cask "hasp" do
  version "0.2.0-preview.1"
  sha256 "bf8b7aabc5944a76e1d3031f32ca0e9a786edd33af6a16bcfe706d73e0a1d725"

  url "https://github.com/gofenix/Hasp/releases/download/v#{version}/Hasp-#{version}-universal.zip"
  name "Hasp"
  desc "Native macOS menu-bar utility for audio output, Bluetooth devices, appearance, and menu-bar folding"
  homepage "https://github.com/gofenix/Hasp"

  depends_on macos: ">= :tahoe"

  app "Hasp.app"

  # Preferences and Application Support hold menu-bar recovery data.
  # Hasp restores visibility on normal quit.
end
