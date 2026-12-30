cask "whisperjot" do
  version "0.3.0"
  sha256 "3a2b19ef52b29a3789fa417d06a3080b3b318b13972ec0470a5b0ea3cbaf228a"

  url "https://github.com/cyanxxy/whisperjot/releases/download/#{version}/WhisperJot-#{version}-macOS-arm64.zip"
  name "WhisperJot"
  desc "Dictate text at the cursor with on-device or cloud transcription"
  homepage "https://github.com/cyanxxy/whisperjot"

  depends_on arch: :arm64
  depends_on macos: :tahoe

  app "WhisperJot.app"
end
