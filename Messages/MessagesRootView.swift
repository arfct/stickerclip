import StickerKit
import SwiftUI

/// Root of the Messages extension, as the plan lays it out: compact is the
/// stickers with Paste and the add menu; expanded adds Select, for deleting,
/// and the storage status.
///
/// The controls float in the bottom-right corner and the grid scrolls under
/// them. The scroll content has a bottom margin taller than the controls, so
/// the last row can always be scrolled clear of them.
///
/// No `NavigationStack` and no `.toolbar(placement: .bottomBar)`, which does
/// not render in the compact presentation.
struct MessagesRootView: View {
    @Environment(LibraryModel.self) private var library
    @Environment(MessagesHost.self) private var host
    @State private var selecting = false
    @State private var selection: Set<Sticker.ID> = []
    @State private var confirmingDelete = false

    var body: some View {
        ZStack(alignment: .bottom) {
            grid
                .frame(maxHeight: .infinity)
            bar
        }
        .tint(.primary)
        .libraryNotices()
        .task { await library.load() }
        .onChange(of: host.isExpanded) { _, expanded in
            if !expanded {
                selecting = false
                selection = []
            }
        }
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
        }
    }

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 10) {
            if selecting {
                Button("Done") {
                    selecting = false
                    selection = []
                }
                .capsuleGlass()
                Spacer()
                Text(selection.isEmpty ? "Select stickers" : "\(selection.count) selected")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .frame(height: GlassMetrics.button)
                    .individualGlassEffect()
                Spacer()
                Button("Delete", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .labelStyle(.iconOnly)
                    .disabled(selection.isEmpty)
                    .frame(width: GlassMetrics.button, height: GlassMetrics.button)
                    .individualGlassEffect(in: .circle)
            } else {
                Spacer()
                if host.isExpanded {
                    Button("Select") {
                        Task { await library.commitDraft() }
                        selecting = true
                    }
                    .capsuleGlass()
                    .disabled(library.stickers.isEmpty)
                }
                PasteStickerButton()
                AddStickerMenu()
            }
        }
        .padding(.horizontal, GlassMetrics.barInset)
        .padding(.vertical, GlassMetrics.barVerticalInset)
        .accessibilityIdentifier("add-bar")
    }

    // MARK: Grid

    @ViewBuilder
    private var grid: some View {
        if library.stickers.isEmpty, library.draft == nil, library.isReady, !library.isLoading {
            ContentUnavailableView {
                Label("No stickers yet", systemImage: "square.on.square.dashed")
            } description: {
                Text("Paste an image, a link or some text, or add one from Files or Photos.")
            }
        } else {
            ScrollView {
                if host.isExpanded {
                    StorageStatusView()
                        .padding(.top, 12)
                }
                if let draft = library.draft, !selecting {
                    StickerEditorView(draft: draft) { draft in
                        MessagesStickerView(draft: draft)
                    }
                    .padding(.top, 8)
                    .transition(.opacity)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10) {
                    ForEach(library.stickers) { sticker in
                        cell(sticker)
                    }
                }
                .padding(GlassMetrics.gridPadding)
            }
            // Room to scroll the last row clear of the floating controls.
            .contentMargins(.bottom, GlassMetrics.button + GlassMetrics.barVerticalInset * 2 + GlassMetrics.gridPadding, for: .scrollContent)
            .overlay {
                if library.isImporting { ProgressView().controlSize(.large) }
            }
            .animation(.default, value: library.draft?.url)
        }
    }

    @ViewBuilder
    private func cell(_ sticker: Sticker) -> some View {
        if selecting {
            let selected = selection.contains(sticker.id)
            StickerThumbnail(sticker: sticker, edge: 80)
                .frame(height: 92)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                        .background(Circle().fill(.background))
                }
                .contentShape(.rect)
                .onTapGesture {
                    if selected { selection.remove(sticker.id) } else { selection.insert(sticker.id) }
                }
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityLabel("Sticker")
        } else {
            // The system view, so peel-to-drag and tap-to-insert are
            // Messages' own.
            MessagesStickerView(sticker: sticker)
                .frame(height: 92)
                .contextMenu {
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        selection = [sticker.id]
                        confirmingDelete = true
                    }
                }
        }
    }
}
