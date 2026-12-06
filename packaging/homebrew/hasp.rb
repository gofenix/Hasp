cask "hasp" do
  version "0.1.1-preview.1"
  sha256 :no_check # Updated automatically by scripts/release-package.py

  url "https://github.com/gofenix/Hasp/releases/download/v#{version}/Hasp-#{version}-universal.zip"
  name "Hasp"
  desc "Native macOS menu-bar utility for audio output, Bluetooth devices, appearance, and menu-bar folding"
  homepage "https://github.com/gofenix/Hasp"

  depends_on macos: ">= :tahoe"

  app "Hasp.app"

  # Preferences and Application Support hold menu-bar recovery data.
  # Hasp restores visibility on normal quit.
end
