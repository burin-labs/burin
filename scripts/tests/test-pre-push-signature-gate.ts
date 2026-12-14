#!/usr/bin/env node

// Behavioral coverage for .husky/pre-push, the hook that shifts this repo's
// `required_signatures` ruleset left from merge-time to push-time.
//
// The hook had no test, and it showed: the new-branch range is three arguments
// (`<sha> --not --remotes=origin`) and was passed to `git rev-list` quoted, so
// git rejected it as a single revision, `2>/dev/null` swallowed the fatal, and
// the loop inspected zero commits. Every unsigned commit on a branch's FIRST
// push — the dominant workflow here, where every lane pushes a fresh branch off
// origin/main — was waved through by a hook that appeared to run and exited 0.
//
// Each case drives the real hook through a throwaway repo with a real origin,
// feeding it the same stdin git does, so what is asserted is the shipped exit
// code rather than a re-reading of the script.
//
// The accept path (a signed commit passes) is deliberately not covered: it needs
// a signing key, which a CI runner has no business holding. What is covered is
// every way the hook can decline to inspect a commit, since that — not a bad
// verdict on an inspected commit — is how the gate has actually failed.

import { execFileSync, spawnSync } from "node:child_process"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import path from "node:path"
import process from "node:process"
import { fileURLToPath } from "node:url"

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..")
const hook = path.join(repoRoot, ".husky", "pre-push")
const ZERO = "0".repeat(40)

let failures = 0

function assert(label: string, condition: boolean, detail = ""): void {
  if (condition) {
    process.stdout.write(`ok - ${label}\n`)
    return
  }
  failures += 1
  process.stderr.write(`not ok - ${label}${detail ? `\n    ${detail}` : ""}\n`)
}

function git(cwd: string, ...args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim()
}

/** An origin plus a clone of it, so `--remotes=origin` means something. */
function makeRepoPair(): { clone: string; cleanup: () => void } {
  const base = mkdtempSync(path.join(tmpdir(), "prepush-"))
  const origin = path.join(base, "origin")
  const clone = path.join(base, "clone")
  execFileSync("git", ["init", "-q", "--bare", "--initial-branch=main", origin])

  const seed = path.join(base, "seed")
  execFileSync("git", ["init", "-q", "--initial-branch=main", seed])
  git(seed, "config", "user.email", "test@example.com")
  git(seed, "config", "user.name", "Test")
  writeFileSync(path.join(seed, "seed.txt"), "seed\n")
  git(seed, "add", "seed.txt")
  git(seed, "-c", "commit.gpgsign=false", "commit", "-q", "-m", "seed")
  git(seed, "remote", "add", "origin", origin)
  git(seed, "push", "-q", "--no-verify", "origin", "main")

  execFileSync("git", ["clone", "-q", origin, clone])
  git(clone, "config", "user.email", "test@example.com")
  git(clone, "config", "user.name", "Test")
  return { clone, cleanup: () => rmSync(base, { force: true, recursive: true }) }
}

function commitUnsigned(cwd: string, message: string): string {
  writeFileSync(path.join(cwd, `${message.replace(/\W/g, "_")}.txt`), `${message}\n`)
  git(cwd, "add", "-A")
  git(cwd, "-c", "commit.gpgsign=false", "commit", "-q", "-m", message)
  return git(cwd, "rev-parse", "HEAD")
}

/** Drive the hook exactly as git does: refs and shas on stdin. */
function runHook(cwd: string, stdin: string, env = process.env): { status: number; output: string } {
  const result = spawnSync("sh", [hook, "origin", cwd], { cwd, encoding: "utf8", input: stdin, env })
  return { status: result.status ?? -1, output: `${result.stdout ?? ""}${result.stderr ?? ""}` }
}

/** How many commits the hook says it inspected, or -1 when it did not say. */
function inspectedCount(output: string): number {
  const match = output.match(/pre-push: inspected (\d+) commit\(s\)/)
  return match === null ? -1 : Number(match[1])
}

/** How many of those the hook fully verified, or -1 when it did not say. */
function verifiedCount(output: string): number {
  const match = output.match(/inspected \d+ commit\(s\), (\d+) fully verified/)
  return match === null ? -1 : Number(match[1])
}

const { clone, cleanup } = makeRepoPair()
try {
  // Real revision ranges and signature headers, with only Git's cryptographic
  // verdict controlled. No signing key is needed to prove a bad verdict blocks.
  {
    const base = git(clone, "rev-parse", "origin/main")
    const tree = git(clone, "rev-parse", `${base}^{tree}`)
    const signedObject = (parent: string, message: string): string => execFileSync(
      "git", ["hash-object", "-t", "commit", "-w", "--stdin"], {
        cwd: clone,
        encoding: "utf8",
        input: `tree ${tree}\nparent ${parent}\nauthor Test <test@example.com> 1700000000 +0000\n`
          + `committer Test <test@example.com> 1700000000 +0000\ngpgsig fixture-signature\n\n${message}\n`,
      },
    ).trim()
    const first = signedObject(base, "first signature fixture")
    const second = signedObject(first, "second signature fixture")
    const bin = path.join(clone, "signature-fixture-bin")
    mkdirSync(bin)
    writeFileSync(path.join(bin, "git"), `#!/bin/sh
if [ "$1" = rev-list ] && [ "\${FAIL_VERIFY_ENUM:-}" = 1 ]; then
  case " $* " in *" --remotes=origin "*) exit 1 ;; esac
fi
if [ "$1" = log ] && [ "$2" = -1 ] && [ "$3" = '--format=%G?' ]; then
  printf '%s\\n' "\${SIG_VERDICT:-B}"
  exit 0
fi
exec "$REAL_GIT" "$@"
`, { mode: 0o755 })
    const env = {
      ...process.env,
      REAL_GIT: execFileSync("which", ["git"], { encoding: "utf8" }).trim(),
      PATH: `${bin}${path.delimiter}${process.env.PATH ?? ""}`,
    }
    for (const remote of [ZERO, base]) {
      const input = `refs/heads/multi ${second} refs/heads/multi ${remote}\n`
      const { status, output } = runHook(clone, input, env)
      assert(`a multi-commit bad signature is blocked (remote ${remote})`, status === 1, output)
      assert("both new signature verdicts are checked", verifiedCount(output) === 2, output)
    }
    // Git reports N for an SSH-signed commit it cannot verify (no
    // allowed-signers file, as in a cloud session). The header is present, so
    // that verdict must not read as unsigned; an unsigned commit still blocks
    // through the structural header check below.
    const unverifiable = runHook(clone,
      `refs/heads/multi ${second} refs/heads/multi ${base}\n`, { ...env, SIG_VERDICT: "N" })
    assert("a signed commit Git cannot verify is not blocked as unsigned",
      !unverifiable.output.includes("invalid or missing signature"), unverifiable.output)
    const unknown = runHook(clone,
      `refs/heads/multi ${second} refs/heads/multi ${base}\n`, { ...env, FAIL_VERIFY_ENUM: "1" })
    assert("an unreadable verification set is blocked", unknown.status === 1, unknown.output)
    assert("the missing verification measurement is named",
      unknown.output.includes("cannot determine signature verification set"), unknown.output)
  }

  // The regression. A new branch reports an all-zero remote sha, which selects
  // the three-argument range; the hook must still inspect the commits it names.
  {
    git(clone, "checkout", "-q", "-b", "feature")
    const sha = commitUnsigned(clone, "unsigned on new branch")
    const { status, output } = runHook(clone, `refs/heads/feature ${sha} refs/heads/feature ${ZERO}\n`)
    assert("an unsigned commit on a NEW branch is blocked", status === 1, output)
    assert("the block names the offending commit", output.includes(sha), output)
  }

  // The path that already worked, pinned so a fix to one range cannot break it.
  {
    const before = git(clone, "rev-parse", "HEAD")
    const sha = commitUnsigned(clone, "unsigned on existing branch")
    const { status, output } = runHook(clone, `refs/heads/feature ${sha} refs/heads/feature ${before}\n`)
    assert("an unsigned commit on an EXISTING branch is blocked", status === 1, output)
  }

  // A range the hook cannot enumerate is zero commits inspected. Failing open
  // there is what let the quoted range through for so long.
  {
    const { status, output } = runHook(
      clone,
      `refs/heads/feature deadbeefdeadbeefdeadbeefdeadbeefdeadbeef refs/heads/feature ${ZERO}\n`,
    )
    assert("a range git cannot enumerate is blocked, not skipped", status === 1, output)
    assert("the enumeration failure explains itself", output.includes("cannot enumerate"), output)
  }

  // Deleting a branch pushes an all-zero LOCAL sha and carries no commits to
  // check; blocking that would be a false positive.
  {
    const { status, output } = runHook(clone, `(delete) ${ZERO} refs/heads/feature ${ZERO}\n`)
    assert("a branch deletion is allowed", status === 0, output)
  }

  // THE case bc#9102 is about. `$remote_sha..$local_sha` asks what changed on
  // the BRANCH since its own stale tip, which after a rebase onto a newer main
  // is every main commit in between. On a real push that was 29 commits to add
  // 1, at about twenty seconds each of gpg keyserver timeout, and the idle SSH
  // connection was dropped by the server before the hook returned.
  //
  // The count is asserted rather than the wall time. A slow hook and a hook
  // inspecting the wrong commits look the same from outside, and only one of
  // them is the defect.
  {
    // Four commits land on main after this branch forked.
    git(clone, "checkout", "-q", "main")
    const forkPoint = git(clone, "rev-parse", "HEAD")
    for (const n of [1, 2, 3, 4]) commitUnsigned(clone, `main commit ${n}`)
    git(clone, "push", "-q", "--no-verify", "origin", "main")
    const mainTip = git(clone, "rev-parse", "HEAD")

    // A branch with one commit of its own, forked BEFORE those four.
    git(clone, "checkout", "-q", "-b", "rebased", forkPoint)
    commitUnsigned(clone, "branch own commit")
    const staleTip = git(clone, "rev-parse", "HEAD")
    git(clone, "push", "-q", "--no-verify", "origin", "rebased")
    execFileSync("git", ["fetch", "-q", "origin"], { cwd: clone })

    // Rebase it onto the newer main. This is the push that used to sweep up
    // everything between the stale tip and the new head.
    //
    // `commit.gpgsign=false` on the rebase, not just on the original commit:
    // rebase re-creates the commit under the ambient configuration, so on a
    // developer machine with a signing key the rebased commit comes back
    // SIGNED and the block assertions below quietly stop testing anything,
    // while on a keyless CI runner they still fail. A test whose verdict
    // depends on whether the machine holds a key is not a test.
    git(clone, "-c", "commit.gpgsign=false", "rebase", "-q", "--no-verify", mainTip)
    const localSha = git(clone, "rev-parse", "HEAD")
    assert(
      "the fixture really is a rebase over landed commits",
      git(clone, "rev-list", "--count", `${staleTip}..${localSha}`) === "5",
      `the old range holds ${git(clone, "rev-list", "--count", `${staleTip}..${localSha}`)} commits`,
    )

    const { status, output } = runHook(
      clone,
      `refs/heads/rebased ${localSha} refs/heads/rebased ${staleTip}\n`,
    )
    // The range comes from the server, so all five are inspected: the four
    // landed ones are on origin/main but NOT on origin/rebased, which is the
    // ref being pushed. What the tracking refs buy is how each is checked.
    assert(
      "the whole server-side range is inspected",
      inspectedCount(output) === 5,
      `inspected ${inspectedCount(output)}; ${output}`,
    )
    assert(
      "only the commit origin does not have anywhere is fully verified",
      verifiedCount(output) === 1,
      `verified ${verifiedCount(output)}; ${output}`,
    )
    // And it is still a gate: that one commit is unsigned and must be blocked.
    assert("the branch's own unsigned commit is still blocked", status === 1, output)
    assert("the block names the branch's own commit", output.includes(localSha), output)
  }

  // The four commits already on origin/main are not inspected even when the
  // push carries nothing new at all, which is the zero-work case the old range
  // turned into twenty-nine gpg lookups.
  {
    git(clone, "checkout", "-q", "main")
    const mainSha = git(clone, "rev-parse", "HEAD")
    const { status, output } = runHook(clone, `refs/heads/main ${mainSha} refs/heads/main ${mainSha}\n`)
    assert("a push that adds nothing inspects nothing", inspectedCount(output) === 0, output)
    assert("and verifies nothing", verifiedCount(output) === 0, output)
    assert("and is allowed", status === 0, output)
  }

  // THE round-two finding. A range subtracted from `refs/remotes/origin/*`
  // trusts this checkout's idea of what the server has, and that idea can be
  // ahead of the server. Rewrite the remote branch backwards, leave the
  // tracking ref pointing at the newer commit it used to have, and an unsigned
  // commit sitting at that stale position reads as "already on origin": the
  // range comes back empty and the hook exits 0 having inspected nothing.
  //
  // The remote sha git puts on stdin is the server's own advertised state, so
  // it cannot be stale in that direction, and this case is what holds the hook
  // to reading it.
  {
    git(clone, "checkout", "-q", "-b", "rewound", "main")
    const keptOnServer = git(clone, "rev-parse", "HEAD")
    const unsigned = commitUnsigned(clone, "unsigned then rewound")
    git(clone, "push", "-q", "--no-verify", "origin", "rewound")
    execFileSync("git", ["fetch", "-q", "origin"], { cwd: clone })

    // The server is rewound to before that commit, and the tracking ref is put
    // back where a checkout that has not fetched since would have it. Pushing
    // updates the tracking ref as a side effect, which is why it is restored
    // by hand here: the state under test is a checkout whose idea of origin is
    // AHEAD of the server, and no amount of pushing from this clone produces
    // it.
    git(clone, "push", "-q", "--no-verify", "--force", "origin", `${keptOnServer}:refs/heads/rewound`)
    git(clone, "update-ref", "refs/remotes/origin/rewound", unsigned)
    assert(
      "the fixture leaves the tracking ref stale, ahead of the server",
      git(clone, "rev-parse", "refs/remotes/origin/rewound") === unsigned,
      git(clone, "rev-parse", "refs/remotes/origin/rewound"),
    )

    // git would advertise the rewound tip. A hook reading the tracking ref
    // instead sees nothing to do.
    const { status, output } = runHook(
      clone,
      `refs/heads/rewound ${unsigned} refs/heads/rewound ${keptOnServer}\n`,
    )
    assert(
      "a stale tracking ref does not hide the commit from the range",
      inspectedCount(output) === 1,
      `inspected ${inspectedCount(output)}; ${output}`,
    )
    assert("and the unsigned commit is blocked", status === 1, output)
    assert("the block names it", output.includes(unsigned), output)
  }
} finally {
  cleanup()
}

if (failures > 0) {
  process.stderr.write(`\n${failures} check(s) failed\n`)
  process.exit(1)
}
process.stdout.write("\npre-push signature gate tests passed\n")
