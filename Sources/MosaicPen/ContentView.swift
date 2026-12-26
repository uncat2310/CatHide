import AppKit
import KeyboardShortcuts
import MosaicCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var translation: InlineTranslation?
    @State private var compactTools = false
    @State private var showCompressSheet = false
    @Bindable var state: MosaicDocumentState
    var shortcutStore: ShortcutStore
    @AppStorage("catHide.suppressLaunchGuide") private var suppressLaunchGuide = true
    @AppStorage("catHide.appearance") private var appearanceRawValue = AppAppearance.system.rawValue
    @AppStorage("catHide.lastExportFormat") private var lastExportFormatRaw = ExportFormat.png.rawValue
    @State private var isReading = false
    @State private var currentFitScale: CGFloat = 1.0
    @State private var isDropTargeted = false
    @State private var showGuideSheet = false
    @State private var hasHandledInitialAppear = false
    @State private var isHoveringBottomControls = false
    @State private var isScrubbingZoom = false

    @State private var showUnsavedCloseAlert = false
    @State private var showDropChoiceDialog = false
    @State private var pendingDropURLs: [URL] = []
    @State private var pendingDropItems: [MosaicQueueItem] = []

    private static let lastExportDirectoryKey = "catHide.lastExportDirectory"

    private var preferredExportFormat: ExportFormat {
        ExportFormat(rawValue: lastExportFormatRaw) ?? .png
    }

    private var zoomLabel: String {
        switch state.zoomMode {
        case .fit:
            return isReading ? "适宽" : "适应"
        case .custom(let value):
            return "\(Int((value * 100).rounded()))%"
        }
    }

    private var currentDisplayedScale: CGFloat {
        switch state.zoomMode {
        case .fit:
            return currentFitScale
        case .custom(let value):
            return value
        }
    }

    private var isZoomedBeyondFit: Bool {
        state.isMultiImageMode
            && !state.isCropping
            && state.zoomMode != .fit
            && currentDisplayedScale > currentFitScale * 1.04
    }

    private var showsExpandedFilmstrip: Bool {
        state.isMultiImageMode && !state.isCropping && (!isZoomedBeyondFit || state.isFilmstripExpandedWhileZoomed)
    }

    @State private var sideTool: Feature?
    @State private var sideImage: CGImage?
    @State private var sampler: PaletteSelection?

    private func closeSideTool() {
        sideTool = nil
        sideImage = nil
        sampler = nil
    }

    private func toggleSideTool(_ feature: Feature) {
        if feature == .palette, sampler?.picking == true { sampler?.picking = false; return }
        if sideTool == feature { closeSideTool(); return }
        guard state.busyMessage == nil, !state.isCropping, state.suggestions == nil else { return }
        state.endTranslationPreview()
        guard let image = state.renderFinalImage() else { return }
        sideImage = image
        sampler = feature == .palette ? PaletteSelection(image) : nil
        sideTool = feature
    }

    @ViewBuilder private var imageToolPanel: some View {
        if let sideTool, let sideImage {
            ImageToolPanel(image: sideImage, palette: sampler, useInk: { color in
                state.inkColor = .sampled(color.r * 65536 + color.g * 256 + color.b)
                if state.tool != .arrow { state.tool = .pen }
                closeSideTool()
            }, close: closeSideTool)
            .id(sideTool)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, showsExpandedFilmstrip ? 150 : 76)
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                if state.hasImage {
                    MosaicCanvasView(state: state, currentFitScale: $currentFitScale, isReading: $isReading, sampler: sampler)
                        .clipped()
                        .ignoresSafeArea(.container, edges: .top)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .overlay { imageToolPanel }
                } else {
                    emptyDropView
                        .ignoresSafeArea(.container, edges: .top)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Each toolbar has its own material. A shared glass container
                // joins adjacent controls as the filmstrip or a status appears.
                VStack(spacing: 2) {
                    if let busy = state.busyMessage {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(busy)
                                .font(.callout.weight(.medium))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .floatingGlassCapsule()
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if let toast = state.toastMessage {
                        Text(toast)
                            .font(.callout.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .floatingGlassCapsule()
                            .padding(.bottom, 8)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .allowsHitTesting(false)
                    }

                    if state.hasImage {
                        if state.isCropping {
                            floatingCropPill
                        } else if let session = state.suggestions {
                            SuggestionPill(state: state, session: session)
                        } else {
                            floatingControlPill
                        }
                    }

                    if state.isMultiImageMode && !state.isCropping {
                        if isZoomedBeyondFit && !state.isFilmstripExpandedWhileZoomed {
                            CollapsedFilmstripPill(positionText: state.queuePositionText) {
                                withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                    state.isFilmstripExpandedWhileZoomed = true
                                }
                            }
                            .padding(.top, 6)
                            .transition(.scale(scale: 0.9).combined(with: .opacity))
                        } else {
                            FilmstripBarView(
                                state: state,
                                shortcutStore: shortcutStore,
                                onAdd: { openImagePanel() },
                                onCollapse: isZoomedBeyondFit ? {
                                    withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                                        state.isFilmstripExpandedWhileZoomed = false
                                    }
                                } : nil
                            )
                            .padding(.top, 10)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                }
                .padding(.horizontal, compactTools ? 8 : 16)
                .padding(.bottom, showsExpandedFilmstrip ? 6 : (state.hasImage ? 14 : 24))
                .animation(.spring(response: 0.24, dampingFraction: 0.84), value: showsExpandedFilmstrip)
                .onHover { hovering in
                    isHoveringBottomControls = hovering
                    state.isPointerOverFloatingControls = hovering || isScrubbingZoom
                }
            }
            .overlay {
                if isDropTargeted && state.hasImage {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
                        .padding(12)
                        .allowsHitTesting(false)
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: state.toastMessage)
        .animation(.easeOut(duration: 0.18), value: state.busyMessage)
        .animation(.spring(response: 0.26, dampingFraction: 0.86), value: state.suggestions != nil)
        .onChange(of: state.currentItem?.id) { _, _ in closeSideTool() }
        .onChange(of: state.suggestions != nil) { _, active in if active { closeSideTool() } }
        .onReceive(NotificationCenter.default.publisher(for: .catHideSideTool)) { note in
            if (note.object as? MosaicDocumentState) === state, let feature = note.userInfo?["tool"] as? Feature {
                toggleSideTool(feature)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideToggleTranslation)) { note in
            if (note.object as? MosaicDocumentState) === state { toggleTranslation() }
        }
        .onChange(of: state.translationID) { _, id in
            if id == nil { translation?.cancel(); translation = nil }
        }
        .onDisappear {
            translation?.cancel()
            translation = nil
            state.endTranslationPreview()
        }
        .onChange(of: isZoomedBeyondFit) { _, zoomed in
            if !zoomed {
                state.isFilmstripExpandedWhileZoomed = false
            }
        }
        .onChange(of: state.isCropping) { _, cropping in
            if cropping {
                closeSideTool()
                state.isFilmstripExpandedWhileZoomed = false
                state.isComparingOriginal = false
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 944 } action: { compactTools = $0 }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            state.isComparingOriginal = false
        }
    }

    var body: some View {
        workspace
        .navigationTitle("")
        .toolbar {
            if state.hasImage {
                ToolbarItemGroup(placement: .navigation) {
                    Button {
                        requestCloseToHome()
                    } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                    .help("关闭全部并返回首页" + shortcutStore.combo(for: .closeToHome).hintSuffix)

                    Button {
                        openImagePanel()
                    } label: {
                        Image(systemName: "folder")
                            .accessibilityLabel("打开")
                    }
                    .disabled(state.isCropping)
                    .help("打开图片、PDF 或文件夹" + shortcutStore.combo(for: .openImage).hintSuffix)
                }
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .navigation)
                }
                ToolbarItemGroup(placement: .navigation) {
                    Button("复制图片", systemImage: "square.on.square") {
                        if !state.copyToPasteboard() { state.showToast("无法复制图片，请重试") }
                    }
                    .disabled(!state.canShareCurrentPage)
                    .help("复制图片" + shortcutStore.combo(for: .copyResult).hintSuffix)

                    Menu {
                        Button(state.currentPDFPage == nil ? "导出图片…" : "导出 PDF…",
                               systemImage: state.currentPDFPage == nil ? "photo" : "doc.richtext",
                               action: saveImagePanel)
                            .applyShortcut(shortcutStore.combo(for: .exportCurrent))
                        if state.isMultiImageMode {
                            Button(state.batchExportCount == 0 ? "批量导出…" : "批量导出（\(state.batchExportCount)）…",
                                   systemImage: "square.stack", action: batchExportPanel)
                                .applyShortcut(shortcutStore.combo(for: .batchExport))
                                .disabled(state.batchExportCount == 0)
                        }
                        Button("智能压缩…", systemImage: "arrow.down.right.and.arrow.up.left") {
                            showCompressSheet = true
                        }
                        .applyShortcut(shortcutStore.combo(for: .smartCompress))
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .imageScale(.large)
                            .offset(y: -1)
                            .accessibilityLabel("导出")
                    }
                    .menuIndicator(.hidden)
                    .disabled(!state.canShareCurrentPage)
                    .help("导出" + shortcutStore.combo(for: .exportCurrent).hintSuffix)
                    AppearanceToggleButton(state: state, appearanceRawValue: $appearanceRawValue)
                }

                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.flexible, placement: .primaryAction)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        state.undo()
                    } label: {
                        Label("撤销", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(state.isCropping || !state.canUndo)
                    .help("撤销" + shortcutStore.combo(for: .undo).hintSuffix)

                    Button {
                        state.redo()
                    } label: {
                        Label("重做", systemImage: "arrow.uturn.forward")
                    }
                    .disabled(state.isCropping || !state.canRedo)
                    .help("重做" + shortcutStore.combo(for: .redo).hintSuffix)

                    Button {
                        state.restoreOriginal()
                    } label: {
                        Label("恢复原图", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!state.canRestore)
                    .help("恢复原图，可撤销" + shortcutStore.combo(for: .clearAll).hintSuffix)
                }

                // Keep history separate from image actions.
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        if state.suggestions != nil {
                            state.cancelSuggestions()
                        } else {
                            Task { await state.startAutoDetect() }
                        }
                    } label: {
                        Image(systemName: Feature.redact.icon)
                            .foregroundStyle(state.suggestions != nil ? Color.accentColor : Color.primary)
                            .accessibilityLabel(state.suggestions == nil ? Feature.redact.title : "取消自动打码")
                    }
                    .disabled(!state.canAutoDetect)
                    .help(state.suggestions != nil
                          ? "取消自动打码 (Esc)"
                          : Feature.redact.title + shortcutStore.combo(for: .autoDetect).hintSuffix)

                    imageAction(.ocr)
                    imageAction(.translate)
                    imageAction(.palette)
                    imageAction(.pin)
                }

                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        if state.isCropping {
                            state.cancelCrop()
                        } else {
                            state.beginCrop()
                        }
                    } label: {
                        Image(systemName: "crop")
                            .foregroundStyle(
                                (state.isCropping || !state.cropRect.isFull || state.rotationQuarterTurns != 0)
                                ? Color.accentColor
                                : Color.primary
                            )
                            .accessibilityLabel("裁剪")
                    }
                    .disabled(!state.canCrop && !state.isCropping)
                    .help(state.currentPDFPage != nil ? "PDF 不支持裁剪" : "裁剪与旋转" + shortcutStore.combo(for: .toggleCrop).hintSuffix)

                    CompareOriginalButton(state: state)
                }

            }

            if !state.hasImage {
                if #available(macOS 26.0, *) {
                    ToolbarSpacer(.flexible, placement: .primaryAction)
                }
                ToolbarItem(placement: .primaryAction) {
                    AppearanceToggleButton(state: state, appearanceRawValue: $appearanceRawValue)
                }
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .alert(
            "无法处理图片",
            isPresented: Binding(
                get: { state.errorMessage != nil },
                set: { if !$0 { state.errorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {
                state.errorMessage = nil
            }
        } message: {
            Text(state.errorMessage ?? "")
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideOpenImage)) { _ in
            openImagePanel()
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideExportImage)) { _ in
            if state.canShareCurrentPage {
                saveImagePanel()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideBatchExport)) { _ in
            if state.isMultiImageMode && state.canShareCurrentPage {
                batchExportPanel()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideRequestCloseToHome)) { _ in
            if state.hasImage {
                requestCloseToHome()
            }
        }
        .alert("有 \(state.unsavedCount) 项修改未导出", isPresented: $showUnsavedCloseAlert) {
            Button("丢弃修改并返回", role: .destructive) {
                state.closeAllImages()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("返回首页将丢失未导出的修改。")
        }
        .confirmationDialog("如何导入新文件？", isPresented: $showDropChoiceDialog, titleVisibility: .visible) {
            Button("追加") {
                commitPendingDrop(append: true)
            }
            Button("替换当前文件", role: .destructive) {
                commitPendingDrop(append: false)
            }
            Button("取消", role: .cancel) {
                pendingDropURLs.removeAll()
                pendingDropItems.removeAll()
            }
        } message: {
            if state.hasUnsavedChanges { Text("替换将丢失未导出的修改。") }
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideZoomIn)) { _ in
            if state.hasImage {
                state.zoomIn(currentScale: currentFitScale)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideZoomOut)) { _ in
            if state.hasImage {
                state.zoomOut(currentScale: currentFitScale)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .catHideShowGuide)) { _ in
            showGuideSheet = true
        }
        .modifier(SmartCompressHost(state: state, isPresented: $showCompressSheet))
        .onAppear {
            registerWindowActions()
            state.pdfPasswordProvider = { name, wrongBefore in
                PDFPasswordPrompt.ask(fileName: name, wrongBefore: wrongBefore)
            }
            guard !hasHandledInitialAppear else { return }
            hasHandledInitialAppear = true
            if !UserDefaults.standard.bool(forKey: WelcomeView.doneKey) {
                // First launch: the welcome window (with the permission step) replaces the guide.
                AppDelegate.showWelcome()
            } else if !suppressLaunchGuide {
                showGuideSheet = true
            }
        }
        .sheet(isPresented: $showGuideSheet) {
            GuideSheetView(
                shortcutStore: shortcutStore,
                suppressLaunchGuide: $suppressLaunchGuide,
                onClose: { showGuideSheet = false }
            )
        }
    }

    private func toggleTranslation() {
        closeSideTool()
        if state.translationID != nil {
            state.endTranslationPreview()
            return
        }
        guard !state.isCropping, state.suggestions == nil, state.busyMessage == nil,
              let image = state.renderFinalImage() else { return }
        let id = state.beginTranslationPreview()
        let model = InlineTranslation(image: image) { [weak state] output in
            state?.updateTranslationPreview(output, id: id)
        }
        model.showDraft = { [weak state] image in state?.updateTranslationDraft(image, id: id) }
        translation = model
        model.start()
    }

    private func imageAction(_ feature: Feature) -> some View {
        let shortcut = feature.editorAction.map { shortcutStore.combo(for: $0).hintSuffix } ?? ""
        return Button(feature.title, systemImage: feature.icon) {
            if feature == .translate { toggleTranslation(); return }
            if feature == .ocr || feature == .palette { toggleSideTool(feature); return }
            guard let image = state.renderFinalImage() else {
                state.showToast("无法读取当前图片，请重试")
                return
            }
            feature.open(image)
        }
        .disabled(feature == .pin ? !state.canShareCurrentPage :
                  (state.isCropping || state.suggestions != nil || state.busyMessage != nil))
        .help(feature == .translate && state.translationID != nil ? "关闭翻译" + shortcut : feature.title + shortcut)
        .foregroundStyle(sideTool == feature ? Color.accentColor : Color.primary)
        .accessibilityAddTraits(sideTool == feature || feature == .translate && state.translationID != nil ? .isSelected : [])
    }

    private var floatingControlPill: some View {
        HStack(spacing: 12) {
            if let translation, state.translationID != nil {
                EditorTranslationBar(model: translation, compare: state.isComparingOriginal) {
                    state.endTranslationPreview()
                }
                Button("精修译图", systemImage: "slider.horizontal.3") {
                    guard let image = state.translatedPage else { return }
                    state.openCapturedImage(image, fileName: "译图.png")
                }
                .buttonStyle(ToolButtonStyle(side: 42, text: true))
                .disabled(state.translatedPage == nil)
                .help("添加为新图，保留原图")
                .floatingGlassCapsule()
            } else {
                HStack(spacing: compactTools ? 8 : 12) {
                    LiquidGlassSegmentedControl(options: MosaicTool.allCases, selection: toolSelection) { tool in
                        HStack(spacing: 4) {
                            Image(systemName: tool.systemImage)
                                .font(.system(size: compactTools ? 15 : 13, weight: .medium))
                            if !compactTools { Text(tool.title) }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(tool.title)
                        .help(toolHelp(tool))
                    }
                    .frame(width: compactTools ? 160 : 286)

                    ToolDivider()

                    // Reserve the widest controls (sampled colour + curved arrow).
                    // The tool switcher and zoom controls stay under the pointer.
                    ZStack {
                        if state.tool.isAnnotation {
                            InkControls(state: state, compact: compactTools)
                                .transition(.blurReplace.combined(with: .scale(0.97, anchor: .leading)))
                        } else {
                            maskControls
                                .transition(.blurReplace.combined(with: .scale(0.97, anchor: .leading)))
                        }
                    }
                    .frame(width: compactTools ? 398 : 445)
                }
                .padding(.horizontal, 10)
                .frame(height: 48)
                .floatingGlassCapsule()
            }

            LiquidGlassZoomControl(
                zoomLabel: zoomLabel,
                fitTitle: isReading ? "适宽" : "适应窗口",
                shortcutStore: shortcutStore,
                currentDisplayScale: currentDisplayedScale,
                onZoomOut: { state.zoomOut(currentScale: currentFitScale) },
                onZoomFit: { state.zoomFit() },
                onZoomIn: { state.zoomIn(currentScale: currentFitScale) },
                onScrubZoom: { scale in state.zoomMode = .custom(scale) },
                onInteractionChanged: { active in
                    isScrubbingZoom = active
                    state.isPointerOverFloatingControls = isHoveringBottomControls || active
                }
            )
            .padding(.horizontal, 6)
            .frame(height: state.translationID == nil ? 48 : 42)
            .floatingGlassCapsule()
        }
        .transaction { if reduceMotion { $0.animation = nil } }
    }

    private func toolHelp(_ tool: MosaicTool) -> String {
        let action: AppShortcutAction = switch tool {
        case .mosaic: .toolMosaic
        case .rectangle: .toolRectangle
        case .eraser: .toolEraser
        case .pen: .toolPen
        case .arrow: .toolArrow
        }
        return tool.title + shortcutStore.combo(for: action).hintSuffix
    }

    /// Keep the controls in one place while the selected group changes.
    private var toolSelection: Binding<MosaicTool> {
        Binding(
            get: { state.tool },
            set: { newTool in
                if newTool.isAnnotation != state.tool.isAnnotation {
                    withAnimation(.smooth(duration: 0.32)) { state.tool = newTool }
                } else {
                    withAnimation(.smooth(duration: 0.2)) { state.tool = newTool }
                }
            }
        )
    }

    /// 笔刷 size and 打码 style, for the masking tools.
    private var maskControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if !compactTools {
                    Text(state.tool == .eraser ? "直径" : "笔刷").fixedSize().font(.callout.weight(.medium))
                }
                Circle()
                    .fill(state.tool == .eraser ? Color.primary.opacity(0.28) : Color.primary.opacity(0.85))
                    .overlay {
                        if state.tool == .eraser {
                            Circle().strokeBorder(Color.primary.opacity(0.85), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                        }
                    }
                    .frame(width: indicatorDiameter, height: indicatorDiameter)
                    .frame(width: 18, height: 18)

                // brushSize rounds to whole pixels. A stepped slider also draws 120 tick marks.
                Slider(value: $state.brushSize, in: MosaicDocumentState.minBrushSize...MosaicDocumentState.maxBrushSize)
                    .frame(width: compactTools ? 58 : 88)
                    .accessibilityLabel(state.tool == .eraser ? "橡皮擦直径" : "打码笔直径")
                    .accessibilityValue("\(Int(state.brushSize)) 像素")
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: state.adjustBrushSize(by: 1)
                        case .decrement: state.adjustBrushSize(by: -1)
                        @unknown default: break
                        }
                    }
                    .help("调整粗细（\(shortcutStore.combo(for: .brushSmaller).displayString) / \(shortcutStore.combo(for: .brushLarger).displayString)）")

                BrushSizeInputView(state: state)
            }
            .disabled(state.tool == .rectangle)
            .opacity(state.tool == .rectangle ? 0.45 : 1)
            ToolDivider()
            if state.tool == .eraser {
                BrushSamples(tool: .eraser, pixels: $state.inkPixels, side: compactTools ? 26 : 30, width: 214)
            } else {
                MaskEffectControls(state: state)
            }
        }
    }

    private var floatingCropPill: some View {
        HStack(spacing: 10) {
            if isReading {
                Button("裁掉上方") { state.cropPage(.above) }
                    .buttonStyle(ToolButtonStyle(text: true)).help("从当前视图顶部开始保留")
                Button("裁掉下方") { state.cropPage(.below) }
                    .buttonStyle(ToolButtonStyle(text: true)).help("保留到当前视图底部")
                Button("只留此屏") { state.cropPage(.screen) }
                    .buttonStyle(ToolButtonStyle(text: true)).help("选中当前可见区域")
                Menu(state.cropAspectPreset == .free ? "比例" : state.cropAspectPreset.title) {
                    ForEach(CropAspectPreset.allCases, id: \.self) { preset in
                        Button(preset.title) { state.setCropAspectPreset(preset) }
                    }
                }.menuStyle(.borderlessButton).fixedSize()
            } else {
                LiquidGlassSegmentedControl(
                    options: CropAspectPreset.allCases,
                    selection: Binding(
                        get: { state.cropAspectPreset },
                        set: { state.setCropAspectPreset($0) }
                    )
                ) { preset in
                    Text(preset.title)
                }
                .frame(width: 238)
            }
            ToolDivider()
            Button {
                state.rotateClockwiseInCrop()
            } label: {
                if isReading { Image(systemName: "rotate.right") }
                else { Label("旋转 90°", systemImage: "rotate.right") }
            }
                .accessibilityLabel("旋转 90°")
                .buttonStyle(ToolButtonStyle(text: !isReading))
                .help("顺时针旋转 90°")
            Button("还原") { state.resetDraftCrop() }
                .buttonStyle(ToolButtonStyle(text: true))
                .disabled(state.draftCropRect.isFull && state.cropAspectPreset == .free)
                .help("恢复完整裁剪范围")
            ToolDivider()
            Button("取消") { state.cancelCrop() }
                .buttonStyle(ToolButtonStyle(text: true))
                .keyboardShortcut(.cancelAction)
                .help("取消裁剪 (Esc)")
            Button("完成") { state.applyCrop() }
                .buttonStyle(ToolButtonStyle(primary: true, text: true))
                .keyboardShortcut(.defaultAction)
                .help("应用裁剪 (Return)")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .padding(.vertical, 6)
        .floatingGlassCapsule()
        .transaction { if reduceMotion { $0.animation = nil } }
    }

    private var indicatorDiameter: CGFloat {
        let ratio = (state.brushSize - MosaicDocumentState.minBrushSize)
            / (MosaicDocumentState.maxBrushSize - MosaicDocumentState.minBrushSize)
        return 6 + ratio * 11
    }

    private func homeAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .symbolRenderingMode(.monochrome)
                    .frame(width: 18, height: 18)
                    .accessibilityHidden(true)
                Text(title).font(.body.weight(.medium))
            }
            .frame(width: 94)
        }
        .buttonStyle(ToolButtonStyle(side: 38, text: true))
        .accessibilityLabel(title)
    }

    private var emptyDropView: some View {
        ZStack {
            Color(nsColor: .windowBackgroundColor)
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 112, height: 112)
                        .scaleEffect(isDropTargeted && !reduceMotion ? 1.06 : 1)
                        .accessibilityHidden(true)
                    Text(isDropTargeted ? "松开导入" : "猫猫藏藏")
                        .font(.largeTitle.bold())
                    Text("拖入图片、PDF 或文件夹")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 3) {
                    homeAction("打开", symbol: "folder") { openImagePanel() }
                        .help("打开图片、PDF 或文件夹" + shortcutStore.combo(for: .openImage).hintSuffix)
                    ToolDivider()
                    homeAction("粘贴", symbol: "clipboard") { state.pasteFromPasteboard() }
                        .help("从剪贴板粘贴" + shortcutStore.combo(for: .pasteImage).hintSuffix)
                    ToolDivider()
                    homeAction("截图", symbol: "camera") { ScreenshotController.shared.start() }
                        .help("截图、长截图或录屏 " + (KeyboardShortcuts.getShortcut(for: .screenshot)?.description ?? ""))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .floatingGlassCapsule()
                .accessibilityElement(children: .contain)
                .accessibilityLabel("开始操作")
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        Color.accentColor.opacity(0.68),
                        style: StrokeStyle(lineWidth: 2, dash: [8, 6])
                    )
                    .background(
                        Color.accentColor.opacity(0.045),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .padding(.top, 56)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.16), value: isDropTargeted)
    }

    /// Fallback for when the menu bar icon is off (it normally registers these).
    private func registerWindowActions() {
        let open = openWindow
        let settings = openSettings
        if AppDelegate.openMainWindowAction == nil {
            AppDelegate.openMainWindowAction = { open(id: "main") }
        }
        if AppDelegate.openSettingsAction == nil {
            AppDelegate.openSettingsAction = { settings() }
        }
        if AppDelegate.openWelcomeAction == nil {
            AppDelegate.openWelcomeAction = { open(id: WelcomeView.windowID) }
        }
    }

    private func openImagePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .pdf]
        panel.prompt = "打开"

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            if state.hasImage {
                state.appendImages(from: panel.urls)
            } else {
                state.loadImages(from: panel.urls)
            }
        }
    }

    private func requestCloseToHome() {
        if state.hasUnsavedChanges {
            showUnsavedCloseAlert = true
        } else {
            state.closeAllImages()
        }
    }

    private func commitPendingDrop(append: Bool) {
        if !pendingDropURLs.isEmpty {
            let urls = pendingDropURLs
            pendingDropURLs.removeAll()
            pendingDropItems.removeAll()
            if append {
                state.appendImages(from: urls)
            } else {
                state.loadImages(from: urls)
            }
        } else if !pendingDropItems.isEmpty {
            let items = pendingDropItems
            pendingDropURLs.removeAll()
            pendingDropItems.removeAll()
            if append {
                state.appendQueueItems(items)
            } else if items.count == 1, let single = items.first, let img = single.inMemoryImage {
                state.loadImage(img, fileName: single.fileName)
            } else {
                state.loadQueue(items)
            }
        }
    }

    private func rememberedExportDirectoryURL() -> URL? {
        guard let path = UserDefaults.standard.string(forKey: Self.lastExportDirectoryKey),
              FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func saveImagePanel() {
        if let page = state.currentPDFPage {
            savePDFPanel(page: page)
            return
        }
        let initialFormat = preferredExportFormat
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = initialFormat == .jpeg ? [.jpeg] : [.png]
        panel.directoryURL = rememberedExportDirectoryURL() ?? state.sourceURL?.deletingLastPathComponent()
        panel.nameFieldStringValue = state.suggestedExportFileName(format: initialFormat)
        panel.prompt = "导出"

        let formatAccessory = ExportFormatAccessoryController(initialFormat: initialFormat) { selectedFormat in
            lastExportFormatRaw = selectedFormat.rawValue
            panel.allowedContentTypes = selectedFormat == .jpeg ? [.jpeg] : [.png]
            let currentName = panel.nameFieldStringValue
            let baseName = (currentName as NSString).deletingPathExtension
            let cleanBase = baseName.isEmpty ? "cathide" : baseName
            panel.nameFieldStringValue = "\(cleanBase).\(selectedFormat.fileExtension)"
        }
        panel.accessoryView = formatAccessory.view

        finishExport(panel, retaining: formatAccessory)
    }

    /// A PDF exports whole (pictures only) or just the current page as PNG / JPEG.
    private func savePDFPanel(page: PDFPageRef) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = rememberedExportDirectoryURL() ?? page.url.deletingLastPathComponent()
        panel.nameFieldStringValue = state.suggestedExportFileName(fileExtension: "pdf", wholePDF: true)
        panel.prompt = "导出"
        panel.message = "导出后仅保留图像，文字无法选中或搜索。"

        let total = state.pageNumber?.total ?? 1
        let accessory = ExportFormatAccessoryController(pageCount: total) { choice in
            let stem = (panel.nameFieldStringValue as NSString).deletingPathExtension
            switch choice {
            case .wholePDF:
                panel.allowedContentTypes = [.pdf]
                panel.nameFieldStringValue = state.suggestedExportFileName(fileExtension: "pdf", wholePDF: true)
            case .pagePNG, .pageJPEG:
                let format: ExportFormat = choice == .pagePNG ? .png : .jpeg
                lastExportFormatRaw = format.rawValue
                panel.allowedContentTypes = [format == .png ? .png : .jpeg]
                let base = stem.isEmpty ? "cathide" : stem
                panel.nameFieldStringValue = base.contains("_p")
                    ? "\(base).\(format.fileExtension)"
                    : state.suggestedExportFileName(fileExtension: format.fileExtension, wholePDF: false)
            }
        }
        panel.accessoryView = accessory.view

        finishExport(panel, retaining: accessory)
    }

    // An AppKit control doesn't retain its target. Keep the format controller
    // alive for the entire modal panel, including the last format change.
    private func finishExport(_ panel: NSSavePanel, retaining controller: AnyObject) {
        guard withExtendedLifetime(controller, { panel.runModal() }) == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: Self.lastExportDirectoryKey)
        do {
            try state.exportImage(to: url)
        } catch {
            state.errorMessage = error.localizedDescription
        }
    }

    private func batchExportPanel() {
        guard state.modifiedCount > 0 else {
            state.showToast("暂无已编辑的图片")
            return
        }

        let initialFormat = preferredExportFormat
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = rememberedExportDirectoryURL() ?? state.sourceURL?.deletingLastPathComponent()
        panel.prompt = "导出到此文件夹"
        panel.message = "导出 \(state.batchExportCount) 个文件，PDF 仅保留图像。"

        var chosenFormat: ExportFormat = initialFormat
        let formatAccessory = ExportFormatAccessoryController(initialFormat: initialFormat) { selectedFormat in
            chosenFormat = selectedFormat
            lastExportFormatRaw = selectedFormat.rawValue
        }
        panel.accessoryView = formatAccessory.view

        if withExtendedLifetime(formatAccessory, { panel.runModal() }) == .OK, let directoryURL = panel.url {
            UserDefaults.standard.set(directoryURL.path, forKey: Self.lastExportDirectoryKey)
            do {
                try state.batchExportModified(to: directoryURL, format: chosenFormat)
            } catch {
                state.errorMessage = error.localizedDescription
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let imageProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard !fileProviders.isEmpty || !imageProviders.isEmpty else { return false }

        Task { @MainActor in
            var droppedURLs: [URL] = []
            for provider in fileProviders {
                if let url = await loadDroppedFileURL(from: provider) {
                    droppedURLs.append(url)
                }
            }
            if !droppedURLs.isEmpty {
                if state.hasImage {
                    pendingDropURLs = droppedURLs
                    pendingDropItems.removeAll()
                    showDropChoiceDialog = true
                } else {
                    state.loadImages(from: droppedURLs)
                }
                return
            }

            var loadedItems: [(image: CGImage, fileName: String)] = []
            for provider in imageProviders {
                if let resolved = await loadDroppedImage(from: provider) {
                    loadedItems.append(resolved)
                }
            }

            if !loadedItems.isEmpty {
                let queueItems = loadedItems.map { entry in
                    MosaicQueueItem(
                        fileName: entry.fileName,
                        granularity: state.granularity,
                        effectStyle: state.effectStyle,
                        inMemoryImage: entry.image,
                        thumbnail: MosaicRenderer.makeThumbnail(from: entry.image)
                    )
                }
                if state.hasImage {
                    pendingDropURLs.removeAll()
                    pendingDropItems = queueItems
                    showDropChoiceDialog = true
                } else if loadedItems.count == 1, let single = loadedItems.first {
                    state.loadImage(single.image, fileName: single.fileName)
                } else {
                    state.loadQueue(queueItems)
                }
            } else if !imageProviders.isEmpty {
                state.errorMessage = MosaicRenderError.invalidImageFile.localizedDescription
            }
        }
        return true
    }

    private func preferredExtension(for provider: NSItemProvider) -> String {
        let types = provider.registeredTypeIdentifiers
        if types.contains(UTType.jpeg.identifier) { return "jpg" }
        if types.contains(UTType.heic.identifier) { return "heic" }
        if types.contains(UTType.webP.identifier) { return "webp" }
        return "png"
    }

    private func loadDroppedFileURL(from provider: NSItemProvider) async -> URL? {
        let dataURL: URL? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                let parsed = data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                continuation.resume(returning: parsed)
            }
        }
        if let dataURL {
            return dataURL
        }

        return await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let parsed = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: parsed)
                } else if let str = item as? String {
                    let url = str.hasPrefix("file://") ? URL(string: str) : URL(fileURLWithPath: str)
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadDroppedImage(from provider: NSItemProvider) async -> (image: CGImage, fileName: String)? {
        let suggestedName = provider.suggestedName
        let fallbackExt = preferredExtension(for: provider)

        let fileResult: (CGImage, String)? = await withCheckedContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                guard let url,
                      let cgImage = try? MosaicRenderer.loadOrientedImage(from: url) else {
                    continuation.resume(returning: nil)
                    return
                }
                let name = MosaicRenderer.resolvedImageFileName(
                    suggestedName: suggestedName,
                    fileURL: url,
                    preferredExtension: fallbackExt
                )
                continuation.resume(returning: (cgImage, name))
            }
        }
        if let fileResult {
            return fileResult
        }

        return await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data,
                      let cgImage = MosaicRenderer.loadOrientedImage(from: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                let name = MosaicRenderer.resolvedImageFileName(
                    suggestedName: suggestedName,
                    fileURL: nil,
                    preferredExtension: fallbackExt
                )
                continuation.resume(returning: (cgImage, name))
            }
        }
    }
}

@MainActor
private final class ExportFormatAccessoryController: NSObject {
    let view: NSView
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let select: (Int) -> Void

    convenience init(initialFormat: ExportFormat, onFormatChanged: @escaping (ExportFormat) -> Void) {
        self.init(["PNG（无损）", "JPEG（体积小）"], selected: initialFormat == .jpeg ? 1 : 0) {
            onFormatChanged($0 == 1 ? .jpeg : .png)
        }
    }

    convenience init(pageCount: Int, onChange: @escaping (PDFExportChoice) -> Void) {
        self.init(["PDF（全部 \(pageCount) 页）", "PNG（仅当前页）", "JPEG（仅当前页）"], selected: 0) {
            onChange($0 == 1 ? .pagePNG : $0 == 2 ? .pageJPEG : .wholePDF)
        }
    }

    private init(_ titles: [String], selected: Int, select: @escaping (Int) -> Void) {
        self.select = select
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 36))
        let label = NSTextField(labelWithString: "导出格式：")
        label.translatesAutoresizingMaskIntoConstraints = false
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.addItems(withTitles: titles)
        popup.selectItem(at: selected)
        container.addSubview(label)
        container.addSubview(popup)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            popup.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8),
            popup.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            popup.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12)
        ])

        self.view = container
        super.init()

        popup.target = self
        popup.action = #selector(formatChanged)
    }

    @objc private func formatChanged() {
        select(popup.indexOfSelectedItem)
    }
}

private struct CollapsedFilmstripPill: View {
    let positionText: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "photo.stack")
                    .font(.system(size: 12, weight: .medium))
                Text(positionText)
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
            }
            .foregroundStyle(Color.primary.opacity(isHovering ? 1.0 : 0.88))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .floatingGlassCapsule()
            .overlay(
                Capsule()
                    .fill(Color.primary.opacity(isHovering ? 0.06 : 0))
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovering ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isHovering)
        .onHover { hovering in
            isHovering = hovering
        }
        .help("点击展开多图预览栏")
    }
}
