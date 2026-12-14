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
    func pipelineDidCallBuiltin(_ name: String, args: [String])
    func pipelineDidFinishBuiltin(_ name: String, duration: TimeInterval)
    func pipelineDidStartRetry(attempt: Int, of: Int)
    func pipelineDidStartParallel(count: Int, label: String?)
    func pipelineDidFinishParallelItem(index: Int, of: Int)
    func pipelineDidProgress(description: String, current: Int?, total: Int?)
    func pipelineDidWarn(_ message: String)
    func pipelineDidLog(level: HarnLogLevel, message: String)
    func pipelineDidTime(label: String, duration: TimeInterval)
    func pipelineDidComplete(success: Bool, summary: String?)

    /// Structured status update from a Harn pipeline phase.
    /// Rendered by the IDE as progress bars, phase cards, and file indicators.
    func pipelineDidReportStatus(_ status: PipelineStatus)
}

/// Log levels for Harn's log.info/warn/error builtins
public enum HarnLogLevel: String {
    case info, warn, error
}

public extension HarnPipelineDelegate {
    func pipelineDidStart(name: String) {}
    func pipelineDidStartPhase(_ phase: String, metadata: [String: String]) {}
    func pipelineDidEndPhase(_ phase: String, duration: TimeInterval, success: Bool) {}
    func pipelineDidCallBuiltin(_ name: String, args: [String]) {}
    func pipelineDidFinishBuiltin(_ name: String, duration: TimeInterval) {}
    func pipelineDidStartRetry(attempt: Int, of: Int) {}
    func pipelineDidStartParallel(count: Int, label: String?) {}
    func pipelineDidFinishParallelItem(index: Int, of: Int) {}
    func pipelineDidProgress(description: String, current: Int?, total: Int?) {}
    func pipelineDidWarn(_ message: String) {}
    func pipelineDidLog(level: HarnLogLevel, message: String) {}
    func pipelineDidTime(label: String, duration: TimeInterval) {}
    func pipelineDidComplete(success: Bool, summary: String?) {}
    func pipelineDidReportStatus(_ status: PipelineStatus) {}
}
