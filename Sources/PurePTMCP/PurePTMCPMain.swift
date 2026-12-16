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
        Set \(KeychainCredentialStore.accessGroupEnvKey) or sign with a shared Keychain Access
        Group (<TEAM_ID>.\(KeychainCredentialStore.sharedAccessGroupSuffix)) to avoid macOS ACL
        prompts. For ad-hoc builds, run `purept status` once in Terminal and click Always Allow.
        """
      )
      return
    }
    if !args.isEmpty {
      let detail = SensitiveTextRedactor.redactSensitiveText(args.joined(separator: " "))
      fputs("Unknown or unexpected argument(s): \(detail)\n", stderr)
      Foundation.exit(2)
    }

    let store = PurePTStore.makeSharedAppStore()
    let service = PurePTAutomationService(store: store)
    let server = PurePTMCPServer(service: service)

    await server.runBoundedStdioLoop(
      readNext: { readBoundedStdioLine(maxBytes: PurePTMCPServer.maxLineUTF8Bytes) },
      writeLine: { line in
        print(line)
        fflush(stdout)
      }
    )
  }

  private static func readBoundedStdioLine(maxBytes: Int) -> MCPStdioLineResult {
    flockfile(stdin)
    defer { funlockfile(stdin) }
    return PurePTMCPServer.readBoundedLine(maxBytes: maxBytes) {
      while true {
        let ch = getc_unlocked(stdin)
        if ch == EOF {
          if ferror(stdin) != 0 && errno == EINTR {
            clearerr(stdin)
            continue
          }
          return nil
        }
        return UInt8(truncatingIfNeeded: ch)
      }
    }
  }
}
