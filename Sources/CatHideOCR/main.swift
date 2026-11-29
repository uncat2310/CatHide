import Foundation
import MosaicCore

// CatHideOCR: does 自动识别 for the app in a process of its own, so the ~80 MB Vision text
// model can be given back by simply ending this process. It reads requests on stdin and
// answers on stdout until the app closes the pipe (or quits), then exits.

signal(SIGPIPE, SIG_IGN)
let input = FileHandle.standardInput
let output = FileHandle.standardOutput

// Load the model now, while the user is still looking at the picture.
_ = try? SensitiveDetector.detect(in: SensitiveDetector.warmUpImage())

while let image = OCRWire.readRequest(from: input) {
    let found: [PrivacySuggestion]
    do {
        found = try SensitiveDetector.detect(in: image)
    } catch {
        FileHandle.standardError.write(Data("CatHideOCR: \(error)\n".utf8))
        found = []
    }
    guard let data = try? OCRWire.response(found), (try? output.write(contentsOf: data)) != nil else { break }
}
exit(0)
