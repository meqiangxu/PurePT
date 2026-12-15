import Foundation
import PurePTCore

#if canImport(Darwin)
  import Darwin
#endif

@main
struct PurePTMCPMain {
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.contains("--version") || args.contains("-v") {
      print("\(PurePTMCPServer.serverName) \(PurePTMCPServer.serverVersion)")
      return
    }
    if args.contains("--help") || args.contains("-h") {
      print(
        """
        Usage: \(PurePTMCPServer.serverName) [--version] [--help]

        Runs PurePT's privacy-safe local MCP server over newline-delimited JSON-RPC 2.0 stdio.
        Reads server profiles from PurePT's shared UserDefaults and Keychain.
        """
      )
      return
    }
    if let unknown = args.first {
      fputs("Unknown argument: \(unknown)\n", stderr)
      Foundation.exit(2)
    }

    let store = PurePTStore.makeSharedAppStore()
    let service = PurePTAutomationService(store: store)
    let server = PurePTMCPServer(service: service)

    await server.runStdioLoop(
      readLine: { Swift.readLine(strippingNewline: true) },
      writeLine: { line in
        print(line)
        fflush(stdout)
      }
    )
  }
}
