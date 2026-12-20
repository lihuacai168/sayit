# SayIt

**Say → Type.** 纯 Swift 原生 macOS 离线语音输入工具：零 Python 依赖、无需外部服务端，单个 `.app` 内置 **Apple Silicon MLX GPU (`Qwen3-ASR-1.7B-8bit`)** 毫秒级本地转写，配合原生菜单栏、实时波形悬浮胶囊与全局双快捷键，说完即自动粘贴上屏。

<p align="center">
  <img src="docs/screenshot-menubar.png" alt="SayIt 菜单栏界面" width="320" />
</p>

## 特性
- **完全离线 & 零外部依赖**：无需 Python、无需 Docker、无需另起本地 HTTP 服务，安装 `SayIt.app` 即可直接使用。
- **Apple Silicon MLX GPU 加速 & 双模型切换**：内置 `Qwen3-ASR-1.7B-8bit`（约 1.8 GB，高精度）与 `Qwen3-ASR-0.6B-4bit`（约 400 MB，轻量极速），支持在首次引导页和顶部菜单栏一键切换，支持勾选 `hf-mirror.com` 国内镜像加速下载。
- **原生 macOS 体验**：
  - 顶部菜单栏常驻（不占 Dock），支持一键勾选 **开机自动启动**（`SMAppService`）；
  - 非激活悬浮胶囊 HUD + 7 段实时音量波形 + 系统提示音；
  - `CGEventTap` 全局双快捷键（默认 `left_ctrl+z`），支持菜单栏交互录制，自动吞掉触发键防止前台应用响铃；
  - 首次启动自带 **权限 + 模型一站式引导页**（麦克风 / 辅助功能 / 输入监控 / 模型下载进度与重试），全部就绪后即开即用；
  - 智能静音裁剪与长停顿压缩（`AudioProcessing.compactAudioSilence`）；
  - `NSPasteboard` + `Cmd+V` 极速上屏并支持自动恢复剪贴板；
  - 热更新个人词典（`~/Library/Application Support/SayIt/dictionary.json`），支持文本替换规则与识别热词。

## 系统要求
- **macOS 15.0 (Sequoia) 或更高版本**
- **Apple Silicon (M1 / M2 / M3 / M4 系列)**
- 建议 **16 GB 及以上统一内存**（`Qwen3-ASR-1.7B-8bit` 常驻约 2.5 GB）

---

## 安装

### 方式 0：让 AI Agent 帮你一键安装（推荐）
直接把下面这段提示词复制发给你的 AI 编程助手（如 Claude Code、Cursor、Codex、Antigravity 等）：

```text
请帮我安装并启动开源 macOS 离线语音输入工具 SayIt（https://github.com/lihuacai168/sayit）：
1. 先确认本机是 Apple Silicon (arm64) 且 macOS >= 15.0。
2. 如果已安装 Homebrew，请执行：
   brew tap lihuacai168/sayit https://github.com/lihuacai168/sayit
   brew trust lihuacai168/sayit
   brew install --cask lihuacai168/sayit/sayit
   如果未安装 Homebrew，请改用一键脚本安装：
   curl -fsSL https://raw.githubusercontent.com/lihuacai168/sayit/main/scripts/install.sh | sh
3. 安装完成后执行 open /Applications/SayIt.app 启动应用，并提醒我在弹出的引导页中完成「麦克风 / 辅助功能 / 输入监控」3 项授权与离线模型下载（16GB+ 内存选 1.7B，8GB 内存可选 0.6B；国内网络可勾选 hf-mirror.com 镜像加速）。
```

### 方式 1：Homebrew（推荐）
```bash
brew tap lihuacai168/sayit https://github.com/lihuacai168/sayit
brew trust lihuacai168/sayit
brew install --cask lihuacai168/sayit/sayit
```
更新：
```bash
brew upgrade --cask sayit
```

### 方式 2：一键安装脚本（不依赖 Homebrew）
```bash
curl -fsSL https://raw.githubusercontent.com/lihuacai168/sayit/main/scripts/install.sh | sh
```
指定版本安装：
```bash
SAYIT_VERSION=v0.1.0 curl -fsSL https://raw.githubusercontent.com/lihuacai168/sayit/main/scripts/install.sh | sh
```
> 以上两种方式均不会触发 macOS 未签名隔离弹窗（`com.apple.quarantine`）。

### 方式 3：手动从 GitHub Releases 下载
从 [Releases](https://github.com/lihuacai168/sayit/releases) 下载 `SayIt-vX.Y.Z-arm64.zip`，解压后拖入 `/Applications/`。
由于开源版未购买 Apple Developer ID 商业签名，浏览器手动下载后首次打开请执行：
```bash
xattr -dr com.apple.quarantine /Applications/SayIt.app
open /Applications/SayIt.app
```

---

## 使用说明
1. **首次启动权限引导**：打开 `SayIt.app` 后会自动弹出权限引导页，依次授予 **麦克风**、**辅助功能**、**输入监控** 3 项权限即可开始使用。
2. **开始说话**：按下快捷键（默认 **`Left Ctrl + Z`**）开始录音，说完再按一次立即转写并粘贴到当前光标处。
3. **自定义词典与热词**：在顶部菜单栏点击「编辑词典...」打开 `~/Library/Application Support/SayIt/dictionary.json`，将 `"enabled"` 改为 `true` 即可热生效：
   ```json
   {
     "enabled": true,
     "hotwords": ["Gemini", "Claude", "Swift", "MLX"],
     "replacements": {
       "sense voice": "SenseVoice"
     }
   }
   ```

---

## 从源码构建

需要 Xcode 16+（Xcode 26 请先安装 Metal Toolchain：`xcodebuild -downloadComponent MetalToolchain`）。

```bash
# 运行核心单元测试
swift test --filter SayItCoreTests

# 编译 Release 版并打包 dist/SayIt.app（含 MLX Metal Shader）
./scripts/build-app.sh

# 运行或安装
open dist/SayIt.app
```

> 本地频繁开发时，可在钥匙串创建一个名为 `SayIt Dev` 的自签名代码签名证书，`scripts/build-app.sh` 会自动检测并使用它签名，避免每次重新编译后 macOS 重置辅助功能与输入监控权限。

## 发布新版本（GitHub Actions 自动打包）
推送语义化版本 tag 即可触发 [.github/workflows/release.yml](.github/workflows/release.yml) 在 `macos-15` Apple Silicon runner 上自动测试、编译打包 `SayIt.app`、计算 `SHA256SUMS.txt`、发布 GitHub Release 并同步更新 [Casks/sayit.rb](Casks/sayit.rb)：

```bash
git tag v0.1.0
git push origin v0.1.0
```

## 致谢
- [soniqo/speech-swift](https://github.com/soniqo/speech-swift) — Swift MLX Qwen3-ASR 推理实现
- [ml-explore/mlx-swift](https://github.com/ml-explore/mlx-swift) — Apple Silicon MLX Swift 框架
- [Qwen3-ASR](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit) — 语音识别模型权重

## License
[MIT](LICENSE)
