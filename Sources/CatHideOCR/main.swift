import Foundation
import MosaicCore

// A failed scan closes the pipe. The caller distinguishes this from a
// successful empty result and can start a fresh worker on the next request.
signal(SIGPIPE, SIG_IGN)
let input = FileHandle.standardInput
let output = FileHandle.standardOutput
var worker = OCRWire.Worker()
while true {
    do {
        let sent = try autoreleasepool {
            guard let data = try worker.readAnswer(from: input) else { return false }
            try output.write(contentsOf: data)
            return true
        }
        if !sent { break }
    } catch {
        exit(1)
    }
}
