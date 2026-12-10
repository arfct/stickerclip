import StickerKit
import SwiftUI

/// The sticker you just added, before it joins the library: a real sticker
/// with the controls that shape it.
///
/// The clip outline with the sticker inside it, a hint above, and a column of
/// controls down the right (160pt outline, 136pt sticker, 44pt controls, from
/// the original storyboard). The preview is supplied by the surface: Messages
/// passes an `MSStickerView` so the sticker can be peeled straight into the
/// conversation.
///
/// No Save button: the draft is committed when the next sticker is added or
/// the surface goes away. Discard is the deliberate act.
struct StickerEditorView<Preview: View>: View {
    @Environment(LibraryModel.self) private var library
    let draft: DraftSticker
    var hint = "Drag sticker to attach it"
    @ViewBuilder let preview: (DraftSticker) -> Preview

    private let outline: CGFloat = 160
    private let sticker: CGFloat = 136
    private let control: CGFloat = 44

    var body: some View {
        VStack(spacing: 4) {
            Label(hint, systemImage: "arrow.up")
                .labelStyle(.titleAndTrailingIcon)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .frame(height: 34)

            HStack(spacing: 0) {
                control("Discard", symbol: "xmark.circle") {
                    Task { await library.discardDraft() }
                }
                .frame(width: control)

                ZStack {
                    Image("Clip")
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.primary)
                        .opacity(0.55)
                        .frame(width: outline, height: outline)
                    preview(draft)
                        .frame(width: sticker, height: sticker)
                }
                .frame(maxWidth: .infinity)

                controls
                    .frame(width: control)
            }
        }
        .padding(.bottom, 8)
    }

    /// Outline, bigger, smaller. They follow the size actually rendered, not
    /// the one asked for: a bordered photo that steps down to fit the byte
    /// limit cannot get bigger, so Bigger is off. An animation is kept whole,
    /// so there is nothing for them to act on.
    @ViewBuilder
    private var controls: some View {
        if draft.isPassthrough {
            Image(systemName: "play.circle")
                .imageScale(.large)
                .foregroundStyle(.tertiary)
                .frame(width: control, height: control)
                .accessibilityLabel("Animated, kept as is")
        } else {
            VStack(spacing: 0) {
                control("Outline", symbol: draft.hasBorder ? "circle.circle.fill" : "circle.circle") {
                    var options = draft.options
                    options.hasBorder = !draft.hasBorder
                    options.size = draft.size
                    update(options)
                }
                control("Bigger", symbol: "plus.circle") { resize(to: draft.biggerSize) }
                    .disabled(draft.biggerSize == nil)
                control("Smaller", symbol: "minus.circle") { resize(to: draft.smallerSize) }
                    .disabled(draft.smallerSize == nil)
            }
        }
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .imageScale(.large)
                .frame(width: control, height: control)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(title)
    }

    private func resize(to size: Int?) {
        guard let size else { return }
        var options = draft.options
        options.size = size
        options.hasBorder = draft.hasBorder
        update(options)
    }

    private func update(_ options: StickerRenderer.Options) {
        Task { await library.updateDraft(options) }
    }
}

/// The original's hint put its arrow after the text.
struct TitleAndTrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon.imageScale(.small)
        }
    }
}

extension LabelStyle where Self == TitleAndTrailingIconLabelStyle {
    static var titleAndTrailingIcon: TitleAndTrailingIconLabelStyle { .init() }
}
