import Foundation

enum ACPInboundMessage {
    case response(ACPResponse)
    case request(ACPRequest)
    case notification(ACPNotification)
}

struct ACPNDJSONFramer {
    private var buffer = Data()
    private let decoder = JSONDecoder()

    mutating func append(_ data: Data) -> [ACPInboundMessage] {
        buffer.append(data)
        var messages: [ACPInboundMessage] = []

        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = Data(buffer[..<newlineIndex])
            buffer.removeSubrange(...newlineIndex)

            guard !line.isEmpty else { continue }
            // A response has no `method` and a request has one, so try the request first:
            // a request line also decodes as a response with neither result nor error.
            if let request = try? decoder.decode(ACPRequest.self, from: line) {
                messages.append(.request(request))
            } else if let response = try? decoder.decode(ACPResponse.self, from: line) {
                messages.append(.response(response))
            } else if let notification = try? decoder.decode(ACPNotification.self, from: line) {
                messages.append(.notification(notification))
            }
        }

        return messages
    }
}
