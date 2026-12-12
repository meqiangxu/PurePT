cask "purept" do
  version "1.0.0"
  sha256 "913051fdb821bb72fafb9a77b34113377b3fc31b91e8a4a32e0498b525e3f1e9"

  url "https://github.com/meqiangxu/PurePT/releases/download/v#{version}/PurePT-#{version}.dmg"
  name "PurePT"
  desc "Native macOS Private Tracker client powered by transmission-daemon JSON-RPC"
  homepage "https://github.com/meqiangxu/PurePT"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :sonoma"
  depends_on formula: "transmission-cli"

  app "PurePT.app"

  zap trash: [
    "~/Library/Application Support/PurePT",
    "~/Library/Caches/com.purept.app",
    "~/Library/Preferences/com.purept.app.plist",
    "~/Library/Saved Application State/com.purept.app.savedState",
  ]

  caveats <<~EOS
    PurePT connects to transmission-daemon over JSON-RPC.
    To start a local daemon on this Mac, run:
      brew services start transmission-cli
  EOS
end
