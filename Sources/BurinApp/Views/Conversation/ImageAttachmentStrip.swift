//
//  ImageAttachmentStrip.swift
//  burin
//
//  Shared preview strip for image attachments in chat input surfaces.
//

import SwiftUI
import AppKit

struct ImageAttachmentStrip: View {
    @Binding var images: [Data]
    let horizontalPadding: CGFloat

    init(images: Binding<[Data]>, horizontalPadding: CGFloat = 10) {
        self._images = images
        self.horizontalPadding = horizontalPadding
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(images.indices, id: \.self) { idx in
                    ZStack(alignment: .topTrailing) {
                        if let nsImage = NSImage(data: images[idx]) {
                            Image(nsImage: nsImage)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 48, height: 48)
                                .continuousCornerRadius(BurinCornerRadius.sm)
                                .clipped()
                        }
                        Button(action: { images.remove(at: idx) }, label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.burin(BurinFontSize.headline))
                                .foregroundColor(.white)
                                .background(Circle().fill(Color.black.opacity(0.5)))
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .help(L10n.LLMPanelExt.removeImage)
                        .accessibilityLabel(L10n.LLMPanelExt.removeImage)
                        .offset(x: -2, y: 2)
                    }
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 4)
        }
    }
}
