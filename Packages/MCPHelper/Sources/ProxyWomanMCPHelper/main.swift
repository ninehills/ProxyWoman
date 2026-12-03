import Foundation
import MCPWire

private let usage = "usage: proxywoman-mcp [--handshake <path>] [--version]\n"
private func err(_ text: String) { FileHandle.standardError.write(Data(text.utf8)) }
private func fail(_ msg: String, _ code: Int32) -> Never {
    err(msg)
    exit(code)
}
signal(SIGPIPE, SIG_IGN)

var explicit: String?, args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "--version":
        print("proxywoman-mcp 1")
        exit(0)
    case "--handshake":
        guard let v = args.popFirst(), !v.isEmpty else { fail("proxywoman-mcp: --handshake needs a path\n\(usage)", 64) }
        explicit = v
    default: fail("proxywoman-mcp: unknown argument \(arg)\n\(usage)", 64)
    }
}

let envPath = ProcessInfo.processInfo.environment["PROXYWOMAN_MCP_HANDSHAKE"]
let handshakeURL: URL
if let explicit {
    handshakeURL = URL(fileURLWithPath: explicit)
} else if let envPath, !envPath.isEmpty {
    handshakeURL = URL(fileURLWithPath: envPath)
} else if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
    handshakeURL = MCPPaths.handshakeURL(in: MCPPaths.standardDirectory(applicationSupport: support, appName: "ProxyWoman"))
} else {
    fail("proxywoman-mcp: cannot locate the Application Support directory\n", 1)
}
exit(StdioRelay(handshakeURL: handshakeURL, input: STDIN_FILENO, output: STDOUT_FILENO, log: { err("proxywoman-mcp: \($0)\n") }).run())
