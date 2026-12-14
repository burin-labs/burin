//
//  SubprocessIOProtection.swift
//  LSPClient
//

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

enum SubprocessIOProtection {
    // LSP/DAP transports write to child-process stdin pipes. If a language
    // server or debug adapter exits between launch and the first request,
    // that pipe can close before Swift's FileHandle write runs. POSIX delivers
    // SIGPIPE to the whole host process by default, which would crash the IDE
    // or XCTest instead of surfacing a normal write error.
    private static let brokenPipeIgnored: Void = {
        #if canImport(Darwin)
        Darwin.signal(SIGPIPE, SIG_IGN)
        #elseif canImport(Glibc)
        _ = Glibc.signal(SIGPIPE, SIG_IGN)
        #endif
    }()

    static func ignoreBrokenPipeSignal() {
        _ = brokenPipeIgnored
    }
}
