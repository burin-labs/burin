// Purpose-bound disclosure policy and key custody for protected profiles.

import Foundation

public enum ProtectedActionEnvironment: String, Codable, Sendable { case mock, test, live }
public enum ProtectedDisclosureSource: String, Codable, Sendable {
    case userProfile = "user_profile"
    case fictionalTestFixture = "fictional_test_fixture"
}
public enum ProtectedAuthorizationMethod: String, Codable, Sendable {
    case manual, policy
    case adversarialAuto = "adversarial_auto"
    case managedPolicy = "managed_policy"
    case testFixture = "test_fixture"
}
public enum ProtectedAuthenticationAssurance: String, Codable, Sendable {
    case none, session
    case osReauthenticated = "os_reauthenticated"
    case managed
}

public struct ProtectedDisclosureRequest: Codable, Equatable, Sendable {
    public let intentFingerprint: String
    public let provider: String
    public let operation: String
    public let environment: ProtectedActionEnvironment
    public let recipient: String
    public let purpose: String
    public let fieldClasses: [ProtectedFieldClass]
    public let source: ProtectedDisclosureSource
    public let requireReauthentication: Bool

    enum CodingKeys: String, SnakeCaseCodingKey {
        case intentFingerprint, provider, operation, environment, recipient, purpose, fieldClasses, source,
            requireReauthentication
    }

    public func validatedClasses() throws -> Set<ProtectedFieldClass> {
        guard intentFingerprint.hasPrefix("sha256:"), intentFingerprint.count == 71,
              intentFingerprint.dropFirst(7).allSatisfy({ $0.isHexDigit }),
              !fieldClasses.isEmpty, Set(fieldClasses).count == fieldClasses.count else {
            throw ProtectedProfileError.invalidProfile
        }
        try validateIdentifier(provider)
        try validateOperation(operation)
        try validateText(recipient, maximum: 300)
        try validateText(purpose, maximum: 500)
        guard !(environment == .live && source == .fictionalTestFixture) else {
            throw ProtectedProfileError.fixtureForLiveAction
        }
        return Set(fieldClasses)
    }
}

public struct ProtectedDisclosureAuthorization: Codable, Equatable, Sendable {
    public let method: ProtectedAuthorizationMethod
    public let assurance: ProtectedAuthenticationAssurance
}

public struct ProtectedDisclosurePolicy: Equatable, Sendable {
    public var requireReauthentication: Bool
    public var forbidAutomaticDisclosure: Bool
    public init(requireReauthentication: Bool = false, forbidAutomaticDisclosure: Bool = false) {
        self.requireReauthentication = requireReauthentication
        self.forbidAutomaticDisclosure = forbidAutomaticDisclosure
    }
}

public struct ProtectedDisclosureMetadata: Codable, Equatable, Sendable {
    public let schema: String
    public let intentFingerprint: String
    public let provider: String
    public let operation: String
    public let recipient: String
    public let purpose: String
    public let fieldClasses: [ProtectedFieldClass]
    public let source: ProtectedDisclosureSource
    public let authenticationAssurance: ProtectedAuthenticationAssurance

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, intentFingerprint, provider, operation, recipient, purpose, fieldClasses, source,
            authenticationAssurance
    }
}

public struct ProtectedDisclosureValues: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public let legalIdentity: ProtectedLegalIdentity?
    public let birthDate: String?
    public let contactDetails: ProtectedContactDetails?
    public let accessibilityNeeds: [ProtectedAccessibilityNeed]
    public let loyaltyAccounts: [ProtectedLoyaltyAccount]
    public let travelDocuments: [ProtectedTravelDocument]
    public var debugDescription: String { "ProtectedDisclosureValues([REDACTED])" }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case legalIdentity, birthDate, contactDetails, accessibilityNeeds, loyaltyAccounts, travelDocuments
    }
}

extension ProtectedDisclosureValues: CustomStringConvertible {
    public var description: String { debugDescription }
}

public struct ProtectedProfileDisclosure: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public let metadata: ProtectedDisclosureMetadata
    public let values: ProtectedDisclosureValues
    public var debugDescription: String { "ProtectedProfileDisclosure([REDACTED])" }

    enum CodingKeys: String, CodingKey {
        case metadata
        case values = "protected_values"
    }
}

extension ProtectedProfileDisclosure: CustomStringConvertible {
    public var description: String { debugDescription }
}

public final class ProtectedProfileManager: @unchecked Sendable {
    public static let keyAccount = "burin-protected-profile-key-v1"
    private let store: ProtectedProfileStore
    private let credentials: CredentialService
    private let transaction: FileTransaction

    public init(store: ProtectedProfileStore = .init(), credentials: CredentialService = .shared) {
        self.store = store
        self.credentials = credentials
        self.transaction = FileTransaction(privateResourceURL: store.url)
    }

    public func status() throws -> ProtectedProfileStatus {
        try withTransaction {
            let exists = FileManager.default.fileExists(atPath: store.url.path)
            return try store.status(key: exists ? requireKey() : nil)
        }
    }

    public func save(_ profile: ProtectedProfile) throws {
        try withTransaction {
            let existing = loadKey()
            var key = existing ?? randomKey()
            defer { key.resetBytes(in: 0..<key.count) }
            let created = existing == nil
            if created {
                credentials.set(Self.keyAccount, value: key.base64EncodedString())
                guard loadKey() == key else { throw ProtectedProfileError.storage("credential_store") }
            }
            do {
                try store.save(profile, key: key)
            } catch {
                if created { credentials.delete(Self.keyAccount) }
                throw error
            }
        }
    }

    public func export() throws -> ProtectedProfile {
        try withTransaction {
            var key = try requireKey()
            defer { key.resetBytes(in: 0..<key.count) }
            return try store.load(key: key)
        }
    }

    public func export(to target: URL) throws {
        try store.export(export(), to: target)
    }

    @discardableResult
    public func delete() throws -> Bool {
        try withTransaction {
            let deleted = try store.delete()
            credentials.delete(Self.keyAccount)
            return deleted
        }
    }

    public func disclose(
        _ request: ProtectedDisclosureRequest,
        policy: ProtectedDisclosurePolicy,
        authorization: ProtectedDisclosureAuthorization
    ) throws -> ProtectedProfileDisclosure {
        let classes = try request.validatedClasses()
        if policy.requireReauthentication || request.requireReauthentication,
           ![.osReauthenticated, .managed].contains(authorization.assurance) {
            throw ProtectedProfileError.reauthenticationRequired
        }
        if policy.forbidAutomaticDisclosure,
           authorization.method != .manual {
            throw ProtectedProfileError.automaticDisclosureForbidden
        }
        let profile: ProtectedProfile
        switch request.source {
        case .userProfile: profile = try export()
        case .fictionalTestFixture:
            guard request.environment != .live else { throw ProtectedProfileError.fixtureForLiveAction }
            profile = Self.fictionalTestProfile
        }
        let missing = classes.subtracting(profile.availableClasses)
        guard missing.isEmpty else {
            throw ProtectedProfileError.missingFields(ProtectedFieldClass.canonicalized(missing))
        }
        let ordered = ProtectedFieldClass.canonicalized(classes)
        return ProtectedProfileDisclosure(
            metadata: .init(
                schema: "burin.protected_profile_disclosure.v1",
                intentFingerprint: request.intentFingerprint,
                provider: request.provider,
                operation: request.operation,
                recipient: request.recipient,
                purpose: request.purpose,
                fieldClasses: ordered,
                source: request.source,
                authenticationAssurance: authorization.assurance
            ),
            values: .init(
                legalIdentity: classes.contains(.legalIdentity) ? profile.legalIdentity : nil,
                birthDate: classes.contains(.birthDate) ? profile.birthDate : nil,
                contactDetails: classes.contains(.contactDetails) ? profile.contactDetails : nil,
                accessibilityNeeds: classes.contains(.accessibilityNeeds) ? profile.accessibilityNeeds : [],
                loyaltyAccounts: classes.contains(.loyaltyAccounts) ? profile.loyaltyAccounts : [],
                travelDocuments: classes.contains(.travelDocuments) ? profile.travelDocuments : []
            )
        )
    }

    private func loadKey() -> Data? {
        guard let encoded = credentials.get(Self.keyAccount) else { return nil }
        return Data(base64Encoded: encoded)
    }

    private func withTransaction<Value>(_ operation: () throws -> Value) throws -> Value {
        do {
            return try transaction.withLock(operation)
        } catch let error as ProtectedProfileError {
            throw error
        } catch {
            throw ProtectedProfileError.storage("transaction")
        }
    }

    private func requireKey() throws -> Data {
        guard let key = loadKey(), key.count == 32 else { throw ProtectedProfileError.missing }
        return key
    }

    private func randomKey() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    private static let fictionalTestProfile = ProtectedProfile(
        legalIdentity: .init(
            givenName: "Test",
            familyName: "Traveler",
            title: "ms",
            gender: .f
        ),
        birthDate: "1990-01-01",
        contactDetails: .init(email: "traveler@example.invalid", phone: "+15550101000"),
        travelDocuments: [.init(
            documentType: .passport,
            issuingCountry: "US",
            number: "TEST000000",
            expiryDate: "2099-01-01",
            nationality: "US"
        )]
    )
}
