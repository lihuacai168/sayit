cask "sayit" do
  arch arm: "arm64"

  version "0.1.4"
  sha256 "04fb081e83173883a26c8bd11cc899ab25e6acf6d30fccb7055eb16f851a7edf"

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
