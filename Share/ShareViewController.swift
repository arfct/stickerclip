import StickerKit
import SwiftUI
import UIKit

/// "Save to Stickerclip": saves every shared image, link or piece of text
/// straight into the library through `StickerImporter`, reports what
/// happened, and closes. No editor: the share sheet is a quick in and out,
/// and the sticker can be adjusted by re-adding it.
final class ShareViewController: UIViewController {
    private let library = LibraryModel()

    override func loadView() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? [])
            .flatMap { $0.attachments ?? [] }
        let root = ShareRootView(providers: providers) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }
        .environment(library)
        let host = UIHostingController(rootView: root)
        addChild(host)
        view = host.view
        host.didMove(toParent: self)
    }
}

struct ShareRootView: View {
    @Environment(LibraryModel.self) private var library
    let providers: [NSItemProvider]
    let done: () -> Void

    @State private var outcome: LibraryModel.SaveOutcome?

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let outcome {
                    Image(systemName: outcome.saved > 0 ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .font(.system(size: 44))
                        .foregroundStyle(outcome.saved > 0 ? .green : .orange)
                    Text(outcome.summary)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                    if let detail = outcome.detail {
                        Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                } else {
                    ProgressView("Saving…")
                }
                StorageStatusView()
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Save to Stickerclip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done", action: done).disabled(outcome == nil)
            }
        }
        .task {
            await library.load()
            outcome = await library.save(providers)
            if outcome?.failed == 0 {
                try? await Task.sleep(for: .seconds(1.2))
                done()
            }
        }
    }
}
