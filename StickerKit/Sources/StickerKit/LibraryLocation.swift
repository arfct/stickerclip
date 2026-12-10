import Foundation

/// Where the sticker library lives for this process.
///
/// Resolution order: the iCloud ubiquity container when an iCloud account is
/// signed in and the container can be reached, else the App Group container
/// shared by the app and its extensions, else the process's own Application
/// Support. The last case only happens without entitlements (unit tests) and
/// keeps the store usable there.
public enum LibraryLocation: Sendable, Equatable {
    /// The ubiquity container's root (the folder holding `Documents`).
    case iCloud(URL)
    /// `<App Group>/Library/Application Support`.
    case appGroup(URL)
    case processLocal(URL)

    /// The folder holding the sticker files.
    ///
    /// In iCloud that is `Documents/Stickers`: `Documents` is what the Files
    /// app shows as the Stickerclip folder in iCloud Drive, and the subfolder
    /// keeps the library apart from the loose files 1.x builds left directly
    /// in `Documents` (which `LegacyMigrator` imports). The container declares
    /// `NSUbiquitousContainerSupportedFolderLevels: One` to allow it.
    public var stickersDirectory: URL {
        switch self {
        case .iCloud(let url):
            url.appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Stickers", isDirectory: true)
        case .appGroup(let url), .processLocal(let url):
            url.appendingPathComponent("Stickers", isDirectory: true)
        }
    }

    /// The top of the ubiquity container's document scope, where 1.x builds
    /// wrote stickers directly. Nil when the library is not in iCloud.
    public var legacyCloudDocuments: URL? {
        if case .iCloud(let url) = self { return url.appendingPathComponent("Documents", isDirectory: true) }
        return nil
    }

    public var isSynced: Bool {
        if case .iCloud = self { return true }
        return false
    }

    /// Words for the UI.
    public var displayName: String {
        switch self {
        case .iCloud: "iCloud Drive"
        case .appGroup: "On this device"
        case .processLocal: "This process only"
        }
    }

    /// Resolves off the main actor: `url(forUbiquityContainerIdentifier:)` can
    /// block while iCloud sets the container up on first use.
    public static func resolve(in environment: LibraryEnvironment = .live) async -> LibraryLocation {
        await Task.detached(priority: .userInitiated) {
            if environment.hasICloudAccount(), let cloud = environment.ubiquityContainer() {
                let location = LibraryLocation.iCloud(cloud)
                if location.prepare() {
                    Diagnostics.log("location=iCloud \(location.stickersDirectory.path)")
                    return location
                }
                Diagnostics.log("iCloud container unusable at \(location.stickersDirectory.path)")
            }
            return local(in: environment)
        }.value
    }

    /// The location used when signed out, and the one whose files move into
    /// iCloud when an account appears.
    public static func local(in environment: LibraryEnvironment) -> LibraryLocation {
        if let group = environment.appGroupContainer {
            let local = LibraryLocation.appGroup(group.appendingPathComponent("Library/Application Support", isDirectory: true))
            if local.prepare() { return local }
            Diagnostics.log("app group unusable at \(local.stickersDirectory.path)")
        }
        return .processLocal(environment.processSupport)
    }

    /// Creates the folder, reporting whether this location can actually hold
    /// the library, so a container that will not have us falls back instead of
    /// putting an error in the user's face.
    @discardableResult
    public func prepare() -> Bool {
        do {
            if case .iCloud = self {
                try Coordinated.createDirectory(stickersDirectory)
            } else {
                try FileManager.default.createDirectory(at: stickersDirectory, withIntermediateDirectories: true)
            }
            return true
        } catch {
            Diagnostics.log("prepare failed: \(Diagnostics.describe(error))")
            return false
        }
    }
}

/// What `LibraryLocation` needs from the system, injectable so the iCloud
/// path is testable on a simulator with no account: a test passes a temp
/// directory as the ubiquity container.
public struct LibraryEnvironment: Sendable {
    public var hasICloudAccount: @Sendable () -> Bool
    public var ubiquityContainer: @Sendable () -> URL?
    public var appGroupContainer: URL?
    public var processSupport: URL
    /// Where this process keeps its drafts. Local and never synced: a draft
    /// is per-process scratch until committed.
    public var draftsDirectory: URL
    /// The process's own `Documents`: where 1.1.1 kept stickers when no
    /// iCloud account was signed in. Only the Messages extension's matters.
    public var legacyLocalDocuments: URL?

    public init(
        hasICloudAccount: @escaping @Sendable () -> Bool,
        ubiquityContainer: @escaping @Sendable () -> URL?,
        appGroupContainer: URL?,
        processSupport: URL,
        draftsDirectory: URL,
        legacyLocalDocuments: URL?
    ) {
        self.hasICloudAccount = hasICloudAccount
        self.ubiquityContainer = ubiquityContainer
        self.appGroupContainer = appGroupContainer
        self.processSupport = processSupport
        self.draftsDirectory = draftsDirectory
        self.legacyLocalDocuments = legacyLocalDocuments
    }

    public static var live: LibraryEnvironment {
        let fileManager = FileManager.default
        let group = fileManager.containerURL(forSecurityApplicationGroupIdentifier: Identifiers.appGroup)
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Per process, so the app never adopts a draft the extension is still
        // editing. In the App Group when there is one so it survives the
        // extension being killed; never in the ubiquity container.
        let process = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let drafts = (group?.appendingPathComponent("Library/Application Support", isDirectory: true) ?? support)
            .appendingPathComponent("Drafts", isDirectory: true)
            .appendingPathComponent(process, isDirectory: true)
        return LibraryEnvironment(
            hasICloudAccount: { FileManager.default.ubiquityIdentityToken != nil },
            ubiquityContainer: { FileManager.default.url(forUbiquityContainerIdentifier: Identifiers.iCloudContainer) },
            appGroupContainer: group,
            processSupport: support,
            draftsDirectory: drafts,
            legacyLocalDocuments: fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
        )
    }

    /// Where builds before this one put drafts: the process's `tmp/Drafts`,
    /// which nothing ever cleared.
    public static var legacyTemporaryDrafts: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Drafts", isDirectory: true)
    }
}
