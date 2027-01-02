import XCTest
@testable import BurinApp
@testable import BurinCore

final class HoverMarkdownParserTests: XCTestCase {

    // MARK: - Basic parsing

    func testParseEmptyString() {
        let result = HoverMarkdownParser.parse("")
        XCTAssertTrue(result.sections.isEmpty)
        XCTAssertEqual(result.symbolName, "")
    }

    func testParseCodeSignature() {
        let markdown = """
        ```typescript
        function greet(name: string): string
        ```
        """
        let result = HoverMarkdownParser.parse(markdown)
        XCTAssertEqual(result.symbolName, "greet")
        XCTAssertEqual(result.sections.count, 1)
        if case .codeSignature(let code) = result.sections[0] {
            XCTAssertTrue(code.contains("function greet"))
        } else {
            XCTFail("Expected codeSignature section")
        }
    }

    func testParseSeparator() {
        let markdown = """
        ```ts
        const x: number
        ```
        ---
        Some documentation
        """
        let result = HoverMarkdownParser.parse(markdown)
        XCTAssertTrue(result.sections.contains(where: {
            if case .separator = $0 { return true }
            return false
        }))
    }

    // MARK: - JSDoc/TSDoc directives

    func testParseJSDocParams() {
        let markdown = """
        ```typescript
        function fetch(url: string, options: RequestInit): Promise<Response>
        ```
        ---
        Fetches a resource from the network.

        @param url - The URL to fetch
        @param options - Request configuration
        """
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")

        let paramSections = result.sections.compactMap { section -> [HoverTooltipContent.ParameterDoc]? in
            if case .parameterList(let params) = section { return params }
            return nil
        }.flatMap { $0 }

        XCTAssertEqual(paramSections.count, 2)
        XCTAssertEqual(paramSections[0].name, "url")
        XCTAssertEqual(paramSections[0].description, "The URL to fetch")
        XCTAssertEqual(paramSections[1].name, "options")
    }

    func testParseJSDocParamsWithType() {
        let markdown = "@param {string} name - The user's name"
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")

        let paramSections = result.sections.compactMap { section -> [HoverTooltipContent.ParameterDoc]? in
            if case .parameterList(let params) = section { return params }
            return nil
        }.flatMap { $0 }

        XCTAssertEqual(paramSections.count, 1)
        XCTAssertEqual(paramSections[0].name, "name")
        XCTAssertEqual(paramSections[0].type, "string")
        XCTAssertEqual(paramSections[0].description, "The user's name")
    }

    func testParseJSDocReturns() {
        let markdown = "@returns {boolean} Whether the operation succeeded"
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")

        let returnSection = result.sections.first(where: {
            if case .returnType = $0 { return true }
            return false
        })
        XCTAssertNotNil(returnSection)
        if case .returnType(let type, let desc) = returnSection {
            XCTAssertEqual(type, "boolean")
            XCTAssertEqual(desc, "Whether the operation succeeded")
        }
    }

    func testParseJSDocDeprecated() {
        let markdown = "@deprecated Use newFunction() instead"
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")
        XCTAssertTrue(result.isDeprecated)

        let depSection = result.sections.first(where: {
            if case .deprecation = $0 { return true }
            return false
        })
        XCTAssertNotNil(depSection)
        if case .deprecation(let msg) = depSection {
            XCTAssertTrue(msg.contains("newFunction()"))
        }
    }

    func testParseJSDocExample() {
        let markdown = """
        Does something useful.

        @example
        const result = doSomething(42)
        console.log(result)
        """
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")

        let exampleSection = result.sections.first(where: {
            if case .example = $0 { return true }
            return false
        })
        XCTAssertNotNil(exampleSection)
        if case .example(let code) = exampleSection {
            XCTAssertTrue(code.contains("doSomething(42)"))
        }
    }

    func testParseJSDocSee() {
        let markdown = """
        Some docs
        @see otherFunction
        @see AnotherClass
        """
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")

        let seeSection = result.sections.first(where: {
            if case .seeAlso = $0 { return true }
            return false
        })
        XCTAssertNotNil(seeSection)
        if case .seeAlso(let refs) = seeSection {
            XCTAssertEqual(refs.count, 2)
            XCTAssertEqual(refs[0], "otherFunction")
            XCTAssertEqual(refs[1], "AnotherClass")
        }
    }

    func testParseJSDocThrows() {
        let markdown = "@throws {Error} If the input is invalid"
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")

        let throwsSection = result.sections.first(where: {
            if case .throwsDoc = $0 { return true }
            return false
        })
        XCTAssertNotNil(throwsSection)
    }

    func testParseInlineLink() {
        let text = "See {@link MyClass} for details"
        let resolved = HoverMarkdownParser.resolveInlineLinks(
            text,
            linkPattern: "\\{@link\\s+([^}|]+?)(?:\\|([^}]+))?\\}"
        )
        XCTAssertEqual(resolved, "See MyClass for details")
    }

    func testParseInlineLinkWithDisplayText() {
        let text = "See {@link MyClass|the main class} for details"
        let resolved = HoverMarkdownParser.resolveInlineLinks(
            text,
            linkPattern: "\\{@link\\s+([^}|]+?)(?:\\|([^}]+))?\\}"
        )
        XCTAssertEqual(resolved, "See the main class for details")
    }

    // MARK: - Python reST directives

    func testParsePythonParam() {
        let markdown = ":param name: The user's name"
        let result = HoverMarkdownParser.parse(markdown, language: "python")

        let paramSections = result.sections.compactMap { section -> [HoverTooltipContent.ParameterDoc]? in
            if case .parameterList(let params) = section { return params }
            return nil
        }.flatMap { $0 }

        XCTAssertEqual(paramSections.count, 1)
        XCTAssertEqual(paramSections[0].name, "name")
    }

    func testParsePythonReturns() {
        let markdown = ":returns: The computed value"
        let result = HoverMarkdownParser.parse(markdown, language: "python")

        let returnSection = result.sections.first(where: {
            if case .returnType = $0 { return true }
            return false
        })
        XCTAssertNotNil(returnSection)
    }

    // MARK: - Swift DocC directives

    func testParseSwiftParameter() {
        let markdown = "- Parameter name: The user's name"
        let result = HoverMarkdownParser.parse(markdown, language: "swift")

        let paramSections = result.sections.compactMap { section -> [HoverTooltipContent.ParameterDoc]? in
            if case .parameterList(let params) = section { return params }
            return nil
        }.flatMap { $0 }

        XCTAssertEqual(paramSections.count, 1)
        XCTAssertEqual(paramSections[0].name, "name")
    }

    func testParseSwiftReturns() {
        let markdown = "- Returns: The computed result"
        let result = HoverMarkdownParser.parse(markdown, language: "swift")

        let returnSection = result.sections.first(where: {
            if case .returnType = $0 { return true }
            return false
        })
        XCTAssertNotNil(returnSection)
    }

    func testParseSwiftThrows() {
        let markdown = "- Throws: An error if the input is invalid"
        let result = HoverMarkdownParser.parse(markdown, language: "swift")

        let throwsSection = result.sections.first(where: {
            if case .throwsDoc = $0 { return true }
            return false
        })
        XCTAssertNotNil(throwsSection)
    }

    // MARK: - Go deprecated

    func testParseGoDeprecated() {
        let markdown = "Deprecated: Use NewFunction instead."
        let result = HoverMarkdownParser.parse(markdown, language: "go")
        XCTAssertTrue(result.isDeprecated)
    }

    // MARK: - Rust section headers

    func testParseRustExampleSection() {
        let markdown = """
        Computes the factorial.

        # Examples

        let result = factorial(5);
        assert_eq!(result, 120);
        """
        let result = HoverMarkdownParser.parse(markdown, language: "rust")

        let exampleSection = result.sections.first(where: {
            if case .example = $0 { return true }
            return false
        })
        XCTAssertNotNil(exampleSection)
        if case .example(let code) = exampleSection {
            XCTAssertTrue(code.contains("factorial(5)"))
        }
    }

    func testParseRustPanicsSection() {
        let markdown = """
        Does something.

        # Panics

        Panics if the index is out of bounds.
        """
        let result = HoverMarkdownParser.parse(markdown, language: "rust")

        let throwsSection = result.sections.first(where: {
            if case .throwsDoc = $0 { return true }
            return false
        })
        XCTAssertNotNil(throwsSection)
    }

    // MARK: - Doxygen (C/C++)

    func testParseCppDoxygenParam() {
        let markdown = "@param name The user's name"
        let result = HoverMarkdownParser.parse(markdown, language: "cpp")

        let paramSections = result.sections.compactMap { section -> [HoverTooltipContent.ParameterDoc]? in
            if case .parameterList(let params) = section { return params }
            return nil
        }.flatMap { $0 }

        XCTAssertEqual(paramSections.count, 1)
        XCTAssertEqual(paramSections[0].name, "name")
    }

    func testParseCppDoxygenReturn() {
        let markdown = "@return The computed value"
        let result = HoverMarkdownParser.parse(markdown, language: "cpp")

        let returnSection = result.sections.first(where: {
            if case .returnType = $0 { return true }
            return false
        })
        XCTAssertNotNil(returnSection)
    }

    // MARK: - Symbol name extraction

    func testExtractSymbolNameFunction() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "function greet(name: string)"), "greet")
    }

    func testExtractSymbolNameClass() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "class MyService"), "MyService")
    }

    func testExtractSymbolNameConst() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "const MAX_SIZE: number"), "MAX_SIZE")
    }

    func testExtractSymbolNameDef() {
        XCTAssertEqual(HoverMarkdownParser.extractSymbolName(from: "def calculate(x)"), "calculate")
    }

    // MARK: - Inline markdown formatting

    func testAttributedStringInlineCode() {
        let result = HoverMarkdownParser.attributedString(from: "Use `myFunc()` here", fontSize: 11)
        XCTAssertTrue(result.length > 0)
        // Should contain the text without backticks
        XCTAssertTrue(result.string.contains("myFunc()"))
        XCTAssertFalse(result.string.contains("`"))
    }

    // MARK: - Rust inline link

    func testParseRustInlineLink() {
        let text = "See [`Vec`] and [`HashMap`] for details"
        let resolved = HoverMarkdownParser.resolveInlineLinks(
            text,
            linkPattern: "\\[`([^`]+)`\\]"
        )
        XCTAssertEqual(resolved, "See Vec and HashMap for details")
    }

    // MARK: - Swift DocC inline link

    func testParseSwiftDoccLink() {
        let text = "See ``MyClass`` for details"
        let resolved = HoverMarkdownParser.resolveInlineLinks(
            text,
            linkPattern: "``([^`]+)``"
        )
        XCTAssertEqual(resolved, "See MyClass for details")
    }

    // MARK: - Unclosed code block

    func testParseUnclosedCodeBlock() {
        let markdown = """
        ```typescript
        function broken(): void
        """
        let result = HoverMarkdownParser.parse(markdown)
        // Should not crash, should still extract what it can
        XCTAssertFalse(result.sections.isEmpty)
    }

    // MARK: - No language (default patterns)

    func testParseWithNoLanguageFallsBackToDefault() {
        let markdown = "@param name - The name"
        let result = HoverMarkdownParser.parse(markdown)

        let paramSections = result.sections.compactMap { section -> [HoverTooltipContent.ParameterDoc]? in
            if case .parameterList(let params) = section { return params }
            return nil
        }.flatMap { $0 }

        XCTAssertEqual(paramSections.count, 1)
        XCTAssertEqual(paramSections[0].name, "name")
    }

    // MARK: - Full hover with signature + docs

    func testParseCompleteHoverResult() {
        let markdown = """
        ```typescript
        function fetchUser(id: string, options?: RequestOptions): Promise<User>
        ```
        ---
        Fetches a user from the API.

        @param id - The user's unique identifier
        @param options - Optional request configuration
        @returns {Promise<User>} The fetched user object
        @throws {NotFoundError} If the user doesn't exist
        @example
        const user = await fetchUser("abc123")
        @see UserService
        @deprecated Use fetchUserV2 instead
        """
        let result = HoverMarkdownParser.parse(markdown, language: "typescript")
        XCTAssertEqual(result.symbolName, "fetchUser")
        XCTAssertTrue(result.isDeprecated)

        // Should have: codeSignature, separator, documentation, parameterList, returnType, throwsDoc, example, seeAlso, deprecation
        XCTAssertTrue(result.sections.count >= 6, "Expected at least 6 sections, got \(result.sections.count)")

        // Verify key sections exist
        XCTAssertTrue(result.sections.contains(where: { if case .codeSignature = $0 { return true }; return false }))
        XCTAssertTrue(result.sections.contains(where: { if case .parameterList = $0 { return true }; return false }))
        XCTAssertTrue(result.sections.contains(where: { if case .returnType = $0 { return true }; return false }))
        XCTAssertTrue(result.sections.contains(where: { if case .example = $0 { return true }; return false }))
        XCTAssertTrue(result.sections.contains(where: { if case .deprecation = $0 { return true }; return false }))
    }

    /// The tip is one text, so a kind of section left out of it would just be missing.
    @MainActor
    func testTheTipSaysEverything() {
        let content = HoverTooltipContent(symbolName: "pick", sections: [
            .codeSignature("func pick(n: Int) -> Fruit"), .documentation("Picks `n` of them."), .separator,
            .codeBlock(language: "ts", code: "const a = 1"),
            .parameterList([.init(name: "n", type: "Int", description: "how many")]),
            .returnType(type: "Fruit", description: "the best one"), .example(code: "pick(n: 2)"),
            .deprecation("Use `choose`."), .seeAlso(["choose"]), .throwsDoc("when none is left")
        ], isDeprecated: true)
        XCTAssertEqual(content.text(isDark: false).string, """
        Deprecated
        pick
        func pick(n: Int) -> Fruit
        Picks n of them.
        const a = 1
        Parameters
        n: Int — how many
        Returns
        Fruit — the best one
        Example
        pick(n: 2)
        Use choose.
        See also
        choose
        Throws
        when none is left
        """)

        let zoom = BurinZoom.shared
        let (defaults, step) = (zoom.defaults, zoom[.ui])
        zoom.defaults = nil
        defer { (zoom[.ui], zoom.defaults) = (step, defaults) }
        zoom[.ui] = 6
        let large = content.text(isDark: false)
        large.enumerateAttribute(.font, in: NSRange(location: 0, length: large.length)) { font, range, _ in
            let part = (large.string as NSString).substring(with: range)
            guard part != "\n" else { return }
            XCTAssertGreaterThanOrEqual((font as? NSFont)?.pointSize ?? 0, BurinFontSize.caption * 1.6, part)
        }
    }
}
