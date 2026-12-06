import Combine
import Foundation

/// One edit made in this app whose previous version may go to Google Photos'
/// Trash once the edited version is backed up.
struct PendingEditReplacement: Codable, Equatable, Sendable {
    let assetIdentifier: String
    /// SHA-1 of the version the edit replaced, exactly as a backup uploads it.
    let previousHash: Data
    let editedAt: Date
}

/// What to do with a pending replacement, decided from facts gathered first.
/// Kept free of PhotoKit and the network so every rule is testable.
enum EditReplacementStep: Equatable {
    /// The edit has not landed, or the edited version is not in Google yet.
    case wait
    /// Every check passed: the edited version is in Google Photos and the
    /// previous version is still there under a different item.
    case trashPrevious
    /// Nothing will ever be done; the reason goes to the activity log.
    case drop(String)
}

enum EditReplacementPolicy {
    /// A replacement still waiting after this long is given up: the photo was
    /// most likely never going to be backed up again.
    static let expiry: TimeInterval = 30 * 24 * 60 * 60

    /// - Parameters:
    ///   - currentHash: the photo's bytes now, as a backup would upload them;
    ///     nil when they cannot be read (deleted, or only in iCloud).
    ///   - editedVersionOnGoogle: whether Google holds `currentHash`.
    ///   - previousOnGoogle: whether Google holds `previousHash`.
    static func step(for pending: PendingEditReplacement, currentHash: Data?,
                     editedVersionOnGoogle: Bool, previousOnGoogle: Bool,
                     now: Date = Date()) -> EditReplacementStep {
        let expired = now.timeIntervalSince(pending.editedAt) > expiry
        guard let currentHash else {
            return expired ? .drop("the photo could not be read for 30 days") : .wait
        }
        // Same bytes as before the edit: the save has not reached the library
        // yet, or the edit was reverted. Trashing now would remove the only copy.
        guard currentHash != pending.previousHash else {
            return expired ? .drop("the photo still matched its earlier version after 30 days") : .wait
        }
        guard editedVersionOnGoogle else {
            return expired ? .drop("the edited version was not backed up within 30 days") : .wait
        }
        guard previousOnGoogle else {
            return .drop("the earlier version is no longer in Google Photos")
        }
        return .trashPrevious
    }
}

/// Keeps the pending replacements on disk and works through them whenever the
/// upload queue changes, so the earlier version goes to Trash soon after the
/// edited one is confirmed in Google Photos.
@MainActor
final class EditReplacementCoordinator: ObservableObject {
    @Published private(set) var pending: [PendingEditReplacement] = []

    private let exporter: MediaExporter
    private let client: @MainActor () -> GPMCClient?
    private let fileURL: URL
    private var isProcessing = false
    private var processAgain = false
    private var subscription: AnyCancellable?

    nonisolated static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("pending-edit-replacements.json")
    }

    init(exporter: MediaExporter, client: @escaping @MainActor () -> GPMCClient?,
         fileURL: URL = EditReplacementCoordinator.defaultURL) {
        self.exporter = exporter
        self.client = client
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([PendingEditReplacement].self, from: data) {
            pending = saved
        }
    }

    /// Re-check after queue activity settles: an upload finishing is what lets
    /// a waiting replacement go ahead.
    func observe(_ queue: UploadQueue) {
        subscription = queue.$items
            .debounce(for: .seconds(3), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.pending.isEmpty else { return }
                Task { await self.process() }
            }
    }

    func record(_ replacement: PendingEditReplacement) {
        // A newer edit of the same photo keeps the oldest version it replaces
        // queued too: each earlier version is its own item in Google Photos.
        guard !pending.contains(where: { $0.assetIdentifier == replacement.assetIdentifier
                                         && $0.previousHash == replacement.previousHash }) else { return }
        pending.append(replacement)
        save()
        DiagnosticEventLog.shared.record(
            "edit",
            "Will move the earlier version of an edited photo to Google Photos' Trash once the edited version is backed up"
        )
    }

    func process() async {
        guard !pending.isEmpty else { return }
        guard !isProcessing else { processAgain = true; return }
        guard let client = client() else { return }
        isProcessing = true
        defer { isProcessing = false }

        var finished: [PendingEditReplacement] = []
        for item in pending {
            if Task.isCancelled { break }
            let current = try? await exporter.contentHash(of: .asset(localIdentifier: item.assetIdentifier),
                                                          allowsNetworkAccess: false)
            do {
                var editedOnGoogle = false
                var previousOnGoogle = false
                if let current, current != item.previousHash {
                    editedOnGoogle = try await client.remoteMediaKey(forSHA1: current) != nil
                    if editedOnGoogle {
                        previousOnGoogle = try await client.remoteMediaKey(forSHA1: item.previousHash) != nil
                    }
                }
                switch EditReplacementPolicy.step(for: item, currentHash: current,
                                                  editedVersionOnGoogle: editedOnGoogle,
                                                  previousOnGoogle: previousOnGoogle) {
                case .wait:
                    continue
                case .drop(let reason):
                    finished.append(item)
                    DiagnosticEventLog.shared.record("edit", "Kept an edited photo's earlier version in Google Photos: \(reason)")
                case .trashPrevious:
                    try await client.moveToTrash(sha1Hashes: [item.previousHash])
                    finished.append(item)
                    DiagnosticEventLog.shared.record(
                        "edit",
                        "Moved the earlier version of an edited photo to Google Photos' Trash; the edited version is backed up"
                    )
                }
            } catch {
                DiagnosticEventLog.shared.record(
                    "edit",
                    "Could not finish replacing an edited photo's earlier version yet (\(error.localizedDescription)); will try again",
                    level: .warning
                )
            }
        }
        if !finished.isEmpty {
            pending.removeAll { item in finished.contains(item) }
            save()
        }
        if processAgain {
            processAgain = false
            await process()
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
