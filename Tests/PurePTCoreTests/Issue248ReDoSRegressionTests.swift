import Darwin
import Foundation
import PurePTCore
import Testing

@Suite("Issue #248 ReDoS Regression Tests")
struct Issue248ReDoSRegressionTests {
  private static let maxAllowedDuration: Duration = .seconds(1)

  private static func measureThreadCPUDuration(_ body: () -> Void) -> Duration {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    if start == 0 {
      return ContinuousClock().measure(body)
    }
    body()
    let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    guard end >= start else {
      return .zero
    }
    return .nanoseconds(Int64(clamping: end - start))
  }

  @Test("SensitiveTextRedactor handles unclosed quotes with many backslashes in linear time")
  func quotedValueBackslashReDoS() {
    let evenBackslashes = String(repeating: "\\", count: 1_000)
    let oddBackslashes = String(repeating: "\\", count: 1_001)
    let escapedQuotes = String(repeating: "\\\"", count: 500)
    let escapedChars = String(repeating: "\\a", count: 500)

    let payloads = [
      "\"passkey\": \"\(evenBackslashes)",
      "\"passkey\": \"\(oddBackslashes)",
      "\"passkey\": '\(evenBackslashes)",
      "passkey: \"\(evenBackslashes)",
      "passkey: \"\(oddBackslashes)",
      "passkey: '\(evenBackslashes)",
      "passkey \"\(evenBackslashes)",
      "passkey \"\(oddBackslashes)",
      "passkey '\(evenBackslashes)",
      "passkey=\"\(evenBackslashes)",
      "passkey=\"\(oddBackslashes)",
      "passkey='\(evenBackslashes)",
      "\"passkey\": \"\(escapedQuotes)",
      "passkey: \"\(escapedChars)",
      "passkey \"\(escapedQuotes)",
      "passkey=\"\(escapedChars)",
    ]

    for payload in payloads {
      let elapsed = Self.measureThreadCPUDuration {
        _ = SensitiveTextRedactor.redactSensitiveText(payload)
      }
      #expect(
        elapsed < Self.maxAllowedDuration,
        "Redaction took \(elapsed) for payload prefix \(payload.prefix(24))"
      )
    }
  }

  @Test("SensitiveTextRedactor preserves escaping and single-line quoted-value matching")
  func quotedValueEscapingAndMultilineSafety() {
    let jsonEscapedQuote = #"{"passkey":"sec\"ret123"}"#
    let redactedJSONEscaped = SensitiveTextRedactor.redactSensitiveText(jsonEscapedQuote)
    #expect(redactedJSONEscaped == #"{"passkey":"REDACTED"}"#)

    let jsonTrailingBackslash = #"{"passkey":"sec123\\"}"#
    let redactedJSONTrailing = SensitiveTextRedactor.redactSensitiveText(jsonTrailingBackslash)
    #expect(redactedJSONTrailing == #"{"passkey":"REDACTED"}"#)

    let colonEscaped = #"passkey: "sec\"ret123""#
    #expect(SensitiveTextRedactor.redactSensitiveText(colonEscaped) == #"passkey: "REDACTED""#)

    let spaceEscaped = #"passkey 'sec\'ret123'"#
    #expect(SensitiveTextRedactor.redactSensitiveText(spaceEscaped) == #"passkey 'REDACTED'"#)

    let kvEscaped = #"passkey="sec\"ret123"&ok=1"#
    #expect(SensitiveTextRedactor.redactSensitiveText(kvEscaped) == #"passkey="REDACTED"&ok=1"#)

    let lineSeparators = ["\n", "\r", "\u{000B}", "\u{000C}", "\u{0085}", "\u{2028}", "\u{2029}"]
    for sep in lineSeparators {
      let jsonSample = "\"note\": \"unclosed\(sep)\"passkey\": \"secret_next_line\""
      let redactedJSON = SensitiveTextRedactor.redactSensitiveText(jsonSample)
      #expect(!redactedJSON.contains("secret_next_line"))
      #expect(redactedJSON.contains("\"passkey\": \"REDACTED\""))

      let colonSample = "passkey: \"unclosed\(sep)token=\"secret_next_line\""
      let redactedColon = SensitiveTextRedactor.redactSensitiveText(colonSample)
      #expect(!redactedColon.contains("secret_next_line"))
      #expect(redactedColon.contains("token=\"REDACTED\""))

      let spaceSample = "passkey \"unclosed\(sep)token=\"secret_next_line\""
      let redactedSpace = SensitiveTextRedactor.redactSensitiveText(spaceSample)
      #expect(!redactedSpace.contains("secret_next_line"))
      #expect(redactedSpace.contains("token=\"REDACTED\""))

      let equalsSample = "passkey=\"unclosed\(sep)token=\"secret_next_line\""
      let redactedEquals = SensitiveTextRedactor.redactSensitiveText(equalsSample)
      #expect(!redactedEquals.contains("secret_next_line"))
      #expect(redactedEquals.contains("token=\"REDACTED\""))
    }
  }

  @Test("DiagnosticsSanitizer handles unclosed bracket colon runs in linear time")
  func bracketedIPv6ReDoS() {
    let payloads = [
      "[" + String(repeating: ":", count: 2_000),
      "[" + String(repeating: "0:", count: 1_000),
      "[" + String(repeating: "::", count: 1_000),
      "[" + String(repeating: "a", count: 1_000) + ":" + String(repeating: ":", count: 1_000),
      String(repeating: "[::", count: 500),
    ]

    for payload in payloads {
      let elapsed = Self.measureThreadCPUDuration {
        _ = DiagnosticsSanitizer.sanitize(payload)
      }
      #expect(
        elapsed < Self.maxAllowedDuration,
        "Sanitization took \(elapsed) for payload prefix \(payload.prefix(24))"
      )
    }
  }

  @Test("DiagnosticsSanitizer still redacts valid bracketed IPv6 addresses")
  func bracketedIPv6Correctness() {
    let samples = [
      "[::1]:9091",
      "[::]:80",
      "[fe80::1%en0]:9091",
      "[fe80::1%25en0]:9091",
      "[2001:db8::1]",
      "[2001:db8:85a3:0:0:8a2e:370:7334]:8080",
    ]

    for sample in samples {
      let sanitized = DiagnosticsSanitizer.sanitize("Connect failed at \(sample)")
      #expect(sanitized == "Connect failed at [REDACTED_IP]")
    }

    // IPv4 rule runs before bracketed IPv6, so IPv4-mapped literals are scrubbed in two passes.
    let ipv4Mapped = DiagnosticsSanitizer.sanitize("Connect failed at [::ffff:192.0.2.1]")
    #expect(!ipv4Mapped.contains("192.0.2.1"))
    #expect(!ipv4Mapped.contains("ffff"))
    #expect(ipv4Mapped.contains("[REDACTED_IP]"))
  }
}
