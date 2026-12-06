import AVKit
import Photos
import SwiftUI

// MARK: - Shared exporter

private struct MediaExporterKey: EnvironmentKey {
    static let defaultValue = MediaExporter()
}

extension EnvironmentValues {
    /// The exporter the uploader uses, so the editor hashes photos exactly as a
    /// backup reads them.
    var mediaExporter: MediaExporter {
        get { self[MediaExporterKey.self] }
        set { self[MediaExporterKey.self] = newValue }
    }
}

// MARK: - Backup status of one library item

enum BackupBadge: Equatable {
    case backedUp
    case editedSinceBackup
    case inProgress
    case waiting
    case failed
    case notBackedUp

    var symbol: String {
        switch self {
        case .backedUp: return "checkmark.icloud.fill"
        case .editedSinceBackup: return "arrow.triangle.2.circlepath.icloud"
        case .inProgress: return "arrow.up.circle.fill"
        case .waiting: return "clock.fill"
        case .failed: return "exclamationmark.icloud.fill"
        case .notBackedUp: return "icloud.slash"
        }
    }

    var color: Color {
        switch self {
        case .backedUp: return .green
        case .editedSinceBackup: return .orange
        case .inProgress, .waiting: return BackupTheme.blue
        case .failed: return .red
        case .notBackedUp: return .secondary
        }
    }

    var label: String {
        switch self {
        case .backedUp: return "Backed up"
        case .editedSinceBackup: return "Edited since its backup"
        case .inProgress: return "Backing up now"
        case .waiting: return "Waiting to back up"
        case .failed: return "Backup failed"
        case .notBackedUp: return "Not backed up"
        }
    }

    var explanation: String {
        switch self {
        case .backedUp:
            return "This photo's current version is in Google Photos."
        case .editedSinceBackup:
            return "It was edited after it was backed up. The edited version is backed up on the next run if it's in a selected album, or tap Back Up Now."
        case .inProgress:
            return "It's being checked or uploaded right now."
        case .waiting:
            return "It's in the queue and will upload on the next run."
        case .failed:
            return "The last attempt failed. The Activity tab has the reason; tap Back Up Now to try again."
        case .notBackedUp:
            return "It isn't in a selected album, or hasn't been reached yet. Tap Back Up Now to back up just this item."
        }
    }
}

/// What the queue knows, reshaped once per change so each grid cell is a
/// dictionary lookup rather than a scan of every completed key.
struct GalleryBackupIndex {
    var completed: Set<String> = []
    /// Asset identifier → every edit mark recorded for it at backup time.
    var recordedEditMarks: [String: Set<String>] = [:]
    /// Asset identifier → state of its unfinished `.asset` row.
    var active: [String: UploadItem.State] = [:]

    init() {}

    init(completedKeys: Set<String>, items: [UploadItem]) {
        completed = completedKeys
        for key in completedKeys where key.hasPrefix(UploadQueue.editStateKeyPrefix) {
            let rest = key.dropFirst(UploadQueue.editStateKeyPrefix.count)
            guard let at = rest.lastIndex(of: "@") else { continue }
            recordedEditMarks[String(rest[..<at]), default: []].insert(String(rest[rest.index(after: at)...]))
        }
        for item in items {
            guard case .asset(let identifier) = item.source else { continue }
            switch item.state {
            case .done, .alreadyBackedUp, .cancelled: continue
            default: active[identifier] = item.state
            }
        }
    }

    static func completedKey(for identifier: String) -> String { "asset:" + identifier }

    func isBackedUp(_ identifier: String) -> Bool { completed.contains(Self.completedKey(for: identifier)) }

    func badge(for identifier: String, editMark: String?) -> BackupBadge {
        if let state = active[identifier] {
            if case .failed = state { return .failed }
            return state.isWorking ? .inProgress : .waiting
        }
        guard isBackedUp(identifier) else { return .notBackedUp }
        if let editMark, let marks = recordedEditMarks[identifier], !marks.contains(editMark) {
            return .editedSinceBackup
        }
        return .backedUp
    }
}

// MARK: - Library model

@MainActor
final class GalleryModel: NSObject, ObservableObject, PHPhotoLibraryChangeObserver {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "All"
        case notBackedUp = "Not Backed Up"
        case backedUp = "Backed Up"
        var id: String { rawValue }
    }

    @Published private(set) var assets: [PHAsset] = []
    @Published private(set) var index = GalleryBackupIndex()
    @Published var filter: Filter = .all { didSet { rebuild() } }

    let imageManager = PHCachingImageManager()
    private var fetchResult: PHFetchResult<PHAsset>?
    private var isRegistered = false

    func load() {
        if !isRegistered {
            PHPhotoLibrary.shared().register(self)
            isRegistered = true
        }
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        fetchResult = PHAsset.fetchAssets(with: options)
        rebuild()
    }

    func update(completedKeys: Set<String>, items: [UploadItem]) {
        index = GalleryBackupIndex(completedKeys: completedKeys, items: items)
        if filter != .all { rebuild() }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            guard let current = self.fetchResult,
                  let details = changeInstance.changeDetails(for: current) else { return }
            self.fetchResult = details.fetchResultAfterChanges
            self.rebuild()
        }
    }

    private func rebuild() {
        guard let fetchResult else { assets = []; return }
        var list: [PHAsset] = []
        list.reserveCapacity(fetchResult.count)
        let filter = filter
        let index = index
        fetchResult.enumerateObjects { asset, _, _ in
            switch filter {
            case .all: list.append(asset)
            case .backedUp: if index.isBackedUp(asset.localIdentifier) { list.append(asset) }
            case .notBackedUp: if !index.isBackedUp(asset.localIdentifier) { list.append(asset) }
            }
        }
        assets = list
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }
}

// MARK: - Grid

struct GalleryView: View {
    @EnvironmentObject private var queue: UploadQueue
    @EnvironmentObject private var albums: PhotoAlbumStore
    @StateObject private var model = GalleryModel()
    private let spacing: CGFloat = 2
    private let columnCount = 4

    var body: some View {
        NavigationView {
            Group {
                if albums.canRead {
                    grid
                } else {
                    EmptyState(symbol: "photo.on.rectangle.angled",
                               title: "Photo Access Needed",
                               message: "Allow access to your photo library in Settings to browse and edit photos here.")
                }
            }
            .navigationTitle("Photos")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Picker("Show", selection: $model.filter) {
                            ForEach(GalleryModel.Filter.allCases) { Text($0.rawValue).tag($0) }
                        }
                    } label: {
                        Image(systemName: model.filter == .all
                              ? "line.3.horizontal.decrease.circle"
                              : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("Filter")
                }
            }
        }
        .navigationViewStyle(.stack)
        .onAppear {
            if albums.canRead { model.load() }
            model.update(completedKeys: queue.completedSourceKeys, items: queue.items)
        }
        .onReceive(queue.$completedSourceKeys) { keys in model.update(completedKeys: keys, items: queue.items) }
        .onReceive(queue.$items) { items in model.update(completedKeys: queue.completedSourceKeys, items: items) }
        .onChange(of: albums.canRead) { canRead in if canRead { model.load() } }
    }

    private var grid: some View {
        GeometryReader { proxy in
            let side = max(40, floor((proxy.size.width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)))
            ScrollView {
                if model.assets.isEmpty {
                    EmptyState(symbol: "photo",
                               title: model.filter == .all ? "No Photos" : "Nothing Here",
                               message: model.filter == .all
                                   ? "Photos in your library appear here."
                                   : "No photos match \"\(model.filter.rawValue)\".")
                }
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: spacing), count: columnCount),
                          spacing: spacing) {
                    ForEach(model.assets, id: \.localIdentifier) { asset in
                        NavigationLink(destination: PhotoDetailView(asset: asset)) {
                            GalleryThumbnail(asset: asset, manager: model.imageManager, side: side,
                                             badge: model.index.badge(for: asset.localIdentifier,
                                                                      editMark: asset.editMark))
                        }
                        .buttonStyle(.plain)
                    }
                }
                Text("\(model.assets.count.formatted()) item\(model.assets.count == 1 ? "" : "s")")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 16)
            }
        }
    }
}

struct GalleryThumbnail: View {
    let asset: PHAsset
    let manager: PHCachingImageManager
    let side: CGFloat
    let badge: BackupBadge
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(uiColor: .secondarySystemBackground)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: side, height: side)
                    .clipped()
            }
            HStack(spacing: 4) {
                if asset.mediaType == .video {
                    Text(Self.duration(asset.duration))
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                } else if asset.hasAdjustments {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                }
                Spacer(minLength: 0)
                Image(systemName: badge.symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(badge == .notBackedUp ? Color.white : badge.color)
                    .padding(3)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .padding(4)
        }
        .frame(width: side, height: side)
        .clipped()
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(asset.mediaType == .video ? "Video" : "Photo"), \(badge.label)")
        .onAppear(perform: request)
        .onDisappear(perform: cancel)
    }

    private func request() {
        guard image == nil, requestID == nil else { return }
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let pixels = side * displayScale
        requestID = manager.requestImage(for: asset, targetSize: CGSize(width: pixels, height: pixels),
                                         contentMode: .aspectFill, options: options) { result, _ in
            if let result { image = result }
        }
    }

    private func cancel() {
        if let requestID { manager.cancelImageRequest(requestID) }
        requestID = nil
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, (total / 60) % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Single item

struct PhotoDetailView: View {
    @EnvironmentObject private var queue: UploadQueue
    @EnvironmentObject private var preferences: BackupPreferences
    @EnvironmentObject private var editReplacement: EditReplacementCoordinator
    @EnvironmentObject private var account: PhotosAccount
    @Environment(\.mediaExporter) private var exporter
    @Environment(\.displayScale) private var displayScale

    @State private var asset: PHAsset
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var showInfo = false
    @State private var showEditor = false
    @State private var message: String?
    @State private var isWorking = false

    init(asset: PHAsset) {
        _asset = State(initialValue: asset)
    }

    private var badge: BackupBadge {
        GalleryBackupIndex(completedKeys: queue.completedSourceKeys, items: queue.items)
            .badge(for: asset.localIdentifier, editMark: asset.editMark)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if asset.mediaType == .video {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView().tint(.white)
                }
            } else if let image {
                ZoomableImageView(image: image)
                    .ignoresSafeArea(edges: .horizontal)
            } else {
                ProgressView().tint(.white)
            }
            if isWorking {
                ProgressView().tint(.white).scaleEffect(1.4)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Label(badge.label, systemImage: badge.symbol)
                    .labelStyle(.titleAndIcon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(badge.color)
            }
        }
        // A bar of its own rather than a bottom toolbar: inside the tab view
        // the tab bar covers a bottom toolbar, so Edit never appeared.
        .safeAreaInset(edge: .bottom) { actionBar }
        .task(id: asset.localIdentifier + (asset.modificationDate?.description ?? "")) { await load() }
        .onDisappear { player?.pause() }
        .sheet(isPresented: $showInfo) {
            PhotoInfoSheet(asset: asset, badge: badge,
                           replacementPending: editReplacement.pending.contains { $0.assetIdentifier == asset.localIdentifier })
        }
        .fullScreenCover(isPresented: $showEditor) {
            PhotoEditorView(asset: asset) { result in
                showEditor = false
                if let result { Task { await finishEdit(result) } }
            }
            .environmentObject(preferences)
        }
        .alert("Photos Backup", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private var actionBar: some View {
        HStack(spacing: 0) {
            barButton("Info", symbol: "info.circle") { showInfo = true }
            if asset.mediaType == .image {
                barButton("Edit", symbol: "slider.horizontal.3") { showEditor = true }
                    .disabled(isWorking || image == nil)
            }
            Menu {
                Button {
                    backUpNow()
                } label: {
                    Label("Back Up Now", systemImage: "arrow.up.circle")
                }
                if asset.hasAdjustments && asset.mediaType == .image {
                    Button(role: .destructive) {
                        Task { await revert() }
                    } label: {
                        Label("Revert to Original", systemImage: "arrow.uturn.backward")
                    }
                }
            } label: {
                barLabel("More", symbol: "ellipsis.circle")
            }
            .disabled(isWorking)
        }
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private func barButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { barLabel(title, symbol: symbol) }
    }

    private func barLabel(_ title: String, symbol: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.title3)
            Text(title).font(.caption2.weight(.medium))
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func load() async {
        if asset.mediaType == .video {
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            let item: AVPlayerItem? = await withCheckedContinuation { continuation in
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                    continuation.resume(returning: item)
                }
            }
            if let item { player = AVPlayer(playerItem: item) }
            return
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.resizeMode = .exact
        let screen = UIScreen.main.bounds.size
        // Twice the screen, so zooming in stays sharp without decoding a 48 MP image.
        let longest = max(screen.width, screen.height) * displayScale * 2
        let target = CGSize(width: longest, height: longest)
        let loaded: UIImage? = await withCheckedContinuation { continuation in
            var resumed = false
            PHImageManager.default().requestImage(for: asset, targetSize: target, contentMode: .aspectFit,
                                                  options: options) { result, info in
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !resumed, !degraded || result == nil else { return }
                resumed = true
                continuation.resume(returning: result)
            }
        }
        image = loaded
    }

    private func refreshAsset() {
        if let fresh = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil).firstObject {
            asset = fresh
        }
    }

    private func backUpNow() {
        guard account.status.isUsable else {
            message = "Connect your Google account first, in Settings."
            return
        }
        let result = queue.reverify([.asset(localIdentifier: asset.localIdentifier)])
        message = result.enqueued > 0
            ? "Queued. It uploads with the rest of the queue; items already in Google Photos finish in seconds."
            : "It's already in the queue."
    }

    private func revert() async {
        isWorking = true
        defer { isWorking = false }
        do {
            try await PhotoEditSaver.revert(asset)
            refreshAsset()
            image = nil
            await load()
            if queue.completedSourceKeys.contains(GalleryBackupIndex.completedKey(for: asset.localIdentifier)) {
                queue.reverify([.asset(localIdentifier: asset.localIdentifier)])
            }
        } catch {
            message = PhotoEditSaver.describe(error)
        }
    }

    private func finishEdit(_ result: PhotoEditResult) async {
        refreshAsset()
        image = nil
        await load()
        let identifier = asset.localIdentifier
        if result.savedAsCopy { return }
        // Only an item that was backed up before is backed up again here; the
        // rest follow the album selection, as any edit made in Photos would.
        let wasBackedUp = queue.completedSourceKeys.contains(GalleryBackupIndex.completedKey(for: identifier))
        if wasBackedUp, account.status.isUsable {
            queue.reverify([.asset(localIdentifier: identifier)])
        }
        guard preferences.replaceGoogleCopyAfterEditing, let previous = result.previousHash else { return }
        // Back Up Edited Photo Originals keeps every unedited original on
        // purpose, so the first edit of a photo leaves its original alone.
        if preferences.backUpEditedPhotoOriginals && !result.wasEditedBefore { return }
        editReplacement.record(PendingEditReplacement(assetIdentifier: identifier, previousHash: previous, editedAt: Date()))
    }
}

struct PhotoInfoSheet: View {
    let asset: PHAsset
    let badge: BackupBadge
    let replacementPending: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section("Backup") {
                    Label(badge.label, systemImage: badge.symbol)
                        .foregroundStyle(badge.color)
                    Text(badge.explanation)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if replacementPending {
                        Text("The earlier version goes to Google Photos' Trash once this edited version is backed up.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("Details") {
                    if let date = asset.creationDate {
                        row("Taken", date.formatted(date: .abbreviated, time: .shortened))
                    }
                    row("Name", PHAssetResource.assetResources(for: asset).first?.originalFilename ?? "—")
                    row("Size", "\(asset.pixelWidth) × \(asset.pixelHeight)")
                    if asset.mediaType == .video {
                        row("Length", GalleryThumbnail.duration(asset.duration))
                    }
                    if asset.mediaSubtypes.contains(.photoLive) { row("Type", "Live Photo") }
                    if asset.hasAdjustments { row("Edited", "Yes — Revert to Original undoes it") }
                }
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
    }
}

/// Pinch and double-tap zoom, which SwiftUI has no built-in view for on iOS 15.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1
        scrollView.maximumZoomScale = 6
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.backgroundColor = .clear
        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
        ])
        context.coordinator.imageView = imageView
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)
        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            scrollView.setZoomScale(1, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView = recognizer.view as? UIScrollView else { return }
            if scrollView.zoomScale > 1 {
                scrollView.setZoomScale(1, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(width: scrollView.bounds.width / 3, height: scrollView.bounds.height / 3)
                scrollView.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                           width: size.width, height: size.height), animated: true)
            }
        }
    }
}
