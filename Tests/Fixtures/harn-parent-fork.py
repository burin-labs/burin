import json
import os
import sys


def emit(value):
    print(json.dumps(value), flush=True)


with open(os.environ["BURIN_FAKE_HARN_LOG"], "a", encoding="utf-8") as log:
    for line in sys.stdin:
        log.write(line)
        log.flush()
        message = json.loads(line)
        if "id" not in message:
            continue
        method = message.get("method")
        if method == os.environ.get("BURIN_FAKE_FORK_REFUSAL"):
            emit({"jsonrpc": "2.0", "id": message["id"], "error": {
                "code": -32602, "message": method + " refused",
            }})
            continue
        result = {}
        if method == "session/load":
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": "parent-session", "replayed": True,
            }})
            # Identity carried only inside the nested update envelope.
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "sessionId": "parent-session"},
            }})
            # A kind this build does not decode still names its session.
            emit({"jsonrpc": "2.0", "method": "_harn/agentEvent", "params": {
                "sessionId": "parent-session", "kind": "kind_from_a_newer_harn",
            }})
            for session in ["parent-session", "other-session"]:
                emit({"jsonrpc": "2.0", "method": "_harn/agentEvent", "params": {
                    "sessionId": session, "kind": "iteration_start", "iteration": 0,
                }})
            # Standard ACP load response acknowledges the requested identity
            # without returning a sessionId, unlike session/new and fork.
            result = {}
            if os.environ.get("BURIN_FAKE_CHECKPOINT_TRACKING"):
                result["workspaceCheckpointTracking"] = True
        elif method == "session/workspace_checkpoint" and message["params"]["action"] == "restore":
            if os.environ.get("BURIN_FAKE_RESTORE_REFUSAL"):
                emit({"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32000, "message": "restore failed"}})
                continue
            result = {"available": True, "boundary_id": message["params"]["boundaryId"], "restored": [],
                      "refused": [], "skipped": [], "failed": [], "irreversible": []}
        elif method == "session/workspace_checkpoint":
            result = {"available": True, "boundary_id": message["params"]["boundaryId"],
                      "session_id": message["params"]["sessionId"],
                      "entries": [{"path": "src/lib.rs", "action": "restore", "writers": [{"kind": "unknown"}]},
                                  {"path": "notes.md", "action": "refuse", "reason": "changed outside this session",
                                   "writers": [{"kind": "unknown"}]}],
                      "irreversible": [{"call_id": "tc_9", "invocation": 3, "side_effect": "network"}]}
        elif method == "harn.session_history.boundaries":
            selected = {"schema": "harn.canonical_session_boundary.v1", "session_id": "parent-session",
                        "event_id": 19, "record_hash": "selected-record"}
            result = {"tip": {**selected, "event_id": 27, "record_hash": "tip-record"},
                      "positions": [{"source_event_id": "selected-source", "origin_session_id": "parent-session",
                                     "before_boundary": {**selected, "event_id": 11, "record_hash": "before-record"},
                                     "boundary": selected}]}
        elif method == "session/fork":
            result = {"sessionId": "child-session", "parent_id": "parent-session"}
            if message["params"].get("inheritWorkspaceCheckpoint"):
                result["workspaceCheckpoint"] = {"available": True, "boundaries": 1, "calls": 1}
        elif method == "session/new":
            result = {"sessionId": "wrong-fresh-session"}
        elif method == "session/prompt":
            emit({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": "child-session",
            }})
            emit({"jsonrpc": "2.0", "method": "_harn/agentEvent", "params": {
                "sessionId": "child-session", "kind": "iteration_start", "iteration": 0,
            }})
            result = {"stopReason": "end_turn", "_meta": {"harn": {"terminal": {
                "kind": "natural", "reason": "completed", "owner": "agent",
            }}}}
        emit({"jsonrpc": "2.0", "id": message["id"], "result": result})
