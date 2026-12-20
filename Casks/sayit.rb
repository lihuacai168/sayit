cask "sayit" do
  arch arm: "arm64"

  version "0.1.2"
  sha256 "132f1e3fbd8a7efe8f5b7f2e2fd6ba0de43945fad0d0f71b12c35d59e461286d"

  url "https://github.com/lihuacai168/sayit/releases/download/v#{version}/SayIt-v#{version}-#{arch}.zip"
  name "SayIt"
  desc "Offline macOS voice-to-text dictation powered by Apple Silicon MLX (Qwen3-ASR 1.7B)"
  homepage "https://github.com/lihuacai168/sayit"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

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
