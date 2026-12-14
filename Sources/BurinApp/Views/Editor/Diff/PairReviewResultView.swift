//
//  PairReviewResultView.swift
//  burin
//
//  Displays the pair-programming review feedback as rendered markdown.
//

import SwiftUI

struct PairReviewResultView: View {
    let result: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L10n.LLMPanelExt.pairProgram, systemImage: "person.2.circle")
                    .font(.headline)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding()

            Divider()

            ScrollView {
                Text(result)
                    .textSelection(.enabled)
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 500, idealWidth: 600, minHeight: 300, idealHeight: 400)
    }
}
