import Foundation
import PurePTCore

@main
struct PurePTCLIMain {
  static func main() async {
    let store = PurePTStore.makeSharedAppStore()
    let service = PurePTAutomationService(store: store)
    let runner = PurePTCLIRunner(service: service)
    let output = await runner.run(arguments: Array(CommandLine.arguments.dropFirst()))

    if !output.stdout.isEmpty {
      fputs(output.stdout, stdout)
    }
    if !output.stderr.isEmpty {
      fputs(output.stderr, stderr)
    }
    Foundation.exit(output.exitCode)
  }
}
