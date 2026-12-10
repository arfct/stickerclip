import Messages
import SwiftUI
import UIKit

/// Messages requires an `MSMessagesAppViewController`, so this one hosts the
/// SwiftUI root and relays presentation changes and lifecycle.
final class MessagesViewController: MSMessagesAppViewController {
    /// This process is the only one that can read the 1.x extension's own
    /// `Documents`, so it is the one that migrates them.
    private let library = LibraryModel(migratesLocalDocuments: true)
    private let host = MessagesHost()

    override func loadView() {
        host.requestPresentation = { [weak self] style in self?.requestPresentationStyle(style) }

        let root = MessagesRootView()
            .environment(library)
            .environment(host)
        let hosting = UIHostingController(rootView: root)
        hosting.view.backgroundColor = .clear

        view = UIView()
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)

        // The system filters a paste by the types its target declares.
        let accepting = UIPasteConfiguration(forAccepting: UIImage.self)
        accepting.addTypeIdentifiers(forAccepting: NSURL.self)
        accepting.addTypeIdentifiers(forAccepting: NSString.self)
        pasteConfiguration = accepting
    }

    override func willBecomeActive(with conversation: MSConversation) {
        host.didTransition(to: presentationStyle)
        Task { await library.load() }
    }

    /// Leaving is what saves the draft (there is no Save button), and the
    /// extension can be suspended or killed right after Home, so the save
    /// happens here, synchronously, before returning. An awaited commit in a
    /// Task could never get to run.
    override func willResignActive(with conversation: MSConversation) {
        library.finalizeDraftNow()
    }

    override func didResignActive(with conversation: MSConversation) {
        library.finalizeDraftNow()
    }

    override func willTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        host.didTransition(to: presentationStyle)
    }

    override func didTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        host.didTransition(to: presentationStyle)
    }

    // Polled by the system every couple of seconds while a paste control is
    // on screen, often with an empty array. Answer and do nothing else.
    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        true
    }

    /// A system paste aimed at the controller itself (a hardware keyboard's
    /// Command-V, for instance); the on-screen control has its own path.
    override func paste(itemProviders: [NSItemProvider]) {
        Task { await library.add(itemProviders) }
    }
}
