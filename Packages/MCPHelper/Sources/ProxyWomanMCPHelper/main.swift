import Foundation
import MCPWire

private func err(_ m: String) { FileHandle.standardError.write(Data(m.utf8)) }
private func die(_ m: String, _ code: Int32) -> Never {
  err(m)
  exit(code)
}
signal(SIGPIPE, SIG_IGN)
var explicit: String?, args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
  if arg == "--version" {
    print("proxywoman-mcp 1")
    exit(0)
  } else if arg == "--handshake", let v = args.popFirst(), !v.isEmpty { explicit = v }
  else { die("usage: proxywoman-mcp [--handshake <path>] [--version]\n", 64) }
}
let path = explicit ?? ProcessInfo.processInfo.environment["PROXYWOMAN_MCP_HANDSHAKE"].flatMap { $0.isEmpty ? nil : $0 }
guard let url = path.map(URL.init(fileURLWithPath:))
  ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first.map({ MCPPaths.handshakeURL(in: MCPPaths.standardDirectory(applicationSupport: $0, appName: "ProxyWoman")) })
else { die("proxywoman-mcp: no Application Support directory\n", 1) }
exit(StdioRelay(handshakeURL: url, input: STDIN_FILENO, output: STDOUT_FILENO, log: { err("proxywoman-mcp: \($0)\n") }).run())
