import ApplicationServices
import CoreGraphics
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

func log(_ message: String) {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(message)")
}

struct Options {
    var host = "127.0.0.1"
    var port: UInt16 = 8765
    var webDir = URL(fileURLWithPath: CommandLine.arguments[0])
        .resolvingSymlinksInPath()
        .deletingLastPathComponent()
        .appendingPathComponent("web")
    var maxDimension = 1920
    var bitrate = 6_000_000
    /// Page origins allowed to open the WebSocket, such as the tailscale serve URL.
    /// Browsers let any site open a WebSocket to any host, so without this check a page on
    /// another site, opened on any tailnet device, could control this Mac.
    var origins: [String] = []
    /// The account name pages show while this session isn't on the console ("alex isn't on screen").
    var label = NSFullUserName().split(separator: " ").first.map(String.init) ?? NSUserName()
}

var options = Options()
var it = CommandLine.arguments.dropFirst().makeIterator()
while let arg = it.next() {
    switch arg {
    case "--host": options.host = it.next() ?? options.host
    case "--port": options.port = UInt16(it.next() ?? "") ?? options.port
    case "--web": options.webDir = URL(fileURLWithPath: it.next() ?? ".")
    case "--max": options.maxDimension = Int(it.next() ?? "") ?? options.maxDimension
    case "--bitrate": options.bitrate = Int(it.next() ?? "") ?? options.bitrate
    case "--origin": if let o = it.next() { options.origins.append(o) }
    case "--label": options.label = it.next() ?? options.label
    default:
        print("usage: chapscreen [--host 127.0.0.1] [--port 8765] [--web dir] [--max 1920] [--bitrate 6000000] [--origin https://mymac.example.ts.net]... [--label name]")
        exit(2)
    }
}

log("screen recording: \(CGPreflightScreenCaptureAccess()), accessibility: \(AXIsProcessTrusted())")
log("web dir: \(options.webDir.path)")

let app = App(options: options)
do {
    try app.start()
} catch {
    log("failed to start: \(error)")
    exit(1)
}
dispatchMain()
