//
//  SymbolSearchView.swift
//  burin
//
//  Cross-file symbol search (Cmd+T). Queries workspace symbols from all active
//  language servers and shows results in a floating overlay, similar to VS Code's
//  "Go to Symbol in Workspace" (Cmd+T).
//

import SwiftUI

struct SymbolSearchView: View {
    @Binding var isPresented: Bool
    @Binding var selectedFilePath: String?

    @State private var query = ""
    @State private var results: [SymbolResult] = []
    @State private var selectedIndex = 0
    @State private var isSearching = false
    @StateObject private var lspManager = LSPManager.shared

    struct SymbolResult: Identifiable {
        let id = UUID()
        let name: String
        let kind: SymbolKind
        let filePath: String
        let fileName: String
        let line: Int
    }

    enum SymbolKind: Int {
        case file = 1, module, namespace, package
        case `class` = 5, method, property, field, constructor
        case `enum` = 10, interface, function, variable, constant
        case string = 15, number, boolean, array, object
        case key = 20, null, enumMember, `struct`, event
        case `operator` = 25, typeParameter
        // Pragma kinds (non-LSP, high values to avoid collisions)
        case mark = 100, todo, fixme

        var icon: String {
            switch self {
            case .class, .struct: return "c.square"
            case .method, .function, .constructor: return "f.cursive"
            case .property, .field, .variable: return "v.square"
            case .enum, .enumMember: return "e.square"
            case .interface: return "i.square"
            case .constant: return "k.square"
            case .module, .namespace, .package: return "m.square"
            case .mark: return "bookmark"
            case .todo: return "checklist"
            case .fixme: return "exclamationmark.triangle"
            default: return "s.square"
            }
        }

        var color: Color {
            switch self {
            case .class, .struct: return .orange
            case .method, .function, .constructor: return BurinColors.accent
            case .property, .field, .variable: return BurinColors.info
            case .enum, .enumMember: return .green
            case .interface: return .cyan
            case .constant: return .yellow
            case .mark: return .gray
            case .todo: return .orange
            case .fixme: return .red
            default: return .gray
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Search field
            HStack(spacing: 8) {
                Image(systemName: "number")
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(BurinColors.accent)

                TextField("Search symbols across workspace...", text: $query)
                    .textFieldStyle(.plain)
                    .font(.burin(BurinFontSize.headline))
                    .onSubmit { navigateToSelected() }

                if isSearching {
                    ProgressView()
                        .scaleEffect(0.5)
                        .frame(width: 16, height: 16)
                }

                Text("ESC")
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.gray)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(BurinColors.surfaceSubtle)
                    .continuousCornerRadius(BurinCornerRadius.xs)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider()

            // Results
            if results.isEmpty && !query.isEmpty && !isSearching {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 20))
                        .foregroundColor(.gray)
                    Text("No symbols found")
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.gray)
                }
                .fillFrame()
                .padding()
            } else if query.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "number")
                        .font(.system(size: 20))
                        .foregroundColor(.gray)
                    Text("Type to search symbols")
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.gray)
                    Text("Functions, classes, variables across all files")
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray.opacity(0.6))
                }
                .fillFrame()
                .padding()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                                symbolRow(result, isSelected: index == selectedIndex)
                                    .id(index)
                                    .onTapGesture {
                                        selectedIndex = index
                                        navigateToSelected()
                                    }
                            }
                        }
                    }
                    .onChange(of: selectedIndex) { _, idx in
                        withAnimation { proxy.scrollTo(idx) }
                    }
                }
            }
        }
        .frame(width: 550, height: 350)
        .background(.ultraThinMaterial)
        .continuousCornerRadius(BurinCornerRadius.xlg)
        .shadow(color: .black.opacity(0.3), radius: 15, x: 0, y: 5)
        .onChange(of: query) { _, newQuery in
            performSearch(newQuery)
        }
        .onAppear {
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard isPresented else { return event }
                switch event.keyCode {
                case 126: // Up arrow
                    selectedIndex = max(0, selectedIndex - 1)
                    return nil
                case 125: // Down arrow
                    selectedIndex = min(max(0, results.count - 1), selectedIndex + 1)
                    return nil
                case 53: // Escape
                    isPresented = false
                    return nil
                case 36: // Return
                    navigateToSelected()
                    return nil
                default:
                    return event
                }
            }
        }
    }

    private func symbolRow(_ result: SymbolResult, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: result.kind.icon)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(result.kind.color)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(result.name)
                    .font(.burin(BurinFontSize.bodyLarge, design: .monospaced))
                    .foregroundColor(isSelected ? .white : .primary)
                    .lineLimit(1)

                Text("\(result.fileName):\(result.line + 1)")
                    .font(.burin(BurinFontSize.caption, design: .monospaced))
                    .foregroundColor(isSelected ? .white.opacity(0.7) : .secondary)
                    .lineLimit(1)
            }

            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isSelected ? BurinColors.accent.opacity(0.8) : Color.clear)
        .contentShape(Rectangle())
    }

    private func performSearch(_ query: String) {
        guard !query.isEmpty else {
            results = []
            return
        }

        isSearching = true
        Task {
            let symbols = await lspManager.workspaceSymbols(query: query)
            let lspResults = symbols.map { sym in
                let path = sym.location.uri.replacingOccurrences(of: "file://", with: "")
                return SymbolResult(
                    name: sym.name,
                    kind: SymbolKind(rawValue: sym.kind) ?? .variable,
                    filePath: path,
                    fileName: URL(fileURLWithPath: path).lastPathComponent,
                    line: sym.location.range.start.line
                )
            }

            // Also search pragma symbols from repo scanner
            let pragmaResults: [SymbolResult]
            if let scanResult = RepoScanner.shared.scanResult {
                let lowerQuery = query.lowercased()
                pragmaResults = scanResult.symbols
                    .filter { [.mark, .todo, .fixme].contains($0.kind) }
                    .filter { $0.name.lowercased().contains(lowerQuery) }
                    .prefix(20)
                    .map { sym in
                        let pragmaKind: SymbolKind
                        switch sym.kind {
                        case .mark: pragmaKind = .mark
                        case .todo: pragmaKind = .todo
                        case .fixme: pragmaKind = .fixme
                        default: pragmaKind = .mark
                        }
                        return SymbolResult(
                            name: sym.name,
                            kind: pragmaKind,
                            filePath: sym.filePath,
                            fileName: URL(fileURLWithPath: sym.filePath).lastPathComponent,
                            line: sym.line - 1
                        )
                    }
            } else {
                pragmaResults = []
            }

            await MainActor.run {
                results = lspResults + pragmaResults
                selectedIndex = 0
                isSearching = false
            }
        }
    }

    private func navigateToSelected() {
        guard selectedIndex < results.count else { return }
        let result = results[selectedIndex]
        selectedFilePath = result.filePath
        isPresented = false

        // Scroll to line after a brief delay for the file to load
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(
                name: .editorScrollToLine,
                object: nil,
                userInfo: ["line": result.line + 1, "filePath": result.filePath]
            )
        }
    }
}
