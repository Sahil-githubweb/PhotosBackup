import Photos
import SwiftUI

enum EditorTool: String, CaseIterable, Identifiable {
    case suggestions, crop, adjust, filters, markup
    var id: String { rawValue }
    var title: String {
        switch self {
        case .suggestions: return "Suggestions"
        case .crop: return "Crop"
        case .adjust: return "Adjust"
        case .filters: return "Filters"
        case .markup: return "Markup"
        }
    }
    var symbol: String {
        switch self {
        case .suggestions: return "wand.and.stars"
        case .crop: return "crop.rotate"
        case .adjust: return "slider.horizontal.3"
        case .filters: return "camera.filters"
        case .markup: return "pencil.tip"
        }
    }
}

enum EditSuggestion: String, CaseIterable, Identifiable {
    case enhance, warm, cool, vivid, blackAndWhite
    var id: String { rawValue }
    var title: String {
        switch self {
        case .enhance: return "Enhance"
        case .warm: return "Warm"
        case .cool: return "Cool"
        case .vivid: return "Vivid"
        case .blackAndWhite: return "B&W"
        }
    }
    func isActive(in recipe: EditRecipe) -> Bool {
        switch self {
        case .enhance: return recipe.autoEnhance
        case .warm: return recipe.filter == .warm
        case .cool: return recipe.filter == .cool
        case .vivid: return recipe.filter == .vivid
        case .blackAndWhite: return recipe.filter == .noir
        }
    }
    func toggle(_ recipe: inout EditRecipe) {
        let active = isActive(in: recipe)
        switch self {
        case .enhance: recipe.autoEnhance.toggle()
        case .warm: recipe.filter = active ? .none : .warm
        case .cool: recipe.filter = active ? .none : .cool
        case .vivid: recipe.filter = active ? .none : .vivid
        case .blackAndWhite: recipe.filter = active ? .none : .noir
        }
        if self != .enhance { recipe.filterStrength = 1 }
    }
}

/// Renders off the main thread, one render at a time: the renderer caches
/// auto-enhance filters and markup between renders.
actor PreviewRenderer {
    private let renderer = EditRenderer()

    func render(_ base: CIImage, recipe: EditRecipe, includeCrop: Bool = true, includeMarkup: Bool = true) -> CGImage? {
        renderer.cgImage(renderer.render(base, recipe: recipe, includeCrop: includeCrop, includeMarkup: includeMarkup))
    }
}

@MainActor
final class PhotoEditorModel: ObservableObject {
    @Published var recipe = EditRecipe() { didSet { if recipe != oldValue { schedulePreview() } } }
    @Published var tool: EditorTool = .suggestions { didSet { if tool != oldValue { schedulePreview() } } }
    @Published private(set) var preview: UIImage?
    @Published private(set) var original: UIImage?
    @Published private(set) var filterThumbnails: [FilterPreset: UIImage] = [:]
    @Published private(set) var suggestionThumbnails: [EditSuggestion: UIImage] = [:]
    @Published private(set) var isLoading = true
    @Published private(set) var isSaving = false
    @Published private(set) var canUndo = false
    @Published var error: String?

    let asset: PHAsset
    private(set) var initialRecipe = EditRecipe()
    private var session: PhotoEditSaver.Session?
    private var previewBase: CIImage?
    private let renderer = PreviewRenderer()
    private var renderTask: Task<Void, Never>?
    private var undoStack: [EditRecipe] = []

    init(asset: PHAsset) {
        self.asset = asset
    }

    var hasChanges: Bool { recipe != initialRecipe }

    /// Pixel size of the image the crop box is drawn over: rotated, before cropping.
    var cropImageSize: CGSize {
        EditGeometry.turnedSize(previewBase?.extent.size ?? CGSize(width: 1, height: 1), quarterTurns: recipe.quarterTurns)
    }

    func load() async {
        do {
            let session = try await PhotoEditSaver.open(asset)
            self.session = session
            let base = session.base
            let longest = max(base.extent.width, base.extent.height)
            let scale = min(1, 1600 / max(longest, 1))
            let scaled = scale < 1
                ? base.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1]).zeroed()
                : base
            // Decode once: re-reading the full file on every slider move is slow.
            let decoded = await renderer.render(scaled, recipe: EditRecipe())
            guard let decoded else { throw PhotoEditSaver.Failure.unreadable }
            previewBase = CIImage(cgImage: decoded)
            original = UIImage(cgImage: decoded)
            if let restored = session.restored {
                initialRecipe = restored
                recipe = restored
            }
            isLoading = false
            schedulePreview()
            await makeThumbnails()
        } catch {
            isLoading = false
            self.error = PhotoEditSaver.describe(error)
        }
    }

    func beginChange() {
        undoStack.append(recipe)
        if undoStack.count > 50 { undoStack.removeFirst() }
        canUndo = true
    }

    func change(_ apply: (inout EditRecipe) -> Void) {
        beginChange()
        apply(&recipe)
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        recipe = previous
        canUndo = !undoStack.isEmpty
    }

    private func schedulePreview() {
        renderTask?.cancel()
        guard let base = previewBase else { return }
        let recipe = recipe
        let tool = tool
        renderTask = Task { [renderer] in
            // Coalesce bursts of slider updates into one render.
            try? await Task.sleep(nanoseconds: 12_000_000)
            guard !Task.isCancelled else { return }
            let image = await renderer.render(base, recipe: recipe,
                                              includeCrop: tool != .crop, includeMarkup: tool != .markup)
            guard !Task.isCancelled, let image else { return }
            self.preview = UIImage(cgImage: image)
        }
    }

    private func makeThumbnails() async {
        guard let base = previewBase else { return }
        let side = max(base.extent.width, base.extent.height)
        let small = base.applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: min(1, 200 / max(side, 1)), kCIInputAspectRatioKey: 1,
        ]).zeroed()
        for preset in FilterPreset.allCases {
            var recipe = EditRecipe()
            recipe.filter = preset
            if let image = await renderer.render(small, recipe: recipe) {
                filterThumbnails[preset] = UIImage(cgImage: image)
            }
        }
        for suggestion in EditSuggestion.allCases {
            var recipe = EditRecipe()
            suggestion.toggle(&recipe)
            if let image = await renderer.render(small, recipe: recipe) {
                suggestionThumbnails[suggestion] = UIImage(cgImage: image)
            }
        }
    }

    func save(asCopy: Bool, exporter: MediaExporter) async -> PhotoEditResult? {
        guard let session else { return nil }
        isSaving = true
        defer { isSaving = false }
        let wasEdited = asset.hasAdjustments
        var previous: Data?
        if !asCopy {
            // The version about to be replaced, read exactly as a backup reads
            // it. Never downloads: a photo only in iCloud is simply not replaced.
            previous = try? await exporter.contentHash(of: .asset(localIdentifier: asset.localIdentifier),
                                                       allowsNetworkAccess: false)
        }
        do {
            if asCopy {
                try await PhotoEditSaver.saveCopy(recipe, session: session, of: asset)
            } else {
                try await PhotoEditSaver.save(recipe, session: session, asset: asset)
            }
            DiagnosticEventLog.shared.record("edit", asCopy ? "Saved an edited copy of a photo" : "Saved an edit to a photo")
            return PhotoEditResult(previousHash: previous, wasEditedBefore: wasEdited, savedAsCopy: asCopy)
        } catch {
            self.error = PhotoEditSaver.describe(error)
            return nil
        }
    }
}

struct PhotoEditorView: View {
    let asset: PHAsset
    let onFinish: (PhotoEditResult?) -> Void

    @StateObject private var model: PhotoEditorModel
    @Environment(\.mediaExporter) private var exporter
    @State private var adjustment: Adjustment = .brightness
    @State private var comparing = false
    @State private var showSaveOptions = false
    @State private var confirmDiscard = false
    @State private var penColor = RGBAColor.palette[2]
    @State private var highlighter = false
    @State private var currentStroke: [CGPoint] = []

    init(asset: PHAsset, onFinish: @escaping (PhotoEditResult?) -> Void) {
        self.asset = asset
        self.onFinish = onFinish
        _model = StateObject(wrappedValue: PhotoEditorModel(asset: asset))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                canvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                panel
                    .frame(height: 132)
                toolBar
            }
            if model.isLoading || model.isSaving {
                Color.black.opacity(0.35).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.3)
                    Text(model.isSaving ? "Saving…" : "Opening…").foregroundStyle(.white).font(.subheadline)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { await model.load() }
        .confirmationDialog("Save your changes?", isPresented: $showSaveOptions, titleVisibility: .visible) {
            Button("Save") { save(asCopy: false) }
            Button("Save as Copy") { save(asCopy: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Save changes this photo on your iPhone; iOS asks first, and Revert to Original undoes it. Save as Copy keeps the original as it is.")
        }
        .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { onFinish(nil) }
            Button("Keep Editing", role: .cancel) {}
        }
        .alert("Couldn't Edit", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) {
                if model.original == nil { onFinish(nil) }
            }
        } message: {
            Text(model.error ?? "")
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack {
            Button("Cancel") {
                if model.hasChanges { confirmDiscard = true } else { onFinish(nil) }
            }
            Spacer()
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .disabled(!model.canUndo)
                .accessibilityLabel("Undo")
            Spacer()
            Button("Save") { showSaveOptions = true }
                .font(.body.weight(.semibold))
                .disabled(model.isLoading || model.isSaving || !model.hasChanges)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: Canvas

    private var canvas: some View {
        GeometryReader { proxy in
            let shown = comparing ? model.original : (model.preview ?? model.original)
            ZStack {
                if let shown {
                    let fit = Self.fitted(shown.size, in: proxy.size)
                    Image(uiImage: shown)
                        .resizable()
                        .frame(width: fit.width, height: fit.height)
                        .position(x: fit.midX, y: fit.midY)
                    if model.tool == .crop, !comparing {
                        CropOverlayView(rect: Binding(get: { model.recipe.crop }, set: { model.recipe.crop = $0 }),
                                        ratio: model.recipe.aspect.ratio(imageSize: model.cropImageSize),
                                        imageSize: model.cropImageSize,
                                        onBegin: { model.beginChange() })
                            .frame(width: fit.width, height: fit.height)
                            .position(x: fit.midX, y: fit.midY)
                    }
                    if model.tool == .markup {
                        MarkupCanvasView(strokes: model.recipe.strokes, current: $currentStroke,
                                         color: penColor, highlighter: highlighter, width: Self.penWidth) { points in
                            guard !points.isEmpty else { return }
                            model.change {
                                $0.strokes.append(MarkupStroke(points: points, color: penColor,
                                                               width: Self.penWidth, highlighter: highlighter))
                            }
                        }
                        .frame(width: fit.width, height: fit.height)
                        .position(x: fit.midX, y: fit.midY)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.12, maximumDistance: 30, pressing: { pressing in
                if model.tool != .crop && model.tool != .markup { comparing = pressing }
            }, perform: {})
            .overlay(alignment: .top) {
                if comparing {
                    Text("Original")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 6)
                }
            }
        }
    }

    private static let penWidth = 0.008

    static func fitted(_ image: CGSize, in container: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / image.width, container.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    // MARK: Tool panels

    @ViewBuilder private var panel: some View {
        switch model.tool {
        case .suggestions: suggestionsPanel
        case .crop: cropPanel
        case .adjust: adjustPanel
        case .filters: filtersPanel
        case .markup: markupPanel
        }
    }

    private var suggestionsPanel: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(EditSuggestion.allCases) { suggestion in
                    Tile(image: model.suggestionThumbnails[suggestion], title: suggestion.title,
                         selected: suggestion.isActive(in: model.recipe)) {
                        model.change { suggestion.toggle(&$0) }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
        }
    }

    private var cropPanel: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Text("Straighten").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { model.recipe.straighten }, set: { model.recipe.straighten = $0 }),
                       in: -45...45, step: 0.5, onEditingChanged: { began in if began { model.beginChange() } })
                Text("\(Int(model.recipe.straighten.rounded()))°")
                    .font(.caption.monospacedDigit())
                    .frame(width: 38, alignment: .trailing)
            }
            HStack {
                toolButton("Rotate", symbol: "rotate.left") {
                    // The rotated image's size, read before the change starts.
                    let size = EditGeometry.turnedSize(model.cropImageSize, quarterTurns: 1)
                    model.change { recipe in
                        recipe.quarterTurns = (recipe.quarterTurns + 3) % 4
                        recipe.crop = EditGeometry.fitted(ratio: recipe.aspect.ratio(imageSize: size), imageSize: size)
                    }
                }
                toolButton("Flip", symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                    model.change { recipe in
                        recipe.flipped.toggle()
                        recipe.crop.origin.x = 1 - recipe.crop.maxX
                    }
                }
                Menu {
                    ForEach(CropAspect.allCases) { aspect in
                        Button {
                            let size = model.cropImageSize
                            model.change { recipe in
                                recipe.aspect = aspect
                                recipe.crop = EditGeometry.fitted(ratio: aspect.ratio(imageSize: size), imageSize: size)
                            }
                        } label: {
                            if model.recipe.aspect == aspect { Label(aspect.title, systemImage: "checkmark") } else { Text(aspect.title) }
                        }
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "aspectratio").font(.title3)
                        Text(model.recipe.aspect.title).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                }
                toolButton("Reset", symbol: "arrow.counterclockwise") {
                    model.change { recipe in
                        recipe.quarterTurns = 0
                        recipe.flipped = false
                        recipe.straighten = 0
                        recipe.crop = EditRecipe.unitRect
                        recipe.aspect = .free
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private var adjustPanel: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(adjustment.title).font(.caption).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
                Slider(value: Binding(get: { model.recipe[keyPath: adjustment.keyPath] },
                                      set: { model.recipe[keyPath: adjustment.keyPath] = $0 }),
                       in: adjustment.range, onEditingChanged: { began in if began { model.beginChange() } })
                Text("\(Int((model.recipe[keyPath: adjustment.keyPath] * 100).rounded()))")
                    .font(.caption.monospacedDigit())
                    .frame(width: 36, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Adjustment.allCases) { item in
                        let changed = model.recipe[keyPath: item.keyPath] != 0
                        Button {
                            adjustment = item
                        } label: {
                            VStack(spacing: 4) {
                                ZStack(alignment: .topTrailing) {
                                    Image(systemName: item.symbol)
                                        .font(.title3)
                                        .frame(width: 44, height: 44)
                                        .background(Circle().fill(adjustment == item ? Color.white.opacity(0.2) : Color.clear))
                                    if changed { Circle().fill(BackupTheme.blue).frame(width: 7, height: 7) }
                                }
                                Text(item.title).font(.caption2).lineLimit(1)
                            }
                            .frame(width: 74)
                            .foregroundStyle(adjustment == item ? Color.white : Color.white.opacity(0.7))
                        }
                        .simultaneousGesture(TapGesture(count: 2).onEnded {
                            model.change { $0[keyPath: item.keyPath] = 0 }
                        })
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .padding(.top, 10)
    }

    private var filtersPanel: some View {
        VStack(spacing: 8) {
            if model.recipe.filter != .none {
                HStack(spacing: 10) {
                    Text("Strength").font(.caption).foregroundStyle(.secondary)
                    Slider(value: Binding(get: { model.recipe.filterStrength }, set: { model.recipe.filterStrength = $0 }),
                           in: 0...1, onEditingChanged: { began in if began { model.beginChange() } })
                    Text("\(Int((model.recipe.filterStrength * 100).rounded()))")
                        .font(.caption.monospacedDigit()).frame(width: 36, alignment: .trailing)
                }
                .padding(.horizontal, 16)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(FilterPreset.allCases) { preset in
                        Tile(image: model.filterThumbnails[preset], title: preset.title,
                             selected: model.recipe.filter == preset, compact: model.recipe.filter != .none) {
                            model.change { $0.filter = preset; $0.filterStrength = 1 }
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.top, model.recipe.filter == .none ? 12 : 6)
    }

    private var markupPanel: some View {
        VStack(spacing: 14) {
            Picker("Tool", selection: $highlighter) {
                Text("Pen").tag(false)
                Text("Highlighter").tag(true)
            }
            .pickerStyle(.segmented)
            HStack(spacing: 12) {
                ForEach(RGBAColor.palette, id: \.self) { color in
                    Button {
                        penColor = color
                    } label: {
                        Circle()
                            .fill(Color(uiColor: color.uiColor))
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Color.white, lineWidth: penColor == color ? 3 : 1))
                    }
                    .accessibilityLabel("Color")
                }
                Spacer(minLength: 0)
                Button {
                    model.change { _ = $0.strokes.popLast() }
                } label: { Image(systemName: "delete.left") }
                    .disabled(model.recipe.strokes.isEmpty)
                    .accessibilityLabel("Remove last line")
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func toolButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.caption2)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Tool bar

    private var toolBar: some View {
        HStack {
            ForEach(EditorTool.allCases) { tool in
                Button {
                    model.tool = tool
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: tool.symbol).font(.body.weight(.semibold))
                        Text(tool.title).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .foregroundStyle(model.tool == tool ? BackupTheme.blue : Color.white.opacity(0.75))
                }
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 4)
        .background(Color.black)
    }

    private func save(asCopy: Bool) {
        Task {
            if let result = await model.save(asCopy: asCopy, exporter: exporter) { onFinish(result) }
        }
    }
}

private struct Tile: View {
    let image: UIImage?
    let title: String
    let selected: Bool
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Color.white.opacity(0.08)
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .frame(width: compact ? 60 : 72, height: compact ? 60 : 72)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(selected ? BackupTheme.blue : Color.clear, lineWidth: 3))
                Text(title)
                    .font(.caption2.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? BackupTheme.blue : Color.white.opacity(0.8))
            }
        }
        .buttonStyle(.plain)
    }
}

/// The crop box: drag inside to move it, drag a corner to resize it.
struct CropOverlayView: View {
    @Binding var rect: CGRect
    let ratio: CGFloat?
    let imageSize: CGSize
    let onBegin: () -> Void
    @State private var startRect: CGRect?

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let frame = CGRect(x: rect.minX * size.width, y: rect.minY * size.height,
                               width: rect.width * size.width, height: rect.height * size.height)
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(frame)
                }
                .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                Path { path in
                    for step in 1...2 {
                        let x = frame.minX + frame.width * CGFloat(step) / 3
                        let y = frame.minY + frame.height * CGFloat(step) / 3
                        path.move(to: CGPoint(x: x, y: frame.minY)); path.addLine(to: CGPoint(x: x, y: frame.maxY))
                        path.move(to: CGPoint(x: frame.minX, y: y)); path.addLine(to: CGPoint(x: frame.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.45), lineWidth: 0.5)
                .allowsHitTesting(false)
                Rectangle()
                    .stroke(Color.white, lineWidth: 1.5)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .allowsHitTesting(false)
                Color.clear
                    .contentShape(Rectangle())
                    .frame(width: max(frame.width - 44, 1), height: max(frame.height - 44, 1))
                    .offset(x: frame.minX + 22, y: frame.minY + 22)
                    .gesture(DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            if startRect == nil { startRect = rect; onBegin() }
                            guard let start = startRect else { return }
                            rect = EditGeometry.moved(start, by: CGSize(width: value.translation.width / size.width,
                                                                       height: value.translation.height / size.height))
                        }
                        .onEnded { _ in startRect = nil })
                ForEach(CropCorner.allCases, id: \.self) { corner in
                    handle(corner)
                        .position(point(of: corner, in: frame))
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if startRect == nil { startRect = rect; onBegin() }
                                guard let start = startRect else { return }
                                rect = EditGeometry.resized(start, corner: corner,
                                                            by: CGSize(width: value.translation.width / size.width,
                                                                       height: value.translation.height / size.height),
                                                            ratio: ratio, imageSize: imageSize)
                            }
                            .onEnded { _ in startRect = nil })
                }
            }
        }
    }

    private func point(of corner: CropCorner, in frame: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: return CGPoint(x: frame.minX, y: frame.minY)
        case .topRight: return CGPoint(x: frame.maxX, y: frame.minY)
        case .bottomLeft: return CGPoint(x: frame.minX, y: frame.maxY)
        case .bottomRight: return CGPoint(x: frame.maxX, y: frame.maxY)
        }
    }

    private func handle(_ corner: CropCorner) -> some View {
        let length: CGFloat = 18
        let x: CGFloat = (corner == .topLeft || corner == .bottomLeft) ? 1 : -1
        let y: CGFloat = (corner == .topLeft || corner == .topRight) ? 1 : -1
        return ZStack {
            Color.clear.frame(width: 44, height: 44).contentShape(Rectangle())
            Path { path in
                path.move(to: CGPoint(x: 22 + x * length, y: 22))
                path.addLine(to: CGPoint(x: 22, y: 22))
                path.addLine(to: CGPoint(x: 22, y: 22 + y * length))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 44, height: 44)
    }
}

/// Draw with a finger. Lines are kept in unit coordinates of the final photo.
struct MarkupCanvasView: View {
    let strokes: [MarkupStroke]
    @Binding var current: [CGPoint]
    let color: RGBAColor
    let highlighter: Bool
    let width: Double
    let onFinish: ([CGPoint]) -> Void

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                let all = strokes + (current.isEmpty ? [] : [MarkupStroke(points: current, color: color, width: width, highlighter: highlighter)])
                let side = min(size.width, size.height)
                for stroke in all where !stroke.points.isEmpty {
                    var path = Path()
                    let points = stroke.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
                    path.move(to: points[0])
                    if points.count == 1 { path.addLine(to: points[0]) }
                    for point in points.dropFirst() { path.addLine(to: point) }
                    var tint = stroke.color
                    if stroke.highlighter { tint.alpha = 0.4 }
                    context.stroke(path, with: .color(Color(uiColor: tint.uiColor)),
                                   style: StrokeStyle(lineWidth: CGFloat(stroke.width) * side * (stroke.highlighter ? 2.5 : 1),
                                                      lineCap: .round, lineJoin: .round))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let size = geo.size
                    guard size.width > 0, size.height > 0 else { return }
                    current.append(CGPoint(x: min(max(value.location.x / size.width, 0), 1),
                                           y: min(max(value.location.y / size.height, 0), 1)))
                }
                .onEnded { _ in
                    onFinish(current)
                    current = []
                })
        }
    }
}
