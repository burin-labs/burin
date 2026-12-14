# macOS Accessibility Audit

Last refreshed: 2026-08-10

This checklist covers the native macOS app only. TUI screen-reader behavior is
tracked separately.

## Maintained Gates

- `swift test --filter AccessibilityUITests` checks the app-level accessibility
  contracts that can be verified through SwiftPM and ViewInspector:
  transcript announcement coalescing, approval-row summaries, and tool-call
  group labels/state.
- `.github/workflows/ui-smoke.yml` runs the `UITests` slice for pull requests
  that touch `Sources/BurinApp/**`, `Tests/BurinAppTests/**`, package
  manifests, or the UI workflow/smoke scripts. The real-app `ui-smoke` job
  stays schedule/manual only because hosted macOS minutes make per-PR bundle
  launches inappropriate.
- `scripts/run-ui-smoke.sh` is the scheduled/manual canary for runners with an
  interactive macOS window session. It builds the real app bundle (pinned Harn
  staged by `build-app-bundle.sh`), opens a generated Git workspace whose
  `git ls-files -z` output exceeds pipe capacity, configures a deterministic
  mock provider through `.burin/testbench-settings.json` /
  `BURIN_UI_TEST_MOCK_FIXTURE`, submits a prompt through the composer
  (`.focusAIChatInput` + submit), and asserts durable user-turn append, Harn
  turn start, rendered mock reply, main-actor heartbeat progress during
  the turn, and a visible outcome after cancel. Failure retains the
  automation snapshot, app/unified logs, and `.burin` log state.
- The installed TUI already exercises the same host→Harn mock-provider
  orchestration boundary via CI's `Sources/BurinCore/Resources/pipelines/infra/tui-smoke.harn`
  (real PTY prompt submit + `TUI_SMOKE_REPLY`).

Apple's full
[`XCUIApplication.performAccessibilityAudit(for:_:)`](https://developer.apple.com/documentation/xctest/xcuiapplication/performaccessibilityaudit%28for%3A_%3A%29)
API is the next escalation once Burin has an Xcode UI-test bundle. The current
repo uses a SwiftPM app test target, so the maintained gate starts with
deterministic semantic checks instead of pretending an XCUITest bundle exists.

## VoiceOver Walkthrough

Run this pass before launch and after any large app-shell, editor, transcript,
approval, or settings change.

1. Enable VoiceOver and launch Burin with a small Swift project.
2. Onboarding/demo:
   - Move through every visible control with VoiceOver navigation only.
   - Confirm recent project rows, open-folder controls, and setup actions expose
     names, roles, and disabled state.
3. Agent panel:
   - Send a prompt that streams assistant output and tool calls.
   - Confirm the transcript announces start, tool activity, transcript output,
     and completion without token-by-token spam.
   - Use the Agent timeline rotor to jump between messages, tool calls, progress,
     and timeline events.
   - Expand/collapse a grouped tool-call row and confirm its label includes the
     group summary plus collapsed/expanded and running/completed/failed state.
4. Approval sheet:
   - Trigger a permission request.
   - Confirm focus lands on the default allow action after the first request is
     selected.
   - Move through each row and confirm VoiceOver reads the tool, request summary,
     risk labels, scope details, and selected state.
   - Deny, allow, cancel all, and change the remember scope using only keyboard
     and VoiceOver commands.
5. Diff review:
   - Trigger pending edits and open the unified review sheet.
   - Use the Hunks rotor to move between hunks.
   - Accept/reject individual hunks, accept/reject all, and hand-edit proposed
     content without losing focus.
6. Editor:
   - Focus the native editor and confirm it announces the file name and language.
   - Move the caret, select text, and create multiple selections; confirm
     multi-cursor summaries are announced when selections change.
   - Open diagnostics, find/replace, split editor controls, and terminal panes.
7. Settings:
   - Visit Accessibility settings.
   - Toggle Reduce Motion, Screen-reader agent output, and Single-hand input.
   - Change UI, editor, and transcript font scales at the largest supported
     values and confirm text remains readable without overlap.
8. Sidebars:
   - Navigate file tree, project sidebar, background tasks, HITL inbox, document
     outline, and debug/sidebar panels.
   - Confirm row labels identify the destination/action and selected state.
9. System preferences:
   - Repeat the primary agent + editor + settings pass with Reduce Motion,
     Increase Contrast, and the largest Dynamic Type/Text Size settings enabled.

## Remediation Notes

- Dynamic transcript announcements are intentionally coarse. Announcing every
  streamed token makes the app unusable; the app announces start, tool activity,
  transcript output, and completion instead.
- Approval rows are treated as one selectable element. Child icon/text labels
  are ignored so VoiceOver does not read the checkbox state without the request
  context.
- The native editor keeps standard `NSTextView` semantics and adds only the
  missing app-specific label/help. Text editing, selection, and insertion-point
  behavior remain owned by AppKit.
