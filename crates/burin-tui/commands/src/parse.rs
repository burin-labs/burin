//! Slash-command argument parser.
//!
//! Quotes preserve internal whitespace. Outside single quotes, a backslash
//! can escape whitespace or a quote; path separators otherwise stay literal.
//!
//! The Rust handlers consume the raw token vector directly. Every handler that
//! needs structure does a small positional match against `args`, so this module
//! stops at tokenizing plus splitting the leading command word from its argument
//! tokens.

/// A parsed slash-command invocation: the canonical leading word (with its
/// leading `/`) and the argument tokens that follow it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedCommand {
    /// The command word including the leading slash, e.g. `/model`. Lowercased
    /// is *not* applied — command names are matched verbatim against the
    /// registry, which is itself all-lowercase.
    pub name: String,
    /// The argument tokens after the command word, with quotes resolved and
    /// escapes applied (so `"a b"` is one token `a b`).
    pub args: Vec<String>,
}

impl ParsedCommand {
    /// The first argument token, if any.
    #[must_use]
    pub fn first_arg(&self) -> Option<&str> {
        self.args.first().map(String::as_str)
    }

    /// The argument tokens re-joined with single spaces. This is the rough
    /// used by handlers that treat the tail as free text.
    #[must_use]
    pub fn args_joined(&self) -> String {
        self.args.join(" ")
    }
}

/// Parse a raw input line into a [`ParsedCommand`].
///
/// Returns `None` when the trimmed input is empty or does not begin with a
/// `/` (i.e. it is an ordinary prompt, not a slash command). The first token
/// is the command word; everything after it is the argument vector.
#[must_use]
pub fn parse(input: &str) -> Option<ParsedCommand> {
    let tokens = tokenize(input);
    let mut iter = tokens.into_iter();
    let name = iter.next()?;
    if !name.starts_with('/') {
        return None;
    }
    Some(ParsedCommand {
        name,
        args: iter.collect(),
    })
}

/// Tokenize a slash-command line into whitespace-separated tokens, honoring
/// quotes and escaped spaces or quotes. Empty input yields an empty vector.
/// Single quotes preserve backslashes as well as whitespace.
fn tokenize(input: &str) -> Vec<String> {
    let mut tokens: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut has_token = false;
    let mut quote: Option<char> = None;
    let mut chars = input.chars().peekable();
    while let Some(ch) = chars.next() {
        if ch == '\\' && quote != Some('\'') {
            let escaped = chars.next_if(|next| {
                (*next == '"' || *next == '\'') && quote.is_none_or(|q| q == *next)
                    || (quote.is_none() && next.is_whitespace())
            });
            current.push(escaped.unwrap_or(ch));
            has_token = true;
            continue;
        }
        if let Some(q) = quote {
            if ch == q {
                quote = None;
            } else {
                current.push(ch);
            }
            continue;
        }
        if ch == '\'' || ch == '"' {
            quote = Some(ch);
            // An empty quoted span ("") is still a real (empty) token.
            has_token = true;
            continue;
        }
        if ch.is_whitespace() {
            if has_token {
                tokens.push(std::mem::take(&mut current));
                has_token = false;
            }
            continue;
        }
        current.push(ch);
        has_token = true;
    }
    if has_token {
        tokens.push(current);
    }
    tokens
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_bare_command() {
        let parsed = parse("/help").expect("command");
        assert_eq!(parsed.name, "/help");
        assert!(parsed.args.is_empty());
    }

    #[test]
    fn splits_plain_args() {
        let parsed = parse("/model set effort high").expect("command");
        assert_eq!(parsed.name, "/model");
        assert_eq!(parsed.args, vec!["set", "effort", "high"]);
    }

    #[test]
    fn preserves_double_quoted_arg() {
        let parsed = parse(r#"/feedback note "this is one arg""#).expect("command");
        assert_eq!(parsed.name, "/feedback");
        assert_eq!(parsed.args, vec!["note", "this is one arg"]);
    }

    #[test]
    fn preserves_single_quoted_arg() {
        let parsed = parse("/memory add 'hello world'").expect("command");
        assert_eq!(parsed.args, vec!["add", "hello world"]);
    }

    #[test]
    fn honors_backslash_escape() {
        let parsed = parse(r#"/x a\ b c"#).expect("command");
        // `a\ b` is one token `a b`; `c` is separate.
        assert_eq!(parsed.args, vec!["a b", "c"]);
    }

    #[test]
    fn collapses_runs_of_whitespace() {
        let parsed = parse("/cost    \t  extra").expect("command");
        assert_eq!(parsed.name, "/cost");
        assert_eq!(parsed.args, vec!["extra"]);
    }

    #[test]
    fn leading_whitespace_is_trimmed() {
        let parsed = parse("   /clear  ").expect("command");
        assert_eq!(parsed.name, "/clear");
        assert!(parsed.args.is_empty());
    }

    #[test]
    fn empty_input_is_none() {
        assert!(parse("").is_none());
        assert!(parse("   ").is_none());
    }

    #[test]
    fn non_slash_input_is_none() {
        assert!(parse("hello there").is_none());
        assert!(parse("model list").is_none());
    }

    #[test]
    fn empty_quotes_form_empty_token() {
        let parsed = parse(r#"/replace latest """#).expect("command");
        assert_eq!(parsed.args, vec!["latest", ""]);
    }

    #[test]
    fn args_joined_round_trips_plain_tokens() {
        let parsed = parse("/scan a b c").expect("command");
        assert_eq!(parsed.args_joined(), "a b c");
        assert_eq!(parsed.first_arg(), Some("a"));
    }

    #[test]
    fn trailing_backslash_is_literal() {
        let parsed = parse(r"/x foo\").expect("command");
        assert_eq!(parsed.args, vec!["foo\\"]);
    }

    #[test]
    fn bug_regression_paths_and_quoted_regular_expressions_keep_their_backslashes() {
        let parsed = parse(r#"/attach C:\Users\dev\image.png 'src\file.rs' "\d+\.rs""#).unwrap();
        assert_eq!(
            parsed.args,
            [r"C:\Users\dev\image.png", r"src\file.rs", r"\d+\.rs"]
        );
    }
}
