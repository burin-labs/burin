//
//  DirectoryMetadata+TypedAccessors.swift
//  BurinCore
//
//  Typed convenience accessors layered on top of the generic
//  namespace-keyed `DirectoryMetadata.get/set` API. Each property reads
//  from / writes to a well-known namespace/key so existing consumer code
//  keeps working without learning the schema-free shape.
//

import Foundation

extension DirectoryMetadata {

    // -- test namespace --
    public var testCommand: String? {
        get { get(MetadataNamespace.test, "command")?.stringValue }
        set { setTyped(MetadataNamespace.test, "command", newValue) }
    }
    public var testFilterTemplate: String? {
        get { get(MetadataNamespace.test, "filterTemplate")?.stringValue }
        set { setTyped(MetadataNamespace.test, "filterTemplate", newValue) }
    }
    public var testFramework: String? {
        get { get(MetadataNamespace.test, "framework")?.stringValue }
        set { setTyped(MetadataNamespace.test, "framework", newValue) }
    }
    public var testFunctionTemplate: String? {
        get { get(MetadataNamespace.test, "functionTemplate")?.stringValue }
        set { setTyped(MetadataNamespace.test, "functionTemplate", newValue) }
    }
    public var mockLibrary: String? {
        get { get(MetadataNamespace.test, "mockLibrary")?.stringValue }
        set { setTyped(MetadataNamespace.test, "mockLibrary", newValue) }
    }
    public var setupFunction: String? {
        get { get(MetadataNamespace.test, "setupFunction")?.stringValue }
        set { setTyped(MetadataNamespace.test, "setupFunction", newValue) }
    }
    public var teardownFunction: String? {
        get { get(MetadataNamespace.test, "teardownFunction")?.stringValue }
        set { setTyped(MetadataNamespace.test, "teardownFunction", newValue) }
    }
    public var assertionAPI: [String]? {
        get { get(MetadataNamespace.test, "assertionAPI")?.stringList }
        set { setTypedList(MetadataNamespace.test, "assertionAPI", newValue) }
    }
    public var instantiationExamples: [String]? {
        get { get(MetadataNamespace.test, "instantiationExamples")?.stringList }
        set { setTypedList(MetadataNamespace.test, "instantiationExamples", newValue) }
    }

    // -- conventions namespace --
    public var importConventions: [String]? {
        get {
            get(MetadataNamespace.conventions, "importConventions")?.stringList
                ?? get(MetadataNamespace.conventions, "imports")?.stringList
        }
        set { setTypedList(MetadataNamespace.conventions, "imports", newValue) }
    }
    public var namingConvention: String? {
        get {
            get(MetadataNamespace.conventions, "namingConvention")?.stringValue
                ?? get(MetadataNamespace.conventions, "naming")?.stringValue
        }
        set { setTyped(MetadataNamespace.conventions, "naming", newValue) }
    }

    // -- classification namespace --
    public var isTestDirectory: Bool? {
        get { get(MetadataNamespace.classification, "isTestDirectory")?.boolValue }
        set { setTypedBool(MetadataNamespace.classification, "isTestDirectory", newValue) }
    }
    public var isPackageRoot: Bool? {
        get { get(MetadataNamespace.classification, "isPackageRoot")?.boolValue }
        set { setTypedBool(MetadataNamespace.classification, "isPackageRoot", newValue) }
    }
    public var entryPointFiles: [String]? {
        get { get(MetadataNamespace.classification, "entryPointFiles")?.stringList }
        set { setTypedList(MetadataNamespace.classification, "entryPointFiles", newValue) }
    }
    public var frameworks: [String]? {
        get { get(MetadataNamespace.classification, "frameworks")?.stringList }
        set { setTypedList(MetadataNamespace.classification, "frameworks", newValue) }
    }
    public var lintCommand: String? {
        get { get(MetadataNamespace.classification, "lintCommand")?.stringValue }
        set { setTyped(MetadataNamespace.classification, "lintCommand", newValue) }
    }
    public var availableScripts: [String: String]? {
        get { get(MetadataNamespace.classification, "availableScripts")?.stringDict }
        set {
            if let nv = newValue {
                set(MetadataNamespace.classification, "availableScripts", .dict(nv.mapValues { .string($0) }))
            } else {
                namespaces[MetadataNamespace.classification]?.removeValue(forKey: "availableScripts")
            }
        }
    }

    // -- types namespace --
    public var definedTypes: [String]? {
        get { get(MetadataNamespace.types, "definedTypes")?.stringList }
        set { setTypedList(MetadataNamespace.types, "definedTypes", newValue) }
    }
    public var publicSignatures: [String]? {
        get { get(MetadataNamespace.types, "publicSignatures")?.stringList }
        set { setTypedList(MetadataNamespace.types, "publicSignatures", newValue) }
    }

    // -- parsing namespace --
    public var passedCountPatterns: [String]? {
        get {
            get(MetadataNamespace.parsing, "passedCountPatterns")?.stringList
                ?? get(MetadataNamespace.parsing, "passedCount")?.stringList
        }
        set { setTypedList(MetadataNamespace.parsing, "passedCount", newValue) }
    }
    public var failedCountPatterns: [String]? {
        get {
            get(MetadataNamespace.parsing, "failedCountPatterns")?.stringList
                ?? get(MetadataNamespace.parsing, "failedCount")?.stringList
        }
        set { setTypedList(MetadataNamespace.parsing, "failedCount", newValue) }
    }
    public var totalCountPatterns: [String]? {
        get { get(MetadataNamespace.parsing, "totalCount")?.stringList }
        set { setTypedList(MetadataNamespace.parsing, "totalCount", newValue) }
    }
    public var testPassIndicators: [String]? {
        get {
            get(MetadataNamespace.parsing, "testPassIndicators")?.stringList
                ?? get(MetadataNamespace.parsing, "passIndicators")?.stringList
        }
        set { setTypedList(MetadataNamespace.parsing, "passIndicators", newValue) }
    }
    public var compileErrorPatterns: [String]? {
        get {
            get(MetadataNamespace.parsing, "compileErrorPatterns")?.stringList
                ?? get(MetadataNamespace.parsing, "compileErrors")?.stringList
        }
        set { setTypedList(MetadataNamespace.parsing, "compileErrors", newValue) }
    }

    // -- enrichment namespace --
    public var errorHandlingPattern: String? {
        get { get(MetadataNamespace.enrichment, "errorHandling")?.stringValue }
        set { setTyped(MetadataNamespace.enrichment, "errorHandling", newValue) }
    }
    public var apiEndpoints: [String]? {
        get { get(MetadataNamespace.enrichment, "apiEndpoints")?.stringList }
        set { setTypedList(MetadataNamespace.enrichment, "apiEndpoints", newValue) }
    }

    // -- codebase namespace --
    public var codePatterns: [String]? {
        get { get(MetadataNamespace.codebase, "codePatterns")?.stringList }
        set { setTypedList(MetadataNamespace.codebase, "codePatterns", newValue) }
    }
    public var antiPatterns: [String]? {
        get { get(MetadataNamespace.codebase, "antiPatterns")?.stringList }
        set { setTypedList(MetadataNamespace.codebase, "antiPatterns", newValue) }
    }
    public var availableHelpers: [String]? {
        get { get(MetadataNamespace.codebase, "helpers")?.stringList }
        set { setTypedList(MetadataNamespace.codebase, "helpers", newValue) }
    }
    public var coChangeFiles: [String]? {
        get { get(MetadataNamespace.codebase, "coChangeFiles")?.stringList }
        set { setTypedList(MetadataNamespace.codebase, "coChangeFiles", newValue) }
    }

    // -- churn_grounded_facts namespace --
    public var churnGroundedFactBlocks: [String: MetadataValue]? {
        get { namespace(MetadataNamespace.churnGroundedFacts) }
        set {
            if let value = newValue, !value.isEmpty {
                namespaces[MetadataNamespace.churnGroundedFacts] = value
            } else {
                namespaces.removeValue(forKey: MetadataNamespace.churnGroundedFacts)
            }
        }
    }

    // MARK: - Typed setter helpers

    fileprivate mutating func setTyped(_ ns: String, _ key: String, _ value: String?) {
        if let v = value {
            set(ns, key, .string(v))
        } else {
            namespaces[ns]?.removeValue(forKey: key)
        }
    }

    fileprivate mutating func setTypedBool(_ ns: String, _ key: String, _ value: Bool?) {
        if let v = value {
            set(ns, key, .bool(v))
        } else {
            namespaces[ns]?.removeValue(forKey: key)
        }
    }

    fileprivate mutating func setTypedList(_ ns: String, _ key: String, _ value: [String]?) {
        if let v = value {
            set(ns, key, .list(v.map { .string($0) }))
        } else {
            namespaces[ns]?.removeValue(forKey: key)
        }
    }
}
