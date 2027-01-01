"""Measurement on a throwaway runner: what Burin finds when started from the Dock."""
import hashlib
import json
import os
import pathlib
import plistlib
import subprocess
import tempfile
import threading
import time

work = pathlib.Path(tempfile.mkdtemp(prefix="dock-", dir=pathlib.Path.home())).resolve()
TOKEN = "fake-gh-login-dock-canary"


def dock_path():
    app = work / "Probe.app/Contents"
    (app / "MacOS").mkdir(parents=True)
    source = work / "probe.swift"
    out = work / "probe.txt"
    source.write_text(
        """
import Foundation
func child() -> String {
    let p = Process(); let pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "echo $PATH"]; p.standardOutput = pipe
    try! p.run(); p.waitUntilExit()
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)!
}
func seen() -> String { ProcessInfo.processInfo.environment["PATH"] ?? "none" }
var text = "app: \\(seen())\\nchild: \\(child())"
setenv("PATH", seen() + ":/made/up/folder", 1)
text += "app after setenv: \\(seen())\\nchild after setenv: \\(child())"
try! text.write(toFile: "%s", atomically: true, encoding: .utf8)
"""
        % out
    )
    subprocess.run(["swiftc", str(source), "-o", str(app / "MacOS/Probe")], check=True)
    (app / "Info.plist").write_bytes(
        plistlib.dumps({"CFBundleExecutable": "Probe", "CFBundleIdentifier": "test.probe", "LSUIElement": True})
    )
    subprocess.run(["open", "-W", str(app.parent)], check=True)
    text = out.read_text()
    print("MEASURED started like from the Dock\n" + text)
    return text.splitlines()[0].removeprefix("app: ")


def stand_in_gh():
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


def asks(label, path, log):
    log.write_text("")
    root = pathlib.Path(tempfile.mkdtemp(prefix="run-", dir=work))
    project, home = root / "project", root / "home"
    project.mkdir()
    home.mkdir()
    (home / "workspace-trust.json").write_text(
        json.dumps(
            {
                "version": 1,
                "entries": [
                    {
                        "id": "sha256:" + hashlib.sha256(str(project).encode()).hexdigest(),
                        "path": str(project),
                        "trustLevel": "trusted",
                        "createdAt": "2026-01-01T00:00:00.000Z",
                        "updatedAt": "2026-01-01T00:00:00.000Z",
                    }
                ],
            }
        )
    )
    environment = {
        "HOME": str(root),
        "BURIN_HOME": str(home),
        "BURIN_SKIP_KEYCHAIN": "1",
        "PATH": path,
        "LANG": "en_US.UTF-8",
        "TMPDIR": "/tmp",
        "HARN_PROJECT_ROOT": str(project),
    }
    pipeline = pathlib.Path("Sources/BurinCore/Resources/pipelines/mode/auto.harn").resolve()
    process = subprocess.Popen(
        [str(pathlib.Path("crates/burin-tui/target/debug/burin").resolve()),
         "acp-serve", "--github-login", "en", str(pipeline)],
        cwd=project, env=environment, text=True,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    frames, errors = [], []
    for stream, into in ((process.stdout, frames), (process.stderr, errors)):
        threading.Thread(target=lambda s=stream, i=into: i.extend(s), daemon=True).start()
    grants = [
        {"name": f"burin-env:{name}", "source": {"env": {"var": name}},
         "expose_as_env": name, "expose_to": "session"}
        for name in ("PATH", "HOME")
    ]
    for number, method, params in (
        (1, "initialize", {"protocolVersion": 1, "clientCapabilities": {}}),
        (2, "session/new", {"cwd": str(project), "mcpServers": [],
                            "environmentPolicy": {"kind": "granted", "grants": grants}}),
    ):
        line = {"jsonrpc": "2.0", "id": number, "method": method, "params": params}
        process.stdin.write(json.dumps(line) + "\n")
        process.stdin.flush()
    answered = False
    for _ in range(60):
        time.sleep(1)
        answered = any('"id":2' in frame.replace(" ", "") for frame in frames)
        if answered or any("githubLoginQuestion" in frame for frame in frames):
            break
    process.kill()
    asked = any("githubLoginQuestion" in frame for frame in frames)
    print(f"MEASURED {label}\n  path: {path}\n  login question: {asked}; chat opened: {answered}; "
          f"frames: {len(frames)}\n  what gh was asked: {log.read_text().split(chr(10))}")
    if not asked and not answered:
        print("  no result; last messages:", "".join(errors[-15:]), "".join(frames[-3:])[:2000])
    shell = subprocess.run(["/bin/zsh", "-c", "command -v gh || echo not found"],
                           env=environment, capture_output=True, text=True)
    print("  a command looking for gh:", shell.stdout.strip())
    assert TOKEN not in "".join(frames + errors)


dock = dock_path()
log = stand_in_gh()
asks("as it is today", dock, log)
asks("with the Homebrew folder at the end", dock + ":/opt/homebrew/bin", log)
