//
//  HostOS.swift
//  BurinCore
//
//  Host OS + package-manager detection used by the environment scanner
//  catalog to pick the right install command at runtime.
//
//  Lives next to the other cross-platform façades (BurinLogger, MutexBox,
//  CredentialService). Per AGENTS.md, exclusion is a last resort — everything
//  in BurinCore must build on macOS, Linux, and Windows.
//

import Foundation

public enum HostOS: String, Sendable, Codable, Equatable, CaseIterable {
    case macOS
    case linuxApt
    case linuxPacman
    case linuxOther
    case windows
    case unknown

    /// Detected host. `.linuxApt` / `.linuxPacman` are picked via the presence
    /// of `/usr/bin/apt` or `/usr/bin/pacman` so distributions that ship
    /// multiple managers still get a usable choice.
    public static var current: HostOS {
        detect(fileExists: { FileManager.default.fileExists(atPath: $0) })
    }

    /// Overridable for tests — lets us simulate apt / pacman / macOS without
    /// touching the real filesystem.
    public static func detect(fileExists: (String) -> Bool) -> HostOS {
        #if os(macOS)
        return .macOS
        #elseif os(Linux)
        if fileExists("/usr/bin/apt-get") || fileExists("/usr/bin/apt") {
            return .linuxApt
        }
        if fileExists("/usr/bin/pacman") {
            return .linuxPacman
        }
        return .linuxOther
        #elseif os(Windows)
        return .windows
        #else
        return .unknown
        #endif
    }

    public var isLinux: Bool {
        self == .linuxApt || self == .linuxPacman || self == .linuxOther
    }
}
