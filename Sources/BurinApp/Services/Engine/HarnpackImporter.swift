//
//  HarnpackImporter.swift
//  BurinApp
//
//  IDE entry point for the .harnpack import + run flow.
//  Triggered by File → Import Pack… (see `burinApp.swift` and
//  `EditorView+Observers.swift`).
//
//  The IDE owns the UX:
//    1. NSOpenPanel chooses a local .harnpack file.
//    2. `HarnWorkflowPreviewRunner` reads the bundle's manifest summary
//       (graph digest, bundle id/version, trigger ids).
//    3. A trust modal asks the user whether to allow the pack. For
//       unsigned bundles a "remember unsigned override" toggle persists
//       to `~/.burin/harnpack-trust.json` so the modal doesn't re-prompt
//       on every import.
//    4. On accept, `HarnWorkflowRunReceiptRunner` runs the bundle and
//       returns the Release record (`HarnWorkflowRunReceipt`). The
//       receipt is written to `<project>/.burin/receipts/harnpack-<id>.json`
//       so the existing AuditTrailPanel / ReceiptStore picks it up
//       on the next file-watcher tick.
//
//  Harn owns the verify + run steps (this is the shell-out path); the
//  importer is a thin glue layer.
//

import AppKit
import BurinCore
import Foundation
import UniformTypeIdentifiers
import LSPClient

@MainActor
public enum HarnpackImporter {

    /// Launch the full flow: pick a file, preview, prompt for trust,
    /// run, persist the receipt. Called from the File → Import Pack…
    /// menu observer.
    public static func runImport(projectRoot: String?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a .harnpack bundle to import"
        if let harnpackType = UTType(filenameExtension: "harnpack") {
            panel.allowedContentTypes = [harnpackType]
        }
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        runImport(bundlePath: url.path, projectRoot: projectRoot)
    }

    /// Run the import flow against a known bundle path. Surfaced so
    /// callers other than the menu (e.g. the assistive command router
    /// in `burinApp.swift`'s `burin://` URL handler) can drive the
    /// flow with a pre-resolved path.
    public static func runImport(bundlePath: String, projectRoot: String?) {
        if let projectRoot, !ProjectPrograms.mayRun(in: projectRoot) { return }
        Task.detached(priority: .userInitiated) {
            let result = Result<HarnpackImportOutcome, Error> {
                try HarnpackImportFlow.execute(
                    bundlePath: bundlePath,
                    projectRoot: projectRoot,
                    trustStore: HarnpackTrustStore(),
                    askForTrust: { request in
                        // Hop back to the main thread for the modal,
                        // then return the user's answer.
                        DispatchQueue.main.sync {
                            HarnpackTrustAlert.show(request: request)
                        }
                    }
                )
            }
            await MainActor.run {
                present(result: result)
            }
        }
    }

    @MainActor
    private static func present(result: Result<HarnpackImportOutcome, Error>) {
        switch result {
        case .success(let outcome):
            switch outcome {
            case .cancelled(let reason):
                let alert = NSAlert()
                alert.messageText = String(localized: "Import cancelled")
                alert.informativeText = reason
                alert.alertStyle = .informational
                alert.addButton(withTitle: String(localized: "OK"))
                alert.runModal()
            case .ran(let release, let savedTo):
                HarnpackReleaseAlert.show(release: release, savedTo: savedTo)
            }
        case .failure(let error):
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = String(localized: "Import failed")
            alert.informativeText = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
        }
    }
}

/// The trust prompt input. Surfaces enough info for the modal to
/// render the key id, fingerprint, harn version, and first-seen
/// status. `signedFor == nil` means the bundle is unsigned.
public struct HarnpackTrustRequest: Sendable {
    public let bundleId: String
    public let bundleVersion: String
    public let harnVersion: String
    public let signedFor: SignedFor?
    public let previousEntry: HarnpackTrustEntry?
    /// Capability scopes the bundle's extension declares (from
    /// `[package].permissions`), enumerated for install-time consent. Empty
    /// when the bundle is not an extension.
    public let requestedScopes: [String]
    /// Publisher display name, if the bundle is an extension.
    public let publisher: String?
    /// Whether the publisher is a trusted first party. Third-party extensions
    /// get the warning-triangle treatment + a louder consent prompt.
    public let isFirstParty: Bool

    public init(
        bundleId: String,
        bundleVersion: String,
        harnVersion: String,
        signedFor: SignedFor?,
        previousEntry: HarnpackTrustEntry?,
        requestedScopes: [String] = [],
        publisher: String? = nil,
        isFirstParty: Bool = false
    ) {
        self.bundleId = bundleId
        self.bundleVersion = bundleVersion
        self.harnVersion = harnVersion
        self.signedFor = signedFor
        self.previousEntry = previousEntry
        self.requestedScopes = requestedScopes
        self.publisher = publisher
        self.isFirstParty = isFirstParty
    }

    public struct SignedFor: Sendable {
        public let keyId: String
        public let fingerprint: String?
        public let algorithm: String?

        public init(keyId: String, fingerprint: String?, algorithm: String?) {
            self.keyId = keyId
            self.fingerprint = fingerprint
            self.algorithm = algorithm
        }
    }

    public var isUnsigned: Bool { signedFor == nil }
    /// True when this bundle declares extension contributions/scopes.
    public var isExtension: Bool { !requestedScopes.isEmpty || publisher != nil }
}

/// User's answer from the trust modal.
public enum HarnpackTrustDecision: Sendable {
    case allowAndRemember
    case allowOnce
    case deny
}

public enum HarnpackImportOutcome: Sendable {
    case ran(release: HarnWorkflowRunReceipt, savedTo: String?)
    case cancelled(reason: String)
}

/// Pure flow — separated from `HarnpackImporter` so unit tests can
/// drive it without spinning up AppKit.
public enum HarnpackImportFlow {

    /// Fetch the manifest summary for a bundle path. Defaulted to
    /// `HarnWorkflowPreviewRunner` but injectable so tests can stub
    /// the subprocess shell-out.
    public typealias PreviewProvider = (
        _ bundlePath: String,
        _ projectRoot: String
    ) throws -> HarnWorkflowPreview

    /// Run the bundle and return a Release receipt. Injectable for
    /// the same reason.
    public typealias RunProvider = (
        _ bundlePath: String,
        _ projectRoot: String,
        _ receiptOutPath: String
    ) throws -> HarnWorkflowRunReceiptResult

    /// The open folder must be trusted as well as the pack: Harn runs the pack
    /// in that folder. With no folder open only the pack is asked about.
    public static func execute(
        bundlePath: String,
        projectRoot openFolder: String?,
        trustStore: HarnpackTrustStore,
        previewProvider: PreviewProvider? = nil,
        runProvider: RunProvider? = nil,
        askForTrust: (HarnpackTrustRequest) -> HarnpackTrustDecision
    ) throws -> HarnpackImportOutcome {
        let projectRoot = openFolder ?? BurinPlatformPaths.homeDirectory
        let requireTrust: @Sendable (String) throws -> Void = { folder in
            if openFolder != nil { try WorkspaceTrustStore.shared.requireProjectPrograms(in: folder) }
        }
        let previewProvider = previewProvider ?? { bundle, root in
            try HarnWorkflowPreviewRunner(requireTrust: requireTrust).previewBundle(at: bundle, projectRoot: root)
        }
        let runProvider = runProvider ?? { bundle, root, receiptOut in
            try HarnWorkflowRunReceiptRunner(requireTrust: requireTrust).runBundle(
                at: bundle,
                projectRoot: root,
                options: HarnWorkflowRunReceiptOptions(receiptOutPath: receiptOut, timeoutSeconds: 60)
            )
        }
        let preview: HarnWorkflowPreview
        do {
            preview = try previewProvider(bundlePath, projectRoot)
        } catch {
            return .cancelled(reason: previewFailureReason(error: error, bundle: bundlePath))
        }

        // Today's `harn workflow preview --json` doesn't surface
        // signature metadata; every harn-v0.8.25 pack ships unsigned.
        // Once Harn lands E6.3 (signed packs) we'll plumb the real
        // signature through here — for now `signedFor` is always nil.
        let identity = preview.extensionIdentity
        let trustRequest = HarnpackTrustRequest(
            bundleId: preview.bundleId,
            bundleVersion: preview.bundleVersion,
            harnVersion: "(see manifest)",
            signedFor: nil,
            previousEntry: nil,
            requestedScopes: identity?.permissions ?? [],
            publisher: identity?.publisher,
            isFirstParty: ExtensionRegistry.defaultFirstPartyCheck(preview.bundleId)
        )
        // F8 mitigation: check the per-bundle unsigned override (the global
        // "__unsigned__" entry no longer exists). Pass the actual bundleId
        // so approving pack A never silently auto-approves pack B.
        if trustRequest.isUnsigned, !trustStore.isUnsignedAllowed(bundleId: preview.bundleId) {
            let decision = askForTrust(trustRequest)
            switch decision {
            case .deny:
                return .cancelled(
                    reason: "Aborted: refused unsigned harnpack. " +
                        "Re-run after the publisher signs the bundle, " +
                        "or accept once to add the unsigned override."
                )
            case .allowAndRemember:
                _ = trustStore.trustUnsigned(bundleId: preview.bundleId)
            case .allowOnce:
                break
            }
        }

        let receiptDirectory = (projectRoot as NSString)
            .appendingPathComponent(".burin/receipts")
        let receiptFileName = ReceiptStore.harnpackReceiptFileName(
            bundleId: preview.bundleId,
            digestPrefix: preview.graphDigestHashShort
        )
        let receiptOutPath = (receiptDirectory as NSString)
            .appendingPathComponent(receiptFileName)

        // If this bundle is an extension (declares `[[contributes]]`), cache
        // its contribution metadata so the ExtensionRegistry picks it up at
        // launch. The user already consented via the trust prompt above; the
        // declared scopes are enumerable from `preview.extensionIdentity`.
        if preview.isExtension, let metadata = preview.metadata {
            if let dir = try? ExtensionStore().installManifest(
                extensionId: preview.bundleId, metadata: metadata) {
                // Unpack the bundle's contribution assets (preview HTML, theme
                // JSON, …) into the install dir so the host can load them; the
                // dir becomes the web `bundleRoot`. Best-effort: the manifest
                // (and thus the contributions) is already cached.
                extractBundleAssets(bundlePath: bundlePath, into: dir)
            }
        }

        let result: HarnWorkflowRunReceiptResult
        do {
            result = try runProvider(bundlePath, projectRoot, receiptOutPath)
        } catch {
            return .cancelled(reason: runFailureReason(error: error, bundle: bundlePath))
        }
        return .ran(release: result.receipt, savedTo: result.savedTo)
    }

    /// Extract a `.harnpack` (tar.zst) into `dir`. Bundled contribution assets
    /// land at their bundle-relative paths (`assets/…`, `canon/…`, `SKILL.md`);
    /// the runtime files (`sources/`, `bytecode/`, manifest, sbom) come along
    /// too but are harmless. Best-effort — the manifest is already cached, and
    /// contributions that need no assets work regardless. macOS bsdtar supports
    /// `--zstd`.
    private static func extractBundleAssets(bundlePath: String, into dir: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["--zstd", "-xf", bundlePath, "-C", dir]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try ChildProcessLaunch.launch(process)
            process.waitUntilExit()
        } catch {
            // Best-effort; ignore extraction failures.
        }
    }

    private static func previewFailureReason(error: Error, bundle: String) -> String {
        let head = "Could not read .harnpack manifest"
        let detail = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        return "\(head): \(detail) (bundle: \(bundle))"
    }

    private static func runFailureReason(error: Error, bundle: String) -> String {
        let head = "Could not write the import receipt"
        let detail = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        return "\(head): \(detail) (bundle: \(bundle))"
    }
}

private extension HarnWorkflowPreview {
    /// Short prefix of the graph digest for filename use. The full
    /// digest stays in the receipt body — this is just to avoid
    /// `harnpack-hello.json` colliding across bundles with the same
    /// id but different graphs.
    var graphDigestHashShort: String {
        let digest = graphDigest
        let stripped = digest.contains(":") ? digest.split(separator: ":").last.map(String.init) ?? digest : digest
        return String(stripped.prefix(12))
    }
}
