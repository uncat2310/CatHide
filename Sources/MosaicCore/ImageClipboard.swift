import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A PNG is always available, including after quit. Provide the secondary
/// bitmap format lazily so copying a long page does not encode it twice or
/// retain its full-resolution source until the clipboard is replaced.
public final class ImageClipboard: NSObject, NSPasteboardItemDataProvider {
    private let png: Data

    private init(_ data: Data) { png = data }

    @discardableResult
    public static func write(_ png: Data, to board: NSPasteboard = .general) -> Bool {
        let item = NSPasteboardItem()
        guard item.setData(png, forType: .png) else { return false }
        item.setDataProvider(ImageClipboard(png), forTypes: [.tiff])
        board.clearContents()
        return board.writeObjects([item])
    }

    public func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                           provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff else { return }
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil)
        else { return }
        let properties = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5]]
        CGImageDestinationAddImageFromSource(destination, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        item.setData(data as Data, forType: .tiff)
    }
}
