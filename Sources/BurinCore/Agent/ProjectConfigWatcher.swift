//
//  ProjectConfigWatcher.swift
//  BurinCore
//
//  Event-driven freshness for the session-stable bootstrap cache (bc#5379).
//
//  bc#5379 moved the project-rules subtree walk (AGENTS.md / CLAUDE.md /
//  .cursorrules / .burin/rules.md / .cursor/rules/*.mdc — up to ~4000 dirs,
//  ~2s on a large monorepo) into a session-stable bootstrap cache so it runs
//  once per session instead of once per turn. The cost: a mid-session edit to
//  an instruction file was not seen until the next session, because nothing
//  invalidated the cache.
//
//  `session_stable_blocks` already folds a host-supplied `project_config_seq`
//  into its cache key. This watcher supplies it for the IDE: a
//  `FileSystemWatcher` over the project root bumps a monotonic counter whenever
//  an instruction file changes, and `AgentPipelineRunner` projects that counter
//  into `runtime.pipeline_input` as `project_config_seq`, read once per turn.
//  The watch is event-driven, so the per-turn walk bc#5379 removed does not
//  come back.
//
//  Scope tradeoff: `FileSystemWatcher`'s default `excludedDirs` drops `.burin`
//  (and .git / node_modules / build output). Excluding `.burin` avoids waking
//  on the hot per-conversation NDJSON/`events.sqlite` writes, at the cost of not
//  observing a mid-session `.burin/rules.md` edit (it applies next session — the
//  pre-wiring behavior). The four primary instruction sources are covered. This
//  mirrors the interactive TUI watcher (`crates/burin-tui/app/src/config_watch.rs`),
//  which — because `notify` delivers all events and only filters afterward —
//  additionally catches `.burin/rules.md`; the small asymmetry is inherent to
//  the two watcher backends and is documented on both sides.
//
//  Freshness contract while discovery is stalled (bc#8875). A file already
//  known to the watcher is re-stat'd on the turn, so an edit to it is seen by
//  the next turn. A file that did not exist when discovery stalled is a
//  different case: the enumerable rules directory is re-listed on the turn,
//  and everything else, including a nested `sub/AGENTS.md`, is found by the
//  60-second recheck below. A nested instruction file created mid-session is
//  therefore picked up within one recheck period, not immediately, and a turn
//  starting inside that window serves the rules as they were. This is the
//  stated behavior, not a gap to be closed by re-resolving every turn: an
//  unchanged tree must never bump `project_config_seq`, because a counter that
//  moves on its own would invalidate the bootstrap cache bc#5379 exists to
//  keep, and `ProjectConfigWatcherTests` asserts that quiet tree in every case.
//  The stalled notice states this bound in plain words with the recheck
//  interval as a number, once, next to the existing stalled notice (bc#9023).
//
//  Pure Foundation — no AppKit. Thread-safe: the counter is a MutexBox read on
//  the pipeline-input callback thread and written on the watcher's dispatch
//  queue.
//

import Crypto
import Foundation

/// What the watcher knows about its own delivery, as opposed to its
/// attachment.
///
/// bc#8875: a starved `fseventsd` accepted the stream and then delivered
/// nothing for two minutes, so `isWatching` was true the whole time the
/// watcher was dead. Attachment is not liveness, and a bool cannot hold the
/// difference.
public enum ProjectConfigWatchHealth: Equatable {
    /// The watcher wrote a probe and saw the daemon report it.
    case live
    /// The daemon did not report this watcher's own probe within the bound.
    /// The string is the plain-words reason, for a person, not a code.
    case stalled(String)
}

/// Thread-safety: every mutable field is behind a `MutexBox`, and the probe
/// and its recheck timer run on one serial queue. Unchecked because the
/// compiler cannot see that invariant through `MutexBox`.
public final class ProjectConfigWatcher: @unchecked Sendable {
    /// How long the daemon gets to report the watcher's own probe write.
    ///
    /// Generous on purpose. A loaded but healthy host delivers in
    /// milliseconds; the sick one delivered nothing in 120 seconds. Anything
    /// in between would trade false alarms for detection speed, and a false
    /// "stalled" costs a per-turn stat rather than correctness.
    private static let livenessBound: TimeInterval = 15

    /// How often a stalled watcher re-probes, so recovery is automatic.
    ///
    /// This number is also the product contract for nested discovery: a
    /// nested instruction file created while discovery is stalled is picked up
    /// within one recheck period, 60 seconds, rather than on the turn that
    /// created it. See the file header for why that bound is stated rather
    /// than closed.
    private static let recheckInterval: TimeInterval = 60

    /// This watcher's recheck period. Production uses the static default.
    private let recheckInterval: TimeInterval
    /// The probe deadline. Production uses the static default; tests can make
    /// a silent backend reach its stalled verdict without a fifteen-second wait.
    private let livenessBound: TimeInterval

    private let projectRoot: String
    private let watcher: FileSystemWatcher
    private let seq = MutexBox<Int>(initialState: 0)
    private let health = MutexBox<ProjectConfigWatchHealth>(initialState: .live)
    /// The stalled notice is said once per session, not once per turn.
    private let noticeDelivered = MutexBox<Bool>(initialState: false)
    /// Last seen size and modification time for each known instruction file,
    /// used only while stalled.
    private let knownFiles = MutexBox<[String: FileStamp]>(initialState: [:])
    /// How many liveness probes have reached a verdict.
    ///
    /// Internal so a test can wait for the probe to CONCLUDE rather than for
    /// the health field to read `.live`, which it already does before the
    /// first probe runs. A test that waits on the field alone passes with the
    /// probe wiring removed, which is how a vacuous liveness assertion looks.
    private let probeVerdicts = MutexBox<Int>(initialState: 0)

    /// The instruction files discovered off the turn, held as paths. A turn
    /// stats this list and nothing else; see `rediscoverInstructionFiles`.
    ///
    /// Paths, not `URL`s, on purpose: `URL` caches resource values, so
    /// re-reading size and modification time from the same `URL` object
    /// returns the first reading forever and every later edit reads as no
    /// change. That is the exact failure this fallback exists to prevent.
    private let knownCandidates = MutexBox<[String]>(initialState: [])
    private let probeQueue = DispatchQueue(label: "com.burin.code.config-watch-probe", qos: .utility)
    /// Behind a lock, not a bare field: it is written from the probe queue on
    /// a state transition and cancelled from `stop()` on whatever thread ends
    /// the session.
    private let recheckTimer = MutexBox<DispatchSourceTimer?>(initialState: nil)

    /// Set by `stop()`, read by the liveness probe before it publishes.
    ///
    /// The probe can be parked in its bounded wait when a session ends. Without
    /// this it would wake after teardown, publish a verdict, and re-arm the
    /// recheck timer, so a stopped watcher could keep mutating its own health
    /// and rescheduling work for a session that is over.
    private let stopped = MutexBox<Bool>(initialState: false)

    /// Whether the adopted set came from the fallback rather than the resolver.
    /// Only a fallback set may be extended by re-enumeration; a set the
    /// resolver named is the resolver's answer.
    private let usingFallbackCandidates = MutexBox<Bool>(initialState: false)

    /// Size, modification time, and a content digest. The digest is what makes
    /// a same-size rewrite inside the filesystem's timestamp granularity visible;
    /// size and mtime alone would read it as unchanged (bc#9890). Instruction
    /// files are small, and only a stalled turn pays for the read.
    struct FileStamp: Equatable {
        let size: Int64
        let modified: Date
        let digest: Data?
    }

    /// Build (but do not start) a watcher over `projectRoot`. Call `start()` at
    /// session start and `stop()` when the session ends.
    /// What the liveness probe reads to decide the daemon answered.
    ///
    /// Injectable for the same reason `noteChangedPaths` is internal: the
    /// product behaviour under a dead daemon must be testable without a dead
    /// daemon. A starved `fseventsd` cannot be summoned on demand, and a
    /// fixture that merely watches a missing directory does not reproduce it
    /// — FSEvents accepts that path and delivers once it appears, so the
    /// probe succeeds and nothing is being tested.
    private let livenessSource: () -> UInt64

    /// Whether a test supplied the liveness signal in place of the backend.
    ///
    /// Production has no injected source, so delivery of the probe's own file
    /// is the only thing that can prove liveness. A test that supplies one is
    /// standing in for the backend and drives that signal itself.
    private let isUsingInjectedLivenessSource: Bool

    /// Where the stalled fallback learns WHICH files to stat.
    ///
    /// One owner: the same resolver the prompt path loads its rules from, so
    /// the fallback cannot name a different set than the thing it is standing
    /// in for. That resolver already reports user-scope files outside the
    /// workspace, editor packs, and nested files, none of which a
    /// project-root list can enumerate correctly.
    ///
    /// `nil` means the question could not be asked, which is not the same as
    /// an empty answer and must never be read as one: the previous set is
    /// kept rather than replaced with nothing.
    ///
    /// Injectable so a test can state a set without spawning a runtime; the
    /// resolver's own correctness is its own, and is tested where it lives.
    public typealias InstructionSourceResolver = @Sendable (String) async -> [String]?

    private let sourceResolver: InstructionSourceResolver

    public convenience init(projectRoot: String) {
        self.init(projectRoot: projectRoot, livenessSource: nil, sourceResolver: nil)
    }

    internal convenience init(projectRoot: String, livenessSource: (() -> UInt64)?) {
        self.init(projectRoot: projectRoot, livenessSource: livenessSource, sourceResolver: nil)
    }

    internal init(
        projectRoot: String,
        livenessSource: (() -> UInt64)?,
        sourceResolver: InstructionSourceResolver?,
        recheckInterval: TimeInterval = ProjectConfigWatcher.recheckInterval,
        livenessBound: TimeInterval = ProjectConfigWatcher.livenessBound,
        watcherBackend: FileSystemWatcherBackend? = nil
    ) {
        // Injectable so the delayed-discovery contract can be MEASURED rather
        // than asserted in prose. A nested instruction file is found by
        // rediscovery on this timer, so the invalidation window for one is the
        // interval, not the session; a test that cannot shrink the interval
        // could only restate that claim.
        self.recheckInterval = recheckInterval
        self.livenessBound = livenessBound
        self.sourceResolver = sourceResolver ?? { root in
            await HarnWorkspaceGuidanceClient.resolve(workspaceRoot: root)
                .flatMap { resolution in
                    resolution.watchPaths(workspaceRoot: root)
                }
        }
        self.projectRoot = projectRoot
        if let watcherBackend {
            self.watcher = FileSystemWatcher(backend: watcherBackend)
        } else {
            self.watcher = FileSystemWatcher(
                path: projectRoot,
                livenessProbeDirectory: BurinGitignoreManager.projectBurinDirectory(
                    projectRoot: projectRoot
                )
            )
        }
        let watcher = self.watcher
        self.isUsingInjectedLivenessSource = livenessSource != nil
        self.livenessSource = livenessSource ?? { watcher.rawEventBatches }
        self.watcher.onChange = { [weak self] changedPaths in
            self?.noteChangedPaths(changedPaths)
        }
    }

    /// Begin watching. Best-effort: a backend that cannot start (or the Noop
    /// backend on unsupported platforms) simply never bumps, leaving the token
    /// at 0 so edits apply next session — never a hard failure.
    public func start() {
        // Before attaching, because the Linux backend places its one
        // probe-directory watch at start and cannot watch a directory that
        // does not exist yet.
        _ = try? BurinGitignoreManager.ensureProjectBurinDirectory(projectRoot: projectRoot)
        watcher.start()
        // Baseline before the probe, so an edit made while the probe is still
        // running is caught by the first stalled stat rather than swallowed
        // into the baseline. The candidate set is discovered once here, not
        // per turn; see `rediscoverInstructionFiles`.
        rediscoverInstructionFiles(rebaseline: true)
        probeLiveness()
    }

    /// Write a probe the daemon must report back, and record whether it did.
    ///
    /// The probe file lives under the project's `.burin/` directory, through
    /// the owner that already creates it. Three things make that the right
    /// place. This watcher already excludes `.burin/` from change semantics,
    /// so proving the daemon is awake can never look like an instruction
    /// edit. The backend counts raw batches before filtering, so an excluded
    /// path still proves delivery. And `ensureProjectBurinDirectory` makes
    /// the directory self-ignoring and owner-only, so a probe never puts a
    /// new untracked entry in front of a person reading `git status`.
    ///
    /// The file is removed on every path once written, including when the
    /// probe succeeds early and when it times out.
    private func probeLiveness() {
        probeQueue.async { [weak self] in
            guard let self = self else { return }
            let probeFile = URL(
                fileURLWithPath: BurinGitignoreManager.projectBurinDirectory(
                    projectRoot: self.projectRoot
                )
            ).appendingPathComponent("watch-probe")
            // Reach a verdict, then clean up, then publish the verdict. A
            // `defer` would have cleaned up AFTER the verdict became visible,
            // which left the probe file on disk for an instant once the
            // watcher already read as live. That instant is a real leftover
            // in the person's project, and it is what failed on a hosted
            // Linux runner.
            let outcome = self.runLivenessProbe(writing: probeFile)
            try? ProjectHousekeeping.removeFile(".burin/watch-probe", in: self.projectRoot)
            // Clean up regardless, publish only if the session is still live.
            // The probe file must not survive a stop; the verdict must not.
            guard !self.stopped.withLock({ $0 }) else { return }
            switch outcome {
            case .live:
                self.leaveStalled()
            case .stalled(let reason):
                self.enterStalled(reason)
            }
        }
    }

    /// Write the probe and wait, bounded, for the backend to report it.
    /// Returns the verdict without publishing it, so the caller can clean up
    /// first.
    private func runLivenessProbe(writing probeFile: URL) -> ProjectConfigWatchHealth {
        guard watcher.isWatching else {
            return .stalled("the file watcher could not attach to this project")
        }
        let before = livenessSource()
        // Armed only when the backend is the one answering. A test that
        // injects a source is standing in for the backend, and arming here
        // too would let the real daemon's delivery override the stand-in.
        let probe = FileSystemDeliveryProbe(path: probeFile.path)
        if !isUsingInjectedLivenessSource {
            watcher.armDeliveryProbe(probe)
        }
        defer { watcher.disarmDeliveryProbe() }
        do {
            // Only the probe write. `start()` already created the directory
            // through its owner, and creating it again here also re-applies
            // its permissions — a change to a direct child of the watched
            // root, which the backend reports. The probe would then be
            // answered by its own setup instead of by the write it is
            // supposed to be measuring, and a Linux negative control proved
            // exactly that: the liveness check passed with the
            // probe-directory watch removed.
            // For the same reason this is a plain write, after a look for a link.
            if let link = ProjectHousekeeping.link(on: ".burin/watch-probe", in: projectRoot) { throw link }
            try Data(UUID().uuidString.utf8).write(to: probeFile)
        } catch {
            // Cannot probe, so cannot claim liveness. A read-only or missing
            // project is a real reason to fall back.
            return .stalled("this project could not be written to for a watcher self-check")
        }
        let deadline = Date().addingTimeInterval(livenessBound)
        while Date() < deadline {
            // A stop must not wait out the liveness bound. `stop()` sets
            // `stopped` before it joins this queue, and the runner calls
            // `stop()` from the defer on every run exit, so without this check
            // aborting a run mid-probe would block for the full bound instead
            // of returning. Checked each poll, so the join waits one poll
            // interval rather than up to fifteen seconds.
            if stopped.withLock({ $0 }) {
                return .stalled("the watcher was stopped before its self-check finished")
            }
            // The probe's OWN file by full path, not any advance of the
            // shared batch counter. On a busy project an unrelated queued event advances
            // that counter within milliseconds, which would mark a starved
            // watcher live and let it leave fallback while serving stale
            // rules. `livenessSource` remains the injection seam a test uses
            // to stand in for the backend; a custom source is trusted as
            // before, since a test that supplies one is driving delivery
            // itself.
            let live = isUsingInjectedLivenessSource
                ? livenessSource() != before
                : probe.isDelivered
            if live {
                return .live
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return .stalled("the system file-event service did not report this watcher's own test write")
    }

    /// Whether the first baseline has been taken. The stalled state can be
    /// entered before it, so the two are reconciled at adoption rather than
    /// left as two timers that can cross.
    private let firstBaseline = MutexBox<Bool>(initialState: false)

    /// The file set currently adopted from the resolver, for a test that has
    /// to wait for adoption before asserting on it.
    internal var statedInstructionSources: [String] { knownCandidates.withLock { $0 } }

    /// The verdict count a test can wait on. Incremented by both outcomes, so
    /// waiting on it never biases toward either.
    internal var completedLivenessProbes: Int { probeVerdicts.withLock { $0 } }

    private func enterStalled(_ reason: String) {
        probeVerdicts.withLock { $0 += 1 }
        let wasLive = health.withLock { current -> Bool in
            let wasLive = current == .live
            current = .stalled(reason)
            return wasLive
        }
        guard wasLive else { return }
        // Re-probe on a timer so recovery needs no restart. Scheduled only on
        // the transition into stalled, so a long outage schedules one timer
        // rather than one per check.
        let timer = DispatchSource.makeTimerSource(queue: probeQueue)
        timer.schedule(deadline: .now() + recheckInterval, repeating: recheckInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            // Rediscover before probing. An instruction file created while
            // the watcher is stalled is invisible to a stat of the old list,
            // so the candidate set is refreshed on this timer rather than on
            // the turn.
            // Rediscover WITHOUT re-baselining: a file that appeared during
            // the outage has no previous stamp, which the comparison already
            // reads as a change, and re-baselining here would swallow it.
            self.rediscoverInstructionFiles(rebaseline: false)
            self.probeLiveness()
        }
        recheckTimer.withLock { existing in
            existing?.cancel()
            existing = timer
        }
        timer.resume()
    }

    private func leaveStalled() {
        probeVerdicts.withLock { $0 += 1 }
        let wasStalled = health.withLock { current -> Bool in
            let wasStalled = current != .live
            current = .live
            return wasStalled
        }
        guard wasStalled else { return }
        recheckTimer.withLock { existing in
            existing?.cancel()
            existing = nil
        }
        // Re-baseline, so the first live event is not compared against stamps
        // taken during the outage.
        rediscoverInstructionFiles(rebaseline: true)
    }

    /// Apply a delivered batch: bump the token when it names an instruction
    /// file, otherwise leave it alone.
    ///
    /// Internal so the decision can be tested without the kernel. Whether an
    /// edit is eventually delivered is the operating system's business and is
    /// covered separately; whether a delivered edit bumps the token is this
    /// type's business, and that must fail deterministically when it breaks
    /// rather than depending on event-delivery latency (bc#8811).
    internal func noteChangedPaths(_ changedPaths: [String]) {
        let dependencies = Set(knownCandidates.withLock { $0 })
        guard changedPaths.contains(where: {
            ProjectConfigWatcher.isInstructionPath($0) || dependencies.contains($0)
        }) else { return }
        seq.withLock { $0 += 1 }
    }

    /// Whether the underlying watcher attached a watch. A watcher that never
    /// attached reports no events forever, which reads exactly like a quiet
    /// project unless this is asked.
    public var isWatching: Bool {
        watcher.isWatching
    }

    /// Stop watching. Safe to call more than once.
    ///
    /// Joins the probe queue before returning, so a probe parked in its
    /// bounded wait cannot publish a verdict or re-arm the recheck timer after
    /// teardown. The barrier is the join: `stopped` makes the probe skip
    /// publishing, and the synchronous hop makes `stop()` mean stopped.
    ///
    /// The join is bounded by one poll interval, not by the liveness bound,
    /// because `stopped` is set before it and the probe's wait loop reads that
    /// flag on each poll. A stop is a control event, so it may not wait out a
    /// measurement it has just made irrelevant.
    public func stop() {
        stopped.withLock { $0 = true }
        recheckTimer.withLock { existing in
            existing?.cancel()
            existing = nil
        }
        watcher.stop()
        probeQueue.sync(flags: .barrier) {}
    }

    /// What the watcher currently knows about its own delivery.
    public var watchHealth: ProjectConfigWatchHealth {
        health.withLock { $0 }
    }

    /// The one-per-session line to show a person, or nil if there is nothing
    /// new to say.
    ///
    /// Said once, in plain words, in the status line and the transcript. A
    /// per-turn repetition of the same sentence is noise, and noise is how a
    /// real warning stops being read.
    public func takeStalledNotice() -> String? {
        guard case .stalled = watchHealth else { return nil }
        let alreadySaid = noticeDelivered.withLock { delivered -> Bool in
            let alreadySaid = delivered
            delivered = true
            return alreadySaid
        }
        guard !alreadySaid else { return nil }
        return "instruction-file watching stalled; checking files each turn. "
            + "A newly created nested instruction file may take up to "
            + "\(Int(recheckInterval)) seconds to take effect."
    }

    /// The current monotonic invalidation token, projected into
    /// `runtime.pipeline_input` as `project_config_seq`. Read once per turn so a
    /// turn sees a stable value for its whole assembly.
    public func currentSeq() -> Int {
        // While stalled, the per-turn read is also the freshness check. This
        // is the bounded fallback: the instruction files this watcher already
        // knows, at the root it already holds, compared by size and
        // modification time. NOT a tree walk — that is the per-turn cost
        // bc#5379 removed, and it stays removed. The trade is that a nested
        // instruction file deeper in the tree is only caught by event
        // delivery until the next liveness recheck rediscovers it.
        if case .stalled = watchHealth {
            refreshEnumerableFallbackCandidates()
            restatKnownInstructionFiles()
        }
        return seq.withLock { $0 }
    }

    /// Ask the resolver which files the rules actually came from, and adopt
    /// exactly that set.
    ///
    /// Nothing here restates the loader's tiers. A hand-maintained list under
    /// the project root was wrong three times in review — it missed the
    /// Copilot pack, the product's own rules file, nested files, and then
    /// user-scope files outside the workspace entirely — because it was a
    /// second owner of a policy that already has one.
    ///
    /// Off the turn on purpose: this runs at `start()` and on each liveness
    /// recheck. What a turn pays is the stat of the adopted list, which is
    /// what bc#5379 asked for when it removed the per-turn walk.
    ///
    /// Dependency paths include imports that were unreadable or stopped by
    /// the resolver's hop or cycle limit, so their later appearance or edit
    /// invalidates the same context as a successfully read instruction file.
    private func rediscoverInstructionFiles(rebaseline: Bool) {
        let root = projectRoot
        let resolve = sourceResolver
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            // A resolver that could not be asked returns nil, which keeps the
            // previous set. Replacing it with an empty list would turn "no
            // answer" into "no instruction files", and every later turn would
            // then read as unchanged.
            // An empty answer is adopted as an empty set and then seeded, so
            // "the resolver found nothing" and "the resolver could not be
            // asked" both leave the stalled turn with something true to stat.
            guard let paths = await resolve(root), !paths.isEmpty else {
                // A resolver that could not be asked must not leave the
                // stalled turn statting nothing. Before the first successful
                // discovery the adopted set is empty, so a failure here used
                // to mean an AGENTS.md edit was missed for as long as the
                // resolver stayed down. Seed the well-known root files so the
                // fallback always has something true to stat, and leave the
                // discovery retryable: the next recheck asks again.
                self.adoptFallbackIfUnseeded()
                return
            }
            self.adopt(paths: paths, rebaseline: rebaseline)
        }
    }

    /// The instruction files this watcher stats when the resolver has not
    /// named a set to stat.
    ///
    /// Derived from `supportedInstructionRelativePaths`, the same registry
    /// `isInstructionPath` recognizes, so a supported name can never be
    /// recognized on an event and missed by the fallback. A hand-written
    /// subset was exactly that bug: a file added later under a supported name
    /// the list did not mention never moved the sequence while stalled.
    ///
    /// Stats paths that do not exist yet on purpose. A supported file created
    /// during a stalled window has to move the sequence, and absent-to-present
    /// is the change that says so.
    private func fallbackCandidatePaths() -> [String] {
        let root = URL(fileURLWithPath: projectRoot)
        var paths = ProjectConfigWatcher.supportedInstructionRelativePaths
            .map { root.appendingPathComponent($0).path }
        // The one supported location that is a directory of rule files rather
        // than a fixed name.
        let rulesDir = root.appendingPathComponent(".cursor/rules")
        let rules = (try? FileManager.default.contentsOfDirectory(atPath: rulesDir.path)) ?? []
        paths.append(
            contentsOf: rules
                .filter { $0.hasSuffix(".mdc") }
                .map { rulesDir.appendingPathComponent($0).path }
        )
        return paths
    }

    /// Re-enumerate the one supported location that is a directory rather than
    /// a fixed name, so a rule file CREATED during a stalled window is stat'd
    /// on the turn after it appears.
    ///
    /// The seeded set was a snapshot: a `.cursor/rules/*.mdc` file added after
    /// seeding was never in the list, so no stalled turn ever looked at it.
    /// Fixed names do not need this, because the fallback already stats paths
    /// that do not exist yet and absent-to-present is the change that reports
    /// a new file.
    ///
    /// Only while the fallback owns the set. A set the resolver named is the
    /// resolver's answer, and this must not append to it.
    ///
    /// One directory listing, not a tree walk. A nested `AGENTS.md` at
    /// arbitrary depth still needs the walk bc#5379 removed, which is why
    /// discovery, not this, is the thing that finds it.
    private func refreshEnumerableFallbackCandidates() {
        guard usingFallbackCandidates.withLock({ $0 }) else { return }
        let refreshed = fallbackCandidatePaths()
        knownCandidates.withLock { current in
            let known = Set(current)
            for path in refreshed where !known.contains(path) {
                current.append(path)
            }
        }
    }

    /// Seed the fallback when discovery has never succeeded, or answered with
    /// nothing.
    ///
    /// Never replaces a non-empty set the resolver produced, and never
    /// rebaselines: the point is that a stalled turn has real paths to stat,
    /// not that this guesses at the project's true instruction set.
    private func adoptFallbackIfUnseeded() {
        let seeded = fallbackCandidatePaths()
        knownCandidates.withLock { current in
            guard current.isEmpty else { return }
            current = seeded
            self.usingFallbackCandidates.withLock { $0 = true }
        }
    }

    private func adopt(paths: [String], rebaseline: Bool) {
        knownCandidates.withLock { $0 = paths }
        // The resolver answered, so this set is its answer and the
        // re-enumeration must not append to it.
        usingFallbackCandidates.withLock { $0 = false }
        guard rebaseline else { return }
        knownFiles.withLock { $0 = currentStamps(of: paths) }
        // The window between attaching and the first baseline is unobserved.
        // Liveness can declare itself stalled after 15 seconds while the
        // resolver is still answering — its own timeout is twice that — and
        // an edit made in between would be absorbed into this very baseline
        // and read as unchanged forever after.
        //
        // So the first baseline taken while stalled invalidates once rather
        // than claiming the files are unchanged. The cost of the bump is one
        // re-read of the project rules; the cost of not bumping is a session
        // serving rules the person already edited, which is the whole defect.
        let unobservedWindow = firstBaseline.withLock { taken -> Bool in
            let first = !taken
            taken = true
            return first
        }
        guard unobservedWindow, case .stalled = watchHealth else { return }
        seq.withLock { $0 += 1 }
    }

    /// Stat and hash one known candidate list. No directory read and no
    /// descent: this is the only part of the fallback a turn pays for.
    ///
    /// Read through `FileManager`, not `URL.resourceValues`, because the
    /// latter caches per `URL` instance and would return the first reading on
    /// every later turn.
    private func currentStamps(of candidates: [String]) -> [String: FileStamp] {
        var stamps: [String: FileStamp] = [:]
        for candidate in candidates {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: candidate),
                let size = attributes[.size] as? NSNumber,
                let modified = attributes[.modificationDate] as? Date
            else { continue }
            let digest = FileManager.default.contents(atPath: candidate).map { Data(SHA256.hash(data: $0)) }
            stamps[candidate] = FileStamp(size: size.int64Value, modified: modified, digest: digest)
        }
        return stamps
    }

    /// Compare the known instruction files against their last stamps and bump
    /// once if anything changed, appeared, or disappeared.
    private func restatKnownInstructionFiles() {
        let fresh = currentStamps(of: knownCandidates.withLock { $0 })
        let changed = knownFiles.withLock { previous -> Bool in
            let changed = previous != fresh
            previous = fresh
            return changed
        }
        if changed {
            seq.withLock { $0 += 1 }
        }
    }

    /// Whether a changed path is a project agent-instruction file the bootstrap
    /// subtree walk reads: `AGENTS.md` / `CLAUDE.md` at any depth, `.cursorrules`
    /// anywhere, `.github/copilot-instructions.md`, or a `.cursor/rules/*.mdc`
    /// rule file, or `.burin/rules.md`. No event names `.burin/rules.md`,
    /// because the watch excludes `.burin` (see the file header); the stalled
    /// fallback stats it directly. The filter states it regardless so the two
    /// sets are the same set.
    /// Over-matching is harmless — an extra re-walk yields the same rules at low
    /// cost — while under-matching would serve stale rules, so this biases toward
    /// catching.
    /// Every supported instruction file that lives at a fixed path relative to
    /// the project root.
    ///
    /// One registry, read by both the event filter and the stalled fallback.
    /// `AGENTS.md`, `CLAUDE.md` and `.cursorrules` are also recognized at any
    /// depth on an event; only their root copies can be stated in advance,
    /// since enumerating every depth is the subtree walk this watcher exists
    /// to avoid. Depth is covered as soon as discovery succeeds.
    static let supportedInstructionRelativePaths = [
        "AGENTS.md",
        "CLAUDE.md",
        ".cursorrules",
        ".github/copilot-instructions.md",
        // Burin's own product tier, and the reason this registry is not just
        // the portable editor packs. No event ever names it, because the watch
        // excludes `.burin`; the stalled fallback stats it directly, which is
        // the only route by which a mid-session edit to it moves the token.
        ".burin/rules.md"
    ]

    static func isInstructionPath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        switch name {
        case "AGENTS.md", "CLAUDE.md", ".cursorrules":
            return true
        case "copilot-instructions.md":
            return url.deletingLastPathComponent().lastPathComponent == ".github"
        case "rules.md":
            // Unreachable while the watch excludes `.burin`, and stated anyway
            // so the filter and the registry name the same set. If that
            // exclusion is ever lifted, this is already right rather than
            // silently under-matching.
            return url.deletingLastPathComponent().lastPathComponent == ".burin"
        default:
            guard name.hasSuffix(".mdc") else { return false }
            // A `.cursor/rules/<name>.mdc` rule file: parent dir "rules",
            // grandparent ".cursor".
            let parent = url.deletingLastPathComponent()
            let grandparent = parent.deletingLastPathComponent()
            return parent.lastPathComponent == "rules"
                && grandparent.lastPathComponent == ".cursor"
        }
    }
}
