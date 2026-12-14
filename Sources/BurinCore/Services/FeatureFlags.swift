import Foundation
import BurinHostCoreBindings

private let featureFlagReadPolicy = BurinHostCoreBindings.featureFlagReadPolicy()
private let enabledFeatureFlagVariants = Set(featureFlagReadPolicy.enabledVariants)
private let featureFlagsLogger = BurinLogger(subsystem: "com.burin.code", category: "FeatureFlags")

public enum FlagSource: String, Sendable, Codable {
    case rollout
    case override
    case `default`
    case disabled
    case local

    init(_ source: BurinHostCoreBindings.FlagSource) {
        switch source {
        case .rollout: self = .rollout
        case .override: self = .override
        case .default: self = .default
        case .disabled: self = .disabled
        case .local: self = .local
        }
    }
}

public struct FlagValue: Sendable, Equatable, Codable {
    public let variant: String
    public let source: FlagSource
    public let isOn: Bool

    public init(variant: String, source: FlagSource) {
        self.variant = variant
        self.source = source
        self.isOn = enabledFeatureFlagVariants.contains(variant)
    }

    init(_ value: BurinHostCoreBindings.ResolvedFeatureFlag) {
        variant = value.variant
        source = FlagSource(value.source)
        isOn = value.enabled
    }

    private enum CodingKeys: String, CodingKey {
        case variant, source
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            variant: try values.decode(String.self, forKey: .variant),
            source: try values.decode(FlagSource.self, forKey: .source)
        )
    }
}

/// The Rust reader embeds the shared cache policy and projects it once.
public struct FeatureFlagCachePolicy: Sendable, Codable, Equatable {
    public let refreshIntervalSeconds: TimeInterval
    public let maximumCacheAgeSeconds: TimeInterval
    public let maximumFutureSkewSeconds: TimeInterval

    public static let shared = FeatureFlagCachePolicy(
        refreshIntervalSeconds: TimeInterval(featureFlagReadPolicy.refreshIntervalSeconds),
        maximumCacheAgeSeconds: TimeInterval(featureFlagReadPolicy.maximumCacheAgeSeconds),
        maximumFutureSkewSeconds: TimeInterval(featureFlagReadPolicy.maximumFutureSkewSeconds)
    )
}

/// Native file access and observers around the shared Rust snapshot resolver.
public final class FeatureFlags: @unchecked Sendable {
    public static let shared = FeatureFlags()

    private let lock = NSLock()
    private var values: [String: FlagValue] = [:]
    private var requestedVariants: [String: String] = [:]
    private var requestsValid = true
    private var observers: [UUID: (String, FlagValue) -> Void] = [:]
    private let basePath: () -> URL
    private let now: @Sendable () -> Date

    public convenience init(basePath: @escaping () -> URL = { FeatureFlags.defaultBurinHome() }) {
        self.init(basePath: basePath, now: { Date() })
    }

    init(basePath: @escaping () -> URL, now: @Sendable @escaping () -> Date) {
        self.basePath = basePath
        self.now = now
        refreshFromDisk()
    }

    public static func defaultBurinHome() -> URL {
        URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true)
    }

    public var cachePath: URL {
        if let override = environmentPath("BURIN_FLAGS_FILE") {
            return URL(fileURLWithPath: override)
        }
        return basePath().appendingPathComponent("flags.json")
    }

    public var localOverlayPath: URL {
        if let override = environmentPath("BURIN_FLAGS_LOCAL_FILE") {
            return URL(fileURLWithPath: override)
        }
        return basePath().appendingPathComponent("flags.local.json")
    }

    /// Resolve both files once. Notify observers only when effective values change.
    @discardableResult
    public func refreshFromDisk() -> Bool {
        let cacheURL = cachePath
        let overlayURL = localOverlayPath
        let overlay = readFlagOverlay(overlayURL)
        let snapshot = BurinHostCoreBindings.resolveFeatureFlagSnapshot(
            cache: try? String(contentsOf: cacheURL, encoding: .utf8),
            overlay: overlay.text,
            observedAtUnixMs: Int64((now().timeIntervalSince1970 * 1_000).rounded())
        )
        switch snapshot.cacheDisposition {
        case .malformed:
            featureFlagsLogger.warning("Ignoring malformed flag cache at \(cacheURL.path)")
        case .invalidTimestamp:
            featureFlagsLogger.warning("Ignoring flag cache at \(cacheURL.path): evaluated_at is not RFC 3339")
        case .stale:
            featureFlagsLogger.warning("Ignoring stale flag cache at \(cacheURL.path)")
        case .future:
            featureFlagsLogger.warning("Ignoring future-dated flag cache at \(cacheURL.path)")
        case .missing, .ready:
            break
        }
        if snapshot.overlayDisposition == .malformed {
            featureFlagsLogger.warning("Ignoring malformed local flag overlay at \(overlayURL.path)")
        }
        let nextValues = snapshot.values.mapValues { FlagValue($0) }

        lock.lock()
        let allKeys = Set(values.keys).union(nextValues.keys)
        let changedPairs: [(String, FlagValue)] = allKeys.compactMap { key in
            guard values[key] != nextValues[key] else { return nil }
            return (key, nextValues[key] ?? FlagValue(variant: "off", source: .default))
        }
        values = nextValues
        requestedVariants = snapshot.requestedVariants
        requestsValid = snapshot.requestsValid && overlay.valid
        let observersSnapshot = Array(observers.values)
        lock.unlock()
        for sink in observersSnapshot {
            for (key, value) in changedPairs {
                sink(key, value)
            }
        }
        return !changedPairs.isEmpty
    }

    public func variant(_ key: String, fallback: String = "off") -> FlagValue {
        lock.lock()
        defer { lock.unlock() }
        return values[key] ?? FlagValue(variant: fallback, source: .default)
    }

    /// The host injects this resolved map into the sandboxed pipeline input.
    public func effectiveVariants() -> [String: String] {
        snapshot().variants
    }

    public struct Snapshot: Sendable {
        public let variants: [String: String]
        public let requestedVariants: [String: String]
        public let requestsValid: Bool
    }

    public func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            variants: values.mapValues { $0.variant },
            requestedVariants: requestedVariants,
            requestsValid: requestsValid
        )
    }

    public func isEnabled(_ key: String) -> Bool {
        variant(key).isOn
    }

    @discardableResult
    public func observe(_ sink: @escaping (String, FlagValue) -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = sink
        lock.unlock()
        return id
    }

    public func cancel(_ token: UUID) {
        lock.lock()
        observers.removeValue(forKey: token)
        lock.unlock()
    }
}

private func environmentPath(_ name: String) -> String? {
    guard let raw = ProcessInfo.processInfo.environment[name] else {
        return nil
    }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func readFlagOverlay(_ url: URL) -> (text: String?, valid: Bool) {
    do {
        return (try String(contentsOf: url, encoding: .utf8), true)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
        return (nil, true)
    } catch {
        return (nil, false)
    }
}
