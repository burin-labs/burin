use burin_host_core::message_receipt::{
    MessageReceipt, MessageReceiptAction as Action, MessageReceiptEvent as Event,
    MessageReceiptFailure as Failure, MessageReceiptState as State,
};

fn pending() -> MessageReceipt {
    let mut receipt = MessageReceipt::new("message-1".into());
    assert_eq!(receipt.state(), State::Pending);
    assert_eq!(receipt.apply(Event::Dispatch).action, Action::Send);
    assert_eq!(receipt.apply(Event::Dispatch).action, Action::None);
    receipt
}

fn echo() -> Event {
    Event::TranscriptEcho {
        message_id: "message-1".into(),
    }
}

fn inserted() -> Event {
    Event::InsertionReply {
        message_id: "message-1".into(),
    }
}

#[test]
fn read_requires_both_matching_facts_in_either_order() {
    for events in [[echo(), inserted()], [inserted(), echo()]] {
        let mut receipt = pending();
        assert_eq!(receipt.apply(events[0].clone()).state, State::Pending);
        assert_eq!(receipt.apply(events[0].clone()).state, State::Pending);
        assert_eq!(receipt.apply(events[1].clone()).state, State::Read);
        assert_eq!(receipt.apply(events[1].clone()).state, State::Read);
        assert_eq!(receipt.apply(Event::Withdraw).action, Action::None);
        assert_eq!(receipt.apply(Event::DeliveryFailed).state, State::Read);
    }
}

#[test]
fn withdrawing_before_dispatch_prevents_a_late_task_from_sending() {
    let mut receipt = MessageReceipt::new("message-1".into());
    let update = receipt.apply(Event::Withdraw);
    assert_eq!(update.state, State::Withdrawn);
    assert_eq!(update.action, Action::None);
    assert_eq!(receipt.apply(Event::Dispatch).action, Action::None);
    assert_eq!(receipt.state(), State::Withdrawn);
}

#[test]
fn cancellation_is_once_and_withdrawal_needs_confirmation() {
    let mut receipt = pending();
    let update = receipt.apply(Event::Withdraw);
    assert_eq!(update.state, State::Withdrawing);
    assert_eq!(update.action, Action::Cancel);
    assert_eq!(receipt.apply(Event::Withdraw).action, Action::None);
    assert_eq!(receipt.apply(Event::Dispatch).action, Action::None);
    assert_eq!(
        receipt.apply(Event::WithdrawalConfirmed).state,
        State::Withdrawn
    );
    assert_eq!(
        receipt.apply(Event::WithdrawalConfirmed).state,
        State::Withdrawn
    );
    assert_eq!(receipt.apply(Event::DeliveryFailed).state, State::Withdrawn);
}

#[test]
fn insertion_can_win_the_withdrawal_race() {
    let mut receipt = pending();
    assert_eq!(receipt.apply(Event::Withdraw).state, State::Withdrawing);
    assert_eq!(receipt.apply(echo()).state, State::Withdrawing);
    assert_eq!(receipt.apply(inserted()).state, State::Read);
}

#[test]
fn transport_failure_is_not_evidence_of_read_or_withdrawal() {
    let mut receipt = pending();
    assert_eq!(
        receipt.apply(Event::DeliveryFailed).state,
        State::Failed {
            reason: Failure::DeliveryFailed
        }
    );
    assert_eq!(receipt.apply(Event::Withdraw).action, Action::Cancel);
    assert_eq!(
        receipt.apply(echo()).state,
        State::Failed {
            reason: Failure::DeliveryFailed
        }
    );
    assert_eq!(receipt.apply(inserted()).state, State::Read);

    let mut receipt = pending();
    receipt.apply(Event::DeliveryFailed);
    assert_eq!(receipt.apply(Event::Withdraw).action, Action::Cancel);
    assert_eq!(
        receipt.apply(Event::WithdrawalConfirmed).state,
        State::Withdrawn
    );
}

#[test]
fn wrong_identity_or_impossible_outcomes_stay_visible_failures() {
    let mut receipt = pending();
    assert_eq!(
        receipt
            .apply(Event::InsertionReply {
                message_id: "other".into()
            })
            .state,
        State::Failed {
            reason: Failure::IdentityMismatch
        }
    );
    receipt.apply(echo());
    assert_eq!(
        receipt.apply(inserted()).state,
        State::Failed {
            reason: Failure::IdentityMismatch
        }
    );

    for fact in [echo(), inserted()] {
        let mut receipt = pending();
        receipt.apply(fact.clone());
        assert_eq!(
            receipt.apply(Event::WithdrawalConfirmed).state,
            State::Failed {
                reason: Failure::ConflictingOutcome
            }
        );
        let mut receipt = pending();
        assert_eq!(
            receipt.apply(Event::WithdrawalConfirmed).state,
            State::Withdrawn
        );
        assert_eq!(
            receipt.apply(fact).state,
            State::Failed {
                reason: Failure::ConflictingOutcome
            }
        );
    }
}

#[test]
fn missing_identity_or_undispatched_receipts_cannot_succeed() {
    let mut receipt = MessageReceipt::new("  ".into());
    assert_eq!(receipt.apply(Event::Dispatch).action, Action::None);
    assert_eq!(
        receipt.state(),
        State::Failed {
            reason: Failure::InvalidIdentity
        }
    );
    for event in [echo(), inserted(), Event::WithdrawalConfirmed] {
        let mut receipt = MessageReceipt::new("message-1".into());
        assert_eq!(
            receipt.apply(event).state,
            State::Failed {
                reason: Failure::UnexpectedReceipt
            }
        );
        assert_eq!(receipt.apply(Event::Dispatch).action, Action::None);
    }
}
