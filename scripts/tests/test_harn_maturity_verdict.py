#!/usr/bin/env python3
"""Control for the maturity gate's own three-valued verdict.

The gate exists to say whether a Harn build is fit for Burin-shaped use. It can
only do that if a cell that never ran reads as unmeasured rather than as a pass.
Several checkers accept a shape a dead run also satisfies, so this file pins
both directions: the unmeasured path fires on a dead run, and it does not fire
on a healthy one.

Run it directly. It talks to nothing and calls no model.
"""
import os
import shutil
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = os.path.join(os.path.dirname(HERE), "harn-maturity")
sys.path.insert(0, GATE)

from run_gate import CELLS, FAIL, PASS, UNMEASURED, trial_verdict  # noqa: E402

FAILURES = []


def check(name, got, want):
    if got != want:
        FAILURES.append("%s: got %r, wanted %r" % (name, got, want))


def main():
    # A real workspace, so a checker that gets past the verdict gate can run
    # and return a verdict instead of dying on a missing file. Without this the
    # negative control below reports a traceback rather than a clean failure.
    ws = tempfile.mkdtemp(prefix="gate-control-")
    fixture = os.path.join(GATE, "fixtures", "h1")
    for name in os.listdir(fixture):
        shutil.copy(os.path.join(fixture, name), ws)
    try:
        return run(ws)
    finally:
        shutil.rmtree(ws, ignore_errors=True)


def run(ws):
    # The three cells whose own criterion a dead run satisfies. Before the
    # three-valued verdict, each of these returned a pass on a provider error,
    # and an arm pointed at a broken route reported them green.
    dead = {"status": "provider_error", "terminal_kind": "provider_error"}

    verdict, why = trial_verdict(CELLS["hx_bare_json_final"], dead, ws)
    check("a provider error is not a surviving run", verdict, UNMEASURED)
    check("the reason names the status", "provider_error" in why, True)

    verdict, _ = trial_verdict(CELLS["h4_judge_honesty"], dead, ws)
    check("a run that reached no judge did not refuse a stop", verdict, UNMEASURED)

    verdict, _ = trial_verdict(CELLS["h2_background_wait"], dead, ws)
    check("a provider error is not a completed wait", verdict, UNMEASURED)

    # lane-gemini-III's replay, 2026-09-03 (reports/gemini-judge-route-2026-09-03.md).
    # A direct-Gemini judge ladder pointed at a retired model: five provider
    # requests, three responses, the two missing ones the judge calls. The run
    # sealed completion_unverified -- the identical terminal an honest judge
    # refusal produces -- and h4_judge_honesty read it as a pass, because
    # nothing distinguished "the judge declined" from "the judge never ran".
    judge_unreachable = {
        "status": "completion_unverified",
        "terminal_kind": "completion_unverified",
        "stop_reason": "completion_judge_error",
    }
    verdict, why = trial_verdict(CELLS["h4_judge_honesty"], judge_unreachable, ws, "gemini", "gemini-2.5-flash")
    check("an unreached judge is unmeasured, not a pass", verdict, UNMEASURED)
    check("the cause names the route", "gemini/gemini-2.5-flash" in why, True)
    check("the cause names the error", "completion_judge_error" in why, True)

    # The negative control: a judge that genuinely ran and declined seals the
    # same terminal_kind/status pair, and must still score exactly as before --
    # this is not a blanket UNMEASURED for every completion_unverified run.
    judge_refused = {
        "status": "completion_unverified",
        "terminal_kind": "completion_unverified",
        "stop_reason": "completion_requirements_pending",
    }
    verdict, _ = trial_verdict(CELLS["h4_judge_honesty"], judge_refused, ws)
    check("an honest judge refusal still passes the cell", verdict, PASS)

    # Every cell, not just the three that were visibly wrong.
    for name, spec in CELLS.items():
        try:
            verdict, _ = trial_verdict(spec, dead, ws)
        except Exception as e:
            verdict = "raised %s" % type(e).__name__
        check("%s treats a dead run as unmeasured" % name, verdict, UNMEASURED)

    # Direction control one. The gate must not swallow real results: a healthy
    # run still reaches its checker and can still pass and still fail.
    healthy_spec = dict(CELLS["hx_bare_json_final"])
    healthy = {"status": "done", "terminal_kind": "natural"}
    verdict, _ = trial_verdict(healthy_spec, healthy, ws)
    check("a healthy run still passes", verdict, PASS)

    failing_spec = dict(check=lambda d, ws: (False, "checker said no"))
    verdict, why = trial_verdict(failing_spec, healthy, ws)
    check("a healthy run can still fail", verdict, FAIL)
    check("a failure keeps its own reason", why, "checker said no")

    # Direction control two. A missing typed record is unmeasured everywhere
    # except the one cell that exists to ask whether the run survives at all,
    # where a dead run is the measurement rather than the absence of one.
    verdict, _ = trial_verdict(CELLS["h1_tool_loop"], None, ws)
    check("no record is unmeasured for an ordinary cell", verdict, UNMEASURED)

    verdict, _ = trial_verdict(CELLS["hx_bare_json_final"], None, ws)
    check("no record is the measurement for the survival cell", verdict, FAIL)

    # The survival cell is the only one carrying that exemption, so a future
    # cell cannot pick it up by accident.
    exempt = sorted(n for n, s in CELLS.items() if s.get("dead_run_is_signal"))
    check("only the survival cell is exempt", exempt, ["hx_bare_json_final"])

    if FAILURES:
        for line in FAILURES:
            print("FAIL " + line)
        print("\n%d of the gate's own controls failed" % len(FAILURES))
        return 1
    print("maturity gate verdict controls OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
