# /// script
# requires-python = ">=3.11"
# dependencies = ["pyte==0.8.2", "pillow==11.3.0"]
# ///
"""Capture the actual TUI in an isolated, fixed-size pseudo-terminal.

The PNG is a rendering of observed terminal cells. The ANSI stream is retained
so the presentation can be inspected independently of the image renderer.
"""

import argparse
import codecs
import fcntl
import hashlib
import json
import os
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import termios
import time

import pyte
from PIL import Image, ImageDraw, ImageFont

EXPECTED_FRAMES = ("startup", "help-draft", "help", "history-tail", "history", "help-after-history")


def screen_text(screen, include_history=False):
    rows = list(screen.history.top) if include_history else []
    rows.extend(screen.buffer[row] for row in range(screen.lines))
    return "\n".join("".join(row[column].data for column in range(screen.columns))
                     for row in rows)


def frame(screen, destination, font_path):
    font = ImageFont.truetype(str(font_path), 16)
    cell_width = round(font.getlength("M"))
    cell_height = 22
    image = Image.new("RGB", (screen.columns * cell_width, screen.lines * cell_height), "#181818")
    draw = ImageDraw.Draw(image)
    colors = {
        "default": "#d8d8d8", "black": "#181818", "red": "#cc6666",
        "green": "#b5bd68", "brown": "#f0c674", "blue": "#81a2be",
        "magenta": "#b294bb", "cyan": "#8abeb7", "white": "#d8d8d8",
        "brightblack": "#666666", "brightred": "#ff7777", "brightgreen": "#bbdd77",
        "brightbrown": "#ffdd88", "brightblue": "#99bbff", "brightmagenta": "#ccaaff",
        "brightcyan": "#99dddd", "brightwhite": "#ffffff",
    }

    def color(value, background=False):
        if value == "default" and background:
            return "#181818"
        return colors.get(value, "#" + value if len(value) == 6 else "#d8d8d8")

    for y in range(screen.lines):
        for x in range(screen.columns):
            char = screen.buffer[y][x]
            foreground, background = color(char.fg), color(char.bg, True)
            if char.reverse:
                foreground, background = background, foreground
            origin = (x * cell_width, y * cell_height)
            draw.rectangle((*origin, origin[0] + cell_width - 1, origin[1] + cell_height - 1), fill=background)
            draw.text(origin, char.data, font=font, fill=foreground)
    image.save(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="New artifact directory; never overwritten")
    parser.add_argument("--columns", type=int, default=120)
    parser.add_argument("--rows", type=int, default=36)
    parser.add_argument("--expect", default="Burin", help="Visible text required before recording the startup frame")
    parser.add_argument("--deadline", type=float, default=45)
    parser.add_argument("--density", choices=("standard", "minimal"), default="standard")
    parser.add_argument("--font", type=Path)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    if not os.access(binary, os.X_OK) or not 40 <= args.columns <= 300 or not 12 <= args.rows <= 100:
        parser.error("expected an executable and terminal dimensions within 40..300 by 12..100")
    font_path = args.font or next((p for p in (
        Path("/System/Library/Fonts/Menlo.ttc"),
        Path("/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf"),
    ) if p.is_file()), None)
    if font_path is None:
        parser.error("supply --font with a monospace TTF or TTC file")
    args.output.mkdir(parents=True, exist_ok=False)
    state = args.output / "state"
    project = args.output / "project"
    state.mkdir()
    (state / "burin").mkdir()
    (state / "burin" / "config.json").write_text(
        json.dumps({"tui": {"transcriptDensity": args.density}}) + "\n", encoding="utf-8")
    project.mkdir()
    (project / "README.md").write_text("# UX audit sample\n", encoding="utf-8")
    env = {key: os.environ[key] for key in ("PATH", "LANG", "LC_ALL", "TMPDIR") if key in os.environ}
    env.update({
        "HOME": str(state.resolve()), "BURIN_HOME": str((state / "burin").resolve()),
        "XDG_CONFIG_HOME": str((state / "config").resolve()),
        "XDG_DATA_HOME": str((state / "data").resolve()),
        "XDG_CACHE_HOME": str((state / "cache").resolve()),
        "BURIN_SKIP_KEYCHAIN": "1", "TERM": "xterm-256color", "COLORTERM": "truecolor",
        "COLUMNS": str(args.columns), "LINES": str(args.rows),
    })
    for name in ("OLLAMA_HOST", "LOCAL_LLM_BASE_URL", "LLAMACPP_BASE_URL", "VLLM_BASE_URL", "MLX_BASE_URL"):
        env[name] = "http://127.0.0.1:1"
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", args.rows, args.columns, 0, 0))
    screen = pyte.Screen(args.columns, args.rows)
    stream = pyte.Stream(screen)
    decoder = codecs.getincrementaldecoder("utf-8")("replace")
    records = []
    started = time.monotonic()
    child = subprocess.Popen([str(binary)], cwd=project, env=env, stdin=slave, stdout=slave, stderr=slave,
                             start_new_session=True,
                             preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
    os.close(slave)
    raw = bytearray()

    def capture(name, required):
        if name not in EXPECTED_FRAMES or any(record["name"] == name for record in records):
            raise RuntimeError(f"Unplanned or duplicate frame: {name}")
        last = None
        changed_at = time.monotonic()
        while time.monotonic() - started < args.deadline:
            if select.select([master], [], [], 0.1)[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    chunk = b""
                if not chunk:
                    raise RuntimeError(f"TUI exited before {name}; inspect terminal.ansi")
                raw.extend(chunk)
                stream.feed(decoder.decode(chunk))
            text = screen_text(screen)
            if text != last:
                last, changed_at = text, time.monotonic()
            if required in text and time.monotonic() - changed_at >= 0.5:
                (args.output / f"{name}.txt").write_text(text + "\n", encoding="utf-8")
                frame(screen, args.output / f"{name}.png", font_path)
                records.append({"name": name, "required_text": required, "observed": True,
                                "elapsed_seconds": round(time.monotonic() - started, 3)})
                return
            if child.poll() is not None:
                raise RuntimeError(f"TUI exited with {child.returncode} before {name}")
        raise RuntimeError(f"TUI did not show {required!r} for {name} before the deadline")

    failure = None
    try:
        capture("startup", args.expect)
        os.write(master, b"\x15/help help")
        capture("help-draft", "/help help")
        os.write(master, b"\r")
        capture("help", "Usage:")
        os.write(master, ("/help help\r" * 8 + "/help /theme\r").encode())
        capture("history-tail", "Usage: /theme")
        os.write(master, b"\x1b[5~" * 12)
        capture("history", "Press Enter")
        os.write(master, b"/help /model\r")
        capture("help-after-history", "Usage: /model")
    except Exception as error:
        failure = str(error)
    finally:
        if child.poll() is None:
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait(timeout=5)
        os.close(master)
        (args.output / "terminal.ansi").write_bytes(raw)
        missing = [name for name in EXPECTED_FRAMES if not any(record["name"] == name for record in records)]
        if missing and failure is None:
            failure = f"Missing frames: {', '.join(missing)}"
        if failure:
            (args.output / "failure.txt").write_text(screen_text(screen) + "\n", encoding="utf-8")
            frame(screen, args.output / "failure.png", font_path)
        receipt = {
            "binary": str(binary), "binary_sha256": hashlib.file_digest(binary.open("rb"), "sha256").hexdigest(),
            "columns": args.columns, "rows": args.rows, "density": args.density, "frames": records,
            "expected_frames": EXPECTED_FRAMES, "pending_frames": len(missing), "pending_names": missing,
            "failure": failure,
            "claim": "Observed presentation in a PTY; no assertion about model quality or editing behavior.",
            "blind_spots": ["PNG uses the supplied font and a capture palette; inspect ANSI for original SGR colors.",
                            "PNG omits bold, italic, underline, and strikethrough; inspect ANSI for those styles.",
                            "No physical terminal, screen reader, resize, or reconnect behavior is proved."],
        }
        (args.output / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    if failure:
        raise SystemExit(failure)
    print(json.dumps({"frames": len(records), "pending_frames": len(missing), "output": str(args.output)}))


if __name__ == "__main__":
    main()
