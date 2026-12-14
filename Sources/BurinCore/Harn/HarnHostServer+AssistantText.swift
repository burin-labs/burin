//
//  HarnHostServer+AssistantText.swift
//  BurinCore
//
//  Assistant-text streaming helpers kept separate so the main host server
//  stays focused on request/notification dispatch.
//
//  Visibility is determined by the `user_visible` flag on llm_call session
//  updates (Harn v0.5.72+). No content-based heuristics are needed.
//

import Foundation
