//! The one user-declared conversation mutation waiting for a real turn boundary.

use burin_tui_commands::ParsedCommand;

use super::app::App;

/// A command that may only run after the active prompt reaches a terminal
/// render event. Keeping the parsed invocation preserves quoted arguments.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct DeferredConversationCommand {
    command: ParsedCommand,
    /// The line as typed, to hand back if a stop catches what it sent.
    line: Option<String>,
}

impl App {
    /// Replace the one deferred conversation mutation and return the command
    /// name that was superseded, if any. A single slot makes the user's latest
    /// explicitly typed intent the only work that can run at the boundary.
    pub(crate) fn queue_conversation_command(
        &mut self,
        name: &str,
        args: &[String],
    ) -> Option<String> {
        let queued = DeferredConversationCommand {
            command: ParsedCommand {
                name: name.to_string(),
                args: args.to_vec(),
            },
            line: self.command_line.clone(),
        };
        self.deferred_conversation_command
            .replace(queued)
            .map(|previous| previous.command.name)
    }

    /// Consume the next deferred command once an actual terminal event has
    /// made the session idle. Its line becomes the command line being run.
    pub(crate) fn take_deferred_conversation_command(&mut self) -> Option<ParsedCommand> {
        let queued = self.deferred_conversation_command.take()?;
        self.command_line = queued.line;
        Some(queued.command)
    }

    /// Discard deferred work during a lifecycle transition and return its
    /// command name so the caller can explain the outcome precisely.
    pub(crate) fn discard_deferred_conversation_command(&mut self) -> Option<String> {
        self.deferred_conversation_command
            .take()
            .map(|queued| queued.command.name)
    }
}
