"""Measurement on a throwaway runner: what Burin finds when started from the Dock.

A small app is started in ways that don't pass on a shell's environment. It
completes its path with the real ExecutableResolver.swift, as Burin does at
start, then starts this file again as its child, which starts the chat program.
"""
import hashlib
import json
import os
import pathlib
import plistlib
import subprocess
import sys
import tempfile
import threading
import time

TOKEN = "fake-gh-login-dock-canary"
REPO = pathlib.Path(__file__).resolve().parent.parent

PROBE = """
import Foundation

enum BurinPlatformPaths {
    static let pathListSeparator = ":"
    static let executableSuffix = ""
    static func homeDirectory(environment: [String: String]) -> String { environment["HOME"] ?? NSHomeDirectory() }
    static func expandHome(in path: String) -> String { path }
}

func now() -> String { ProcessInfo.processInfo.environment["PATH"] ?? "none" }

func child(_ step: String) -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["SCRIPT", step, "WORK"]
    process.environment = ProcessInfo.processInfo.environment
    process.standardOutput = pipe
    process.standardError = pipe
    try! process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

@main struct Probe {
    static func main() {
        var text = "the app got: \\(now())\\n" + child("before")
        setenv("PATH", ExecutableResolver.completedPath(), 1)
        text += "the app completed it to: \\(now())\\n" + child("after")
        try! text.write(toFile: "OUT.part", atomically: true, encoding: .utf8)
        rename("OUT.part", "OUT")
    }
}
"""


def say(text):
    for line in text.splitlines():
        print("MEASURED", line, flush=True)


def start_app():
    work = pathlib.Path(tempfile.mkdtemp(prefix="dock-", dir=pathlib.Path.home())).resolve()
    log = stand_in_gh(work)
    for label, start in (
        ("opened by the Finder", lambda app: ["osascript", "-e", f'tell application "Finder" to open POSIX file "{app}"']),
        ("opened by macOS without a shell's environment", lambda app: ["/usr/bin/env", "-i", "/usr/bin/open", str(app)]),
    ):
        folder = work / hashlib.sha256(label.encode()).hexdigest()[:8]
        contents = folder / "Probe.app/Contents"
        (contents / "MacOS").mkdir(parents=True)
        out, source = folder / "out.txt", folder / "probe.swift"
        source.write_text(
            PROBE.replace("SCRIPT", str(pathlib.Path(__file__).resolve()))
            .replace("WORK", str(work)).replace("OUT", str(out))
        )
        subprocess.run(
            ["swiftc", "-parse-as-library", str(source),
             str(REPO / "Sources/BurinCore/Platform/ExecutableResolver.swift"),
             "-o", str(contents / "MacOS/Probe")], check=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps(
            {"CFBundleExecutable": "Probe", "CFBundleIdentifier": f"test.probe.{folder.name}", "LSUIElement": True}))
        say(f"== {label}")
        log.write_text("")
        try:
            done = subprocess.run(start(contents.parent), capture_output=True, text=True, timeout=60)
            if done.returncode:
                say(f"could not start: {done.stderr}")
                continue
        except subprocess.TimeoutExpired:
            say("could not start: no answer after 60 s")
            continue
        for _ in range(180):
            if out.exists():
                break
            time.sleep(1)
        say(out.read_text() if out.exists() else "no result")


def stand_in_gh(work):
    gh = pathlib.Path("/opt/homebrew/bin/gh")
    if gh.exists() or gh.is_symlink():
        subprocess.run(["sudo", "rm", str(gh)], check=True)
    log = work / "gh.log"
    gh.write_text(
        f"""#!/bin/sh
echo "$*" >> {log}
case "$*" in
"config get user --host github.com") echo made-up-account ;;
"auth token --hostname github.com") echo {TOKEN} ;;
*) exit 3 ;;
esac
"""
    )
    gh.chmod(0o755)
    return log


def chat(step, work):
    """Runs as the app's child and uses the path it inherited."""
    log = work / "gh.log"
    log.write_text("")
    root = pathlib.Path(tempfile.mkdtemp(prefix="run-", dir=work))
    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    stamp = "2026-01-01T00:00:00.000Z"
    (home / "workspace-trust.json").write_text(json.dumps({"version": 1, "entries": [{
        "id": "sha256:" + hashlib.sha256(str(project).encode()).hexdigest(), "path": str(project),
        "trustLevel": "trusted", "createdAt": stamp, "updatedAt": stamp}]}))
    environment = {
        "HOME": str(root), "BURIN_HOME": str(home), "BURIN_SKIP_KEYCHAIN": "1",
        "PATH": os.environ.get("PATH", ""), "LANG": "en_US.UTF-8", "TMPDIR": "/tmp",
        "HARN_PROJECT_ROOT": str(project),
    }
    # The runner has no System Integrity Protection, so Burin's sandbox refuses
    # to start here. No command of an agent runs in this measurement.
    process = subprocess.Popen(
        [str(REPO / "crates/burin-tui/target/debug/burin"), "acp-serve", "--github-login", "en",
         "--sandbox-profile", "unrestricted",
         str(REPO / "Sources/BurinCore/Resources/pipelines/mode/auto.harn")],
        cwd=project, env=environment, universal_newlines=True,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    frames, errors = [], []
    for stream, into in ((process.stdout, frames), (process.stderr, errors)):
        threading.Thread(target=lambda s=stream, i=into: i.extend(s), daemon=True).start()
    grants = [{"name": f"burin-env:{name}", "source": {"env": {"var": name}},
               "expose_as_env": name, "expose_to": "session"} for name in ("PATH", "HOME")]
    try:
        for number, method, params in (
            (1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}}),
            (2, "session/new", {"cwd": str(project), "mcpServers": [],
                                "environmentPolicy": {"kind": "granted", "grants": grants}}),
        ):
            process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": number, "method": method, "params": params}) + "\n")
            process.stdin.flush()
    except BrokenPipeError:
        pass
    asked = answered = False
    for _ in range(60):
        time.sleep(1)
        asked = any("githubLoginQuestion" in frame for frame in frames)
        answered = any('"id":2' in frame.replace(" ", "") for frame in frames)
        if asked or answered or process.poll() is not None:
            break
    process.kill()
    found = subprocess.run(["/bin/zsh", "-c", "command -v gh || echo not found"], env=environment,
                           stdout=subprocess.PIPE, universal_newlines=True).stdout.strip()
    print(f"  {step}: its child got {environment['PATH']}")
    print(f"  {step}: a command finds gh at: {found}")
    print(f"  {step}: login question: {asked}; chat opened: {answered}; gh was asked: {log.read_text().splitlines()}")
    if not asked and not answered:
        print("  no result:", "".join(errors[-15:]), "".join(frames[-3:])[:1500])
    assert TOKEN not in "".join(frames + errors)


if len(sys.argv) == 3:
    chat(sys.argv[1], pathlib.Path(sys.argv[2]))
else:
    say("launchctl PATH: " + subprocess.run(["launchctl", "getenv", "PATH"], capture_output=True, text=True).stdout.strip())
    start_app()
