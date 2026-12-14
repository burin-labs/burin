use std::error::Error;
use std::fmt;

use serde_json::Value;

/// A command failure that still has a structured JSON result to print.
#[derive(Debug)]
pub struct CommandError {
    pub exit_code: i32,
    pub value: Value,
    message: String,
}

impl CommandError {
    pub fn new(exit_code: i32, value: Value) -> Self {
        let message = value
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("command failed")
            .to_string();
        Self {
            exit_code,
            value,
            message,
        }
    }
}

impl fmt::Display for CommandError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl Error for CommandError {}
