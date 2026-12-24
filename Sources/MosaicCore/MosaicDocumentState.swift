import AppKit
import CoreGraphics
import Foundation
import Observation

@MainActor
@Observable
public final class MosaicDocumentState {
    public static let minBrushSize = CGFloat(InkSettings.brushRange.lowerBound)
    public static let maxBrushSize = CGFloat(InkSettings.brushRange.upperBound)
    private static let stripExifStorageKey = "catHide.stripExifOnExport"

    public var originalImage: CGImage? { didSet { endTranslationPreview() } }
    // Small previews for clients requesting one. The canvas itself works
    // directly with visible original pixels and never builds a page-wide effect.
    private var preview: (image: CGImage, scale: CGFloat)? {
        guard let originalImage else { return nil }
        if let cached = currentEntry?.preview { return cached }
        let pair = MosaicRenderer.makePreviewImage(from: originalImage)
        if let id = currentItem?.id { preparedImageCache[id]?.preview = pair }
        return pair
    }
    public var previewOriginalImage: CGImage? { preview?.image }
    public var previewScale: CGFloat { preview?.scale ?? 1 }
    public var previewMosaicImage: CGImage? { previewEffectImage(for: currentEffectSpec) }
    public var previewEffectImages: [MosaicEffectSpec: CGImage] { currentEntry?.effects ?? [:] }
    public var sourceURL: URL?
    public var fileName: String = "猫猫藏藏"
    public var isRenamingTitle: Bool = false
    public var isEditingBrushSize: Bool = false
    public var isPointerOverFloatingControls: Bool = false
    public var isFilmstripExpandedWhileZoomed: Bool = false

    public var currentEffectSpec: MosaicEffectSpec {
        MosaicEffectSpec(style: effectStyle, granularity: granularity)
    }

    public var isEditingTextInput: Bool {
        isRenamingTitle || isEditingBrushSize
    }

    public var queue: [MosaicQueueItem] = []
    public var currentIndex: Int = 0

    public var tool: MosaicTool = .mosaic
    /// Pen / arrow colour and width, remembered between launches.
    public var inkColor: InkColor = InkColor(rawValue: UserDefaults.standard.string(forKey: "catHide.inkColor") ?? "") ?? .red {
        didSet { UserDefaults.standard.set(inkColor.rawValue, forKey: "catHide.inkColor") }
    }
    public let ink = InkSettings.shared
    public var inkPixels: Int {
        get { ink.pixels(for: tool, imageWidth: originalImage?.width, height: originalImage?.height) }
        set { ink.setPixels(newValue, for: tool) }
    }
    public var brushSize: CGFloat {
        get { CGFloat(ink.pixels(for: tool == .eraser ? .eraser : .mosaic)) }
        set {
            let bounded = min(Self.maxBrushSize, max(Self.minBrushSize, newValue))
            ink.setPixels(Int(bounded.rounded()), for: tool == .eraser ? .eraser : .mosaic)
        }
    }
    public var granularity: MosaicGranularity = .medium
    public var effectStyle: MosaicEffectStyle = .blur
    public var cropRect: NormalizedCropRect = .full
    public var rotationQuarterTurns: Int = 0
    public var isCropping: Bool = false { didSet { if isCropping { endTranslationPreview() } } }
    // The canvas supplies the exposed part of a long page for aspect presets.
    @ObservationIgnored public var cropViewport: NormalizedCropRect?
    public var draftCropRect: NormalizedCropRect = .full
    public var cropAspectPreset: CropAspectPreset = .free
    public var isComparingOriginal: Bool = false
    public var stripExifOnExport: Bool {
        didSet {
            UserDefaults.standard.set(stripExifOnExport, forKey: Self.stripExifStorageKey)
        }
    }
    public var strokes: [MosaicStroke] = []
    public var redoStack: [MosaicStroke] = []
    public var zoomMode: ZoomMode = .fit
    public var maskRevision: Int = 0 {
        didSet { endTranslationPreview() }
    }

    /// A preview belongs to one rendered page only. A stale async response must
    /// never replace an edit or become the export of a different page.
    public private(set) var translationID: UUID?
    public private(set) var translatedPage: CGImage?
    private var translationDraft: CGImage?
    public var displayedTranslation: CGImage? { translatedPage ?? translationDraft }

    public func updateTranslationDraft(_ image: CGImage?, id: UUID) {
        guard translationID == id, translatedPage == nil else { return }
        translationDraft = image
    }

    public func beginTranslationPreview() -> UUID {
        let id = UUID()
        translationDraft = nil
        translatedPage = nil
        translationID = id
        return id
    }

    public func updateTranslationPreview(_ image: CGImage?, id: UUID) {
        guard translationID == id else { return }
        translationDraft = nil
        translatedPage = image
    }

    public func endTranslationPreview() {
        guard translationID != nil else { return }
        translationID = nil
        translationDraft = nil
        translatedPage = nil
        isComparingOriginal = false
    }

    public var toastMessage: String?
    public var errorMessage: String?

    /// 自动识别 results waiting for the user to confirm (boxes over the current page).
    public var suggestions: SuggestionSession?
    /// Long work in progress (recognising text, exporting a PDF); shown instead of the toast.
    public var busyMessage: String?
    /// Asks for a PDF's password: (file name, the previous try was wrong) → password, nil cancels.
    @ObservationIgnored
    public var pdfPasswordProvider: ((String, Bool) -> String?)?
    @ObservationIgnored
    private var cancelBusyRequested = false

    public struct SuggestionSession: Equatable, Sendable {
        public let itemID: UUID
        public var list: [PrivacySuggestion]
        /// Suggestions the user switched off (everything starts selected).
        public var off: Set<Int>
        /// For a PDF: also find and mask the other pages.
        public var wholeDocument: Bool

        public var pickedCount: Int { list.count - list.filter { off.contains($0.id) }.count }
        public var kinds: [PrivacyKind] {
            PrivacyKind.displayOrder.filter { k in list.contains { $0.kind == k } }
        }
        public func ids(of kind: PrivacyKind) -> [Int] { list.filter { $0.kind == kind }.map(\.id) }
    }

    private struct PreparedImageEntry: Sendable {
        let original: CGImage
        let rotationQuarterTurns: Int
        var preview: (image: CGImage, scale: CGFloat)?
        var effects: [MosaicEffectSpec: CGImage] = [:]

        var byteCount: Int {
            let base = original.bytesPerRow * original.height
            let extra = preview.map { $0.image === original ? 0 : $0.image.bytesPerRow * $0.image.height } ?? 0
            return effects.values.reduce(base + extra) { $0 + $1.bytesPerRow * $1.height }
        }
    }

    private var currentEntry: PreparedImageEntry? {
        guard let id = currentItem?.id, let entry = preparedImageCache[id],
              entry.original === originalImage else { return nil }
        return entry
    }

    private struct CropBackup {
        let zoom: ZoomMode
        let cropRect: NormalizedCropRect
        let rotationQuarterTurns: Int
        let strokes: [MosaicStroke]
        let redoStack: [MosaicStroke]
    }

    @ObservationIgnored
    private var toastTask: Task<Void, Never>?
    @ObservationIgnored
    private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored
    private var preloadTask: Task<Void, Never>?
    @ObservationIgnored
    private var preparedImageCache: [UUID: PreparedImageEntry] = [:]
    @ObservationIgnored
    private var cropBackup: CropBackup?
    private let preparedImageBudget = 128 << 20

    public init() {
        self.stripExifOnExport = UserDefaults.standard.object(forKey: Self.stripExifStorageKey) as? Bool ?? true
    }

    public var hasImage: Bool {
        originalImage != nil
    }

    public var isMultiImageMode: Bool {
        queue.count > 1
    }

    public var currentItem: MosaicQueueItem? {
        queue.indices.contains(currentIndex) ? queue[currentIndex] : nil
    }

    public var currentPDFPage: PDFPageRef? {
        currentItem?.pdfPage
    }

    /// Indices of the pages that belong to the same PDF as the current page.
    public var currentDocumentIndices: [Int] {
        guard let doc = currentPDFPage?.documentID else { return [] }
        return queue.indices.filter { queue[$0].pdfPage?.documentID == doc }
    }

    /// "3 / 12" for the pager (1-based position among this PDF's pages).
    public var pageNumber: (current: Int, total: Int)? {
        let pages = currentDocumentIndices
        guard let pos = pages.firstIndex(of: currentIndex) else { return nil }
        return (pos + 1, pages.count)
    }

    public var canSelectPreviousPage: Bool {
        guard let first = currentDocumentIndices.first else { return false }
        return currentIndex > first
    }

    public var canSelectNextPage: Bool {
        guard let last = currentDocumentIndices.last else { return false }
        return currentIndex < last
    }

    public func selectPreviousPage() {
        if currentPDFPage == nil { selectPrevious(); return }
        guard canSelectPreviousPage else { return }
        selectItem(at: currentIndex - 1)
    }

    public func selectNextPage() {
        if currentPDFPage == nil { selectNext(); return }
        guard canSelectNextPage else { return }
        selectItem(at: currentIndex + 1)
    }

    public var canSelectPrevious: Bool {
        isMultiImageMode && currentIndex > 0
    }

    public var canSelectNext: Bool {
        isMultiImageMode && currentIndex < queue.count - 1
    }

    public var modifiedCount: Int {
        queue.filter(\.hasEdits).count
    }

    public var unsavedCount: Int {
        queue.filter { $0.hasEdits && !$0.isExported }.count
    }

    public var hasUnsavedChanges: Bool {
        unsavedCount > 0
    }

    public var queuePositionText: String {
        guard !queue.isEmpty else { return "" }
        return "\(currentIndex + 1)/\(queue.count)"
    }

    public var canUndo: Bool {
        suggestions == nil && (!strokes.isEmpty || pendingRestoreUndo != nil)
    }

    /// 复原: there is something to take back to the original picture.
    public var canRestore: Bool {
        suggestions == nil && !isCropping && hasImage
            && (!strokes.isEmpty || !cropRect.isFull || rotationQuarterTurns != 0)
    }

    /// What 复原 removed, so one 撤销 brings it all back. Only for the item it was made on,
    /// and only until something else is edited.
    private struct RestoreSnapshot {
        let itemID: UUID
        let strokes: [MosaicStroke]
        let redoStack: [MosaicStroke]
        let cropRect: NormalizedCropRect
        let rotationQuarterTurns: Int
    }

    private var restoreSnapshot: RestoreSnapshot?

    private var pendingRestoreUndo: RestoreSnapshot? {
        guard let restoreSnapshot, queue.indices.contains(currentIndex),
              queue[currentIndex].id == restoreSnapshot.itemID else { return nil }
        return restoreSnapshot
    }

    /// Committed strokes plus the selected suggestions (a preview until 应用).
    public var displayStrokes: [MosaicStroke] {
        guard let session = suggestions, let originalImage,
              queue.indices.contains(currentIndex), queue[currentIndex].id == session.itemID else {
            return strokes
        }
        let preview = session.list.filter { !session.off.contains($0.id) }.map {
            $0.stroke(imageWidth: originalImage.width, imageHeight: originalImage.height, style: effectStyle, granularity: granularity, group: -1)
        }
        return strokes + preview
    }

    public var canRedo: Bool {
        !redoStack.isEmpty && suggestions == nil
    }

    public var imageDimensionsText: String {
        guard let originalImage else { return "" }
        if isCropping || cropRect.isFull {
            return "\(originalImage.width) × \(originalImage.height)"
        }
        let cropped = cropRect.pixelRect(width: originalImage.width, height: originalImage.height)
        return "\(Int(cropped.width)) × \(Int(cropped.height))"
    }

    public var currentFileStem: String {
        let stem = (fileName as NSString).deletingPathExtension
        return stem.isEmpty ? fileName : stem
    }

    public var currentFileExtension: String {
        (fileName as NSString).pathExtension
    }

    @discardableResult
    public func renameCurrentImage(to rawName: String) -> Bool {
        let sanitized = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        guard !sanitized.isEmpty else { return false }

        let existingExt = currentFileExtension
        let sanitizedExt = (sanitized as NSString).pathExtension
        let finalName: String
        if sanitizedExt.isEmpty && !existingExt.isEmpty {
            finalName = "\(sanitized).\(existingExt)"
        } else {
            finalName = sanitized
        }

        fileName = finalName
        // A PDF is renamed as a whole.
        let targets = currentPDFPage == nil ? [currentIndex] : currentDocumentIndices
        for idx in targets where queue.indices.contains(idx) {
            queue[idx].fileName = finalName
            queue[idx].hasCustomFileName = true
        }
        return true
    }

    public var inkWidthInOriginalPixels: CGFloat { CGFloat(inkPixels) }

    public var brushDiameterInOriginalPixels: CGFloat { brushSize }

    /// Images become one item each; a PDF one item per page (after asking for its password).
    private func makeQueueItems(from urls: [URL]) -> [MosaicQueueItem]? {
        let fileURLs = MosaicRenderer.collectImageURLs(from: urls)
        guard !fileURLs.isEmpty else {
            errorMessage = "未找到图片或 PDF"
            return nil
        }
        var items: [MosaicQueueItem] = []
        var problems: [String] = []
        for url in fileURLs {
            if PDFSupport.isPDF(url) {
                do {
                    let ask = pdfPasswordProvider ?? { _, _ in nil }
                    if let pages = try PDFSupport.openPages(url: url, granularity: granularity, effectStyle: effectStyle, askPassword: ask) {
                        items += pages
                    }
                } catch {
                    problems.append(error.localizedDescription)
                }
            } else {
                items.append(MosaicQueueItem(
                    sourceURL: url,
                    fileName: url.lastPathComponent,
                    granularity: granularity,
                    effectStyle: effectStyle
                ))
            }
        }
        if !problems.isEmpty {
            errorMessage = problems.joined(separator: "\n")
        }
        return items.isEmpty ? nil : items
    }

    public func loadImages(from urls: [URL]) {
        guard let items = makeQueueItems(from: urls) else { return }
        loadQueue(items)
    }

    public func appendImages(from urls: [URL]) {
        guard let items = makeQueueItems(from: urls) else { return }
        appendQueueItems(items)
    }

    public func appendQueueItems(_ items: [MosaicQueueItem]) {
        guard !items.isEmpty else { return }
        guard hasImage || !queue.isEmpty else {
            loadQueue(items)
            return
        }
        // A Finder open, paste or a new capture can arrive during an unfinished crop.
        // Restore its backup before changing the current index.
        if isCropping { cancelCrop() }
        suggestions = nil
        syncCurrentQueueItem(resetExportedIfChanged: false)
        let firstInsertedIndex = queue.count
        queue.append(contentsOf: items)
        currentIndex = firstInsertedIndex
        activateItem(at: firstInsertedIndex)
        startThumbnailGeneration()
        startImagePreloading(around: firstInsertedIndex)
        showToast(items.allSatisfy({ $0.pdfPage != nil }) ? "已追加 \(items.count) 页" : "已追加 \(items.count) 项")
    }

    public func loadQueue(_ items: [MosaicQueueItem]) {
        guard !items.isEmpty else { return }
        thumbnailTask?.cancel()
        preloadTask?.cancel()
        clearPreparedImageCache()
        isCropping = false
        cropBackup = nil
        suggestions = nil
        PDFDocumentStore.shared.retain(only: Set(items.compactMap { $0.pdfPage?.documentID }))
        queue = items
        currentIndex = 0
        activateItem(at: 0)
        startThumbnailGeneration()
        startImagePreloading(around: 0)
        if items.count > 1 {
            let docs = Set(items.compactMap { $0.pdfPage?.documentID })
            let images = items.filter { $0.pdfPage == nil }.count
            if docs.count == 1 && images == 0 {
                showToast("已打开 PDF，共 \(items.count) 页")
            } else if docs.isEmpty {
                showToast("已导入 \(items.count) 张图片")
            } else {
                showToast("已导入 \(images) 张图片、\(docs.count) 个 PDF")
            }
        }
    }

    public func loadImage(_ cgImage: CGImage, fileName: String, sourceURL: URL? = nil) {
        thumbnailTask?.cancel()
        preloadTask?.cancel()
        clearPreparedImageCache()
        isCropping = false
        cropBackup = nil
        suggestions = nil
        PDFDocumentStore.shared.retain(only: [])
        let thumb = MosaicRenderer.makeThumbnail(from: cgImage)
        let item = MosaicQueueItem(
            sourceURL: sourceURL,
            fileName: fileName,
            granularity: granularity,
            effectStyle: effectStyle,
            inMemoryImage: sourceURL == nil ? cgImage : nil,
            thumbnail: thumb
        )
        queue = [item]
        currentIndex = 0
        let entry = PreparedImageEntry(original: cgImage, rotationQuarterTurns: item.rotationQuarterTurns)
        cachePreparedEntry(entry, for: item.id)
        applyPreparedEntry(entry, item: item)
    }

    /// After saving a compressed copy, the item counts as exported.
    public func markCurrentExported() {
        if queue.indices.contains(currentIndex) {
            queue[currentIndex].isExported = true
        }
    }

    /// A screenshot sent to the editor: added after the current list instead of replacing it.
    /// `strokes` are marks made in the capture window; they stay editable here.
    public func openCapturedImage(_ image: CGImage, fileName: String, strokes: [MosaicStroke] = [],
                                  isScrollCapture: Bool = false) {
        let lastMask = strokes.last { $0.tool == .mosaic }
        let item = MosaicQueueItem(
            sourceURL: nil,
            fileName: fileName,
            strokes: strokes,
            granularity: lastMask?.granularity ?? granularity,
            effectStyle: lastMask?.effectStyle ?? effectStyle,
            inMemoryImage: image,
            thumbnail: MosaicRenderer.makeThumbnail(from: image),
            isScrollCapture: isScrollCapture
        )
        if hasImage {
            appendQueueItems([item])
        } else {
            loadQueue([item])
        }
    }

    private func startThumbnailGeneration() {
        let itemsSnapshot = queue.enumerated().compactMap { index, item -> (Int, UUID, URL?, CGImage?, PDFPageRef?)? in
            if item.thumbnail != nil { return nil }
            return (index, item.id, item.sourceURL, item.inMemoryImage, item.pdfPage)
        }
        guard !itemsSnapshot.isEmpty else { return }

        thumbnailTask = Task { @MainActor [weak self] in
            for (index, itemID, url, memImage, pdfPage) in itemsSnapshot {
                if Task.isCancelled { return }
                let thumb: CGImage? = await Task.detached(priority: .utility) {
                    if let pdfPage {
                        return PDFDocumentStore.shared.thumbnail(documentID: pdfPage.documentID, index: pdfPage.pageIndex)
                    }
                    if let memImage {
                        return MosaicRenderer.makeThumbnail(from: memImage)
                    }
                    if let url {
                        return MosaicRenderer.makeThumbnail(from: url)
                    }
                    return nil
                }.value

                if Task.isCancelled { return }
                guard let self,
                      self.queue.indices.contains(index),
                      self.queue[index].id == itemID else { continue }
                if let thumb {
                    self.queue[index].thumbnail = thumb
                }
            }
        }
    }

    public func selectItem(at index: Int) {
        guard queue.indices.contains(index), index != currentIndex else { return }
        if isCropping { cancelCrop() }
        suggestions = nil
        syncCurrentQueueItem(resetExportedIfChanged: false)
        currentIndex = index
        activateItem(at: index)
        startImagePreloading(around: index)
    }

    public func selectPrevious() {
        guard canSelectPrevious else { return }
        selectItem(at: currentIndex - 1)
    }

    public func selectNext() {
        guard canSelectNext else { return }
        selectItem(at: currentIndex + 1)
    }

    public func removeItem(at index: Int) {
        guard queue.indices.contains(index) else { return }
        if queue.count == 1 {
            closeAllImages()
            return
        }

        let removed = queue[index]
        if suggestions?.itemID == removed.id { suggestions = nil }
        preparedImageCache.removeValue(forKey: removed.id)

        if index == currentIndex {
            syncCurrentQueueItem(resetExportedIfChanged: false)
        }

        let wasCurrent = index == currentIndex
        queue.remove(at: index)

        if index < currentIndex {
            currentIndex -= 1
        } else if currentIndex >= queue.count {
            currentIndex = queue.count - 1
        }

        if wasCurrent {
            isCropping = false
            cropBackup = nil
            activateItem(at: currentIndex)
            startImagePreloading(around: currentIndex)
        }
        PDFDocumentStore.shared.retain(only: Set(queue.compactMap { $0.pdfPage?.documentID }))
        showToast("已从列表移除")
    }

    public func nextUnexportedIndex(after index: Int) -> Int? {
        guard queue.count > 1 else { return nil }
        for idx in (index + 1)..<queue.count where !queue[idx].isExported {
            return idx
        }
        for idx in 0..<index where !queue[idx].isExported {
            return idx
        }
        return nil
    }

    private func activateItem(at index: Int) {
        guard queue.indices.contains(index) else { return }
        let item = queue[index]
        do {
            let entry: PreparedImageEntry
            if let cached = preparedImageCache[item.id], cached.rotationQuarterTurns == item.rotationQuarterTurns {
                entry = cached
            } else {
                entry = try Self.prepare(item)
            }
            cachePreparedEntry(entry, for: item.id)
            applyPreparedEntry(entry, item: item)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    nonisolated private static func prepare(_ item: MosaicQueueItem) throws -> PreparedImageEntry {
        let raw = try loadSourceImage(for: item)
        return PreparedImageEntry(original: MosaicRenderer.rotateImage(raw, quarterTurns: item.rotationQuarterTurns),
                                  rotationQuarterTurns: item.rotationQuarterTurns)
    }

    /// The item's pixels before rotation: the decoded image, or the PDF page rendered now.
    nonisolated private static func loadSourceImage(for item: MosaicQueueItem) throws -> CGImage {
        if let page = item.pdfPage {
            guard let rendered = PDFDocumentStore.shared.renderPage(documentID: page.documentID, index: page.pageIndex) else {
                throw MosaicRenderError.invalidImageFile
            }
            return rendered
        }
        if let inMemory = item.inMemoryImage {
            return inMemory
        }
        if let url = item.sourceURL {
            return try MosaicRenderer.loadOrientedImage(from: url)
        }
        throw MosaicRenderError.invalidImageFile
    }

    private func neighbors(of index: Int) -> [MosaicQueueItem] {
        [index + 1, index - 1].compactMap { queue.indices.contains($0) ? queue[$0] : nil }
    }

    private func startImagePreloading(around centerIndex: Int) {
        preloadTask?.cancel()
        let candidates = neighbors(of: centerIndex).filter { preparedImageCache[$0.id] == nil }
        guard !candidates.isEmpty, (currentEntry?.byteCount ?? 0) < preparedImageBudget else { return }
        preloadTask = Task { @MainActor [weak self] in
            for item in candidates {
                guard !Task.isCancelled else { return }
                let entry = await Task.detached(priority: .utility) { try? Self.prepare(item) }.value
                guard !Task.isCancelled, let self, self.currentIndex == centerIndex,
                      self.preparedImageCache[item.id] == nil, let entry else { continue }
                self.cachePreparedEntry(entry, for: item.id)
            }
        }
    }

    /// Keep only adjacent decoded images that fit beside the current one.
    /// An unusually long document can use the entire budget by itself.
    private func cachePreparedEntry(_ entry: PreparedImageEntry, for id: UUID) {
        preparedImageCache[id] = entry
        guard let activeID = currentItem?.id else { return }
        var budget = preparedImageBudget - (preparedImageCache[activeID]?.byteCount ?? 0)
        var keep: Set<UUID> = [activeID]
        for item in neighbors(of: currentIndex) {
            if let adjacent = preparedImageCache[item.id], adjacent.byteCount <= budget {
                budget -= adjacent.byteCount
                keep.insert(item.id)
            }
        }
        preparedImageCache = preparedImageCache.filter { keep.contains($0.key) }
    }

    private func clearPreparedImageCache() {
        preparedImageCache.removeAll()
    }

    private func applyPreparedEntry(_ entry: PreparedImageEntry, item: MosaicQueueItem) {
        self.originalImage = entry.original
        self.sourceURL = item.sourceURL
        self.fileName = item.fileName
        self.isRenamingTitle = false
        self.isEditingBrushSize = false
        self.isComparingOriginal = false
        self.isFilmstripExpandedWhileZoomed = false
        self.granularity = item.granularity
        self.effectStyle = item.effectStyle
        self.cropRect = item.cropRect
        self.rotationQuarterTurns = item.rotationQuarterTurns
        self.draftCropRect = item.cropRect
        self.strokes = item.strokes
        self.redoStack = item.redoStack
        self.zoomMode = .fit
        self.errorMessage = nil
        self.maskRevision += 1
    }

    private func syncCurrentQueueItem(resetExportedIfChanged: Bool = true) {
        guard queue.indices.contains(currentIndex) else { return }
        queue[currentIndex].strokes = strokes
        queue[currentIndex].redoStack = redoStack
        queue[currentIndex].granularity = granularity
        queue[currentIndex].effectStyle = effectStyle
        queue[currentIndex].cropRect = cropRect
        queue[currentIndex].rotationQuarterTurns = rotationQuarterTurns
        if resetExportedIfChanged {
            queue[currentIndex].isExported = false
        }
    }

    @discardableResult
    public func pasteFromPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL], !urls.isEmpty {
            let imageURLs = MosaicRenderer.collectImageURLs(from: urls)
            if !imageURLs.isEmpty {
                appendImages(from: imageURLs)
                if imageURLs.count == 1 {
                    showToast("已导入粘贴的图片")
                }
                return true
            }
        }

        let preferredTypes: [(NSPasteboard.PasteboardType, String)] = [
            (.png, "png"),
            (.tiff, "png"),
            (NSPasteboard.PasteboardType("public.jpeg"), "jpg"),
            (NSPasteboard.PasteboardType("public.heic"), "heic")
        ]
        for (type, ext) in preferredTypes {
            if let data = pasteboard.data(forType: type),
               let cgImage = MosaicRenderer.loadOrientedImage(from: data) {
                let name = MosaicRenderer.resolvedImageFileName(suggestedName: nil, preferredExtension: ext)
                openCapturedImage(cgImage, fileName: name)
                showToast("已粘贴剪贴板图片")
                return true
            }
        }

        if let nsImage = NSImage(pasteboard: pasteboard),
           let cgImage = MosaicRenderer.normalizeImage(nsImage) {
            let name = MosaicRenderer.resolvedImageFileName(suggestedName: nil, preferredExtension: "png")
            openCapturedImage(cgImage, fileName: name)
            showToast("已粘贴剪贴板图片")
            return true
        }

        showToast("剪贴板中没有图片")
        return false
    }

    public func commitStroke(_ stroke: MosaicStroke) {
        guard !stroke.points.isEmpty || stroke.rect != nil else { return }
        guard stroke.tool != .eraser || !strokes.isEmpty else { return }
        restoreSnapshot = nil
        strokes.append(stroke)
        redoStack.removeAll()
        syncCurrentQueueItem()
    }

    /// One step back; strokes added together (one 自动识别 apply) go back together.
    public func undo() {
        guard suggestions == nil else { return }
        if let snapshot = pendingRestoreUndo {
            restoreSnapshot = nil
            applyEditState(
                strokes: snapshot.strokes,
                redoStack: snapshot.redoStack,
                cropRect: snapshot.cropRect,
                rotationQuarterTurns: snapshot.rotationQuarterTurns
            )
            showToast("已撤销复原")
            return
        }
        guard let last = strokes.popLast() else { return }
        redoStack.append(last)
        if let group = last.group {
            while let prev = strokes.last, prev.group == group {
                redoStack.append(strokes.removeLast())
            }
        }
        maskRevision += 1
        syncCurrentQueueItem()
    }

    public func redo() {
        guard suggestions == nil, let next = redoStack.popLast() else { return }
        strokes.append(next)
        if let group = next.group {
            while let following = redoStack.last, following.group == group {
                strokes.append(redoStack.removeLast())
            }
        }
        maskRevision += 1
        syncCurrentQueueItem()
    }

    /// 复原: back to the picture as it was opened — no masks, marks, crop or rotation.
    /// One 撤销 brings everything back.
    public func restoreOriginal() {
        guard canRestore, queue.indices.contains(currentIndex) else { return }
        restoreSnapshot = RestoreSnapshot(
            itemID: queue[currentIndex].id,
            strokes: strokes,
            redoStack: redoStack,
            cropRect: cropRect,
            rotationQuarterTurns: rotationQuarterTurns
        )
        applyEditState(strokes: [], redoStack: [], cropRect: .full, rotationQuarterTurns: 0)
        showToast("已恢复原图，可撤销")
    }

    /// Kept for the menu item and its shortcut.
    public func clearAll() {
        restoreOriginal()
    }

    private func applyEditState(
        strokes newStrokes: [MosaicStroke],
        redoStack newRedo: [MosaicStroke],
        cropRect newCrop: NormalizedCropRect,
        rotationQuarterTurns newRotation: Int
    ) {
        guard queue.indices.contains(currentIndex) else { return }
        let rotationChanged = newRotation != rotationQuarterTurns
        strokes = newStrokes
        redoStack = newRedo
        cropRect = newCrop
        draftCropRect = newCrop
        rotationQuarterTurns = newRotation
        queue[currentIndex].strokes = newStrokes
        queue[currentIndex].redoStack = newRedo
        queue[currentIndex].cropRect = newCrop
        queue[currentIndex].rotationQuarterTurns = newRotation
        if rotationChanged {
            // The picture is stored turned; prepare it again the right way round.
            preparedImageCache.removeValue(forKey: queue[currentIndex].id)
            activateItem(at: currentIndex)
            if let preview = originalImage {
                queue[currentIndex].thumbnail = MosaicRenderer.makeThumbnail(from: preview)
            }
        }
        maskRevision += 1
        zoomMode = .fit
        syncCurrentQueueItem()
    }

    public func closeAllImages() {
        guard hasImage || !queue.isEmpty else { return }
        thumbnailTask?.cancel()
        thumbnailTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        clearPreparedImageCache()
        PDFDocumentStore.shared.retain(only: [])
        suggestions = nil
        cancelBusyRequested = true
        busyMessage = nil
        originalImage = nil
        sourceURL = nil
        fileName = "猫猫藏藏"
        isRenamingTitle = false
        isEditingBrushSize = false
        isPointerOverFloatingControls = false
        isFilmstripExpandedWhileZoomed = false
        isCropping = false
        cropBackup = nil
        cropRect = .full
        draftCropRect = .full
        cropAspectPreset = .free
        rotationQuarterTurns = 0
        isComparingOriginal = false
        queue.removeAll()
        currentIndex = 0
        strokes.removeAll()
        redoStack.removeAll()
        zoomMode = .fit
        errorMessage = nil
        maskRevision += 1
    }

    public func setGranularity(_ newGranularity: MosaicGranularity) {
        guard granularity != newGranularity else { return }
        granularity = newGranularity
        syncCurrentQueueItem(resetExportedIfChanged: false)
        if suggestions != nil { maskRevision += 1 }
    }

    public func setEffectStyle(_ newStyle: MosaicEffectStyle) {
        guard effectStyle != newStyle else { return }
        effectStyle = newStyle
        syncCurrentQueueItem(resetExportedIfChanged: false)
        if suggestions != nil { maskRevision += 1 }
    }

    @discardableResult
    public func previewEffectImage(for spec: MosaicEffectSpec) -> CGImage? {
        if let existing = previewEffectImages[spec] { return existing }
        guard let originalImage, let preview,
              let generated = MosaicRenderer.makeEffectImage(
                from: preview.image, style: spec.style, granularity: spec.granularity,
                originalWidth: originalImage.width, originalHeight: originalImage.height, previewScale: preview.scale
              ) else { return nil }
        if let id = currentItem?.id, var entry = currentEntry {
            entry.effects[spec] = generated
            cachePreparedEntry(entry, for: id)
        }
        return generated
    }

    /// PDF pages keep their page size, so they are not cropped or rotated.
    public var canCrop: Bool {
        hasImage && currentPDFPage == nil && suggestions == nil && busyMessage == nil
    }

    public func beginCrop() {
        guard canCrop, !isCropping else { return }
        cropBackup = CropBackup(
            zoom: zoomMode,
            cropRect: cropRect,
            rotationQuarterTurns: rotationQuarterTurns,
            strokes: strokes,
            redoStack: redoStack
        )
        if !cropRect.isFull || (currentItem?.isScrollCapture != true &&
            (originalImage.map { CGFloat($0.height) <= CGFloat($0.width) * 2.5 } ?? true)) {
            zoomMode = .fit
        }
        cropViewport = nil
        draftCropRect = cropRect
        cropAspectPreset = .free
        isFilmstripExpandedWhileZoomed = false
        isCropping = true
    }

    public func setCropAspectPreset(_ preset: CropAspectPreset) {
        cropAspectPreset = preset
        guard let originalImage,
              let ratio = preset.targetAspectRatio(
                originalWidth: originalImage.width,
                originalHeight: originalImage.height
              ) else {
            return
        }
        draftCropRect = CanvasNavigationMath.fittedCropRect(
            within: preset == .original ? .full : (cropViewport ?? .full),
            aspectRatio: ratio,
            imageWidth: CGFloat(originalImage.width),
            imageHeight: CGFloat(originalImage.height)
        )
    }

    public enum PageCrop { case above, below, screen }

    public func cropPage(_ action: PageCrop) {
        guard isCropping, let view = cropViewport else { return }
        let draft = draftCropRect
        let top = action == .below ? draft.y + draft.height : view.y + view.height
        let bottom = action == .above ? draft.y : view.y
        // If a new boundary passes the old opposite edge, start a fresh range.
        let low = bottom < top ? bottom : (action == .above ? 0 : bottom)
        let high = bottom < top ? top : (action == .below ? 1 : top)
        cropAspectPreset = .free
        draftCropRect = action == .screen ? view : NormalizedCropRect(
            x: draft.x, y: low, width: draft.width, height: high - low)
    }

    public func resetDraftCrop() {
        draftCropRect = .full
        cropAspectPreset = .free
    }

    public func rotateClockwiseInCrop() {
        guard let originalImage else { return }
        let oldW = CGFloat(originalImage.width)
        let oldH = CGFloat(originalImage.height)

        func rotateStroke(_ stroke: MosaicStroke) -> MosaicStroke {
            let rotatedPoints = stroke.points.map {
                CanvasNavigationMath.rotatePointClockwise($0, originalWidth: oldW, originalHeight: oldH)
            }
            let rotatedRect = stroke.rect.map {
                CanvasNavigationMath.rotateRectClockwise($0, originalWidth: oldW, originalHeight: oldH)
            }
            return MosaicStroke(
                tool: stroke.tool,
                diameter: stroke.diameter,
                points: rotatedPoints,
                rect: rotatedRect,
                effectStyle: stroke.effectStyle,
                granularity: stroke.granularity,
                group: stroke.group
            )
        }

        strokes = strokes.map(rotateStroke)
        redoStack = redoStack.map(rotateStroke)
        draftCropRect = CanvasNavigationMath.rotateNormalizedCropClockwise(draftCropRect)
        rotationQuarterTurns = (rotationQuarterTurns + 1) % 4

        let rotatedOriginal = MosaicRenderer.rotateImage(originalImage, quarterTurns: 1)
        let entry = PreparedImageEntry(original: rotatedOriginal, rotationQuarterTurns: rotationQuarterTurns)
        self.originalImage = entry.original
        self.maskRevision += 1
        self.zoomMode = .fit

        if queue.indices.contains(currentIndex) {
            let itemID = queue[currentIndex].id
            cachePreparedEntry(entry, for: itemID)
            queue[currentIndex].thumbnail = MosaicRenderer.makeThumbnail(from: entry.original)
            syncCurrentQueueItem()
        }
    }

    public func applyCrop() {
        guard isCropping else { return }
        restoreSnapshot = nil
        let changed = draftCropRect != cropRect || cropBackup?.rotationQuarterTurns != rotationQuarterTurns
        cropRect = draftCropRect
        isCropping = false
        cropBackup = nil
        zoomMode = .fit
        syncCurrentQueueItem(resetExportedIfChanged: changed)
        showToast("已应用裁剪")
    }

    public func cancelCrop() {
        guard isCropping else { return }
        if let backup = cropBackup {
            cropRect = backup.cropRect
            strokes = backup.strokes
            redoStack = backup.redoStack
            let rotationChanged = rotationQuarterTurns != backup.rotationQuarterTurns
            rotationQuarterTurns = backup.rotationQuarterTurns
            if queue.indices.contains(currentIndex) {
                queue[currentIndex].cropRect = backup.cropRect
                queue[currentIndex].rotationQuarterTurns = backup.rotationQuarterTurns
                queue[currentIndex].strokes = backup.strokes
                queue[currentIndex].redoStack = backup.redoStack
                if rotationChanged {
                    preparedImageCache.removeValue(forKey: queue[currentIndex].id)
                    activateItem(at: currentIndex)
                    if let currentOrig = self.originalImage {
                        queue[currentIndex].thumbnail = MosaicRenderer.makeThumbnail(from: currentOrig)
                    }
                }
            }
            maskRevision += 1
        }
        zoomMode = cropBackup?.zoom ?? .fit
        cropBackup = nil
        isCropping = false
    }

    public func adjustBrushSize(by delta: CGFloat) {
        guard tool != .rectangle, delta != 0 else { return }
        inkPixels += delta < 0 ? -1 : 1
    }

    @discardableResult
    public func setBrushSize(fromInput text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = Double(trimmed),
              parsed.isFinite else {
            return false
        }
        let rounded = CGFloat(parsed.rounded())
        brushSize = rounded
        return true
    }

    public func zoomIn(currentScale: CGFloat) {
        let base = switch zoomMode {
        case .fit: currentScale
        case .custom(let value): value
        }
        zoomMode = .custom(min(8.0, base * 1.25))
    }

    public func zoomOut(currentScale: CGFloat) {
        let base = switch zoomMode {
        case .fit: currentScale
        case .custom(let value): value
        }
        zoomMode = .custom(max(0.1, base / 1.25))
    }

    public func zoomFit() {
        zoomMode = .fit
    }

    public func zoomActualSize() {
        zoomMode = .custom(1.0)
    }

    /// A pending privacy selection or streamed translation is for review only.
    public var canShareCurrentPage: Bool {
        hasImage && !isCropping && suggestions == nil && busyMessage == nil
            && (translationID == nil || translatedPage != nil)
    }

    public func renderFinalImage() -> CGImage? {
        guard suggestions == nil else { return nil }
        if translationID != nil { return translatedPage }
        guard let originalImage else { return nil }
        return MosaicRenderer.renderFinalImage(
            original: originalImage,
            strokes: strokes,
            granularity: granularity,
            style: effectStyle,
            cropRect: cropRect
        )
    }

    @discardableResult
    public func copyToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard let rendered = renderFinalImage(),
              let pngData = MosaicRenderer.encodeImage(rendered, format: .png, stripMetadata: true) else {
            return false
        }
        guard ImageClipboard.write(pngData, to: pasteboard) else { return false }
        showToast("已复制到剪贴板")
        return true
    }

    public func exportImage(to url: URL) throws {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf", let page = currentPDFPage {
            try exportPDF(documentID: page.documentID, to: url)
            return
        }
        guard let rendered = renderFinalImage() else {
            throw MosaicRenderError.failedToEncodeImage
        }
        let format: ExportFormat = (ext == "jpg" || ext == "jpeg") ? .jpeg : .png
        guard let data = MosaicRenderer.encodeImage(
            rendered,
            format: format,
            stripMetadata: stripExifOnExport || currentPDFPage != nil,
            sourceMetadataURL: currentPDFPage == nil ? sourceURL : nil
        ) else {
            throw MosaicRenderError.failedToEncodeImage
        }
        try data.write(to: url, options: .atomic)

        if queue.indices.contains(currentIndex) {
            queue[currentIndex].isExported = true
        }
        finishExport(done: currentPDFPage == nil ? "已导出图片" : "已导出当前页")
    }

    /// After an export: move on to the next item that still needs exporting.
    private func finishExport(done: String) {
        guard isMultiImageMode else {
            showToast(done)
            return
        }
        let doc = currentPDFPage?.documentID
        let next = nextUnexportedIndex(after: currentIndex).flatMap { idx -> Int? in
            // Pages of a PDF just exported as a whole are done too.
            if let doc, queue[idx].pdfPage?.documentID == doc { return nil }
            return idx
        }
        if let next {
            selectItem(at: next)
            showToast("\(done) · 下一项 (\(next + 1)/\(queue.count))")
        } else {
            showToast("\(done)（本批已全部完成）")
        }
    }

    /// The pages of one PDF in order, rasterised with their strokes, at their original size.
    private func renderedPDFPages(documentID: UUID) throws -> [(image: CGImage, size: CGSize)] {
        try queue.indices.filter { queue[$0].pdfPage?.documentID == documentID }.map { idx in
            let item = queue[idx]
            guard let page = item.pdfPage else { throw MosaicRenderError.failedToEncodeImage }
            let source: CGImage
            if idx == currentIndex, let originalImage {
                source = originalImage
            } else {
                source = try Self.loadSourceImage(for: item)
            }
            guard let rendered = MosaicRenderer.renderFinalImage(
                original: source,
                strokes: item.strokes,
                granularity: item.granularity,
                style: item.effectStyle
            ) else { throw MosaicRenderError.failedToEncodeImage }
            return (rendered, page.pageSize)
        }
    }

    /// Writes the whole PDF as pictures only, so masked text is gone from the file.
    public func exportPDF(documentID: UUID, to url: URL) throws {
        syncCurrentQueueItem(resetExportedIfChanged: false)
        let pages = try renderedPDFPages(documentID: documentID)
        guard !pages.isEmpty else { throw MosaicRenderError.failedToEncodeImage }
        try PDFSupport.writeImagePDF(pages: pages, to: url)
        for idx in queue.indices where queue[idx].pdfPage?.documentID == documentID {
            queue[idx].isExported = true
        }
        finishExport(done: "已导出 PDF（\(pages.count) 页）")
    }

    /// How many files a batch export writes: one per edited image, one per PDF with an edited page.
    public var batchExportCount: Int {
        var docs = Set<UUID>()
        var images = 0
        for item in queue where item.hasEdits {
            if let doc = item.pdfPage?.documentID { docs.insert(doc) } else { images += 1 }
        }
        return images + docs.count
    }

    @discardableResult
    public func batchExportModified(to directoryURL: URL, format: ExportFormat = .png) throws -> Int {
        syncCurrentQueueItem(resetExportedIfChanged: false)
        let editedIndices = queue.indices.filter { queue[$0].hasEdits }
        guard !editedIndices.isEmpty else {
            showToast("暂无已编辑的图片")
            return 0
        }

        let fm = FileManager.default
        var usedFileNames = Set<String>()
        var exportedCount = 0
        var exportedDocs = Set<UUID>()

        func outputURL(for item: MosaicQueueItem, ext: String) -> URL {
            let stem = ((item.fileName as NSString).deletingPathExtension).trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanStem = stem.isEmpty ? "cathide" : stem
            let outputBase = item.hasCustomFileName ? cleanStem : "\(cleanStem)_cathide"
            return uniqueOutputURL(
                in: directoryURL,
                baseName: outputBase,
                fileExtension: ext,
                usedNames: &usedFileNames,
                fileManager: fm
            )
        }

        for idx in editedIndices {
            let item = queue[idx]
            // An edited PDF is written whole, as one PDF.
            if let page = item.pdfPage {
                guard exportedDocs.insert(page.documentID).inserted else { continue }
                let pages = try renderedPDFPages(documentID: page.documentID)
                try PDFSupport.writeImagePDF(pages: pages, to: outputURL(for: item, ext: "pdf"))
                for j in queue.indices where queue[j].pdfPage?.documentID == page.documentID {
                    queue[j].isExported = true
                }
                exportedCount += 1
                continue
            }

            let sourceCG: CGImage
            if idx == currentIndex, let originalImage {
                sourceCG = originalImage
            } else {
                sourceCG = MosaicRenderer.rotateImage(try Self.loadSourceImage(for: item), quarterTurns: item.rotationQuarterTurns)
            }

            guard let rendered = MosaicRenderer.renderFinalImage(
                original: sourceCG,
                strokes: item.strokes,
                granularity: item.granularity,
                style: item.effectStyle,
                cropRect: item.cropRect
            ), let encoded = MosaicRenderer.encodeImage(
                rendered,
                format: format,
                stripMetadata: stripExifOnExport,
                sourceMetadataURL: item.sourceURL
            ) else {
                throw MosaicRenderError.failedToEncodeImage
            }

            try encoded.write(to: outputURL(for: item, ext: format.fileExtension), options: .atomic)
            queue[idx].isExported = true
            exportedCount += 1
        }

        showToast(exportedDocs.isEmpty ? "已批量导出 \(exportedCount) 张图片" : "已批量导出 \(exportedCount) 个文件")
        return exportedCount
    }

    private func uniqueOutputURL(
        in directory: URL,
        baseName: String,
        fileExtension: String,
        usedNames: inout Set<String>,
        fileManager: FileManager
    ) -> URL {
        var suffixIndex = 1
        while true {
            let candidateName = suffixIndex == 1
                ? "\(baseName).\(fileExtension)"
                : "\(baseName)_\(suffixIndex).\(fileExtension)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            if !usedNames.contains(candidateName) && !fileManager.fileExists(atPath: candidateURL.path) {
                usedNames.insert(candidateName)
                return candidateURL
            }
            suffixIndex += 1
        }
    }

    public func suggestedExportFileName(format: ExportFormat = .png) -> String {
        suggestedExportFileName(fileExtension: format.fileExtension, wholePDF: false)
    }

    /// `wholePDF`: the name for the PDF itself; otherwise a single page gets "_p3" added.
    public func suggestedExportFileName(fileExtension: String, wholePDF: Bool) -> String {
        let isCustom = queue.indices.contains(currentIndex) && queue[currentIndex].hasCustomFileName
        let rawBase = isCustom ? fileName : (sourceURL?.lastPathComponent ?? fileName)
        let stem = (rawBase as NSString).deletingPathExtension.trimmingCharacters(in: .whitespacesAndNewlines)
        var cleanBase = stem.isEmpty ? "cathide" : stem
        if !wholePDF, let page = pageNumber, page.total > 1 {
            cleanBase += "_p\(page.current)"
        }
        return isCustom
            ? "\(cleanBase).\(fileExtension)"
            : "\(cleanBase)_cathide.\(fileExtension)"
    }

    // MARK: - 自动识别

    public var canAutoDetect: Bool {
        hasImage && !isCropping && busyMessage == nil
    }

    /// Stops a long run (recognising the other pages of a PDF).
    public func cancelBusyWork() {
        cancelBusyRequested = true
    }

    /// Reads the current image and shows what looks sensitive as boxes to confirm.
    public func startAutoDetect() async {
        guard canAutoDetect, suggestions == nil, let image = originalImage,
              queue.indices.contains(currentIndex) else { return }
        let itemID = queue[currentIndex].id
        isComparingOriginal = false
        busyMessage = "正在识别敏感信息…"
        defer { busyMessage = nil }
        do {
            let found = try await DetectionService.shared.detect(in: image)
            guard queue.indices.contains(currentIndex), queue[currentIndex].id == itemID else { return }
            // Only what is inside the crop.
            let visible = cropRect.isFull
                ? CGRect(x: 0, y: 0, width: image.width, height: image.height)
                : cropRect.pixelRect(width: image.width, height: image.height)
            let list = found.filter { $0.rect.intersects(visible) }
            if list.isEmpty {
                showToast("未发现敏感信息")
            } else {
                suggestions = SuggestionSession(itemID: itemID, list: list, off: [], wholeDocument: true)
                maskRevision += 1
            }
        } catch {
            showToast("识别失败：\(error.localizedDescription)")
        }
    }

    public func toggleSuggestions(_ ids: [Int], on: Bool) {
        guard var session = suggestions else { return }
        for id in ids {
            if on { session.off.remove(id) } else { session.off.insert(id) }
        }
        suggestions = session
        maskRevision += 1
    }

    public func setSuggestionsWholeDocument(_ on: Bool) {
        suggestions?.wholeDocument = on
    }

    public func cancelSuggestions() {
        guard suggestions != nil else { return }
        suggestions = nil
        maskRevision += 1
    }

    /// Masks the selected boxes in one undo step. For a PDF with 全部页面 on, the other pages are
    /// recognised too and masked the same way (kinds switched off here are skipped there).
    public func applySuggestions() async {
        guard let session = suggestions, let image = originalImage,
              queue.indices.contains(currentIndex), queue[currentIndex].id == session.itemID else { return }
        let group = Int(Date().timeIntervalSince1970 * 1000) & 0x7FFF_FFFF
        let style = effectStyle
        let gran = granularity
        let add = session.list.filter { !session.off.contains($0.id) }.map {
            $0.stroke(imageWidth: image.width, imageHeight: image.height, style: style, granularity: gran, group: group)
        }
        suggestions = nil
        if !add.isEmpty {
            strokes.append(contentsOf: add)
            redoStack.removeAll()
            syncCurrentQueueItem()
        }
        maskRevision += 1

        let others = session.wholeDocument
            ? currentDocumentIndices.filter { $0 != currentIndex }.map { queue[$0] }
            : []
        guard !others.isEmpty else {
            if !add.isEmpty { showToast("已打码 \(add.count) 处，可撤销") }
            return
        }

        let skipped = Set(session.kinds.filter { k in session.list.allSatisfy { $0.kind != k || session.off.contains($0.id) } })
        cancelBusyRequested = false
        var pagesWithMasks = add.isEmpty ? 0 : 1
        var total = add.count
        var done = 0
        for item in others {
            if cancelBusyRequested { break }
            done += 1
            busyMessage = "正在识别其余页面 \(done)/\(others.count)…（Esc 停止）"
            let found: [PrivacySuggestion]
            let size: (Int, Int)
            do {
                let page = try await Task.detached(priority: .userInitiated) {
                    try Self.loadSourceImage(for: item)
                }.value
                found = try await DetectionService.shared.detect(in: page)
                size = (page.width, page.height)
            } catch {
                showToast("识别失败：\(error.localizedDescription)")
                break
            }
            guard let idx = queue.firstIndex(where: { $0.id == item.id }) else { continue }
            let pageStrokes = found.filter { !skipped.contains($0.kind) }.map {
                $0.stroke(imageWidth: size.0, imageHeight: size.1, style: style, granularity: gran, group: group)
            }
            guard !pageStrokes.isEmpty else { continue }
            queue[idx].strokes += pageStrokes
            queue[idx].redoStack.removeAll()
            queue[idx].isExported = false
            pagesWithMasks += 1
            total += pageStrokes.count
        }
        busyMessage = nil
        let stopped = cancelBusyRequested ? "已停止（识别了 \(done)/\(others.count) 页），" : ""
        cancelBusyRequested = false
        showToast(total > 0 ? "\(stopped)在 \(pagesWithMasks) 页中打码 \(total) 处，请核对" : "\(stopped)其余页面未发现敏感信息")
    }

    public func showToast(_ message: String) {
        toastTask?.cancel()
        toastMessage = message
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.0))
            guard !Task.isCancelled else { return }
            self?.toastMessage = nil
        }
    }
}
