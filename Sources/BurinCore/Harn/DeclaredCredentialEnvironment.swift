/// Validates the bounded environment-name list accepted by `credentials.get`.
/// Harn owns each connector's name registry; hosts only enforce this safe wire shape.
enum DeclaredCredentialEnvironment {
    enum ParseResult {
        case success([String])
        case failure(String)
    }

    static func names(from value: ACPValue?) -> ParseResult {
        guard let value else { return .success([]) }
        guard let values = value.arrayValue else {
            return .failure("credentials.get environment_names must be a list")
        }
        guard values.count <= 8 else {
            return .failure("credentials.get accepts at most 8 environment names")
        }

        var names: [String] = []
        names.reserveCapacity(values.count)
        for value in values {
            guard let name = value.stringValue else {
                return .failure("credentials.get environment_names must contain strings")
            }
            guard !name.isEmpty,
                  name.utf8.count <= 128,
                  name.utf8.allSatisfy({ byte in
                      (65...90).contains(byte) || (48...57).contains(byte) || byte == 95
                  }) else {
                return .failure(
                    "credentials.get environment names must use uppercase letters, digits, and underscores"
                )
            }
            names.append(name)
        }
        return .success(names)
    }
}
