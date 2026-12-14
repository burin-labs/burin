//
//  SpotlightIndexingService.swift
//  BurinApp
//

import Foundation
import CoreSpotlight
import CryptoKit
import UniformTypeIdentifiers
import BurinCore

struct SpotlightIndexableItem: Equatable {
    let uniqueIdentifier: String
    let domainIdentifier: String
    let contentTypeIdentifier: String
    let title: String
    let contentDescription: String
    let keywords: [String]
    let updatedAt: Date
}

protocol SpotlightIndexingBackend {
    func index(_ items: [SpotlightIndexableItem])
    func delete(identifiers: [String])
    func delete(domainIdentifiers: [String])
    func replace(_ items: [SpotlightIndexableItem], deletingDomainIdentifiers: [String])
}

final class CoreSpotlightIndexingBackend: SpotlightIndexingBackend, @unchecked Sendable {
    private let logger = BurinLogger(subsystem: "com.burin.code", category: "Spotlight")

    func index(_ items: [SpotlightIndexableItem]) {
        guard CSSearchableIndex.isIndexingAvailable(), !items.isEmpty else { return }

        let searchableItems = items.map { item in
            let attributes = CSSearchableItemAttributeSet(itemContentType: item.contentTypeIdentifier)
            attributes.title = item.title
            attributes.displayName = item.title
            attributes.contentDescription = item.contentDescription
            attributes.keywords = item.keywords
            attributes.contentModificationDate = item.updatedAt
            attributes.lastUsedDate = item.updatedAt
            return CSSearchableItem(
                uniqueIdentifier: item.uniqueIdentifier,
                domainIdentifier: item.domainIdentifier,
                attributeSet: attributes
            )
        }

        CSSearchableIndex.default().indexSearchableItems(searchableItems) { [logger] error in
            if let error {
                logger.error("Failed to index Burin Spotlight items: \(error.localizedDescription)")
            }
        }
    }

    func delete(identifiers: [String]) {
        guard CSSearchableIndex.isIndexingAvailable(), !identifiers.isEmpty else { return }
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers) { [logger] error in
            if let error {
                logger.error("Failed to delete Burin Spotlight items: \(error.localizedDescription)")
            }
        }
    }

    func delete(domainIdentifiers: [String]) {
        guard CSSearchableIndex.isIndexingAvailable(), !domainIdentifiers.isEmpty else { return }
        CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: domainIdentifiers) { [logger] error in
            if let error {
                logger.error("Failed to delete Burin Spotlight domains: \(error.localizedDescription)")
            }
        }
    }

    func replace(_ items: [SpotlightIndexableItem], deletingDomainIdentifiers: [String]) {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        CSSearchableIndex.default().deleteSearchableItems(
            withDomainIdentifiers: deletingDomainIdentifiers
        ) { [weak self] error in
            guard error == nil else {
                if let error {
                    self?.logger.error("Failed to reconcile Burin Spotlight domains: \(error.localizedDescription)")
                }
                return
            }
            self?.index(items)
        }
    }
}

@MainActor
final class SpotlightIndexingService {
    static let shared = SpotlightIndexingService()

    static let projectDomain = "com.burin.code.projects"
    static let conversationDomain = "com.burin.code.conversations"

    private let backend: SpotlightIndexingBackend

    init(backend: SpotlightIndexingBackend = CoreSpotlightIndexingBackend()) {
        self.backend = backend
    }

    func indexRecentProjects(_ projects: [RecentProjectsManager.RecentProject]) {
        backend.index(projects.compactMap(Self.projectItem))
    }

    func indexProject(path: String, name: String, lastOpened: Date) {
        guard let item = Self.projectItem(path: path, name: name, lastOpened: lastOpened) else { return }
        backend.index([item])
    }

    func deleteProject(path: String) {
        guard let identifier = SystemIntegrationDeepLink.openProject(path: path)?.absoluteString else { return }
        backend.delete(identifiers: [identifier])
    }

    func deleteAllProjects() {
        backend.delete(domainIdentifiers: [Self.projectDomain])
    }

    /// Replace one project's Spotlight projection with the canonical survivors.
    ///
    /// The unscoped legacy domain is removed in the same operation. Older app
    /// versions placed every project there, so retaining it would let an
    /// expired conversation title survive the first retention-aware launch.
    func reconcileConversations(_ conversations: [SavedConversation], projectRoot: String) {
        backend.replace(
            conversations.compactMap { Self.conversationItem($0, projectRoot: projectRoot) },
            deletingDomainIdentifiers: [
                Self.conversationDomain(projectRoot: projectRoot),
                Self.conversationDomain
            ]
        )
    }

    func removeAllConversations(projectRoot: String) {
        reconcileConversations([], projectRoot: projectRoot)
    }

    func indexConversation(_ conversation: SavedConversation, projectRoot: String?) {
        guard let projectRoot,
              let item = Self.conversationItem(conversation, projectRoot: projectRoot) else {
            return
        }
        backend.index([item])
    }

    func deleteConversation(id: UUID, projectRoot: String?) {
        guard let projectRoot,
              let identifier = SystemIntegrationDeepLink.openConversation(
                id: id,
                projectPath: projectRoot
              )?.absoluteString else {
            return
        }
        backend.delete(identifiers: [identifier])
    }

    static func projectItem(_ project: RecentProjectsManager.RecentProject) -> SpotlightIndexableItem? {
        projectItem(path: project.path, name: project.name, lastOpened: project.lastOpened)
    }

    static func projectItem(
        path: String,
        name: String,
        lastOpened: Date
    ) -> SpotlightIndexableItem? {
        guard let deepLink = SystemIntegrationDeepLink.openProject(path: path) else { return nil }
        return SpotlightIndexableItem(
            uniqueIdentifier: deepLink.absoluteString,
            domainIdentifier: projectDomain,
            contentTypeIdentifier: UTType.folder.identifier,
            title: name,
            contentDescription: "Open \(displayPath(path)) in Burin Code",
            keywords: ["Burin", "project", name, path],
            updatedAt: lastOpened
        )
    }

    static func conversationItem(
        _ conversation: SavedConversation,
        projectRoot: String
    ) -> SpotlightIndexableItem? {
        guard let deepLink = SystemIntegrationDeepLink.openConversation(
            id: conversation.id,
            projectPath: projectRoot
        ) else {
            return nil
        }
        let projectName = URL(fileURLWithPath: projectRoot).lastPathComponent
        return SpotlightIndexableItem(
            uniqueIdentifier: deepLink.absoluteString,
            domainIdentifier: conversationDomain(projectRoot: projectRoot),
            contentTypeIdentifier: UTType.text.identifier,
            title: conversation.title,
            contentDescription: "Open Burin conversation in \(projectName)",
            keywords: ["Burin", "conversation", conversation.title, projectName, projectRoot],
            updatedAt: conversation.updatedAt
        )
    }

    static func conversationDomain(projectRoot: String) -> String {
        let normalizedRoot = URL(fileURLWithPath: projectRoot, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
        let digest = SHA256.hash(data: Data(normalizedRoot.utf8))
            .prefix(16)
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(conversationDomain).\(digest)"
    }

    private static func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
