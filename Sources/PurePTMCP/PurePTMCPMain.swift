import Foundation
import PurePTCore

#if canImport(Darwin)
  import Darwin
#endif

@main
struct PurePTMCPMain {
  static func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    if args.count == 1, args[0] == "--version" || args[0] == "-v" {
      print("\(PurePTMCPServer.serverName) \(PurePTMCPServer.serverVersion)")
      return
    }
    if args.count == 1, args[0] == "--help" || args[0] == "-h" {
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
      let detail = args.count > 1 ? args.joined(separator: " ") : unknown
      fputs("Unknown or unexpected argument(s): \(detail)\n", stderr)
      Foundation.exit(2)
    }

    let store = PurePTStore.makeSharedAppStore()
    let service = PurePTAutomationService(store: store)
    let server = PurePTMCPServer(service: service)

    await server.runStdioLoop(
      readLine: { readBoundedStdioLine(maxBytes: PurePTMCPServer.maxLineUTF8Bytes) },
      writeLine: { line in
        print(line)
        fflush(stdout)
      }
    )
  }

  private static func readBoundedStdioLine(maxBytes: Int) -> String? {
    var bytes: [UInt8] = []
    bytes.reserveCapacity(min(maxBytes, 4096))
    var sawAnyByte = false
    var exceededCap = false

    while true {
      let ch = fgetc(stdin)
      if ch == EOF {
        break
      }
      sawAnyByte = true
      let byte = UInt8(truncatingIfNeeded: ch)
      if byte == 0x0A {  // '\n'
        break
      }
      if !exceededCap {
        bytes.append(byte)
        if bytes.count > maxBytes {
          exceededCap = true
        }
      }
    }

    guard sawAnyByte else { return nil }
    if let last = bytes.last, last == 0x0D {  // '\r'
      bytes.removeLast()
    }
    if exceededCap {
      return String(repeating: " ", count: maxBytes + 1)
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}
