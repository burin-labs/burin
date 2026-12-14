//
//  CanvasAgentContext+HarnValue.swift
//  burin
//

import BurinCore

extension CanvasAgentContext {
    var harnValue: HarnValue {
        var dict: [String: HarnValue] = [
            "canvasId": .string(canvasId),
            "canvasName": .string(canvasName),
            "attachedElementIds": .list(attachedElementIds.map { .string($0) })
        ]
        if let associatedPath {
            dict["associatedPath"] = .string(associatedPath)
        }
        if let commentId {
            dict["commentId"] = .string(commentId)
        }
        if let commentBody {
            dict["commentBody"] = .string(commentBody)
        }
        if let commentState {
            dict["commentState"] = .string(commentState)
        }
        if let commentThreadId {
            dict["commentThreadId"] = .string(commentThreadId)
        }
        if let anchorX, let anchorY {
            dict["anchor"] = .dict([
                "x": .float(anchorX),
                "y": .float(anchorY)
            ])
        }
        if let taskCardId {
            dict["taskCardId"] = .string(taskCardId)
        }
        if let taskTitle {
            dict["taskTitle"] = .string(taskTitle)
        }
        if let taskSummary {
            dict["taskSummary"] = .string(taskSummary)
        }
        return .dict(dict)
    }
}
