cask "sayit" do
  arch arm: "arm64"

  version "0.1.6"
  sha256 "8ac3a6ce30ea5c155d783610f3383f5e6b8d512295c378c257a53c2a5e1b44b7"

  url "https://github.com/lihuacai168/sayit/releases/download/v#{version}/SayIt-v#{version}-#{arch}.zip"
  name "SayIt"
  desc "Offline macOS voice-to-text dictation powered by Apple Silicon MLX (Qwen3-ASR 1.7B)"
  homepage "https://github.com/lihuacai168/sayit"

  depends_on arch: :arm64
  depends_on macos: :sequoia

  app "SayIt.app"

  postflight do
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/SayIt.app"],
                   must_succeed: false
  end

  zap trash: [
    "~/Library/Application Support/SayIt",
    "~/Library/Preferences/io.github.lihuacai168.sayit.plist",
  ]
end
