import Foundation
import Testing
@testable import BurinCore

@Suite("Protected profile storage")
struct ProtectedProfileStoreTests {
    private let sentinel = "SwiftProtectedSentinel"

    private func profile() -> ProtectedProfile {
        ProtectedProfile(
            revision: 3,
            legalIdentity: .init(givenName: sentinel, familyName: "Traveler"),
            birthDate: "1992-02-29",
            contactDetails: .init(email: "swift-sentinel@example.invalid", phone: "+15550101000")
        )
    }

    @Test("encrypted round trip never writes values")
    func encryptedRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profile.enc")
        let store = ProtectedProfileStore(url: url)
        let key = Data(repeating: 7, count: 32)

        try store.save(profile(), key: key)

        let envelope = try String(contentsOf: url, encoding: .utf8)
        #expect(!envelope.contains(sentinel))
        #expect(try store.load(key: key) == profile())
        #expect(try store.status(key: key).availableClasses == [.legalIdentity, .birthDate, .contactDetails])
        #expect(String(reflecting: profile()) == "ProtectedProfile([REDACTED])")
        #expect(String(describing: profile()) == "ProtectedProfile([REDACTED])")
    }

    @Test("plaintext export is explicit, private, and never overwrites")
    func explicitExport() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("profile.json")
        let store = ProtectedProfileStore(url: directory.appendingPathComponent("profile.enc"))

        try store.export(profile(), to: target)

        #expect(try String(contentsOf: target, encoding: .utf8).contains(sentinel))
        #expect(throws: ProtectedProfileError.self) { try store.export(profile(), to: target) }
        #if !os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #endif
    }

    @Test("wrong key and altered authenticated metadata fail closed")
    func tamperFailsClosed() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("profile.enc")
        let store = ProtectedProfileStore(url: url)
        let key = Data(repeating: 8, count: 32)
        try store.save(profile(), key: key)

        #expect(throws: ProtectedProfileError.self) {
            try store.load(key: Data(repeating: 9, count: 32))
        }
        var envelope = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        envelope["revision"] = 99
        try JSONSerialization.data(withJSONObject: envelope).write(to: url)
        #expect(throws: ProtectedProfileError.self) { try store.load(key: key) }
    }

    @Test("unknown profile fields are rejected")
    func unknownFieldsRejected() throws {
        let data = Data("""
        {"schema":"burin.protected_profile.v1","revision":1,"legal_identity":{"given_name":"A","family_name":"B","secret_extra":"x"}}
        """.utf8)
        #expect(throws: ProtectedProfileError.self) { try ProtectedProfile.decodeValidated(data) }
    }

    @Test("manager owns key custody and exact disclosure")
    func managerCustodyAndDisclosure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = MemoryCredentialBackend()
        let manager = ProtectedProfileManager(
            store: .init(url: directory.appendingPathComponent("profile.enc")),
            credentials: CredentialService(backend: backend)
        )
        try manager.save(profile())
        #expect(backend.get(ProtectedProfileManager.keyAccount) != nil)
        let request = ProtectedDisclosureRequest(
            intentFingerprint: "sha256:" + String(repeating: "a", count: 64),
            provider: "duffel",
            operation: "orders.create",
            environment: .test,
            recipient: "Duffel test mode",
            purpose: "Create the exact approved test order.",
            fieldClasses: [.legalIdentity, .birthDate],
            source: .userProfile,
            requireReauthentication: false
        )
        let disclosed = try manager.disclose(
            request,
            policy: .init(),
            authorization: .init(method: .manual, assurance: .session)
        )
        #expect(disclosed.values.legalIdentity?.givenName == sentinel)
        #expect(disclosed.values.contactDetails == nil)
        #expect(String(reflecting: disclosed) == "ProtectedProfileDisclosure([REDACTED])")
        #expect(String(describing: disclosed) == "ProtectedProfileDisclosure([REDACTED])")
        #expect(try manager.delete())
        #expect(backend.get(ProtectedProfileManager.keyAccount) == nil)
    }

    @Test("required reauthentication fails before disclosure without OS assurance")
    func reauthenticationRequired() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProtectedProfileManager(
            store: .init(url: directory.appendingPathComponent("profile.enc")),
            credentials: CredentialService(backend: MemoryCredentialBackend())
        )
        try manager.save(profile())
        let request = ProtectedDisclosureRequest(
            intentFingerprint: "sha256:" + String(repeating: "b", count: 64),
            provider: "duffel",
            operation: "orders.create",
            environment: .test,
            recipient: "Duffel test mode",
            purpose: "Create the exact approved test order.",
            fieldClasses: [.legalIdentity],
            source: .userProfile,
            requireReauthentication: true
        )

        #expect(throws: ProtectedProfileError.self) {
            try manager.disclose(
                request,
                policy: .init(),
                authorization: .init(method: .manual, assurance: .session)
            )
        }
        let disclosed = try manager.disclose(
            request,
            policy: .init(),
            authorization: .init(method: .manual, assurance: .osReauthenticated)
        )
        #expect(disclosed.metadata.authenticationAssurance == .osReauthenticated)
    }

    @Test("managed policy forbids every non-person disclosure decider")
    func managedPolicyRequiresManualDisclosure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProtectedProfileManager(
            store: .init(url: directory.appendingPathComponent("profile.enc")),
            credentials: CredentialService(backend: MemoryCredentialBackend())
        )
        try manager.save(profile())
        let request = ProtectedDisclosureRequest(
            intentFingerprint: "sha256:" + String(repeating: "c", count: 64),
            provider: "duffel",
            operation: "orders.create",
            environment: .test,
            recipient: "Duffel test mode",
            purpose: "Create the exact approved test order.",
            fieldClasses: [.legalIdentity],
            source: .userProfile,
            requireReauthentication: false
        )

        #expect(throws: ProtectedProfileError.automaticDisclosureForbidden) {
            try manager.disclose(
                request,
                policy: .init(forbidAutomaticDisclosure: true),
                authorization: .init(method: .managedPolicy, assurance: .managed)
            )
        }
        #expect(throws: Never.self) {
            try manager.disclose(
                request,
                policy: .init(forbidAutomaticDisclosure: true),
                authorization: .init(method: .manual, assurance: .session)
            )
        }
    }

    @Test("missing field classes and live fixtures fail with exact reasons")
    func exactPreDispatchFailures() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = ProtectedProfileManager(
            store: .init(url: directory.appendingPathComponent("profile.enc")),
            credentials: CredentialService(backend: MemoryCredentialBackend())
        )
        try manager.save(profile())
        let base = ProtectedDisclosureRequest(
            intentFingerprint: "sha256:" + String(repeating: "d", count: 64),
            provider: "duffel",
            operation: "orders.create",
            environment: .test,
            recipient: "Duffel test mode",
            purpose: "Create the exact approved test order.",
            fieldClasses: [.travelDocuments],
            source: .userProfile,
            requireReauthentication: false
        )

        #expect(throws: ProtectedProfileError.missingFields([.travelDocuments])) {
            try manager.disclose(
                base,
                policy: .init(),
                authorization: .init(method: .manual, assurance: .session)
            )
        }
        let liveFixture = ProtectedDisclosureRequest(
            intentFingerprint: base.intentFingerprint,
            provider: base.provider,
            operation: base.operation,
            environment: .live,
            recipient: base.recipient,
            purpose: base.purpose,
            fieldClasses: [.legalIdentity],
            source: .fictionalTestFixture,
            requireReauthentication: false
        )
        #expect(throws: ProtectedProfileError.fixtureForLiveAction) {
            try manager.disclose(
                liveFixture,
                policy: .init(),
                authorization: .init(method: .manual, assurance: .session)
            )
        }
    }

    @Test("decrypts the shared cross-language AES-GCM fixture")
    func crossLanguageFixture() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("interop.enc")
        try #require(Self.interopEnvelope.data(using: .utf8)).write(to: url)
        let key = try #require(Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8="))

        let profile = try ProtectedProfileStore(url: url).load(key: key)
        #expect(profile.legalIdentity?.givenName == "InteropSentinel")
    }

    @Test("cross-process transaction lock serializes profile and key custody")
    func transactionSerializesManagers() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profileURL = directory.appendingPathComponent("profile.enc")
        let first = FileTransaction(privateResourceURL: profileURL)
        let second = FileTransaction(privateResourceURL: profileURL)
        #expect(first.url.path == profileURL.path + ".lock.sqlite3")

        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let secondStarted = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        finished.enter()
        DispatchQueue.global().async {
            defer { finished.leave() }
            _ = try? first.withLock {
                firstEntered.signal()
                releaseFirst.wait()
            }
        }
        #expect(firstEntered.wait(timeout: .now() + 10) == .success)
        finished.enter()
        DispatchQueue.global().async {
            defer { finished.leave() }
            secondStarted.signal()
            _ = try? second.withLock { secondEntered.signal() }
        }
        #expect(secondStarted.wait(timeout: .now() + 10) == .success)
        #expect(secondEntered.wait(timeout: .now() + 0.1) == .timedOut)
        releaseFirst.signal()
        #expect(secondEntered.wait(timeout: .now() + 10) == .success)
        #expect(finished.wait(timeout: .now() + 10) == .success)

        #if !os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: first.url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #endif
    }

    private static let interopEnvelope = #"{"schema":"burin.protected_profile_envelope.v1","algorithm":"AES-256-GCM","revision":3,"field_classes":["legal_identity","birth_date","contact_details"],"nonce":"AAECAwQFBgcICQoL","ciphertext":"PCCleK2Ar3qve7XpxJsRA62m9VuEHjwIXQO69W8GZtttdYCKnuM+ugbBCYT77kdWzGNToXi6xr1e+3VwfIabmplIv1jpqgQGdSLPALDhb4VdqPNAPw0nDY+S7p8dns3kpZ01xIhjrnvzdVLLFxtAEt9FWIm3t0TsKJMyv6CbQizZO3Ky3IivMnyEapsf63X7BNnTBxgjqmigfYsYlKaIjefI+nCdnqUS1EHngf3l69r0ougYqcIdyACtr7cxoM+SfjzmnyO0uL9WOrqCmG379IkRlhMfOpjaQKSv8nF5v8tzE+SNm106HUFcoKM2kaOL3CgYpoN3"}"#
}

private final class MemoryCredentialBackend: CredentialStoreBackend {
    private var values: [String: String] = [:]
    func get(_ account: String) -> String? { values[account] }
    func set(_ account: String, value: String) { values[account] = value }
    func delete(_ account: String) { values.removeValue(forKey: account) }
    func listAccounts() -> [String] { Array(values.keys) }
}
