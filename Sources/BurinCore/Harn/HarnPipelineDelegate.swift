//
//  HarnPipelineDelegate.swift
//  BurinCore
//
//  Protocol for receiving pipeline execution events from the Harn interpreter.
//  The HarnPipelineBridge adapts these events to the existing AgentDelegate protocol.
//

import Foundation

/// Events emitted by the HarnInterpreter during pipeline execution.
/// All methods have default no-op implementations.
public protocol HarnPipelineDelegate: AnyObject {
    func pipelineDidStart(name: String)
    func pipelineDidStartPhase(_ phase: String, metadata: [String: String])
    func pipelineDidEndPhase(_ phase: String, duration: TimeInterval, success: Bool)
    func pipelineDidFinishBuiltin(_ name: String, duration: TimeInterval)
    func pipelineDidStartRetry(attempt: Int, of: Int)
    func pipelineDidFinishParallelItem(index: Int, of: Int)
    func pipelineDidProgress(description: String, current: Int?, total: Int?)
    func pipelineDidWarn(_ message: String)
    func pipelineDidComplete(success: Bool, summary: String?)
}

/// Log levels for Harn's log.info/warn/error builtins
public enum HarnLogLevel: String {
    case info, warn, error
}

public extension HarnPipelineDelegate {
    func pipelineDidStart(name: String) {}
    func pipelineDidStartPhase(_ phase: String, metadata: [String: String]) {}
    func pipelineDidEndPhase(_ phase: String, duration: TimeInterval, success: Bool) {}
    func pipelineDidFinishBuiltin(_ name: String, duration: TimeInterval) {}
    func pipelineDidStartRetry(attempt: Int, of: Int) {}
    func pipelineDidFinishParallelItem(index: Int, of: Int) {}
    func pipelineDidProgress(description: String, current: Int?, total: Int?) {}
    func pipelineDidWarn(_ message: String) {}
    func pipelineDidComplete(success: Bool, summary: String?) {}
}
