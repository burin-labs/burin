//
//  HarnHostServer+ProjectHostCapabilities.swift
//  BurinCore
//

import Foundation

extension HarnHostServer {
    /// `workspace.search`, returning the structured result pinned by
    /// `lib/host/workspace-search-contract.harn`.
    ///
    /// The dict is the contract, not a convenience: `files_searched` is what
    /// separates "the request selected no files" from "the text is not there",
    /// and a prose-only reply cannot carry that distinction. Every parameter
    /// the caller can set is forwarded — `path` in particular, whose absence
    /// here silently widened every scoped search to the whole project.
    func handleWorkspaceSearch(params: ACPValue) -> ACPValue {
        let object = params.objectValue
        let pattern = object?["pattern"]?.stringValue ?? ""
        guard !pattern.isEmpty else {
            return .string("Error: missing required text pattern")
        }
        guard let toolExec = environment.toolExecutor else {
            return .string("Error: text pattern search is unavailable on this host")
        }

        var input: [String: Any] = ["pattern": pattern]
        if let path = object?["path"]?.stringValue, !path.isEmpty {
            input["path"] = path
        }
        if let glob = object?["glob"]?.stringValue ?? object?["file_glob"]?.stringValue, !glob.isEmpty {
            input["file_glob"] = glob
        }
        if let caseInsensitive = object?["case_insensitive"]?.boolValue {
            input["case_insensitive"] = caseInsensitive
        }
        if let maxMatches = object?["max_matches"]?.intValue {
            input["max_matches"] = maxMatches
        }

        let result = toolExec.workspaceSearch(input)
        if let failure = result.failure {
            return .string(failure)
        }
        return .object([
            "matches": .array(
                result.matches.map { match in
                    .object([
                        "path": .string(match.path),
                        "line": .int(match.line),
                        "text": .string(match.text),
                        "context_before": .array([]),
                        "context_after": .array([])
                    ])
                }
            ),
            "files_searched": .int(result.filesSearched),
            "backend": .string(result.backend)
        ])
    }
    func handleLSPRequest(method: String, params: ACPValue) async -> ACPValue {
        guard let lspManager = environment.lspManager else {
            if method == "diagnostics" {
                return .object([
                    "diagnostics": .array([]),
                    "error_count": .int(0),
                    "warning_count": .int(0),
                    "available": .bool(false),
                    "message": .string("LSP not available")
                ])
            }
            return .object([
                "success": .bool(false),
                "locations": .array([]),
                "message": .string("LSP not available")
            ])
        }

        return await LSPRPC.handle(
            op: method,
            args: params.objectValue ?? [:],
            projectRoot: environment.projectRoot,
            manager: lspManager
        )
    }

    func handleProjectMetadataGet(params: ACPValue) -> ACPValue {
        let dir = params.objectValue?["dir"]?.stringValue ?? ""
        let namespace = params.objectValue?["namespace"]?.stringValue
        let traceBuiltins = ProcessInfo.processInfo.environment["BURIN_TRACE_HARN_BUILTINS"] == "1"
        guard let store = context.directoryMetadata else {
            // Missing store is expected for ad-hoc debug-launched scripts
            // that don't carry an enriched DirectoryMetadataStore — e.g.
            // when the user clicks Play on auto.harn outside an enriched
            // project. Gate the log behind the trace flag so it doesn't
            // spam the Output tab during normal use.
            if traceBuiltins {
                writeToStandardError("[metadata_get] missing store dir=\(dir) namespace=\(namespace ?? "<all>")\n")
            }
            return .null
        }
        let metadata = store.resolve(directory: dir)
        if let namespace {
            guard let fields = metadata.namespace(namespace) else {
                if traceBuiltins {
                    let available = metadata.namespaces.keys.sorted().joined(separator: ",")
                    writeToStandardError("[metadata_get] empty dir=\(dir) namespace=\(namespace) available=[\(available)] entries=\(store.entries.count)\n")
                }
                return .null
            }
            if traceBuiltins {
                writeToStandardError("[metadata_get] hit dir=\(dir) namespace=\(namespace) fields=\(fields.keys.sorted()) entries=\(store.entries.count)\n")
            }
            return .object(fields.mapValues { $0.asACPValue })
        }
        var result: [String: ACPValue] = [:]
        for (name, fields) in metadata.namespaces {
            result[name] = .object(fields.mapValues { $0.asACPValue })
        }
        return .object(result)
    }
    func handleProjectMetadataInspect(params: ACPValue) -> ACPValue {
        let dir = params.objectValue?["dir"]?.stringValue ?? ""
        let namespace = params.objectValue?["namespace"]?.stringValue ?? ""
        let key = params.objectValue?["key"]?.stringValue
        let hasStore = context.directoryMetadata != nil

        let store = context.directoryMetadata ?? DirectoryMetadataStore()
        let metadataManager = MetadataManager(projectRoot: environment.projectRoot)
        metadataManager.metadataStore = store
        let payload = Self.metadataInspectPayload(
            dir: dir,
            namespace: namespace,
            key: key,
            metadataManager: metadataManager
        )
        if ProcessInfo.processInfo.environment["BURIN_TRACE_HARN_BUILTINS"] == "1" {
            writeToStandardError("[metadata_inspect] dir=\(dir) ns=\(namespace) key=\(key ?? "nil") hasStore=\(hasStore) payloadKeys=\(payload.keys.sorted())\n")
        }
        return .object(payload)
    }

    private static func metadataInspectPayload(
        dir: String,
        namespace: String,
        key: String?,
        metadataManager: MetadataManager
    ) -> [String: ACPValue] {
        let resolved = metadataManager.metadataStore.resolve(directory: dir)
        let originDir = metadataManager.metadataStore.originDirectory(
            for: dir,
            namespace: namespace,
            key: key
        )
        let inspectionDir = originDir ?? dir
        let missingStructureHash = resolved.structureHash == nil
        let missingContentHash = resolved.contentHash == nil
        let changeTier: MetadataChangeTier
        if !missingStructureHash && !missingContentHash {
            changeTier = metadataManager.classifyChange(directory: inspectionDir)
        } else {
            changeTier = .none
        }

        var payload: [String: ACPValue] = [
            "dir": .string(dir),
            "namespace": .string(namespace),
            "origin_dir": originDir.map(ACPValue.string) ?? .null,
            "inspected_dir": .string(inspectionDir),
            "missing_structure_hash": .bool(missingStructureHash),
            "missing_content_hash": .bool(missingContentHash),
            "stale_tier1": .bool(changeTier == .structure || changeTier == .content),
            "stale_tier2": .bool(changeTier == .content),
            "has_enriched_at": .bool(resolved.enrichedAt != nil),
            "enriched_at_ms": resolved.enrichedAt.map {
                .double($0.timeIntervalSince1970 * 1000)
            } ?? .null,
            "structure_hash": resolved.structureHash.map(ACPValue.string) ?? .null,
            "content_hash": resolved.contentHash.map(ACPValue.string) ?? .null
        ]

        if !namespace.isEmpty {
            let resolvedFields = resolved.namespace(namespace) ?? [:]
            payload["resolved"] = .object(resolvedFields.mapValues(\.asACPValue))
            if let originDir,
               let originFields = metadataManager.metadataStore.entries[originDir]?.namespace(namespace) {
                payload["origin"] = .object(originFields.mapValues(\.asACPValue))
            } else {
                payload["origin"] = .null
            }
        } else {
            payload["resolved"] = .object(resolved.namespaces.mapValues { .object($0.mapValues(\.asACPValue)) })
            payload["origin"] = .null
        }

        return payload
    }

    func handleSessionChangedPaths() -> ACPValue {
        guard let toolExec = environment.toolExecutor else {
            return .array([])
        }
        var seen = Set<String>()
        var paths: [ACPValue] = []
        for path in toolExec.changedFiles.map(\.path) where seen.insert(path).inserted {
            paths.append(.string(path))
        }
        return .array(paths)
    }
    func handleProjectFileIndex() -> ACPValue {
        guard let scanResult = environment.scanResult else {
            return .array([])
        }
        return .array(scanResult.files.map { file in
            .object([
                "path": .string(file.relativePath)
            ])
        })
    }

    /// Raw symbol index — returns all symbols with their metadata unsorted.
    /// Harn decides ordering based on context.
    func handleProjectSymbolIndex() -> ACPValue {
        guard let scanResult = environment.scanResult else {
            return .array([])
        }
        return .array(scanResult.symbols.map { $0.projectHostPayload() })
    }

    /// Task-ranked symbol index for candidate discovery and context assembly.
    func handleProjectSymbolRank(params: ACPValue) -> ACPValue {
        guard let scanResult = environment.scanResult else {
            return .array([])
        }
        let object = params.objectValue ?? [:]
        let task = object["task"]?.stringValue ?? ""
        let maxResults = object["max_results"]?.intValue ?? 24
        let deprioritizeTests = object["deprioritize_tests"]?.boolValue ?? true
        let ranked = SymbolRelevance.rank(
            task: task,
            symbols: scanResult.symbols,
            maxResults: max(1, maxResults),
            deprioritizeTests: deprioritizeTests
        )
        return .array(ranked.map {
            $0.symbol.projectHostPayload(score: $0.score, matchedKeywords: Array($0.matchedKeywords))
        })
    }

    /// Compute semantic similarity between two descriptive strings.
    /// Used by Harn lookup for embedding-based reranking of missing-symbol suggestions.
    func handleSymbolSimilarity(params: ACPValue) -> ACPValue {
        let a = params.objectValue?["a"]?.stringValue ?? ""
        let b = params.objectValue?["b"]?.stringValue ?? ""
        guard !a.isEmpty, !b.isEmpty else { return .double(0) }
        return .double(SymbolRelevance.similarity(a, b))
    }

    func handleProjectMetadataSet(params: ACPValue) -> ACPValue {
        let dir = params.objectValue?["dir"]?.stringValue ?? ""
        let namespace = params.objectValue?["namespace"]?.stringValue ?? ""
        let value = params.objectValue?["value"] ?? .null

        var data: [String: MetadataValue] = [:]
        if let dict = value.objectValue {
            for (key, item) in dict {
                data[key] = MetadataValue(from: item)
            }
        } else if let strValue = value.stringValue {
            data[namespace] = .string(strValue)
        }
        guard !data.isEmpty else { return .null }

        let keys = data.keys.sorted().joined(separator: ",")
        writeToStandardError("[metadata_set] dir=\(dir.isEmpty ? "." : dir) ns=\(namespace) keys=[\(keys)] via=\(context.metadataManager != nil ? "manager" : "store")\n")
        if let manager = context.metadataManager {
            manager.set(directory: dir, namespace: namespace, data: data)
        } else {
            metadataFallbackLock.lock()
            defer { metadataFallbackLock.unlock() }
            if var store = context.directoryMetadata {
                var meta = store.entries[dir] ?? DirectoryMetadata()
                meta.setNamespace(namespace, data)
                store.entries[dir] = meta
                context.directoryMetadata = store
            }
        }
        return .null
    }
    func handleProjectMetadataSave() throws -> ACPValue {
        if let manager = context.metadataManager {
            do {
                try manager.save()
            } catch {
                writeToStandardError("[metadata_save] FAILED via=manager \(error)\n")
                throw MetadataNotSaved(cause: error)
            }
            let store = manager.metadataStore
            let state = store.effectiveReadyState()
            writeToStandardError("[metadata_save] via=manager dirs=\(store.entries.count) readyState=\(state)\n")
        } else if let store = context.directoryMetadata {
            do {
                try store.save(to: environment.projectRoot)
            } catch {
                writeToStandardError("[metadata_save] FAILED via=store \(error)\n")
                throw MetadataNotSaved(cause: error)
            }
            metadataFallbackLock.lock()
            context.directoryMetadata?.markSaved(store.entries)
            metadataFallbackLock.unlock()
            let state = store.effectiveReadyState()
            writeToStandardError("[metadata_save] via=store dirs=\(store.entries.count) readyState=\(state)\n")
        }
        return .null
    }
    func handleProjectMetadataStale() -> ACPValue {
        guard let manager = context.metadataManager else {
            return .object(["any_stale": .bool(false), "tier1": .array([]), "tier2": .array([])])
        }
        let tier1 = Array(manager.staleTier1)
        let tier2 = Array(manager.staleTier2)
        let anyStale = !tier1.isEmpty || !tier2.isEmpty
        return .object([
            "any_stale": .bool(anyStale),
            "tier1": .array(tier1.map { .string($0) }),
            "tier2": .array(tier2.map { .string($0) })
        ])
    }
    func handleProjectMetadataRefreshHashes() -> ACPValue {
        context.metadataManager?.refreshStaleHashes()
        return .null
    }

    /// Route the readiness snapshot through the librarian registry so durable
    /// context reads share the same facade used by the agent host handlers.
    func handleProjectIntakeStatus() async -> ACPValue {
        let registry = await librarianRegistry()
        let readiness = await ProjectContextReadiness.capture(
            projectRoot: environment.projectRoot,
            scanResult: environment.scanResult,
            metadataStore: context.metadataManager?.metadataStore ?? context.directoryMetadata,
            librarianRegistry: registry
        )
        return readiness.intakeStatusACP()
    }

    /// `project.peer_presence` — per-checkout concurrent-agent coordination on the
    /// IDE surface. Mirrors the Rust host capability's op-based dispatch:
    /// `peers` (read-only scan), `claim` (scan + decide + write my lease),
    /// `heartbeat`, `release`. The IDE does NOT create the worktree here (git
    /// worktree orchestration lives in `BurinApp`'s `GitService`); a
    /// `take_worktree` verdict is reported back so the app layer can pivot.
    func handleProjectPeerPresence(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let op = object["op"]?.stringValue ?? "peers"
        let sessionID = object["session_id"]?.stringValue ?? ""
        let store = PeerPresenceStore(projectRoot: environment.projectRoot)

        switch op {
        case "claim":
            let surface = object["surface"]?.stringValue ?? "ide"
            let hotPaths = object["hot_paths"]?.arrayValue?.compactMap { $0.stringValue } ?? []
            let startedAt = object["started_at"]?.intValue ?? 0
            // `force` proceeds even on overlap — set by the intent handshake after
            // an overlapping peer answered `release`, so we don't re-derive a
            // spurious pivot. Parity with the Rust host.
            let force = object["force"]?.boolValue ?? false
            let peers = store.scanLivePeers(keepSession: sessionID)
            let verdict = force
                ? PeerPresenceVerdict.proceed
                : PeerPresenceStore.decide(peers: peers, myHotPaths: hotPaths)
            let lease = store.myLease(
                sessionId: sessionID,
                surface: surface,
                hotPaths: hotPaths,
                startedAt: startedAt
            )
            // On `proceed` the lease stays in this checkout. On `take_worktree`
            // the app layer creates the worktree and re-homes the lease there, so
            // we still publish here for forensics; the verdict drives the pivot.
            store.writeLease(lease)
            return .object([
                "verdict": .string(verdict.rawValue),
                "peers": peersValue(peers)
            ])

        case "heartbeat":
            return .object(["refreshed": .bool(store.heartbeat(sessionId: sessionID))])

        case "release":
            return .object(["released": .bool(store.release(sessionId: sessionID))])

        default:
            let peers = store.scanLivePeers(keepSession: sessionID)
            return .object(["peers": peersValue(peers)])
        }
    }

    private func peersValue(_ peers: [PeerPresenceLease]) -> ACPValue {
        .array(peers.map { peer in
            ACPValue(jsonEncodable: peer) ?? .object([:])
        })
    }

    /// `project.peer_message` — per-recipient structured mailbox on the IDE
    /// surface (the Agent Coordination Protocol's local transport,
    /// `docs/design/agent-coordination-protocol.md`). Mirrors the Rust host
    /// capability's op dispatch: `send` (deliver to a peer's inbox), `poll`
    /// (read + remove my messages), `peek` (read without removing). Stores
    /// messages under `.burin/agents/<session>.inbox/`, alongside the leases.
    func handleProjectPeerMessage(params: ACPValue) -> ACPValue {
        let object = params.objectValue ?? [:]
        let op = object["op"]?.stringValue ?? "peek"
        let store = PeerMessageStore(projectRoot: environment.projectRoot)

        switch op {
        case "send":
            let to = object["to"]?.stringValue ?? ""
            if to.isEmpty {
                return .object(["sent": .bool(false), "error": .string("missing recipient")])
            }
            let messageId = object["id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                ?? PeerMessageStore.newMessageID()
            let message = PeerMessage(
                id: messageId,
                from: object["from"]?.stringValue ?? "",
                to: to,
                ts: Int(Date().timeIntervalSince1970),
                kind: object["kind"]?.stringValue ?? "msg",
                text: object["text"]?.stringValue ?? "",
                refs: object["refs"]?.arrayValue?.compactMap { $0.stringValue } ?? [],
                data: object["data"].flatMap(Self.jsonValue(from:)),
                replyTo: object["reply_to"]?.stringValue ?? ""
            )
            let sent = store.send(message) != nil
            return .object(["sent": .bool(sent), "id": .string(messageId)])

        case "poll":
            let session = object["session_id"]?.stringValue ?? ""
            if session.isEmpty { return .object(["messages": .array([])]) }
            let kind = object["kind"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let messages = store.poll(session: session, kind: kind)
            return .object(["messages": messagesValue(messages)])

        default:
            let session = object["session_id"]?.stringValue ?? ""
            if session.isEmpty { return .object(["messages": .array([])]) }
            let kind = object["kind"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
            let messages = store.peek(session: session, kind: kind)
            return .object(["messages": messagesValue(messages)])
        }
    }

    private func messagesValue(_ messages: [PeerMessage]) -> ACPValue {
        .array(messages.map { ACPValue(jsonEncodable: $0) ?? .object([:]) })
    }

    /// Bridge an inbound ACP value into the schema-light `JSONValue` the message
    /// envelope carries. Both are Codable with identical JSON, so round-trip.
    private static func jsonValue(from value: ACPValue) -> JSONValue? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: data)
    }

}
