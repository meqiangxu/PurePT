#!/usr/bin/env bash
#
# Builds the release PurePT binary and packages it into a runnable macOS .app
# bundle with Info.plist, generated AppIcon.icns, and ad-hoc code signing.
#
# Usage:
#   ./Scripts/bundle_app.sh [output_app_path]

set -euo pipefail

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
readonly APP_NAME="PurePT"
readonly BUILD_DIR="${PROJECT_DIR}/.build/bundle"

err() {
  echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*" >&2
}

resolve_compatible_sdk() {
  local candidate
  for candidate in \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX15.sdk" \
    "/Library/Developer/CommandLineTools/SDKs/MacOSX14.4.sdk" \
    "$(xcrun --show-sdk-path)"; do
    if [[ -d "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  err "No usable macOS SDK found."
  return 1
}

build_release_binary() {
  local bin_dir
  mkdir -p "${BUILD_DIR}"

  if (cd "${PROJECT_DIR}" && swift build -c release >&2 2>"${BUILD_DIR}/swift-build.log"); then
    bin_dir="$(cd "${PROJECT_DIR}" && swift build -c release --show-bin-path)"
    echo "${bin_dir}/${APP_NAME}"
    return 0
  fi

  err "SwiftPM manifest build failed; falling back to direct swiftc release build."
  err "(See ${BUILD_DIR}/swift-build.log for SwiftPM diagnostics.)"

  local sdk_path
  sdk_path="$(resolve_compatible_sdk)"

  local -a sources=()
  local file
  while IFS= read -r file; do
    sources+=("${file}")
  done < <(find "${PROJECT_DIR}/Sources/PurePT" -name '*.swift' | sort)

  local binary_path="${BUILD_DIR}/${APP_NAME}"
  swiftc \
    -O \
    -target arm64-apple-macosx14.0 \
    -sdk "${sdk_path}" \
    -swift-version 6 \
    -parse-as-library \
    -module-name "${APP_NAME}" \
    "${sources[@]}" \
    -o "${binary_path}"

  echo "${binary_path}"
}

generate_app_icon() {
  local resources_dir="$1"
  local iconset_dir="${BUILD_DIR}/AppIcon.iconset"
  local icon_gen_swift="${BUILD_DIR}/generate_icon.swift"

  rm -rf "${iconset_dir}"
  mkdir -p "${iconset_dir}"

  cat <<'SWIFT' >"${icon_gen_swift}"
import AppKit
import Foundation

let iconsetPath = CommandLine.arguments[1]
let sizes: [(Int, String)] = [
  (16, "icon_16x16.png"),
  (32, "icon_16x16@2x.png"),
  (32, "icon_32x32.png"),
  (64, "icon_32x32@2x.png"),
  (128, "icon_128x128.png"),
  (256, "icon_128x128@2x.png"),
  (256, "icon_256x256.png"),
  (512, "icon_256x256@2x.png"),
  (512, "icon_512x512.png"),
  (1024, "icon_512x512@2x.png"),
]

for (px, filename) in sizes {
  guard
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil,
      pixelsWide: px,
      pixelsHigh: px,
      bitsPerSample: 8,
      samplesPerPixel: 4,
      hasAlpha: true,
      isPlanar: false,
      colorSpaceName: .deviceRGB,
      bytesPerRow: 0,
      bitsPerPixel: 0
    )
  else {
    continue
  }

  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

  let size = CGFloat(px)
  let inset = size * 0.08
  let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
  let cornerRadius = rect.width * 0.225

  // Deep slate-indigo gradient squircle.
  let bgPath = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
  if let gradient = NSGradient(colors: [
    NSColor(calibratedRed: 0.13, green: 0.18, blue: 0.34, alpha: 1.0),
    NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.20, alpha: 1.0),
  ]) {
    gradient.draw(in: bgPath, angle: -90)
  }

  // Subtle glass rim.
  NSColor.white.withAlphaComponent(0.18).setStroke()
  bgPath.lineWidth = max(1, size * 0.012)
  bgPath.stroke()

  // Minimalist PT-Safe shield outline.
  let cx = size * 0.5
  let shield = NSBezierPath()
  shield.move(to: NSPoint(x: cx, y: size * 0.78))
  shield.line(to: NSPoint(x: size * 0.74, y: size * 0.69))
  shield.line(to: NSPoint(x: size * 0.72, y: size * 0.45))
  shield.curve(
    to: NSPoint(x: cx, y: size * 0.21),
    controlPoint1: NSPoint(x: size * 0.70, y: size * 0.31),
    controlPoint2: NSPoint(x: size * 0.58, y: size * 0.24)
  )
  shield.curve(
    to: NSPoint(x: size * 0.28, y: size * 0.45),
    controlPoint1: NSPoint(x: size * 0.42, y: size * 0.24),
    controlPoint2: NSPoint(x: size * 0.30, y: size * 0.31)
  )
  shield.line(to: NSPoint(x: size * 0.26, y: size * 0.69))
  shield.close()

  NSColor(calibratedRed: 0.20, green: 0.82, blue: 0.58, alpha: 0.16).setFill()
  shield.fill()
  NSColor(calibratedRed: 0.30, green: 0.90, blue: 0.66, alpha: 0.95).setStroke()
  shield.lineWidth = max(1.5, size * 0.036)
  shield.lineJoinStyle = .round
  shield.stroke()

  // Crisp upward seeding chevron inside shield.
  let chevron = NSBezierPath()
  chevron.move(to: NSPoint(x: cx - size * 0.11, y: size * 0.46))
  chevron.line(to: NSPoint(x: cx, y: size * 0.59))
  chevron.line(to: NSPoint(x: cx + size * 0.11, y: size * 0.46))
  chevron.move(to: NSPoint(x: cx, y: size * 0.58))
  chevron.line(to: NSPoint(x: cx, y: size * 0.37))
  NSColor.white.withAlphaComponent(0.96).setStroke()
  chevron.lineWidth = max(1.5, size * 0.042)
  chevron.lineCapStyle = .round
  chevron.lineJoinStyle = .round
  chevron.stroke()

  NSGraphicsContext.restoreGraphicsState()

  if let pngData = rep.representation(using: .png, properties: [:]) {
    let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(filename)
    try? pngData.write(to: outURL)
  }
}
SWIFT

  local sdk_icon
  sdk_icon="$(xcrun --show-sdk-path)"
  if swiftc -sdk "${sdk_icon}" "${icon_gen_swift}" -o "${BUILD_DIR}/generate_icon" 2>/dev/null; then
    "${BUILD_DIR}/generate_icon" "${iconset_dir}"
    iconutil -c icns "${iconset_dir}" -o "${resources_dir}/AppIcon.icns" || true
  fi
}

bundle_localizations() {
  local resources_dir="$1"
  local binary_path="$2"
  local xcstrings_src="${PROJECT_DIR}/Sources/PurePT/Resources/Localizable.xcstrings"

  if [[ ! -f "${xcstrings_src}" ]]; then
    err "Missing String Catalog at ${xcstrings_src}"
    return 1
  fi

  cp "${xcstrings_src}" "${resources_dir}/Localizable.xcstrings"

  local binary_dir
  binary_dir="$(dirname "${binary_path}")"
  if [[ -d "${binary_dir}/PurePT_PurePT.bundle" ]]; then
    cp -R "${binary_dir}/PurePT_PurePT.bundle" "${resources_dir}/"
  fi

  # Mirrors StringCatalog.renderDotStrings(forLocale:) for standalone CLI execution.
  local strings_gen_swift="${BUILD_DIR}/generate_strings.swift"
  cat <<'SWIFT' >"${strings_gen_swift}"
import Foundation

struct Catalog: Decodable {
  struct Entry: Decodable {
    let localizations: [String: LocValue]?
  }
  struct LocValue: Decodable {
    let stringUnit: StringUnit?
  }
  struct StringUnit: Decodable {
    let value: String
  }
  let sourceLanguage: String
  let strings: [String: Entry]
}

func escapeDotStrings(_ text: String) -> String {
  var out = ""
  out.reserveCapacity(text.count)
  for scalar in text.unicodeScalars {
    switch scalar {
    case "\\": out.append("\\\\")
    case "\"": out.append("\\\"")
    case "\n": out.append("\\n")
    case "\r": out.append("\\r")
    case "\t": out.append("\\t")
    default: out.unicodeScalars.append(scalar)
    }
  }
  return out
}

guard CommandLine.arguments.count == 3 else {
  fputs("Usage: generate_strings <xcstrings> <resources_dir>\n", stderr)
  exit(2)
}

let srcURL = URL(fileURLWithPath: CommandLine.arguments[1])
let resURL = URL(fileURLWithPath: CommandLine.arguments[2])
let data = try Data(contentsOf: srcURL)
let catalog = try JSONDecoder().decode(Catalog.self, from: data)

for locale in ["en", "zh-Hans"] {
  let lprojURL = resURL.appendingPathComponent("\(locale).lproj")
  try FileManager.default.createDirectory(at: lprojURL, withIntermediateDirectories: true)
  var lines: [String] = []
  lines.reserveCapacity(catalog.strings.count)
  for key in catalog.strings.keys.sorted() {
    let entry = catalog.strings[key]
    let value = entry?.localizations?[locale]?.stringUnit?.value
      ?? entry?.localizations?[catalog.sourceLanguage]?.stringUnit?.value
      ?? key
    lines.append("\"\(escapeDotStrings(key))\" = \"\(escapeDotStrings(value))\";")
  }
  let outURL = lprojURL.appendingPathComponent("Localizable.strings")
  let content = lines.joined(separator: "\n") + "\n"
  try content.write(to: outURL, atomically: true, encoding: .utf8)
}
SWIFT

  local sdk_path
  sdk_path="$(resolve_compatible_sdk)"
  swiftc -sdk "${sdk_path}" "${strings_gen_swift}" -o "${BUILD_DIR}/generate_strings"
  "${BUILD_DIR}/generate_strings" "${xcstrings_src}" "${resources_dir}"

  local locale
  for locale in en zh-Hans; do
    plutil -lint "${resources_dir}/${locale}.lproj/Localizable.strings" >/dev/null
  done
}

write_info_plist() {
  local plist_path="$1"
  cat <<'PLIST' >"${plist_path}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleLocalizations</key>
  <array>
    <string>en</string>
    <string>zh-Hans</string>
  </array>
  <key>CFBundleDisplayName</key>
  <string>PurePT</string>
  <key>CFBundleExecutable</key>
  <string>PurePT</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.purept.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>PurePT</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeExtensions</key>
      <array>
        <string>torrent</string>
      </array>
      <key>CFBundleTypeName</key>
      <string>BitTorrent Document</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>org.bittorrent.torrent</string>
      </array>
    </dict>
  </array>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>Magnet Link</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>magnet</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST
}

main() {
  local output_app="${1:-${PROJECT_DIR}/${APP_NAME}.app}"

  echo "==> Building ${APP_NAME} (release)..."
  local binary_path
  binary_path="$(build_release_binary)"

  echo "==> Packaging ${output_app}..."
  rm -rf "${output_app}"
  mkdir -p "${output_app}/Contents/MacOS" "${output_app}/Contents/Resources"

  cp "${binary_path}" "${output_app}/Contents/MacOS/${APP_NAME}"
  chmod +x "${output_app}/Contents/MacOS/${APP_NAME}"

  generate_app_icon "${output_app}/Contents/Resources"
  bundle_localizations "${output_app}/Contents/Resources" "${binary_path}"
  write_info_plist "${output_app}/Contents/Info.plist"

  echo "==> Ad-hoc signing ${output_app}..."
  codesign --force --deep --sign - "${output_app}" >/dev/null 2>&1 || true

  echo "✅ Successfully created: ${output_app}"
  echo "   Launch with: open \"${output_app}\""
}

main "$@"
