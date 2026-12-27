cask "hasp" do
  version "0.2.0"
  sha256 "0970da8b625cbfceb48ba38a3f5582db85ef757e0f7ddd8d98d8ba247de5659d"

  url "https://github.com/gofenix/Hasp/releases/download/v#{version}/Hasp-#{version}-universal.zip"
  name "Hasp"
  desc "Native macOS menu-bar utility for audio output, Bluetooth devices, appearance, and menu-bar folding"
  homepage "https://github.com/gofenix/Hasp"

  depends_on macos: ">= :tahoe"

  app "Hasp.app"

  # Preferences and Application Support hold menu-bar recovery data.
  # Hasp restores visibility on normal quit.
end
