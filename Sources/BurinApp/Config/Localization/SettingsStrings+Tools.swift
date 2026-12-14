//
//  SettingsStrings+Tools.swift
//  burin
//

import Foundation
import BurinCore

extension SettingsL10n {
    enum Skills {
        static let harnSkills = String(localized: "Harn skills")
        static let showShadowed = String(localized: "Show shadowed")
        static let refresh = String(localized: "Refresh")
        static let installSkillBundle = String(localized: "Install a skill bundle")
        static let installSpecPlaceholder = String(localized: "git URL, owner/repo, or local path")
        static let namePlaceholder = String(localized: "name")
        static let tagPlaceholder = String(localized: "tag")
        static let installing = String(localized: "Installing…")
        static let install = String(localized: "Install")
        static let installCacheHelp = String(localized: "Cached under .harn/skills-cache/; the layered resolver picks it up on the next agent turn.")
        static let noSkillsResolved = String(localized: "No skills resolved. Install one above, or add a SKILL.md under .burin/skills/<name>/.")
        static let shadowed = String(localized: "shadowed")
    }

    enum ProjectChecks {
        static let title = String(localized: "How Burin checks this project")
        static let help = String(localized: "The commands Burin runs to test, build, and lint this project, and where each came from. A command you set here comes first.")
        static let setCommand = String(localized: "Set command")
        static let command = String(localized: "Command")
        static let folder = String(localized: "Folder (project root if empty)")
        static let edit = String(localized: "Edit")
        static let clear = String(localized: "Clear")

        static func label(_ intent: ProjectCheckIntent) -> String {
            switch intent {
            case .test: return String(localized: "Test")
            case .build: return String(localized: "Build")
            case .lint: return String(localized: "Lint")
            case .verify: return String(localized: "Verify")
            }
        }
    }

    enum SkillTrust {
        static let title = String(localized: "Skill trust registry")
        static let help = String(localized: "Review trusted signers and inspect the resolved skills available to the current workspace.")
        static let trustedSigners = String(localized: "Trusted signers")
        static let addSigner = String(localized: "+ Add signer")
        static let addSignerButton = String(localized: "Add signer")
        static let noTrustedSigners = String(localized: "No trusted signers installed yet.")
        static let removeSigner = String(localized: "Remove signer")
        static let discoveredSkills = String(localized: "Discovered skills")
        static let noResolvedSkills = String(localized: "No resolved skills found for this workspace.")
        static let fingerprint = String(localized: "Fingerprint")
        static let label = String(localized: "Label")
        static let added = String(localized: "Added")
        static let skillName = String(localized: "Skill name")
        static let version = String(localized: "Version")
        static let sourceLayer = String(localized: "Source layer")
        static let provenance = String(localized: "Provenance")
        static let signerFingerprint = String(localized: "Signer fingerprint")
        static let addTrustedSigner = String(localized: "Add trusted signer")
        static let addTrustedSignerHelp = String(localized: "Paste a public-key path or a signer fingerprint. Fingerprint-only entries are metadata placeholders until a matching public key is installed.")
        static let signerSourcePlaceholder = String(localized: "~/.harn/keys/release-signer.pem.pub or signer fingerprint")
        static let optionalLabel = String(localized: "Optional label")
        static let adding = String(localized: "Adding…")
        static let skillPreview = String(localized: "SKILL.md preview")
        static let rawFrontmatterJSON = String(localized: "Raw frontmatter JSON")
    }

    enum UserProfile {
        /// Compact destination label for the fixed-width settings sidebar.
        static let sidebarTitle = String(localized: "Learned preferences")
        /// Title above the destination's page content.
        static let pageTitle = String(localized: "Learned preferences")
        /// Heading inside the destination card.
        static let sectionTitle = String(localized: "Learned preferences")
        /// Full name for VoiceOver / tooltip when a localization truncates the sidebar label.
        static let accessibleName = String(localized: "Auto-learned preferences")
        static let help = String(localized: "Burin learns these preferences automatically. They are loaded from your user profile, this project, and the current workspace directory.")
        static let refresh = String(localized: "Refresh")
        static let noPreferences = String(localized: "No auto-learned preferences saved yet.")
        static let forgetThis = String(localized: "Forget this")
        static let user = String(localized: "User")
        static let project = String(localized: "Project")
        static let cwd = String(localized: "Current directory")
    }

    enum Environment {
        static let developmentEnvironment = String(localized: "Development environment")
        static let environmentHelp = String(localized: "Shows development tools detected on your system. Install missing tools to unlock project templates that require them.")
        static func lastScanned(_ time: String) -> String { String(localized: "Last scanned: \(time)") }
        static let notInstalled = String(localized: "Not installed")
        static let notChecked = String(localized: "Not checked")
        static let scanUnavailable = String(localized: "Could not check this machine for development tools, so this list is not an answer about what is installed. Try refreshing.")
        static func versionMismatch(found: String, required: String) -> String { String(localized: "\(found) (need \(required))") }
    }

    enum Keybindings {
        static let pressAKey = String(localized: "Press a key...")
        static let remap = String(localized: "Remap")
        static let editJSON = String(localized: "Edit keybindings.json")
        static let unassigned = String(localized: "Unassigned")
        static func inactiveEntry(_ inactive: KeybindingCustomization.InactiveEntry) -> String {
            let command = inactive.entry.targetCommand
            switch inactive.reason {
            case .invalidKey:
                return String(localized: "Shortcut for \(command) is inactive: unsupported key or sequence.")
            case .unsupportedCondition:
                return String(localized: "Shortcut for \(command) is inactive: desktop conditions are not supported.")
            }
        }
    }

    enum MCP {
        static let mcpServers = String(localized: "MCP servers")
        static let addStdioServer = String(localized: "Add stdio server")
        static let mcpServersHelp = String(localized: "Servers and toggles are saved to mcp.json.")
        static let mcpCatalog = String(localized: "Effective catalog")
        static let refreshCatalog = String(localized: "Refresh catalog")
        static let connectAll = String(localized: "Connect all")
        static let connectAllHelp = String(localized: "Authorize every OAuth MCP server that isn't connected")
        static func connectedAs(_ identity: String) -> String {
            String(localized: "Connected as \(identity)")
        }
        static let noCatalogItems = String(localized: "No MCP catalog items yet.")
        static let noCatalogItemsHelp = String(localized: "Connect or run an MCP server, then refresh the catalog.")
        static let catalogLoading = String(localized: "Loading catalog...")
        static let catalogDefaultOn = String(localized: "Default: enabled")
        static let catalogDefaultOff = String(localized: "Default: disabled")
        static let cloudIntegrations = String(localized: "Cloud integrations")
        static let customServers = String(localized: "Custom servers")
        static let connectorHealth = String(localized: "Connector health")
        static let refresh = String(localized: "Refresh")
        static let server = String(localized: "MCP server")
        static let name = String(localized: "Name")
        static let namePlaceholder = String(localized: "e.g. filesystem")
        static let command = String(localized: "Command")
        static let commandPlaceholder = String(localized: "e.g. npx")
        static let transport = String(localized: "Transport")
        static let url = String(localized: "URL")
        static let urlPlaceholder = String(localized: "e.g. https://mcp.example.com")
        static let discover = String(localized: "Discover")
        static let discovering = String(localized: "Discovering...")
        static let discoveryHelp = String(localized: "Read /.well-known/mcp.json and fill the MCP endpoint.")
        static let discoveryFailed = String(localized: "MCP discovery failed.")
        static func discoveryNotFound(_ source: String) -> String {
            String(localized: "No MCP discovery descriptor found at \(source).")
        }
        static let oauthClientId = String(localized: "OAuth client ID")
        static let oauthClientSecret = String(localized: "OAuth client secret")
        static let oauthClientSecretStored = String(localized: "A client secret is already stored; enter a replacement only if you want to rotate it.")
        static let oauthSecretReference = String(localized: "OAuth secret reference")
        static let oauthScopes = String(localized: "OAuth scopes")
        static let advanced = String(localized: "Advanced")
        static let optional = String(localized: "Optional")
        static let argumentsPerLine = String(localized: "Arguments (one per line)")
        static let environmentVariables = String(localized: "Environment variables")
        static let enabled = String(localized: "Enabled")
        static let cancel = String(localized: "Cancel")
        static let save = String(localized: "Save")
        static let http = String(localized: "HTTP")
        static let stdio = String(localized: "STDIO")
        static let connected = String(localized: "Connected")
        static let connect = String(localized: "Connect")
        static let reconnect = String(localized: "Reconnect")
        static let disconnect = String(localized: "Disconnect")
        static let connecting = String(localized: "Connecting...")
        static let disconnected = String(localized: "Disconnected")
        static let notConnected = String(localized: "Not connected")
        static let connectedLocally = String(localized: "Connected locally")
        static let authorizationExpired = String(localized: "Authorization expired")
        static let authorizationRequired = String(localized: "Authorization required")
        static let openingBrowserAuthorization = String(localized: "Opening browser authorization...")
        static let waitingForBrowserAuthorization = String(localized: "Waiting for browser authorization...")
        static let invalidServerURL = String(localized: "Invalid server URL")
        static let nameRequired = String(localized: "Name is required")
        static let commandRequired = String(localized: "Command is required")
        static let urlRequired = String(localized: "URL is required")
        static let clientIdRequiredForSecret = String(localized: "OAuth client ID is required when a client secret is configured")
        static let oauthRedirectURIs = String(localized: "OAuth redirect URI")
        static let localRedirectURI = String(localized: "Local redirect URI")
        static let copy = String(localized: "Copy")
        static let redirectURIHelp = String(localized: "Use this when registering a custom OAuth client for an MCP server.")
        static let disabled = String(localized: "DISABLED")
        static let about = String(localized: "About")
        static let version = String(localized: "Version:")
        static let versionValue = String(localized: "0.5.0 (POC)")
    }
}
