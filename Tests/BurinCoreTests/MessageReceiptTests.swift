import BurinHostCoreBindings
import XCTest

final class MessageReceiptTests: XCTestCase {
    func testReadRequiresEchoAndReplyAcrossTheNativeProjection() {
        for echoFirst in [true, false] {
            let receipt = HostMessageReceipt(messageId: "message-1")
            XCTAssertEqual(receipt.state(), .pending)
            XCTAssertEqual(receipt.apply(event: .dispatch).action, .send)
            let echo = MessageReceiptEvent.transcriptEcho(messageId: "message-1")
            let reply = MessageReceiptEvent.insertionReply(messageId: "message-1")
            XCTAssertEqual(receipt.apply(event: echoFirst ? echo : reply).state, .pending)
            XCTAssertEqual(receipt.apply(event: echoFirst ? reply : echo).state, .read)
            XCTAssertEqual(receipt.apply(event: .withdraw).action, .none)
            XCTAssertEqual(receipt.apply(event: .deliveryFailed).state, .read)
        }
    }

    func testWithdrawalPreventsLateSendAndRequiresRemoteConfirmationAfterSend() {
        let local = HostMessageReceipt(messageId: "local")
        XCTAssertEqual(local.apply(event: .withdraw).state, .withdrawn)
        XCTAssertEqual(local.apply(event: .dispatch).action, .none)

        let remote = HostMessageReceipt(messageId: "remote")
        XCTAssertEqual(remote.apply(event: .dispatch).action, .send)
        let withdrawing = remote.apply(event: .withdraw)
        XCTAssertEqual(withdrawing.state, .withdrawing)
        XCTAssertEqual(withdrawing.action, .cancel)
        XCTAssertEqual(remote.apply(event: .withdraw).action, .none)
        XCTAssertEqual(remote.apply(event: .withdrawalConfirmed).state, .withdrawn)
    }

    func testWrongMessageCannotSupplyAReadReceipt() {
        let receipt = HostMessageReceipt(messageId: "message-1")
        _ = receipt.apply(event: .dispatch)
        _ = receipt.apply(event: .transcriptEcho(messageId: "message-1"))
        XCTAssertEqual(receipt.apply(event: .insertionReply(messageId: "another")).state,
                       .failed(reason: .identityMismatch))
        XCTAssertEqual(receipt.apply(event: .insertionReply(messageId: "message-1")).state,
                       .failed(reason: .identityMismatch))
    }
}
