import StickerKit
import SwiftUI

@main
struct StickerclipApp: App {
    @State private var library = LibraryModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(library)
        }
        .onChange(of: scenePhase) { _, phase in
            // Save the open draft before the app can be suspended.
            if phase != .active { library.finalizeDraftNow() }
        }
    }
}

/// The app's one screen: the library as a grid, with paste, Photos and Files
/// to add, Select to delete, and where the library is stored.
struct LibraryView: View {
    @Environment(LibraryModel.self) private var library
    @State private var selecting = false
    @State private var selection: Set<Sticker.ID> = []
    @State private var confirmingDelete = false

    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 12)]

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Stickers")
                .toolbar { toolbar }
                .safeAreaInset(edge: .bottom) { bottomBar }
        }
        .tint(.primary)
        .libraryNotices()
        .task { await library.load() }
        .confirmationDialog(
            "Delete \(selection.count) sticker\(selection.count == 1 ? "" : "s")?",
            isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                let doomed = library.stickers.filter { selection.contains($0.id) }
                selection = []
                selecting = false
                Task { await library.remove(doomed) }
            }
        } message: {
            Text(library.location?.isSynced == true
                ? "They will be removed from iCloud Drive on all your devices."
                : "They will be removed from this device.")
        }
    }

    @ViewBuilder
    private var content: some View {
        if library.stickers.isEmpty, library.draft == nil, library.isReady, !library.isLoading {
            ContentUnavailableView {
                Label("No stickers yet", systemImage: "square.on.square.dashed")
            } description: {
                Text("Paste an image, a link or some text, or add one from Photos or Files. Your stickers show up in Messages.")
            }
        } else {
            ScrollView {
                StorageStatusView()
                    .padding(.top, 8)
                if let draft = library.draft, !selecting {
                    StickerEditorView(draft: draft, hint: "Added. Adjust it, or keep going") { draft in
                        DraftPreview(draft: draft)
                    }
                    .padding(.top, 8)
                }
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(library.stickers) { sticker in
                        cell(sticker)
                    }
                }
                .padding(GlassMetrics.gridPadding)
            }
            // The controls float over the grid; leave room to scroll the
            // last row clear of them.
            .contentMargins(.bottom, GlassMetrics.gridPadding, for: .scrollContent)
            .refreshable { await library.refresh() }
            .onDrop(of: [.image, .url, .plainText], isTargeted: nil) { providers in
                Task { await library.add(providers) }
                return true
            }
            .overlay { if library.isImporting { ProgressView().controlSize(.large) } }
        }
    }

    private func cell(_ sticker: Sticker) -> some View {
        StickerThumbnail(sticker: sticker, edge: 96)
            .overlay(alignment: .bottomTrailing) {
                if selecting {
                    Image(systemName: selection.contains(sticker.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selection.contains(sticker.id) ? Color.accentColor : .secondary)
                        .background(Circle().fill(.background))
                }
            }
            .contentShape(.rect)
            .onTapGesture {
                guard selecting else { return }
                if selection.contains(sticker.id) { selection.remove(sticker.id) } else { selection.insert(sticker.id) }
            }
            .contextMenu {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    selection = [sticker.id]
                    confirmingDelete = true
                }
            }
            .accessibilityAddTraits(selection.contains(sticker.id) ? .isSelected : [])
            .accessibilityLabel("Sticker")
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if selecting {
                Button("Done") {
                    selecting = false
                    selection = []
                }
            } else {
                Button("Select") {
                    Task { await library.commitDraft() }
                    selecting = true
                }
                .disabled(library.stickers.isEmpty)
            }
        }
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(selection.isEmpty)
            }
        }
    }

    /// Paste and the add menu, floating in the bottom-right corner. The
    /// inset has no background, so the grid scrolls under the controls.
    @ViewBuilder
    private var bottomBar: some View {
        if !selecting {
            HStack(spacing: 10) {
                Spacer()
                PasteStickerButton()
                AddStickerMenu()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
        }
    }
}

/// The draft as an image, for the app's editor.
private struct DraftPreview: View {
    let draft: DraftSticker
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .task(id: draft.url) { image = UIImage(contentsOfFile: draft.url.path) }
    }
}
