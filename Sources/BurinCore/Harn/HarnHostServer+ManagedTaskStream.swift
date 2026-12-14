//
//  HarnHostServer+ManagedTaskStream.swift
//  BurinCore
//
//  Connects Harn Agents API managed-task streams to the same
//  `session/update` handler used by the local Harn VM bridge.
//

import Foundation

extension HarnHostServer {
    public func attachManagedTaskStream(
        configuration: HarnAgentsTaskStreamConfiguration
    ) -> HarnAgentsTaskStreamBridge {
        let streamBridge = HarnAgentsTaskStreamBridge(configuration: configuration) { [weak self] notification in
            self?.handleNotification(method: notification.method, params: notification.params)
        }
        streamBridge.start()
        return streamBridge
    }
}
