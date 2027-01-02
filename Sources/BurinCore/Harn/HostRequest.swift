import Foundation

/// The call of a reply that is being carried out.
///
/// It was accepted when it came in. It may then wait, for the main thread or for
/// another write, and the reply may be stopped meanwhile. So whatever changes a
/// file or starts a program asks again right before it does.
enum HostRequest {
    /// Set for every call of a reply. Nil for what a person does.
    ///
    /// It stays with the task of the call. Code that goes on elsewhere, as in a
    /// dispatch queue, has to read it before.
    @TaskLocal static var isWanted: (@Sendable () -> Bool)?
    /// The tool that issued this request, when it belongs to a tool call.
    @TaskLocal static var toolCallID: String?

    /// Why the call may not go on; nil while it may.
    static var refusal: String? { isWanted?() == false ? stopped : nil }
    static let stopped = "The reply was stopped."

    struct Stopped: LocalizedError {
        var errorDescription: String? { stopped }
    }
}
