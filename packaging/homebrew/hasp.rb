cask "hasp" do
  version "0.2.1"
  sha256 "e269bb1704b273446136db947988350ed82575e30378579c34f0309fdd3fa215"

  url "https://github.com/gofenix/Hasp/releases/download/v#{version}/Hasp-#{version}-universal.zip"
  name "Hasp"
  desc "Native macOS menu-bar utility for audio output, Bluetooth devices, appearance, and menu-bar folding"
  homepage "https://github.com/gofenix/Hasp"

  depends_on macos: ">= :tahoe"

  app "Hasp.app"

  # Preferences and Application Support hold menu-bar recovery data.
  # Hasp restores visibility on normal quit.
end
