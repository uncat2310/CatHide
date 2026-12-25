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
        if let id = currentItem?.id, var entry = currentEntry {
            entry.preview = pair
            cachePreparedEntry(entry, for: id)
        }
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
    private var detectionTask: Task<Void, Error>?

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
        let original: CGImage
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
    private let preloader = Preloader()

    /// A cancelled decode can finish, but fast page switches must not pile up
    /// multiple full-size image allocations in parallel.
    private actor Preloader {
        func load(_ item: MosaicQueueItem, pixelLimit: Int) -> PreparedImageEntry? {
            guard !Task.isCancelled else { return nil }
            return try? MosaicDocumentState.prepare(item, pixelLimit: pixelLimit)
        }
    }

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

    private func includedInBatch(_ index: Int) -> Bool {
        queue[index].hasEdits || (index == currentIndex && translatedPage != nil)
    }

    public var modifiedCount: Int {
        queue.indices.count(where: includedInBatch)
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
        !isCropping && suggestions == nil && (!strokes.isEmpty || pendingRestoreUndo != nil || currentItem?.crops.last != nil)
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
        !isCropping && suggestions == nil && (!redoStack.isEmpty || currentItem?.redoCrops.last != nil)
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

    public func loadImages(from urls: [URL]) { openURLs(urls, append: false) }

    public func appendImages(from urls: [URL]) { openURLs(urls, append: true) }

    /// Images become one item each; a PDF one item per page (after asking for its password).
    private func openURLs(_ urls: [URL], append: Bool) {
        let files = MosaicRenderer.collectImageURLs(from: urls)
        guard !files.isEmpty else {
            errorMessage = "未找到图片或 PDF"
            return
        }
        openFiles(files, append: append)
    }

    private func openFiles(_ fileURLs: [URL], append: Bool) {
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
        errorMessage = nil
        openItems(items, append: append && !queue.isEmpty)
        if !problems.isEmpty {
            if let errorMessage { problems.append(errorMessage) }
            errorMessage = problems.joined(separator: "\n")
        }
    }

    public func appendQueueItems(_ items: [MosaicQueueItem]) {
        openItems(items, append: !queue.isEmpty)
    }

    public func loadQueue(_ items: [MosaicQueueItem]) {
        openItems(items, append: false)
    }

    private func openItems(_ items: [MosaicQueueItem], append: Bool) {
        guard !items.isEmpty else { return }
        // Never attach the previous canvas to an unreadable file. Keep the
        // batch intact so a temporarily missing file can be retried.
        guard let (first, entry) = firstReadable(items, at: items.indices, cached: false) else {
            PDFDocumentStore.shared.retain(only: Set(queue.compactMap { $0.pdfPage?.documentID }))
            return
        }
        let offset = append ? queue.count : 0
        if append {
            if isCropping { cancelCrop() }
            syncCurrentQueueItem(resetExportedIfChanged: false)
            queue.append(contentsOf: items)
        } else {
            clearPreparedImageCache()
            PDFDocumentStore.shared.retain(only: Set(items.compactMap { $0.pdfPage?.documentID }))
            queue = items
        }
        activate(entry, at: offset + first)
        startThumbnailGeneration()
        if append {
            showToast(items.allSatisfy({ $0.pdfPage != nil }) ? "已追加 \(items.count) 页" : "已追加 \(items.count) 项")
            return
        }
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
        errorMessage = nil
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
        appendQueueItems([item])
    }

    private func startThumbnailGeneration() {
        thumbnailTask?.cancel()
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
                      self.queue[index].id == itemID, self.queue[index].thumbnail == nil else { continue }
                if let thumb {
                    self.queue[index].thumbnail = thumb
                }
            }
        }
    }

    public func selectItem(at index: Int) {
        guard queue.indices.contains(index), index != currentIndex,
              let (_, entry) = firstReadable(queue, at: [index]) else { return }
        if isCropping { cancelCrop() }
        suggestions = nil
        syncCurrentQueueItem(resetExportedIfChanged: false)
        activate(entry, at: index)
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
        if index == currentIndex {
            // Try the item to the right, then the preceding entries. If every
            // alternative failed, leave the only usable canvas in place.
            let count = queue.count
            let others = (1..<count).lazy.map { $0 < count - index ? index + $0 : count - 1 - $0 }
            guard let (next, entry) = firstReadable(queue, at: others) else { return }
            queue.remove(at: index)
            activate(entry, at: next > index ? next - 1 : next)
        } else {
            stopDetection()
            queue.remove(at: index)
            if index < currentIndex { currentIndex -= 1 }
            startImagePreloading(around: currentIndex)
        }
        preparedImageCache.removeValue(forKey: removed.id)
        startThumbnailGeneration()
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

    private func firstReadable(_ items: [MosaicQueueItem], at indices: some Sequence<Int>,
                               cached: Bool = true) -> (Int, PreparedImageEntry)? {
        errorMessage = nil
        for i in indices {
            let item = items[i]
            if cached, let entry = preparedImageCache[item.id],
               entry.rotationQuarterTurns == item.rotationQuarterTurns { return (i, entry) }
            do { return (i, try Self.prepare(item)) }
            catch { errorMessage = "\(item.fileName) 打开失败" }
        }
        return nil
    }

    private func activate(_ entry: PreparedImageEntry, at index: Int) {
        isCropping = false
        cropBackup = nil
        suggestions = nil
        currentIndex = index
        cachePreparedEntry(entry, for: queue[index].id)
        applyPreparedEntry(entry, item: queue[index])
        startImagePreloading(around: index)
    }

    nonisolated private static func prepare(_ item: MosaicQueueItem, pixelLimit: Int = .max) throws -> PreparedImageEntry {
        let turns = item.rotationQuarterTurns
        let image: CGImage?
        if let page = item.pdfPage {
            let size = PDFDocumentStore.pixelSize(forPageSize: page.pageSize)
            guard size.width * size.height <= pixelLimit else { throw MosaicRenderError.invalidImageFile }
            image = PDFDocumentStore.shared.renderPage(documentID: page.documentID, index: page.pageIndex)
                .flatMap { MosaicRenderer.rotated($0, quarterTurns: turns) }
        } else if let raw = item.inMemoryImage {
            guard raw.width <= pixelLimit / max(1, raw.height) else { throw MosaicRenderError.invalidImageFile }
            image = MosaicRenderer.rotated(raw, quarterTurns: turns)
        } else if let url = item.sourceURL {
            image = try MosaicRenderer.loadOrientedImage(from: url, pixelLimit: pixelLimit, quarterTurns: turns)
        } else {
            image = nil
        }
        guard let image else { throw MosaicRenderError.invalidImageFile }
        return PreparedImageEntry(original: image, rotationQuarterTurns: turns)
    }

    private func neighbors(of index: Int) -> [MosaicQueueItem] {
        [index + 1, index - 1].compactMap { queue.indices.contains($0) ? queue[$0] : nil }
    }

    private func startImagePreloading(around centerIndex: Int) {
        preloadTask?.cancel()
        let candidates = neighbors(of: centerIndex).filter { preparedImageCache[$0.id] == nil }
        guard !candidates.isEmpty else { return }
        preloadTask = Task(priority: .utility) { @MainActor [weak self, preloader] in
            for item in candidates {
                guard !Task.isCancelled, let self else { return }
                let used = preparedImageCache.values.reduce(0) { $0 + $1.byteCount }
                guard used < preparedImageBudget else { return }
                let limit = (preparedImageBudget - used) / 4
                guard let entry = await preloader.load(item, pixelLimit: limit),
                      !Task.isCancelled, currentIndex == centerIndex,
                      preparedImageCache[item.id] == nil else { continue }
                cachePreparedEntry(entry, for: item.id)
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
        stopDetection()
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
                let count = queue.count
                openFiles(imageURLs, append: true)
                guard queue.count > count else { return false }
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
        guard !isCropping, suggestions == nil else { return }
        guard !stroke.points.isEmpty || stroke.rect != nil else { return }
        guard stroke.tool != .eraser || !strokes.isEmpty else { return }
        strokes.append(stroke)
        commitMarks()
    }

    private func commitMarks() {
        restoreSnapshot = nil
        redoStack.removeAll()
        if currentItem?.redoCrops.last != nil { queue[currentIndex].redoCrops.removeAll() }
        syncCurrentQueueItem()
    }

    /// A failed rotation must leave the checkpoint and the previous stroke in place.
    private func stepCrop(forward: Bool) -> Bool {
        guard let next = forward ? currentItem?.redoCrops.last : currentItem?.crops.last,
              next.count == strokes.count else { return false }
        let previous = MosaicQueueItem.CropStep(count: strokes.count, rect: cropRect, turns: rotationQuarterTurns)
        let delta = next.turns - rotationQuarterTurns
        guard applyEditState(strokes: reoriented(strokes, by: delta), redoStack: reoriented(redoStack, by: delta),
                             cropRect: next.rect, rotationQuarterTurns: next.turns) else { return true }
        if forward {
            queue[currentIndex].redoCrops.removeLast()
            queue[currentIndex].crops.append(previous)
        } else {
            queue[currentIndex].crops.removeLast()
            queue[currentIndex].redoCrops.append(previous)
        }
        return true
    }

    /// One step back; strokes added together (one 自动识别 apply) go back together.
    public func undo() {
        guard canUndo else { return }
        if let snapshot = pendingRestoreUndo {
            guard applyEditState(
                strokes: snapshot.strokes,
                redoStack: snapshot.redoStack,
                cropRect: snapshot.cropRect,
                rotationQuarterTurns: snapshot.rotationQuarterTurns
            ) else { return }
            restoreSnapshot = nil
            showToast("已撤销复原")
            return
        }
        guard !stepCrop(forward: false), let last = strokes.popLast() else { return }
        redoStack.append(last)
        if let group = last.group {
            let floor = currentItem?.crops.last?.count ?? 0
            while strokes.count > floor, strokes.last?.group == group {
                redoStack.append(strokes.removeLast())
            }
        }
        maskRevision += 1
        syncCurrentQueueItem()
    }

    public func redo() {
        guard canRedo, !stepCrop(forward: true), let next = redoStack.popLast() else { return }
        strokes.append(next)
        if let group = next.group {
            let ceiling = currentItem?.redoCrops.last?.count ?? Int.max
            while strokes.count < ceiling, redoStack.last?.group == group {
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
        let snapshot = RestoreSnapshot(
            itemID: queue[currentIndex].id,
            strokes: strokes,
            redoStack: redoStack,
            cropRect: cropRect,
            rotationQuarterTurns: rotationQuarterTurns
        )
        guard applyEditState(strokes: [], redoStack: [], cropRect: .full, rotationQuarterTurns: 0) else { return }
        queue[currentIndex].crops.removeAll()
        queue[currentIndex].redoCrops.removeAll()
        restoreSnapshot = snapshot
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
    ) -> Bool {
        guard queue.indices.contains(currentIndex), let originalImage else { return false }
        if newRotation != rotationQuarterTurns {
            guard let rotated = MosaicRenderer.rotated(originalImage, quarterTurns: newRotation - rotationQuarterTurns) else {
                errorMessage = "无法旋转图片"
                return false
            }
            setOrientation(rotated, turns: newRotation)
        }
        strokes = newStrokes
        redoStack = newRedo
        cropRect = newCrop
        draftCropRect = newCrop
        maskRevision += 1
        zoomMode = .fit
        syncCurrentQueueItem()
        return true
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
        stopDetection()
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
        restoreSnapshot = nil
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
        guard canCrop, !isCropping, let originalImage else { return }
        cropBackup = CropBackup(
            original: originalImage,
            zoom: zoomMode,
            cropRect: cropRect,
            rotationQuarterTurns: rotationQuarterTurns,
            strokes: strokes,
            redoStack: redoStack
        )
        if !cropRect.isFull || (currentItem?.isScrollCapture != true &&
            CGFloat(originalImage.height) <= CGFloat(originalImage.width) * 2.5) {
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

    private func reoriented(_ list: [MosaicStroke], by turns: Int) -> [MosaicStroke] {
        guard turns != 0, !list.isEmpty, let originalImage else { return list }
        let transform = CanvasNavigationMath.rotation(turns, width: CGFloat(originalImage.width),
                                                       height: CGFloat(originalImage.height))
        return list.map { stroke in
            MosaicStroke(tool: stroke.tool, diameter: stroke.diameter,
                         points: stroke.points.map { $0.applying(transform) }, rect: stroke.rect?.applying(transform),
                         effectStyle: stroke.effectStyle, granularity: stroke.granularity,
                         group: stroke.group, color: stroke.color)
        }
    }

    public func rotateClockwiseInCrop() {
        guard isCropping, let originalImage else { return }
        let turns = (rotationQuarterTurns + 1) % 4
        let source = cropBackup?.original ?? originalImage
        let delta = turns - (cropBackup?.rotationQuarterTurns ?? rotationQuarterTurns)
        guard let rotated = MosaicRenderer.rotated(source, quarterTurns: delta) else {
            errorMessage = "无法旋转图片"
            return
        }
        strokes = reoriented(strokes, by: 1)
        redoStack = reoriented(redoStack, by: 1)
        draftCropRect = CanvasNavigationMath.rotateNormalizedCropClockwise(draftCropRect)
        setOrientation(rotated, turns: turns)
        maskRevision += 1
        zoomMode = .fit
    }

    private func setOrientation(_ image: CGImage, turns: Int) {
        rotationQuarterTurns = turns
        originalImage = image
        if let id = currentItem?.id {
            cachePreparedEntry(PreparedImageEntry(original: image, rotationQuarterTurns: turns), for: id)
            if !isCropping { queue[currentIndex].thumbnail = MosaicRenderer.makeThumbnail(from: image) }
        }
    }

    public func applyCrop() {
        guard isCropping else { return }
        let rotated = cropBackup?.rotationQuarterTurns != rotationQuarterTurns
        let changed = draftCropRect != cropRect || rotated
        if changed, let backup = cropBackup, queue.indices.contains(currentIndex) {
            restoreSnapshot = nil
            queue[currentIndex].crops.append(.init(count: backup.strokes.count, rect: backup.cropRect,
                                                   turns: backup.rotationQuarterTurns))
            queue[currentIndex].redoCrops.removeAll()
        }
        if rotated, let originalImage, queue.indices.contains(currentIndex) {
            queue[currentIndex].thumbnail = MosaicRenderer.makeThumbnail(from: originalImage)
        }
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
            draftCropRect = backup.cropRect
            if rotationQuarterTurns != backup.rotationQuarterTurns {
                setOrientation(backup.original, turns: backup.rotationQuarterTurns)
            }
            syncCurrentQueueItem(resetExportedIfChanged: false)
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
        guard canShareCurrentPage else { return nil }
        if let translatedPage { return translatedPage }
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
        if currentPDFPage != nil { showToast("已导出当前页") }
        else { finishExport(done: "已导出图片") }
    }

    /// After an export: move on to the next item that still needs exporting.
    private func finishExport(done: String) {
        guard isMultiImageMode else {
            showToast(done)
            return
        }
        if let next = nextUnexportedIndex(after: currentIndex) {
            selectItem(at: next)
            showToast(currentIndex == next ? "\(done) · 下一项 (\(next + 1)/\(queue.count))" : done)
        } else {
            showToast("\(done)（本批已全部完成）")
        }
    }

    /// Both exports stream the document, including untouched pages, in queue order.
    @discardableResult
    private func writePDF(_ documentID: UUID, to url: URL) throws -> Int {
        let indices = queue.indices.filter { queue[$0].pdfPage?.documentID == documentID }
        try PDFSupport.writeImagePDF(count: indices.count, to: url) { offset in
            let idx = indices[offset]
            let item = queue[idx]
            guard let page = item.pdfPage else { throw MosaicRenderError.failedToEncodeImage }
            return (try renderedPage(at: idx), page.pageSize)
        }
        for idx in indices { queue[idx].isExported = true }
        return indices.count
    }

    /// The active page includes the current translation. An unfinished
    /// preview may never silently fall back to the untranslated source.
    private func renderedPage(at index: Int) throws -> CGImage {
        if index == currentIndex {
            guard let image = renderFinalImage() else { throw MosaicRenderError.failedToEncodeImage }
            return image
        }
        let item = queue[index]
        let source: CGImage
        if let cached = preparedImageCache[item.id], cached.rotationQuarterTurns == item.rotationQuarterTurns {
            source = cached.original
        } else {
            source = try Self.prepare(item).original
        }
        guard let image = MosaicRenderer.renderFinalImage(
            original: source, strokes: item.strokes, granularity: item.granularity,
            style: item.effectStyle, cropRect: item.cropRect
        ) else { throw MosaicRenderError.failedToEncodeImage }
        return image
    }

    /// Writes the whole PDF as pictures only, so masked text is gone from the file.
    public func exportPDF(documentID: UUID, to url: URL) throws {
        guard canShareCurrentPage else { throw MosaicRenderError.failedToEncodeImage }
        syncCurrentQueueItem(resetExportedIfChanged: false)
        let count = try writePDF(documentID, to: url)
        finishExport(done: "已导出 PDF（\(count) 页）")
    }

    /// How many files a batch export writes: one per edited image, one per PDF with an edited page.
    public var batchExportCount: Int {
        var docs = Set<UUID>()
        var images = 0
        for index in queue.indices where includedInBatch(index) {
            if let doc = queue[index].pdfPage?.documentID { docs.insert(doc) } else { images += 1 }
        }
        return images + docs.count
    }

    @discardableResult
    public func batchExportModified(to directoryURL: URL, format: ExportFormat = .png) throws -> Int {
        guard canShareCurrentPage else { throw MosaicRenderError.failedToEncodeImage }
        syncCurrentQueueItem(resetExportedIfChanged: false)
        let editedIndices = queue.indices.filter(includedInBatch)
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
                try writePDF(page.documentID, to: outputURL(for: item, ext: "pdf"))
                exportedCount += 1
                continue
            }

            let rendered = try renderedPage(at: idx)
            guard let encoded = MosaicRenderer.encodeImage(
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

    /// Also cancel the OCR worker between tiles. A late result must not
    /// dismiss the progress indicator for a newly opened document.
    private func stopDetection() {
        detectionTask?.cancel()
        detectionTask = nil
        busyMessage = nil
    }

    public func cancelBusyWork() {
        guard detectionTask != nil else { return }
        stopDetection()
        showToast("已停止识别")
    }

    private func recognize(_ message: String, work: @escaping @MainActor () async throws -> Void) async {
        busyMessage = message
        let job = Task {
            try Task.checkCancellation()
            try await work()
        }
        detectionTask = job
        let result = await withTaskCancellationHandler {
            await job.result
        } onCancel: { job.cancel() }
        guard detectionTask == job else { return }
        stopDetection()
        if case .failure(let error) = result, !(error is CancellationError) {
            errorMessage = error.localizedDescription
        }
    }

    /// Reads the current image and shows what looks sensitive as boxes to confirm.
    public func startAutoDetect() async {
        guard canAutoDetect, suggestions == nil, let image = originalImage,
              let itemID = currentItem?.id else { return }
        isComparingOriginal = false
        await recognize("正在识别敏感信息…") { [self] in
            let found = try await DetectionService.shared.detect(in: image)
            try Task.checkCancellation()
            guard currentItem?.id == itemID else { return }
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
            commitMarks()
        }
        maskRevision += 1

        let pages = session.wholeDocument ? currentDocumentIndices : []
        guard pages.count > 1 else {
            if !add.isEmpty { showToast("已打码 \(add.count) 处，可撤销") }
            return
        }

        let skipped = Set(session.kinds.filter { k in session.list.allSatisfy { $0.kind != k || session.off.contains($0.id) } })
        await recognize("正在识别其余页面…") { [self] in
            var pagesWithMasks = add.isEmpty ? 0 : 1
            var total = add.count
            for (position, index) in pages.enumerated() where index != currentIndex {
                try Task.checkCancellation()
                let item = queue[index]
                busyMessage = "正在识别第 \(position + 1)/\(pages.count) 页（Esc 停止）"
                do {
                    let page = try await Task.detached(priority: .userInitiated) {
                        try Self.prepare(item).original
                    }.value
                    try Task.checkCancellation()
                    let found = try await DetectionService.shared.detect(in: page)
                    try Task.checkCancellation()
                    guard queue.indices.contains(index), queue[index].id == item.id else { return }
                    let masks = found.filter { !skipped.contains($0.kind) }.map {
                        $0.stroke(imageWidth: page.width, imageHeight: page.height, style: style, granularity: gran, group: group)
                    }
                    guard !masks.isEmpty else { continue }
                    queue[index].strokes += masks
                    queue[index].redoStack.removeAll()
                    queue[index].redoCrops.removeAll()
                    queue[index].isExported = false
                    pagesWithMasks += 1
                    total += masks.count
                } catch {
                    try Task.checkCancellation()
                    errorMessage = "第 \(position + 1) 页识别失败，已停止。请核对未处理的页面。"
                    return
                }
            }
            showToast(total > 0 ? "已在 \(pagesWithMasks) 页打码 \(total) 处，请核对" : "其余页面未发现敏感信息")
        }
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
