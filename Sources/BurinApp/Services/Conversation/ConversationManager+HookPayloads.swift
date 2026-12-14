//
//  ConversationManager+HookPayloads.swift
//  burin
//
//  Payload builders for hook events emitted by the agent loop.
//

import BurinCore

extension ConversationManager {
    func sessionStartHookPayload(
        task: String,
        model: String,
        sessionID: String
    ) -> [String: Any] {
        [
            "session_id": sessionID,
            "transcript_path": currentRunRecordPath ?? "",
            "cwd": projectRoot,
            "permission_mode": chatMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.sessionStart.rawValue,
            "prompt": task,
            "source": "ide",
            "model": model
        ]
    }

    func stopHookPayload(
        lastAssistantMessage: String,
        model: String,
        sessionID: String,
        transcriptPath: String,
        stopHookActive: Bool
    ) -> [String: Any] {
        [
            "session_id": sessionID,
            "transcript_path": transcriptPath,
            "cwd": projectRoot,
            "permission_mode": chatMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.stop.rawValue,
            "last_assistant_message": lastAssistantMessage,
            "model": model,
            "stop_hook_active": stopHookActive
        ]
    }

    func sessionEndHookPayload(
        outcome: String,
        model: String,
        sessionID: String,
        transcriptPath: String,
        lastAssistantMessage: String
    ) -> [String: Any] {
        [
            "session_id": sessionID,
            "transcript_path": transcriptPath,
            "cwd": projectRoot,
            "permission_mode": chatMode.rawValue.lowercased(),
            "hook_event_name": HookEvent.sessionEnd.rawValue,
            "outcome": outcome,
            "model": model,
            "last_assistant_message": lastAssistantMessage
        ]
    }

}
