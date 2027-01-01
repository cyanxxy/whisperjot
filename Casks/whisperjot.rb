cask "whisperjot" do
  version "0.4.0"
  sha256 "fc0831dbf2084919987c437e6cd268b5385ffe7a8f29c5167c07612d97271c82"

  url "https://github.com/cyanxxy/whisperjot/releases/download/#{version}/WhisperJot-#{version}-macOS-arm64.zip"
  name "WhisperJot"
  desc "Dictate text at the cursor with on-device or cloud transcription"
  homepage "https://github.com/cyanxxy/whisperjot"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "WhisperJot.app"
end
