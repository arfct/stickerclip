import PhotosUI
import StickerKit
import SwiftUI
import UIKit

/// The ways into the library (paste, Photos, Files) shared by the app and
/// the Messages extension so the surfaces cannot drift apart.

/// UIKit's paste control, wrapped.
///
/// SwiftUI's `PasteButton` exposes only `tint`, which colours the whole
/// capsule; `UIPasteControl.Configuration` separates background from
/// foreground. Still the system control rather than a `Button` reading
/// `UIPasteboard`: that is what reads the clipboard without an "Allow
/// Paste?" prompt on every tap.
struct PasteStickerButton: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        PasteControl { providers in
            Task { await library.add(providers) }
        }
        .individualGlassEffect(in: .capsule)
        .disabled(!library.isReady)
    }
}

struct PasteControl: UIViewRepresentable {
    let onPaste: @MainActor ([NSItemProvider]) -> Void

    func makeUIView(context: Context) -> PasteControlHost {
        let host = PasteControlHost()
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconAndLabel
        configuration.baseBackgroundColor = .systemBackground
        configuration.baseForegroundColor = .label
        configuration.cornerStyle = .capsule
        let control = UIPasteControl(configuration: configuration)
        // A view is a responder in the chain, so a target the control will
        // actually deliver to.
        control.target = host
        control.translatesAutoresizingMaskIntoConstraints = false
        host.control = control
        host.addSubview(control)
        NSLayoutConstraint.activate([
            control.heightAnchor.constraint(equalToConstant: GlassMetrics.button),
            control.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            control.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        return host
    }

    func updateUIView(_ host: PasteControlHost, context: Context) {
        host.onPaste = onPaste
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PasteControlHost, context: Context) -> CGSize? {
        uiView.intrinsicContentSize
    }
}

final class PasteControlHost: UIView {
    var onPaste: @MainActor ([NSItemProvider]) -> Void = { _ in }
    var control: UIPasteControl?

    override var intrinsicContentSize: CGSize {
        // Never zero: a zero here is a control SwiftUI lays out as nothing.
        let fitted = control?.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width ?? 0
        let width = max(fitted, control?.intrinsicContentSize.width ?? 0)
        return CGSize(width: max(width, GlassMetrics.button), height: GlassMetrics.button)
    }

    // Answer and do nothing else: the system polls this constantly while the
    // control is on screen, often with an empty array.
    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool { true }

    override func paste(itemProviders: [NSItemProvider]) { onPaste(itemProviders) }
}

/// Photos and Files behind one ellipsis menu.
struct AddStickerMenu: View {
    @Environment(LibraryModel.self) private var library
    @State private var photos: [PhotosPickerItem] = []
    @State private var choosingPhotos = false
    @State private var choosingFiles = false

    var body: some View {
        Menu {
            Button("Photos", systemImage: "photo.on.rectangle") { choosingPhotos = true }
            Button("Files", systemImage: "folder") { choosingFiles = true }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: GlassMetrics.button, height: GlassMetrics.button)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .individualGlassEffect(in: .circle)
        .accessibilityLabel("Add a sticker")
        .disabled(!library.isReady)
        .photosPicker(isPresented: $choosingPhotos, selection: $photos, matching: .images)
        .fileImporter(isPresented: $choosingFiles, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty:
                Task { await library.add(urls.map { .file($0) }) }
            case .failure(let error):
                library.notice = .init(title: "Couldn't open that file", message: LibraryModel.describe(error))
            default:
                break
            }
        }
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            Task {
                var sources: [StickerSource] = []
                var failed = 0
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        sources.append(.image(data))
                    } else {
                        failed += 1
                    }
                }
                await library.add(sources)
                if failed > 0 {
                    library.notice = .init(
                        title: failed == items.count ? "Couldn't load from Photos" : "Some photos couldn't be loaded",
                        message: "\(failed) of \(items.count) couldn't be read from your photo library."
                    )
                }
            }
        }
    }
}

/// Shows whatever `LibraryModel.notice` holds, on whichever surface is up.
struct NoticeAlert: ViewModifier {
    @Environment(LibraryModel.self) private var library

    func body(content: Content) -> some View {
        content.alert(
            library.notice?.title ?? "",
            isPresented: Binding(get: { library.notice != nil }, set: { if !$0 { library.notice = nil } }),
            presenting: library.notice
        ) { _ in
            Button("OK") { library.notice = nil }
        } message: { notice in
            Text(notice.message)
        }
    }
}

extension View {
    func libraryNotices() -> some View { modifier(NoticeAlert()) }
}
