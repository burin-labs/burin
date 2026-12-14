//
//  TemplateDiscovery+LLM.swift
//  BurinCore
//
//  LLM-assisted template discovery extracted from TemplateDiscovery.
//

import Foundation

// MARK: - LLM-assisted discovery

extension TemplateDiscovery {

    func discoverWithLLM(
        testDirs: [(String, [String])],
        sourceDirs: [(String, [String])],
        scanResult: ScanResult,
        library: TemplateLibrary,
        provider: LLMProviderInfo
    ) async {
        var samplesByLanguage: [String: [(dir: String, content: String)]] = [:]

        for (dir, files) in testDirs + sourceDirs {
            guard let path = files.first else { continue }
            let ext = URL(fileURLWithPath: path).pathExtension
            let lang = LanguageConfigRegistry.shared.config(forExtension: ext)?.id ?? ext
            let fullPath = (projectRoot as NSString).appendingPathComponent(path)
            guard let content = try? String(contentsOfFile: fullPath, encoding: .utf8) else { continue }
            let truncated = content.components(separatedBy: "\n").prefix(60).joined(separator: "\n")
            samplesByLanguage[lang, default: []].append((dir, truncated))
        }

        for (language, samples) in samplesByLanguage {
            let templates = await extractTemplatesViaLLM(
                language: language, samples: samples, provider: provider
            )
            for (tmpl, content) in templates where library.get(id: tmpl.id) == nil {
                // Dedup by (language, category, directory) — skip if equivalent already exists
                let isDup = library.manifest.templates.contains {
                    $0.language == tmpl.language
                        && $0.category == tmpl.category
                        && $0.directory == tmpl.directory
                }
                guard !isDup else { continue }
                try? library.add(template: tmpl, content: content)
            }
        }
    }

    private func extractTemplatesViaLLM(
        language: String,
        samples: [(dir: String, content: String)],
        provider: LLMProviderInfo
    ) async -> [(Template, String)] {
        var renderedSamples = ""
        for (dir, content) in samples.prefix(5) {
            renderedSamples += "### \(dir)\n```\n\(content)\n```\n\n"
        }
        let samplesText = renderedSamples

        let runner = LightweightPipelineRunner(
            projectRoot: projectRoot,
            extraEnvironment: [
                "HARN_LLM_PROVIDER": provider.harnProviderName,
                "HARN_LLM_MODEL": provider.modelId
            ]
        )
        let text = (try? await runner.run(
            pipeline: "oneshot/template-discovery",
            input: .dict([
                "language": .string(language),
                "samples": .string(samplesText)
            ])
        )) ?? ""

        return parseTemplatesFromLLMOutput(text, language: language)
    }

    func parseTemplatesFromLLMOutput(
        _ text: String, language: String
    ) -> [(Template, String)] {
        var results: [(Template, String)] = []

        var cleaned = text
        if cleaned.contains("```") {
            cleaned = cleaned.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
                .joined(separator: "\n")
        }

        struct LLMTemplate: Decodable {
            let id: String
            let label: String
            let description: String
            let category: String
            let scope: String
            let content: String
        }

        for line in cleaned.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("{") && trimmed.hasSuffix("}") else { continue }
            guard let data = trimmed.data(using: .utf8) else { continue }
            guard let parsed = try? JSONDecoder().decode(LLMTemplate.self, from: data) else { continue }
            guard !parsed.content.isEmpty else { continue }

            let scope: TemplateScope = parsed.scope == "snippet" ? .snippet : .file
            let fullId = "\(language)-\(parsed.id)"

            let tmpl = Template(
                id: fullId,
                label: parsed.label,
                description: parsed.description,
                category: parsed.category,
                language: language,
                scope: scope,
                fileName: "\(fullId).tmpl",
                placeholders: extractPlaceholders(from: parsed.content),
                compilable: false
            )
            results.append((tmpl, parsed.content))
        }

        return results
    }

    func extractPlaceholders(from content: String) -> [String] {
        var placeholders: Set<String> = []
        guard let regex = try? NSRegularExpression(pattern: #"\{(\w+)\}"#) else { return [] }
        let nsContent = content as NSString
        for match in regex.matches(in: content, range: NSRange(location: 0, length: nsContent.length)) {
            guard match.numberOfRanges >= 2 else { continue }
            placeholders.insert(nsContent.substring(with: match.range(at: 1)))
        }
        return Array(placeholders).sorted()
    }
}
