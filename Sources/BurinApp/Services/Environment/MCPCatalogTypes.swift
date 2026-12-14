//
//  MCPCatalogTypes.swift
//  burin
//

import Foundation

enum MCPItemKind: String, Codable, CaseIterable, Equatable {
    case tool
    case resource
    case prompt

    init?(catalogValue: String) {
        switch catalogValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "tool", "tools":
            self = .tool
        case "resource", "resources":
            self = .resource
        case "prompt", "prompts":
            self = .prompt
        default:
            return nil
        }
    }

    var title: String {
        switch self {
        case .tool:
            return String(localized: "Tools")
        case .resource:
            return String(localized: "Resources")
        case .prompt:
            return String(localized: "Prompts")
        }
    }

    var iconName: String {
        switch self {
        case .tool:
            return "hammer"
        case .resource:
            return "doc.text"
        case .prompt:
            return "text.bubble"
        }
    }
}

struct MCPCatalogItem: Identifiable, Codable, Equatable {
    var kind: MCPItemKind
    var name: String
    var title: String?
    var description: String?
    var enabled: Bool

    var id: String {
        "\(kind.rawValue):\(name)"
    }

    var displayTitle: String {
        title?.mcpNilIfBlank ?? name
    }
}

struct MCPCatalogServer: Identifiable, Codable, Equatable {
    var name: String
    var items: [MCPCatalogItem]

    var id: String { name }
}

struct MCPCatalog: Codable, Equatable {
    var schemaVersion: Int
    var defaultEnabled: Bool
    var servers: [MCPCatalogServer]

    static let empty = MCPCatalog(schemaVersion: 1, defaultEnabled: true, servers: [])
}

struct MCPItemDecision: Equatable {
    var server: String
    var kind: MCPItemKind
    var name: String
    var enabled: Bool
}
