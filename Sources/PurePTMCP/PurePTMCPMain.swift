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
      let authReq =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\","
        + "\"params\":{\"name\":\"purept_list_torrents\",\"arguments\":{\"limit\":1}}}"
      print(
        """
        Usage: \(PurePTMCPServer.serverName) [--version] [--help]

        Runs PurePT's privacy-safe local MCP server over newline-delimited JSON-RPC 2.0 stdio.
        Reads server profiles from PurePT's shared UserDefaults and Keychain.
        Default releases and bundle_app.sh do not entitle helpers with a shared Keychain Access
        Group; \(KeychainCredentialStore.accessGroupEnvKey) only selects the group name and does
        not grant entitlements. Shared Data Protection Keychain access requires custom-signing
        and provisioning PurePT.app and its helpers (purept, \(PurePTMCPServer.serverName)) with
        matching keychain-access-groups
        (<TEAM_ID>.\(KeychainCredentialStore.sharedAccessGroupSuffix)).
        On ad-hoc or unentitled builds, approving `purept` does NOT authorize
        \(PurePTMCPServer.serverName) (each binary has its own login Keychain ACL). To authorize
        \(PurePTMCPServer.serverName) in Terminal, use the executable from your MCP host's command
        in place of the example path below. Click Always Allow when prompted.
          printf '%s\\n' '\(authReq)' \\
            | /Applications/PurePT.app/Contents/Helpers/\(PurePTMCPServer.serverName)
        Add "server":"<name|id>" inside "arguments" for a non-active profile, or add
        \(PurePTMCPServer.serverName) under Keychain Access -> PurePT Server RPC Password ->
        Access Control. Re-authorize after rebuilding an ad-hoc build.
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
