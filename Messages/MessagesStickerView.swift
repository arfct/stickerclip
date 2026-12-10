import Messages
import StickerKit
import SwiftUI

/// `MSStickerView` in SwiftUI. The system view gives tap-to-insert and
/// peel-to-drag for free. A sticker iCloud has not downloaded yet shows the
/// thumbnail placeholder instead, since `MSSticker` needs the file.
struct MessagesStickerView: View {
    let url: URL
    let sticker: Sticker?

    init(sticker: Sticker) {
        url = sticker.url
        self.sticker = sticker
    }

    init(draft: DraftSticker) {
        url = draft.url
        sticker = nil
    }

    var body: some View {
        if let sticker, !sticker.isDownloaded {
            StickerThumbnail(sticker: sticker, edge: 80)
        } else {
            SystemStickerView(url: url)
        }
    }
}

private struct SystemStickerView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> MSStickerView {
        let view = MSStickerView()
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ view: MSStickerView, context: Context) {
        guard view.sticker?.imageFileURL != url else { return }
        // The store lists only files that decode, so a failure here is rare;
        // the cell stays empty rather than failing.
        view.sticker = try? MSSticker(contentsOfFileURL: url, localizedDescription: "Sticker")
        view.startAnimating()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: MSStickerView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 100, height: proposal.height ?? 100)
    }
}
