//
//  ProtectedProfileStore.swift
//  BurinCore
//
//  Encrypted, product-owned personal facts for governed outside actions.
//  Values are never assistant memory. Only field-class status and an exact,
//  authorized disclosure leave this module.
//

import Crypto
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public typealias ProtectedFieldClass = HarnExternalActionProtectedFieldClass

extension HarnExternalActionProtectedFieldClass {
    static let canonicalOrder: [Self] = [
        .legalIdentity, .birthDate, .contactDetails,
        .accessibilityNeeds, .loyaltyAccounts, .travelDocuments
    ]

    static func canonicalized(_ values: some Sequence<Self>) -> [Self] {
        let present = Set(values)
        return canonicalOrder.filter(present.contains)
    }
}

public enum ProtectedPassengerGender: String, Codable, Sendable {
    case m
    case f
}

public struct ProtectedLegalIdentity: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public var givenName: String
    public var familyName: String
    public var middleNames: [String]
    public var title: String?
    public var gender: ProtectedPassengerGender?
    public var debugDescription: String { "ProtectedLegalIdentity([REDACTED])" }
    public init(
        givenName: String,
        familyName: String,
        middleNames: [String] = [],
        title: String? = nil,
        gender: ProtectedPassengerGender? = nil
    ) {
        self.givenName = givenName; self.familyName = familyName
        self.middleNames = middleNames; self.title = title; self.gender = gender
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case givenName, familyName, middleNames, title, gender }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        givenName = try values.decode(String.self, forKey: .givenName)
        familyName = try values.decode(String.self, forKey: .familyName)
        middleNames = try values.decodeIfPresent([String].self, forKey: .middleNames) ?? []
        title = try values.decodeIfPresent(String.self, forKey: .title)
        gender = try values.decodeIfPresent(ProtectedPassengerGender.self, forKey: .gender)
    }
}

public struct ProtectedContactDetails: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public var email: String
    public var phone: String
    public var address: ProtectedPostalAddress?
    public var debugDescription: String { "ProtectedContactDetails([REDACTED])" }
    public init(email: String, phone: String, address: ProtectedPostalAddress? = nil) {
        self.email = email; self.phone = phone; self.address = address
    }
}

public struct ProtectedPostalAddress: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public var line1: String
    public var line2: String?
    public var city: String
    public var region: String?
    public var postalCode: String
    public var countryCode: String
    public var debugDescription: String { "ProtectedPostalAddress([REDACTED])" }
    public init(line1: String, line2: String? = nil, city: String, region: String? = nil, postalCode: String, countryCode: String) {
        self.line1 = line1; self.line2 = line2; self.city = city
        self.region = region; self.postalCode = postalCode; self.countryCode = countryCode
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case line1, line2, city, region, postalCode, countryCode }
}

public struct ProtectedAccessibilityNeed: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public var kind: String
    public var details: String?
    public var debugDescription: String { "ProtectedAccessibilityNeed([REDACTED])" }
    public init(kind: String, details: String? = nil) { self.kind = kind; self.details = details }
}

public struct ProtectedLoyaltyAccount: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public var program: String
    public var memberNumber: String
    public var debugDescription: String { "ProtectedLoyaltyAccount([REDACTED])" }
    public init(program: String, memberNumber: String) {
        self.program = program; self.memberNumber = memberNumber
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case program, memberNumber }
}

public enum ProtectedTravelDocumentType: String, Codable, Sendable {
    case passport
    case nationalIdentityCard = "national_identity_card"
}

public struct ProtectedTravelDocument: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public var documentType: ProtectedTravelDocumentType
    public var issuingCountry: String
    public var number: String
    public var expiryDate: String
    public var nationality: String?
    public var debugDescription: String { "ProtectedTravelDocument([REDACTED])" }
    public init(documentType: ProtectedTravelDocumentType, issuingCountry: String, number: String, expiryDate: String, nationality: String? = nil) {
        self.documentType = documentType; self.issuingCountry = issuingCountry
        self.number = number; self.expiryDate = expiryDate; self.nationality = nationality
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case documentType, issuingCountry, number, expiryDate, nationality
    }
}

public struct ProtectedProfile: Codable, Equatable, Sendable, CustomDebugStringConvertible {
    public static let schemaID = "burin.protected_profile.v1"

    public var schema: String
    public var revision: UInt64
    public var legalIdentity: ProtectedLegalIdentity?
    public var birthDate: String?
    public var contactDetails: ProtectedContactDetails?
    public var accessibilityNeeds: [ProtectedAccessibilityNeed]
    public var loyaltyAccounts: [ProtectedLoyaltyAccount]
    public var travelDocuments: [ProtectedTravelDocument]
    public var debugDescription: String { "ProtectedProfile([REDACTED])" }

    public init(
        schema: String = ProtectedProfile.schemaID,
        revision: UInt64 = 1,
        legalIdentity: ProtectedLegalIdentity? = nil,
        birthDate: String? = nil,
        contactDetails: ProtectedContactDetails? = nil,
        accessibilityNeeds: [ProtectedAccessibilityNeed] = [],
        loyaltyAccounts: [ProtectedLoyaltyAccount] = [],
        travelDocuments: [ProtectedTravelDocument] = []
    ) {
        self.schema = schema; self.revision = revision; self.legalIdentity = legalIdentity
        self.birthDate = birthDate; self.contactDetails = contactDetails
        self.accessibilityNeeds = accessibilityNeeds; self.loyaltyAccounts = loyaltyAccounts
        self.travelDocuments = travelDocuments
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, revision, legalIdentity, birthDate, contactDetails, accessibilityNeeds, loyaltyAccounts,
            travelDocuments
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schema = try values.decode(String.self, forKey: .schema)
        revision = try values.decode(UInt64.self, forKey: .revision)
        legalIdentity = try values.decodeIfPresent(ProtectedLegalIdentity.self, forKey: .legalIdentity)
        birthDate = try values.decodeIfPresent(String.self, forKey: .birthDate)
        contactDetails = try values.decodeIfPresent(ProtectedContactDetails.self, forKey: .contactDetails)
        accessibilityNeeds = try values.decodeIfPresent(
            [ProtectedAccessibilityNeed].self,
            forKey: .accessibilityNeeds
        ) ?? []
        loyaltyAccounts = try values.decodeIfPresent(
            [ProtectedLoyaltyAccount].self,
            forKey: .loyaltyAccounts
        ) ?? []
        travelDocuments = try values.decodeIfPresent(
            [ProtectedTravelDocument].self,
            forKey: .travelDocuments
        ) ?? []
    }

    public func validated() throws -> Self {
        guard schema == Self.schemaID, revision > 0 else { throw ProtectedProfileError.invalidProfile }
        if let legalIdentity {
            try validateText(legalIdentity.givenName, maximum: 200)
            try validateText(legalIdentity.familyName, maximum: 200)
            try legalIdentity.middleNames.forEach { try validateText($0, maximum: 200) }
            if let title = legalIdentity.title { try validateText(title, maximum: 40) }
        }
        if let birthDate { try validateDate(birthDate) }
        if let contactDetails {
            try validateEmail(contactDetails.email)
            try validateText(contactDetails.phone, maximum: 80)
            if let address = contactDetails.address {
                try validateText(address.line1, maximum: 300)
                if let line2 = address.line2 { try validateText(line2, maximum: 300) }
                try validateText(address.city, maximum: 200)
                if let region = address.region { try validateText(region, maximum: 200) }
                try validateText(address.postalCode, maximum: 40)
                try validateCountry(address.countryCode)
            }
        }
        for need in accessibilityNeeds {
            try validateIdentifier(need.kind)
            if let details = need.details { try validateText(details, maximum: 1_000) }
        }
        for account in loyaltyAccounts {
            try validateText(account.program, maximum: 200)
            try validateText(account.memberNumber, maximum: 200)
        }
        for document in travelDocuments {
            try validateCountry(document.issuingCountry)
            try validateText(document.number, maximum: 200)
            try validateDate(document.expiryDate)
            if let nationality = document.nationality { try validateCountry(nationality) }
        }
        return self
    }

    public var availableClasses: [ProtectedFieldClass] {
        var classes: [ProtectedFieldClass] = []
        if legalIdentity != nil { classes.append(.legalIdentity) }
        if birthDate != nil { classes.append(.birthDate) }
        if contactDetails != nil { classes.append(.contactDetails) }
        if !accessibilityNeeds.isEmpty { classes.append(.accessibilityNeeds) }
        if !loyaltyAccounts.isEmpty { classes.append(.loyaltyAccounts) }
        if !travelDocuments.isEmpty { classes.append(.travelDocuments) }
        return classes
    }

    public static func decodeValidated(_ data: Data) throws -> Self {
        try ProtectedProfileShape.validate(data)
        return try JSONDecoder().decode(Self.self, from: data).validated()
    }
}

extension ProtectedProfile: CustomStringConvertible {
    public var description: String { debugDescription }
}

public struct ProtectedProfileStatus: Codable, Equatable, Sendable {
    public let schema: String
    public let exists: Bool
    public let revision: UInt64?
    public let availableClasses: [ProtectedFieldClass]

    enum CodingKeys: String, SnakeCaseCodingKey { case schema, exists, revision, availableClasses }
}

public enum ProtectedProfileError: Error, Equatable, LocalizedError {
    case missing
    case missingFields([ProtectedFieldClass])
    case fixtureForLiveAction
    case automaticDisclosureForbidden
    case reauthenticationRequired
    case reauthenticationUnavailable
    case invalidProfile
    case encryption
    case storage(String)

    public var errorDescription: String? {
        switch self {
        case .missing: "No protected profile is stored."
        case let .missingFields(classes):
            "Add these protected personal details before this action: \(classes.map(\.rawValue).joined(separator: ", "))."
        case .fixtureForLiveAction:
            "A fictional test profile cannot be used for a live action."
        case .automaticDisclosureForbidden:
            "Your managed policy requires you to approve this personal-data disclosure."
        case .reauthenticationRequired:
            "Confirm this personal-data disclosure with your device authentication."
        case .reauthenticationUnavailable:
            "Device authentication is unavailable, so personal data was not disclosed."
        case .invalidProfile: "The protected profile is invalid."
        case .encryption: "The protected profile could not be decrypted or verified."
        case .storage: "Protected profile storage is unavailable."
        }
    }
}

public final class ProtectedProfileStore: @unchecked Sendable {
    private static let envelopeSchema = "burin.protected_profile_envelope.v1"
    private static let algorithm = "AES-256-GCM"
    public let url: URL

    public init(url: URL = URL(fileURLWithPath: BurinPlatformPaths.burinFile("protected-profile.json.enc"))) {
        self.url = url
    }

    public func status(key: Data?) throws -> ProtectedProfileStatus {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .init(schema: "burin.protected_profile_status.v1", exists: false, revision: nil, availableClasses: [])
        }
        guard let key else { throw ProtectedProfileError.encryption }
        let profile = try load(key: key)
        return .init(
            schema: "burin.protected_profile_status.v1",
            exists: true,
            revision: profile.revision,
            availableClasses: profile.availableClasses
        )
    }

    public func save(_ profile: ProtectedProfile, key: Data) throws {
        let profile = try profile.validated()
        guard key.count == 32 else { throw ProtectedProfileError.encryption }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var plaintext = try encoder.encode(profile)
        defer { plaintext.resetBytes(in: 0..<plaintext.count) }
        let classes = profile.availableClasses
        let aad = try Self.aad(revision: profile.revision, classes: classes)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), authenticating: aad)
        var ciphertext = sealed.ciphertext
        ciphertext.append(sealed.tag)
        let envelope = ProtectedProfileEnvelope(
            schema: Self.envelopeSchema,
            algorithm: Self.algorithm,
            revision: profile.revision,
            fieldClasses: classes,
            nonce: Data(sealed.nonce).base64EncodedString(),
            ciphertext: ciphertext.base64EncodedString()
        )
        let encoded = try encoder.encode(envelope)
        try writePrivateAtomic(encoded, to: url)
    }

    public func export(_ profile: ProtectedProfile, to target: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var encoded = try encoder.encode(profile.validated())
        defer { encoded.resetBytes(in: 0..<encoded.count) }
        do {
            try writePrivateExclusive(encoded, to: target)
        } catch {
            throw ProtectedProfileError.storage(String(describing: type(of: error)))
        }
    }

    public func load(key: Data) throws -> ProtectedProfile {
        guard key.count == 32 else { throw ProtectedProfileError.encryption }
        guard let encoded = try? Data(contentsOf: url) else { throw ProtectedProfileError.missing }
        let envelope: ProtectedProfileEnvelope
        do {
            envelope = try JSONDecoder().decode(ProtectedProfileEnvelope.self, from: encoded)
        } catch {
            throw ProtectedProfileError.invalidProfile
        }
        guard envelope.schema == Self.envelopeSchema,
              envelope.algorithm == Self.algorithm,
              envelope.revision > 0,
              envelope.fieldClasses == ProtectedFieldClass.canonicalized(envelope.fieldClasses),
              let nonce = Data(base64Encoded: envelope.nonce), nonce.count == 12,
              let combined = Data(base64Encoded: envelope.ciphertext), combined.count >= 16 else {
            throw ProtectedProfileError.invalidProfile
        }
        let ciphertext = combined.dropLast(16)
        let tag = combined.suffix(16)
        let aad = try Self.aad(revision: envelope.revision, classes: envelope.fieldClasses)
        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: nonce),
                ciphertext: ciphertext,
                tag: tag
            )
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw ProtectedProfileError.encryption
        }
        var protectedPlaintext = plaintext
        defer { protectedPlaintext.resetBytes(in: 0..<protectedPlaintext.count) }
        do {
            let profile = try ProtectedProfile.decodeValidated(protectedPlaintext)
            guard profile.revision == envelope.revision,
                  profile.availableClasses == envelope.fieldClasses else {
                throw ProtectedProfileError.invalidProfile
            }
            return profile
        } catch let error as ProtectedProfileError {
            throw error
        } catch {
            throw ProtectedProfileError.invalidProfile
        }
    }

    @discardableResult
    public func delete() throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            throw ProtectedProfileError.storage(String(describing: type(of: error)))
        }
    }

    private static func aad(revision: UInt64, classes: [ProtectedFieldClass]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "algorithm": algorithm,
            "field_classes": classes.map(\.rawValue),
            "revision": revision,
            "schema": envelopeSchema
        ], options: [.sortedKeys])
    }
}

private struct ProtectedProfileEnvelope: Codable {
    let schema: String
    let algorithm: String
    let revision: UInt64
    let fieldClasses: [ProtectedFieldClass]
    let nonce: String
    let ciphertext: String

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, algorithm, revision, fieldClasses, nonce, ciphertext
    }
}

private func writePrivateExclusive(_ data: Data, to url: URL) throws {
    #if os(Windows)
    try data.write(to: url, options: [.withoutOverwriting])
    #else
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw CocoaError(.fileWriteFileExists) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
    } catch {
        try? handle.close()
        try? FileManager.default.removeItem(at: url)
        throw error
    }
    #endif
}

private enum ProtectedProfileShape {
    static func validate(_ data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProtectedProfileError.invalidProfile
        }
        try keys(root, allowed: ["schema", "revision", "legal_identity", "birth_date", "contact_details", "accessibility_needs", "loyalty_accounts", "travel_documents"])
        try object(
            root["legal_identity"],
            allowed: ["given_name", "family_name", "middle_names", "title", "gender"]
        )
        if let contact = root["contact_details"] as? [String: Any] {
            try keys(contact, allowed: ["email", "phone", "address"])
            try object(contact["address"], allowed: ["line1", "line2", "city", "region", "postal_code", "country_code"])
        }
        try array(root["accessibility_needs"], allowed: ["kind", "details"])
        try array(root["loyalty_accounts"], allowed: ["program", "member_number"])
        try array(root["travel_documents"], allowed: ["document_type", "issuing_country", "number", "expiry_date", "nationality"])
    }

    private static func object(_ value: Any?, allowed: Set<String>) throws {
        guard let value else { return }
        guard let object = value as? [String: Any] else { throw ProtectedProfileError.invalidProfile }
        try keys(object, allowed: allowed)
    }

    private static func array(_ value: Any?, allowed: Set<String>) throws {
        guard let value else { return }
        guard let values = value as? [Any] else { throw ProtectedProfileError.invalidProfile }
        for value in values { try object(value, allowed: allowed) }
    }

    private static func keys(_ object: [String: Any], allowed: Set<String>) throws {
        guard Set(object.keys).isSubset(of: allowed) else { throw ProtectedProfileError.invalidProfile }
    }
}

private func writePrivateAtomic(_ data: Data, to url: URL) throws {
    let directory = url.deletingLastPathComponent()
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #endif
        try data.write(to: url, options: [.atomic])
        #if !os(Windows)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    } catch {
        throw ProtectedProfileError.storage(String(describing: type(of: error)))
    }
}

func validateText(_ value: String, maximum: Int) throws {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, value.unicodeScalars.count <= maximum,
          value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
        throw ProtectedProfileError.invalidProfile
    }
}

func validateIdentifier(_ value: String) throws {
    try validateText(value, maximum: 100)
    guard value.utf8.allSatisfy({ byte in
        (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
            || [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-")].contains(byte)
    }) else {
        throw ProtectedProfileError.invalidProfile
    }
}

func validateOperation(_ value: String) throws {
    try validateText(value, maximum: 200)
    guard value.utf8.allSatisfy({ byte in
        (UInt8(ascii: "a") ... UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
            || [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-")].contains(byte)
    }) else {
        throw ProtectedProfileError.invalidProfile
    }
}

func validateCountry(_ value: String) throws {
    guard value.count == 2, value.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
        throw ProtectedProfileError.invalidProfile
    }
}

func validateEmail(_ value: String) throws {
    try validateText(value, maximum: 320)
    let pieces = value.split(separator: "@", omittingEmptySubsequences: false)
    guard pieces.count == 2, !pieces[0].isEmpty, pieces[1].contains("."), !pieces[1].hasSuffix(".") else {
        throw ProtectedProfileError.invalidProfile
    }
}

func validateDate(_ value: String) throws {
    guard value.count == 10, Int(value.prefix(4)).map({ $0 >= 1900 }) == true else {
        throw ProtectedProfileError.invalidProfile
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd"
    formatter.isLenient = false
    guard formatter.date(from: value) != nil else { throw ProtectedProfileError.invalidProfile }
}
