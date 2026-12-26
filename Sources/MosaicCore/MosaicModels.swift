import CoreGraphics
import Foundation

public enum MosaicTool: String, CaseIterable, Identifiable, Sendable {
    case mosaic
    case rectangle
    case eraser
    /// Freehand ink line drawn on top of the picture.
    case pen
    /// An arrow with an optional quadratic control point.
    case arrow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mosaic: "涂抹"
        case .rectangle: "框选"
        case .eraser: "橡皮"
        case .pen: "画笔"
        case .arrow: "箭头"
        }
    }

    public var systemImage: String {
        switch self {
        case .mosaic: "paintbrush.pointed.fill"
        case .rectangle: "rectangle.dashed"
        case .eraser: "eraser.fill"
        case .pen: "pencil.tip"
        case .arrow: "arrow.up.right"
        }
    }

    /// Pen and arrow draw ink; the others paint or remove masking.
    public var isAnnotation: Bool { self == .pen || self == .arrow }
}

/// A few everyday ink colours for the pen and arrow.
public enum InkColor: RawRepresentable, CaseIterable, Identifiable, Hashable, Sendable {
    case red
    case yellow
    case green
    case blue
    case black
    case white
    case sampled(Int)
    public static let allCases:[Self] = [.red,.yellow,.green,.blue,.black,.white]
    private static let names = ["red","yellow","green","blue","black","white"]
    public init?(rawValue:String) {
        if let i = Self.names.firstIndex(of:rawValue) { self = Self.allCases[i] }
        else if let n = Int(rawValue), (0...0xffffff).contains(n) {self = .sampled(n)}
        else {return nil}
    }
    public var rawValue:String {
        switch self {
        case .red: "red"
        case .yellow: "yellow"
        case .green: "green"
        case .blue: "blue"
        case .black: "black"
        case .white: "white"
        case .sampled(let n): String(n)
        }
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .sampled(let n): String(format:"#%06X",n)
        case .red: "红"
        case .yellow: "黄"
        case .green: "绿"
        case .blue: "蓝"
        case .black: "黑"
        case .white: "白"
        }
    }

    /// sRGB components.
    public var rgb: (r: CGFloat, g: CGFloat, b: CGFloat) {
        switch self {
        case .sampled(let n): (CGFloat(n >> 16)/255,CGFloat((n >> 8)&255)/255,CGFloat(n&255)/255)
        case .red: (1.0, 0.23, 0.19)
        case .yellow: (1.0, 0.8, 0.0)
        case .green: (0.2, 0.78, 0.35)
        case .blue: (0.0, 0.48, 1.0)
        case .black: (0.11, 0.11, 0.12)
        case .white: (1.0, 1.0, 1.0)
        }
    }

    public var cgColor: CGColor {
        let c = rgb
        return CGColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: 1)
    }
}

/// Same reference edge as the Windows overlay and editor. Tall captures
/// should keep the same mask strength as a single page of the same width.
private func referenceSide(width: Int, height: Int) -> CGFloat {
    let short = CGFloat(min(width, height))
    let long = CGFloat(max(width, height))
    return long > 2.5 * short ? short : long
}

/// Legacy relative sizes. New explicit widths are kept in InkSettings as output pixels.
public enum InkWidth: String, CaseIterable, Identifiable, Sendable {
    case thin
    case medium
    case thick

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .thin: "细"
        case .medium: "中"
        case .thick: "粗"
        }
    }

    public func pixels(forImageWidth width: Int, height: Int) -> CGFloat {
        let maxDim = referenceSide(width: width, height: height)
        switch self {
        case .thin: return max(3, (maxDim / 400).rounded())
        case .medium: return max(4, (maxDim / 220).rounded())
        case .thick: return max(6, (maxDim / 120).rounded())
        }
    }
}

public enum MosaicEffectStyle: String, CaseIterable, Identifiable, Sendable {
    case blur
    case mosaic
    case solid

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mosaic: "马赛克"
        case .blur: "高斯模糊"
        case .solid: "纯色遮挡"
        }
    }

    public var shortTitle: String {
        switch self {
        case .mosaic: "马赛克"
        case .blur: "模糊"
        case .solid: "纯色"
        }
    }

    public var systemImage: String {
        switch self {
        case .mosaic: "square.grid.3x3.fill"
        case .blur: "drop.halffull"
        case .solid: "square.fill"
        }
    }
}

public enum MosaicGranularity: String, CaseIterable, Identifiable, Sendable {
    case fine
    case medium
    case coarse

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fine: "小"
        case .medium: "中"
        case .coarse: "大"
        }
    }

    public func title(for style: MosaicEffectStyle) -> String {
        switch style {
        case .solid:
            switch self {
            case .fine: return "黑"
            case .medium: return "灰"
            case .coarse: return "白"
            }
        case .mosaic, .blur:
            return title
        }
    }

    public func blockSize(forPixelDimensions width: Int, height: Int) -> CGFloat {
        let maxDim = referenceSide(width: width, height: height)
        switch self {
        case .fine:
            return max(6, (maxDim / 110).rounded())
        case .medium:
            return max(10, (maxDim / 65).rounded())
        case .coarse:
            return max(16, (maxDim / 38).rounded())
        }
    }

    public func blurRadius(forPixelDimensions width: Int, height: Int) -> CGFloat {
        let maxDim = referenceSide(width: width, height: height)
        switch self {
        case .fine:
            return max(4, (maxDim / 150).rounded())
        case .medium:
            return max(8, (maxDim / 80).rounded())
        case .coarse:
            return max(14, (maxDim / 44).rounded())
        }
    }
}

public struct NormalizedCropRect: Equatable, Codable, Sendable {
    public var x: CGFloat
    public var y: CGFloat
    public var width: CGFloat
    public var height: CGFloat

    public static let full = NormalizedCropRect(x: 0, y: 0, width: 1, height: 1)

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isFull: Bool {
        abs(x) < 1e-8 && abs(y) < 1e-8 && abs(width - 1) < 1e-8 && abs(height - 1) < 1e-8
    }

    public func pixelRect(width imgW: Int, height imgH: Int) -> CGRect {
        let w = CGFloat(max(1, imgW))
        let h = CGFloat(max(1, imgH))
        let px = max(0, min(w - 1, (x * w).rounded()))
        let py = max(0, min(h - 1, (y * h).rounded()))
        let pw = max(1, min(w - px, (width * w).rounded()))
        let ph = max(1, min(h - py, (height * h).rounded()))
        return CGRect(x: px, y: py, width: pw, height: ph)
    }

    public func cgImageCroppingRect(width imgW: Int, height imgH: Int) -> CGRect {
        let pr = pixelRect(width: imgW, height: imgH)
        let topY = max(0, CGFloat(imgH) - pr.maxY)
        return CGRect(x: pr.minX, y: topY, width: pr.width, height: pr.height)
    }
}

public enum CropAspectPreset: String, CaseIterable, Identifiable, Sendable {
    case free
    case original
    case square
    case ratio4x3
    case ratio16x9

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .free: "自由"
        case .original: "原比例"
        case .square: "1:1"
        case .ratio4x3: "4:3"
        case .ratio16x9: "16:9"
        }
    }

    public func targetAspectRatio(originalWidth: Int, originalHeight: Int) -> CGFloat? {
        switch self {
        case .free:
            nil
        case .original:
            CGFloat(max(1, originalWidth)) / CGFloat(max(1, originalHeight))
        case .square:
            1.0
        case .ratio4x3:
            4.0 / 3.0
        case .ratio16x9:
            16.0 / 9.0
        }
    }
}

public enum ExportFormat: String, CaseIterable, Sendable {
    case png
    case jpeg

    public var fileExtension: String {
        switch self {
        case .png: "png"
        case .jpeg: "jpg"
        }
    }
}

public enum ZoomMode: Equatable, Sendable {
    case fit
    case custom(CGFloat)
}

public struct MosaicEffectSpec: Equatable, Hashable, Sendable {
    public let style: MosaicEffectStyle
    public let granularity: MosaicGranularity

    public init(style: MosaicEffectStyle, granularity: MosaicGranularity) {
        self.style = style
        self.granularity = granularity
    }
}

public struct MosaicStroke: Equatable, Sendable {
    public let tool: MosaicTool
    public let diameter: CGFloat
    public var points: [CGPoint]
    public let rect: CGRect?
    public let effectStyle: MosaicEffectStyle?
    public let granularity: MosaicGranularity?
    /// Strokes added together (one 自动识别 apply) share a group and undo as one step.
    public let group: Int?
    /// Ink colour of a pen or arrow stroke (`diameter` is then its line width).
    public let color: InkColor?

    public init(
        tool: MosaicTool,
        diameter: CGFloat,
        points: [CGPoint] = [],
        rect: CGRect? = nil,
        effectStyle: MosaicEffectStyle? = nil,
        granularity: MosaicGranularity? = nil,
        group: Int? = nil,
        color: InkColor? = nil
    ) {
        self.tool = tool
        self.diameter = diameter
        self.points = points
        self.rect = rect
        self.effectStyle = effectStyle
        self.granularity = granularity
        self.group = group
        self.color = color
    }

    public var isAnnotation: Bool { tool.isAnnotation }

    public init(
        tool: MosaicTool,
        rect: CGRect,
        effectStyle: MosaicEffectStyle? = nil,
        granularity: MosaicGranularity? = nil,
        group: Int? = nil
    ) {
        self.tool = tool
        self.diameter = 0
        self.points = []
        self.rect = rect
        self.effectStyle = effectStyle
        self.granularity = granularity
        self.group = group
        self.color = nil
    }

    public func resolvedEffectSpec(
        fallbackStyle: MosaicEffectStyle,
        fallbackGranularity: MosaicGranularity
    ) -> MosaicEffectSpec {
        MosaicEffectSpec(
            style: effectStyle ?? fallbackStyle,
            granularity: granularity ?? fallbackGranularity
        )
    }
}

public struct MosaicQueueItem: Identifiable, Sendable {
    /// Place each crop between the corresponding strokes without retaining any image buffers.
    struct CropStep: Sendable {
        let count: Int
        let rect: NormalizedCropRect
        let turns: Int
    }
    var crops: [CropStep] = []
    var redoCrops: [CropStep] = []
    /// A single reset can be undone independently on each page. Retain only
    /// the copy-on-write edit lists, never a source image or another snapshot.
    final class RestoreSnapshot: Sendable {
        let strokes, redoStack: [MosaicStroke]
        let crops, redoCrops: [CropStep]
        let cropRect: NormalizedCropRect
        let rotationQuarterTurns: Int

        init(_ item: MosaicQueueItem) {
            strokes = item.strokes
            redoStack = item.redoStack
            crops = item.crops
            redoCrops = item.redoCrops
            cropRect = item.cropRect
            rotationQuarterTurns = item.rotationQuarterTurns
        }
    }
    var restoreSnapshot: RestoreSnapshot?
    public let id: UUID
    public let sourceURL: URL?
    public var fileName: String
    public var strokes: [MosaicStroke]
    public var redoStack: [MosaicStroke]
    public var granularity: MosaicGranularity
    public var effectStyle: MosaicEffectStyle
    public var cropRect: NormalizedCropRect
    public var rotationQuarterTurns: Int
    public var isExported: Bool
    public var hasCustomFileName: Bool
    public var inMemoryImage: CGImage?
    public var thumbnail: CGImage?
    /// Set when this item is one page of a PDF.
    public var pdfPage: PDFPageRef?
    public var isScrollCapture: Bool

    public var hasEdits: Bool {
        !strokes.isEmpty || !cropRect.isFull || rotationQuarterTurns != 0
    }

    public init(
        id: UUID = UUID(),
        sourceURL: URL? = nil,
        fileName: String,
        strokes: [MosaicStroke] = [],
        redoStack: [MosaicStroke] = [],
        granularity: MosaicGranularity = .medium,
        effectStyle: MosaicEffectStyle = .blur,
        cropRect: NormalizedCropRect = .full,
        rotationQuarterTurns: Int = 0,
        isExported: Bool = false,
        hasCustomFileName: Bool = false,
        inMemoryImage: CGImage? = nil,
        thumbnail: CGImage? = nil,
        pdfPage: PDFPageRef? = nil,
        isScrollCapture: Bool = false
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.fileName = fileName
        self.strokes = strokes
        self.redoStack = redoStack
        self.granularity = granularity
        self.effectStyle = effectStyle
        self.cropRect = cropRect
        self.rotationQuarterTurns = ((rotationQuarterTurns % 4) + 4) % 4
        self.isExported = isExported
        self.hasCustomFileName = hasCustomFileName
        self.inMemoryImage = inMemoryImage
        self.thumbnail = thumbnail
        self.pdfPage = pdfPage
        self.isScrollCapture = isScrollCapture
    }
}

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "白天模式"
        case .dark: "黑夜模式"
        }
    }

    public var systemImage: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max.fill"
        case .dark: "moon.stars.fill"
        }
    }

    public var next: AppAppearance {
        switch self {
        case .system: .light
        case .light: .dark
        case .dark: .system
        }
    }
}

/// One page of an opened PDF. Pages of the same file share `documentID`.
public struct PDFPageRef: Equatable, Sendable {
    public let documentID: UUID
    public let url: URL
    public let pageIndex: Int
    public let pageCount: Int
    /// Page size in points as shown (rotation applied).
    public let pageSize: CGSize

    public init(documentID: UUID, url: URL, pageIndex: Int, pageCount: Int, pageSize: CGSize) {
        self.documentID = documentID
        self.url = url
        self.pageIndex = pageIndex
        self.pageCount = pageCount
        self.pageSize = pageSize
    }
}
