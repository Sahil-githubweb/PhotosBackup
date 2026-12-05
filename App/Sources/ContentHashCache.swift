import CryptoKit
import Foundation

/// Remembers the SHA-1 of photo library files the app has already read, so a
/// later check against Google Photos only needs the network lookup and not
/// another full read of the file. For a photo kept only in iCloud that read is
/// a download, so a remembered hash also means it can be checked without one.
///
/// An entry is keyed by everything that changes the bytes uploaded: the queue
/// item, the resource type and name, the edit mark and the asset's modification
/// date. Any change misses the cache and the file is read again. A wrong hit
/// would skip a photo that is not backed up, so the key errs towards missing:
/// the modification date also moves on favourites and album changes, which
/// only costs a re-read.
///
/// Losing the file is harmless, so it is kept small, saved lazily, and capped.
actor ContentHashCache {
    static let shared = ContentHashCache(fileURL: ContentHashCache.defaultURL)
    static let defaultCapacity = 150_000

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("content-hashes.json")
    }

    private let fileURL: URL
    private let capacity: Int
    /// Loaded on first use, so launching the app does not read the file.
    private var entries: [String: String]?
    private var saveScheduled = false

    init(fileURL: URL, capacity: Int = ContentHashCache.defaultCapacity) {
        self.fileURL = fileURL
        self.capacity = max(1, capacity)
    }

    /// A compact key for one version of one library resource. Hashed so the
    /// file holds no identifiers or filenames.
    static func key(item: String, resourceType: Int, filename: String,
                    editMark: String, modified: Date?) -> String {
        let millis = modified.map { String(Int64(($0.timeIntervalSince1970 * 1000).rounded())) } ?? "-"
        let raw = [item, String(resourceType), filename, editMark, millis].joined(separator: "|")
        let digest = SHA256.hash(data: Data(raw.utf8))
        return Data(digest.prefix(16)).base64EncodedString()
    }

    func hash(for key: String) -> Data? {
        guard let value = load()[key], let data = Data(base64Encoded: value), data.count == 20 else { return nil }
        return data
    }

    func store(_ hash: Data, for key: String) {
        // SHA-1 is 20 bytes; anything else is not something this cache made.
        guard hash.count == 20 else { return }
        var current = load()
        current[key] = hash.base64EncodedString()
        if current.count > capacity {
            // Over the cap: drop an arbitrary tenth. A dropped entry only costs a re-read.
            for stale in Array(current.keys.prefix(max(1, capacity / 10))) where stale != key {
                current.removeValue(forKey: stale)
            }
        }
        entries = current
        scheduleSave()
    }

    var count: Int { load().count }

    func removeAll() {
        entries = [:]
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Writes the cache now. Normally called a few seconds after a change.
    func save() {
        guard let entries, let data = try? JSONEncoder().encode(entries) else { return }
        // Background runs happen while the phone is locked, after its first unlock.
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var url = fileURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    private func load() -> [String: String] {
        if let entries { return entries }
        let loaded = (try? Data(contentsOf: fileURL))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        entries = loaded
        return loaded
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            await self?.saveNow()
        }
    }

    private func saveNow() {
        saveScheduled = false
        save()
    }
}
