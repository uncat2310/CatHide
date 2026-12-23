import Foundation
import MosaicCore

// A failed scan closes the pipe. The caller distinguishes this from a
// successful empty result and can start a fresh worker on the next request.
signal(SIGPIPE, SIG_IGN)
let input = FileHandle.standardInput
let output = FileHandle.standardOutput
while let request = OCRWire.readRequest(from: input) {
    do {
        try autoreleasepool { try output.write(contentsOf: OCRWire.answer(request)) }
    } catch {
        exit(1)
    }
}
