use std::sync::{Arc, Mutex};

pub use burin_host_core::message_receipt::{
    MessageReceiptAction, MessageReceiptEvent, MessageReceiptFailure, MessageReceiptState,
    MessageReceiptUpdate,
};

#[uniffi::remote(Enum)]
enum MessageReceiptFailure {
    InvalidIdentity,
    IdentityMismatch,
    UnexpectedReceipt,
    ConflictingOutcome,
    DeliveryFailed,
}

#[uniffi::remote(Enum)]
enum MessageReceiptState {
    Pending,
    Withdrawing,
    Read,
    Withdrawn,
    Failed { reason: MessageReceiptFailure },
}

#[uniffi::remote(Enum)]
enum MessageReceiptEvent {
    Dispatch,
    TranscriptEcho { message_id: String },
    InsertionReply { message_id: String },
    Withdraw,
    WithdrawalConfirmed,
    DeliveryFailed,
}

#[uniffi::remote(Enum)]
enum MessageReceiptAction {
    None,
    Send,
    Cancel,
}

#[uniffi::remote(Record)]
struct MessageReceiptUpdate {
    state: MessageReceiptState,
    action: MessageReceiptAction,
}

#[derive(uniffi::Object)]
pub struct HostMessageReceipt {
    inner: Mutex<burin_host_core::message_receipt::MessageReceipt>,
}

#[uniffi::export]
impl HostMessageReceipt {
    #[uniffi::constructor]
    pub fn new(message_id: String) -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(burin_host_core::message_receipt::MessageReceipt::new(
                message_id,
            )),
        })
    }

    pub fn state(&self) -> MessageReceiptState {
        self.inner
            .lock()
            .expect("message receipt lock poisoned")
            .state()
    }

    pub fn apply(&self, event: MessageReceiptEvent) -> MessageReceiptUpdate {
        self.inner
            .lock()
            .expect("message receipt lock poisoned")
            .apply(event)
    }
}
