import StickerKit
import SwiftUI

/// Where the library lives, in words, plus anything still downloading or
/// skipped. Every surface shows it, so it is always clear whether stickers
/// sync.
struct StorageStatusView: View {
    @Environment(LibraryModel.self) private var library

    var body: some View {
        if let location = library.location {
            VStack(spacing: 2) {
                Label(location.displayName, systemImage: location.isSynced ? "icloud" : "iphone")
                if library.downloadingCount > 0 {
                    Text("Downloading \(library.downloadingCount) from iCloud")
                }
                if !library.skipped.isEmpty {
                    Text("\(library.skipped.count) unreadable file\(library.skipped.count == 1 ? "" : "s") in the folder")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("storage-status")
        }
    }
}
