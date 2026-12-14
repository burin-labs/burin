//
//  HarnHostPipelineResources.swift
//  BurinCore
//

import Foundation

enum HarnHostPipelineResources {
    static func url(named name: String) -> URL? {
        BurinCoreResources.bundle.url(
            forResource: name,
            withExtension: "harn",
            subdirectory: "host-pipelines"
        )
    }
}
