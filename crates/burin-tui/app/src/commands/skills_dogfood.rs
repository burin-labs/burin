use burin_tui_util::skill_activation::SkillDogfoodOptions;

use super::skills::SKILLS_USAGE;

pub(super) fn parse_skills_dogfood_options(args: &[String]) -> Result<SkillDogfoodOptions, String> {
    let mut options = SkillDogfoodOptions::default();
    let mut index = 1;
    while index < args.len() {
        let arg = args[index].as_str();
        match arg {
            "--headless-probe" => {
                options.headless_probe = true;
                index += 1;
                continue;
            }
            "--live-headless" => {
                options.live_headless = true;
                index += 1;
                continue;
            }
            _ => {}
        }
        if let Some((flag, value, next_index)) = take_option_value(args, index)? {
            match flag {
                "--headless-binary" => options.headless_binary = Some(value),
                "--fixture" => options.fixture = Some(value),
                "--skill" => options.skill_name = Some(value),
                "--model" => options.model = Some(value),
                "--repeat" | "--trials" => {
                    options.repeat = Some(parse_positive_u64(flag, &value)?);
                }
                "--timeout-seconds" => {
                    options.timeout_seconds = Some(parse_positive_u64(flag, &value)?);
                }
                _ => {}
            }
            index = next_index;
            continue;
        }
        return Err(burin_tui_util::localized_format!(
            "Unknown /skills dogfood argument: {arg}\n{SKILLS_USAGE}",
            SKILLS_USAGE = burin_tui_util::localization::translate(SKILLS_USAGE),
            arg = arg
        ));
    }
    if options.live_headless
        && options
            .model
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .is_none()
    {
        return Err(burin_tui_util::localized_format!(
            "--live-headless requires --model and an acquired eval/headless lane.\n{SKILLS_USAGE}",
            SKILLS_USAGE = burin_tui_util::localization::translate(SKILLS_USAGE)
        ));
    }
    Ok(options)
}

fn take_option_value(
    args: &[String],
    index: usize,
) -> Result<Option<(&'static str, String, usize)>, String> {
    for flag in [
        "--headless-binary",
        "--fixture",
        "--skill",
        "--model",
        "--repeat",
        "--trials",
        "--timeout-seconds",
    ] {
        let arg = args[index].as_str();
        if arg == flag {
            let (value, next_index) = take_value(args, index, flag)?;
            return Ok(Some((flag, value, next_index)));
        }
        let assignment_prefix = format!("{flag}=");
        if let Some(value) = arg.strip_prefix(&assignment_prefix) {
            return Ok(Some((flag, non_empty_value(flag, value)?, index + 1)));
        }
    }
    Ok(None)
}

fn take_value(args: &[String], index: usize, flag: &str) -> Result<(String, usize), String> {
    let value = args.get(index + 1).ok_or_else(|| {
        burin_tui_util::localized_format!(
            "{flag} requires a value.\n{SKILLS_USAGE}",
            SKILLS_USAGE = burin_tui_util::localization::translate(SKILLS_USAGE),
            flag = flag
        )
    })?;
    Ok((non_empty_value(flag, value)?, index + 2))
}

fn non_empty_value(flag: &str, value: &str) -> Result<String, String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return Err(burin_tui_util::localized_format!(
            "{flag} requires a value.\n{SKILLS_USAGE}",
            SKILLS_USAGE = burin_tui_util::localization::translate(SKILLS_USAGE),
            flag = flag
        ));
    }
    Ok(trimmed.to_string())
}

fn parse_positive_u64(flag: &str, value: &str) -> Result<u64, String> {
    let parsed = value.trim().parse::<u64>().map_err(|_| {
        burin_tui_util::localized_format!(
            "{flag} must be a positive integer.\n{SKILLS_USAGE}",
            SKILLS_USAGE = burin_tui_util::localization::translate(SKILLS_USAGE),
            flag = flag
        )
    })?;
    if parsed == 0 {
        return Err(burin_tui_util::localized_format!(
            "{flag} must be a positive integer.\n{SKILLS_USAGE}",
            SKILLS_USAGE = burin_tui_util::localization::translate(SKILLS_USAGE),
            flag = flag
        ));
    }
    Ok(parsed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_skills_dogfood_options() {
        let options = parse_skills_dogfood_options(&[
            "dogfood".to_string(),
            "--headless-probe".to_string(),
            "--headless-binary".to_string(),
            "target/debug/burin".to_string(),
            "--fixture=zsh-worktree-agent-rules".to_string(),
            "--skill".to_string(),
            "zsh-scripting".to_string(),
            "--repeat=2".to_string(),
            "--timeout-seconds=240".to_string(),
        ])
        .unwrap();

        assert!(options.headless_probe);
        assert!(!options.live_headless);
        assert_eq!(
            options.headless_binary.as_deref(),
            Some("target/debug/burin")
        );
        assert_eq!(options.fixture.as_deref(), Some("zsh-worktree-agent-rules"));
        assert_eq!(options.skill_name.as_deref(), Some("zsh-scripting"));
        assert_eq!(options.repeat, Some(2));
        assert_eq!(options.timeout_seconds, Some(240));
    }

    #[test]
    fn live_probe_requires_model() {
        let error =
            parse_skills_dogfood_options(&["dogfood".to_string(), "--live-headless".to_string()])
                .expect_err("missing model");

        assert!(error.contains("--live-headless requires --model"));
    }

    #[test]
    fn rejects_bad_timeout() {
        let error = parse_skills_dogfood_options(&[
            "dogfood".to_string(),
            "--timeout-seconds".to_string(),
            "0".to_string(),
        ])
        .expect_err("zero timeout");

        assert!(error.contains("--timeout-seconds must be a positive integer"));
    }
}
