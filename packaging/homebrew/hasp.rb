cask "hasp" do
  version "0.2.2"
  sha256 "a86e5bc8b8e86e60415aff61135df6dfbdc10b229f01f0473b57abcb88524a2c"

  url "https://github.com/gofenix/Hasp/releases/download/v#{version}/Hasp-#{version}-universal.zip"
  name "Hasp"
  desc "Native macOS menu-bar utility for audio output, Bluetooth devices, appearance, and menu-bar folding"
  homepage "https://github.com/gofenix/Hasp"

  depends_on macos: ">= :tahoe"

  app "Hasp.app"

  # Preferences and Application Support hold menu-bar recovery data.
  # Hasp restores visibility on normal quit.
end
