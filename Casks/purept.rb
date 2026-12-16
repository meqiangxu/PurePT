cask "purept" do
  version "2.0.0"
  sha256 "6be5b7a2facd8897bcb098c42b441e52bd0967db31af29229909cba35789635d"

  url "https://github.com/meqiangxu/PurePT/releases/download/v#{version}/PurePT-#{version}.dmg"
  name "PurePT"
  desc "Native macOS Private Tracker client for Transmission and qBittorrent"
  homepage "https://github.com/meqiangxu/PurePT"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64
  depends_on formula: "transmission-cli"

  app "PurePT.app"
  binary "#{appdir}/PurePT.app/Contents/Helpers/purept"
  binary "#{appdir}/PurePT.app/Contents/Helpers/purept-mcp"

  zap trash: [
    "~/Library/Application Support/PurePT",
    "~/Library/Caches/com.purept.app",
    "~/Library/Group Containers/*group.com.purept.shared",
    "~/Library/HTTPStorages/com.purept.app",
    "~/Library/Preferences/com.purept.app.plist",
    "~/Library/Saved Application State/com.purept.app.savedState",
  ]

  caveats <<~EOS
    PurePT connects to Transmission (JSON-RPC) and qBittorrent (WebUI API v2).
    To start a local transmission-daemon on this Mac, run:
      brew services start transmission-cli
  EOS
end
