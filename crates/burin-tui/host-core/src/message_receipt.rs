//! Product receipts for one submitted message. Harn owns when it is inserted.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageReceiptFailure {
    InvalidIdentity,
    IdentityMismatch,
    UnexpectedReceipt,
    ConflictingOutcome,
    DeliveryFailed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageReceiptState {
    Pending,
    Withdrawing,
    /// Both the transcript echo and the insertion reply matched this message.
    Read,
    Withdrawn,
    Failed {
        reason: MessageReceiptFailure,
    },
}

/// Facts must belong to the same session and request as this message. Hosts
/// bind those identities before calling; message identities are checked here.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MessageReceiptEvent {
    Dispatch,
    TranscriptEcho {
        message_id: String,
    },
    InsertionReply {
        message_id: String,
    },
    Withdraw,
    /// The delivery request ended as withdrawn. A cancel-request acknowledgement
    /// alone does not establish that the message was withdrawn.
    WithdrawalConfirmed,
    DeliveryFailed,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MessageReceiptAction {
    None,
    Send,
    Cancel,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MessageReceiptUpdate {
    pub state: MessageReceiptState,
    pub action: MessageReceiptAction,
}

/// Apply events and register the returned transport action before yielding.
/// Withdrawing before dispatch prevents a later send.
#[derive(Debug)]
pub struct MessageReceipt {
    message_id: String,
    dispatched: bool,
    echoed: bool,
    inserted: bool,
    withdrawing: bool,
    withdrawn: bool,
    failure: Option<MessageReceiptFailure>,
}

impl MessageReceipt {
    pub fn new(message_id: String) -> Self {
        let failure = message_id
            .trim()
            .is_empty()
            .then_some(MessageReceiptFailure::InvalidIdentity);
        Self {
            message_id,
            dispatched: false,
            echoed: false,
            inserted: false,
            withdrawing: false,
            withdrawn: false,
            failure,
        }
    }

    pub fn state(&self) -> MessageReceiptState {
        if let Some(reason) = self.failure {
            // A transport error cannot erase a subsequently proven outcome.
            if reason != MessageReceiptFailure::DeliveryFailed || (!self.read() && !self.withdrawn)
            {
                return MessageReceiptState::Failed { reason };
            }
        }
        if self.read() {
            MessageReceiptState::Read
        } else if self.withdrawn {
            MessageReceiptState::Withdrawn
        } else if self.withdrawing {
            MessageReceiptState::Withdrawing
        } else {
            MessageReceiptState::Pending
        }
    }

    pub fn apply(&mut self, event: MessageReceiptEvent) -> MessageReceiptUpdate {
        use MessageReceiptAction as Action;
        use MessageReceiptEvent as Event;
        let mut action = Action::None;
        match event {
            Event::Dispatch => {
                if !self.dispatched && !self.withdrawn && self.failure.is_none() {
                    self.dispatched = true;
                    action = Action::Send;
                }
            }
            Event::Withdraw => {
                if !self.read() && !self.withdrawn && !self.withdrawing {
                    if self.dispatched {
                        self.withdrawing = true;
                        action = Action::Cancel;
                    } else {
                        self.withdrawn = true;
                    }
                }
            }
            Event::TranscriptEcho { ref message_id } | Event::InsertionReply { ref message_id } => {
                if message_id != &self.message_id {
                    self.fail(MessageReceiptFailure::IdentityMismatch);
                } else if !self.dispatched {
                    self.fail(MessageReceiptFailure::UnexpectedReceipt);
                } else if self.withdrawn {
                    self.fail(MessageReceiptFailure::ConflictingOutcome);
                } else if matches!(event, Event::TranscriptEcho { .. }) {
                    self.echoed = true;
                } else {
                    self.inserted = true;
                }
            }
            Event::WithdrawalConfirmed => {
                if self.echoed || self.inserted {
                    self.fail(MessageReceiptFailure::ConflictingOutcome);
                } else if !self.dispatched {
                    self.fail(MessageReceiptFailure::UnexpectedReceipt);
                } else {
                    self.withdrawn = true;
                }
            }
            Event::DeliveryFailed => {
                if !self.read() && !self.withdrawn {
                    self.fail(MessageReceiptFailure::DeliveryFailed);
                }
            }
        }
        MessageReceiptUpdate {
            state: self.state(),
            action,
        }
    }

    fn read(&self) -> bool {
        self.echoed && self.inserted
    }

    fn fail(&mut self, reason: MessageReceiptFailure) {
        if self.failure.is_none() || self.failure == Some(MessageReceiptFailure::DeliveryFailed) {
            self.failure = Some(reason);
        }
    }
}
