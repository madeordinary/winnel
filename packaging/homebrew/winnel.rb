cask "winnel" do
  version "0.3.0"
  sha256 "8f716032ec3e25425d3cf8c02681e5aae1a374ad651b2b2d0b657dcd1c620257"

  url "https://github.com/madeordinary/winnel/releases/download/v#{version}/Winnel-#{version}.dmg"
  name "Winnel"
  desc "Private, encrypted, local-only clipboard history and stack manager"
  homepage "https://github.com/madeordinary/winnel"

  livecheck do
    url "https://github.com/madeordinary/winnel/releases/latest/download/appcast.xml"
    strategy :sparkle, &:short_version
  end

  auto_updates true
  depends_on macos: ">= :sonoma"
  depends_on arch: :arm64

  app "Winnel.app"

  uninstall quit: "org.madeordinary.winnel"

  # Intentionally preserves both the encrypted local vault
  # (`~/Library/Application Support/org.madeordinary.winnel`) and its Keychain key
  # (`org.madeordinary.winnel.storage`) so `brew uninstall --zap` never destroys
  # user-created pins, stacks, or snippets. To erase library data deliberately, use
  # Winnel Settings > Storage > Delete All Data before uninstalling.
  zap trash: [
    "~/Library/Caches/org.madeordinary.winnel",
    "~/Library/HTTPStorages/org.madeordinary.winnel",
    "~/Library/Preferences/org.madeordinary.winnel.plist",
    "~/Library/Saved Application State/org.madeordinary.winnel.savedState",
  ]
end
