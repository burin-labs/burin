enum ACPPermissionOptionKind: String {
    case allowOnce = "allow_once"
    case allowAlways = "allow_always"
    case rejectOnce = "reject_once"
    case rejectAlways = "reject_always"
}

struct ACPPermissionOption {
    let optionId: String
    let name: String
    let kind: ACPPermissionOptionKind
}

struct ACPPermissionOptions {
    let options: [ACPPermissionOption]

    var allowOnceOptionId: String? {
        options.first { $0.kind == .allowOnce }?.optionId
    }

    var rejectOptionId: String? {
        options.first { $0.kind == .rejectOnce }?.optionId
    }

    init(params: ACPValue?) {
        options = (params?["options"]?.arrayValue ?? []).compactMap { option in
            guard
                let optionId = option["optionId"]?.stringValue,
                !optionId.isEmpty,
                let name = option["name"]?.stringValue,
                !name.isEmpty,
                let rawKind = option["kind"]?.stringValue,
                let kind = ACPPermissionOptionKind(rawValue: rawKind)
            else {
                return nil
            }
            return ACPPermissionOption(optionId: optionId, name: name, kind: kind)
        }
    }

    func outcome(granted: Bool) -> ACPValue {
        let optionId = granted ? allowOnceOptionId ?? rejectOptionId : rejectOptionId
        guard let optionId else {
            return .object([
                "outcome": .object([
                    "outcome": .string("cancelled")
                ])
            ])
        }
        return .object([
            "outcome": .object([
                "outcome": .string("selected"),
                "optionId": .string(optionId)
            ])
        ])
    }
}
