
<div align="center">

# SwiftFlash

**原生 Swift / AppKit + CoreText 打造的极速 macOS 轻量代码编辑器。**

**A fast native macOS code editor built with Swift, AppKit, and CoreText.**

免费开源 · 本地运行 / Free & open source · Runs locally on your Mac

[English](#english) · [中文](#中文) · [安全说明 / Security](SECURITY.md)

![platform](https://img.shields.io/badge/platform-macOS%2014%2B%20(Apple%20Silicon)-blue)
![license](https://img.shields.io/badge/license-MIT-green)

</div>

---
## 中文

### ✨ 功能

- ⚡ **CoreText 高性能编辑** —— 基于 `CodeEditTextView` 与 AppKit 原生渲染，支持语法高亮、行注释（`⌘/`）、多光标选词（`⌘D`）、行移动/复制/删除与低延迟大文件滚动。
- 🧠 **LSP 代码智能与符号导航** —— 内置 6 种语言服务器探测与一键安装，支持自动补全、悬停类型/文档（`⌘K`）、跳转定义（`F12`）、查找引用（`⇧F12`）、代码格式化（`⌥⇧F` / 保存时自动格式化）与符号大纲（`⌘⇧O`）。可预览符号重命名和代码操作涉及的跨文件修改。
- 🪟 **分屏编辑、多窗口与会话持久化** —— 左右分屏对照编辑（`⌘\`）、多独立窗口（`⌘⇧N`）、命令面板（`⌘⇧P`）、导航历史（`⌃-` / `⌃⇧-`），自动监听外部文件变更（FSEvents）并恢复标签页与光标位置。支持延时或失焦自动保存，异常退出后可将草稿恢复为独立副本。
- **文件对比** —— 在「文件 → 对比文件」中选择两个文本文件，或右键标签页与其他文件对比。可切换并排和统一视图。已打开的文件使用当前窗口中的编辑内容，包括未保存的修改。
- 🕘 **本地文件历史** —— 右键文件标签页或在命令面板中选择「本地文件历史」，可比较、恢复和撤销。首次编辑保留原文，普通编辑每 10 分钟最多记录一次，空闲时不记录。快照在本机以明文保存，跳过常见敏感路径与超过 5 MiB 的文件，每个路径最多 20 版，保留 30 天，总量上限 200 MiB。
- 🗂 **多项目、Worktree 与分支切换** —— 顶部栏一键切换最近项目（`⌃⌘O`）、Git Worktree（`⌘⇧W`）与分支（`⌘⇧B`）。
- 🔀 **内置 Git 面板与 Diff 视图** —— 查看变更（已暂存 / 未暂存 / 未跟踪）、行内 Gutter Diff 标记与 Hunk 暂存/撤销、提交历史、按领先/落后状态动态切换的远程操作按钮，以及多服务商 AI 提交信息生成（API Key 安全存储于 macOS Keychain）。
- **Git 历史与行归属** —— 在 Git 侧栏的「历史」中点击「在编辑区打开 Git 历史」，按提交说明、哈希、作者或仓库相对路径筛选。右键代码可开启「显示当前行 Git 归属」（默认关闭），选中代码后可「查看选区 Git 历史」。未保存选区无法可靠对应到 HEAD 时，可改看文件 Git 历史。
- 📝 **原生 Markdown 实时预览** —— 支持 `⌘⇧V` 侧边/全屏实时预览，原生解析标题、表格、代码块高亮、任务列表与安全本地/HTTPS 图片。
- 🔍 **快速打开与全局搜索替换** —— `⌘P` 模糊定位工作区文件、`⌘T` 工作区符号跳转，`⌘⇧F` 支持流式 ripgrep 搜索、大小写/全词/正则/通配符过滤。批量替换可按文件和匹配项预览、勾选，取消后保留已完成的修改。
- 💻 **原生 PTY 多标签终端、任务与脚本运行** —— `⌘J` 呼出完整交互式 PTY 终端（支持多标签页 `⌃⇧\``、`⌘` 点击路径跳转与 TUI 程序），`⌘R` / `⌘U` 一键运行与测试项目，并支持零运行时 User Scripts 菜单。
- 🎨 **主题、字体与插件生态** —— `⌘,` 调整多款深浅主题、社区 JSON 主题插件与排版参数，支持自定义 `languages.json` 与从 [swiftflash-plugins](https://github.com/funny-dog/swiftflash-plugins) 在线安装简体中文等界面语言包。

### 项目设置

在 `.swiftflash/settings.json` 中可配置缩进、自动折行、保存清理、保存时格式化和文件过滤。项目值优先于全局设置，启用 `.editorconfig` 时，匹配的文件规则优先。默认保存非空文件时会补末尾换行，设置 `"insertFinalNewline": false` 可关闭。

### 📥 安装

要求 **macOS 14+（Sonoma）、Apple Silicon（arm64）**。

#### 方式一：Homebrew（推荐）

```bash
brew install --cask funny-dog/tap/swiftflash
```

> Homebrew 安装会移除隔离属性以跳过 Gatekeeper 首次检查；若希望保留系统检查，请使用 DMG 安装。Tap 由本项目维护，并非 Homebrew 官方仓库。

#### 方式二：DMG 手动安装

前往 [GitHub Releases](https://github.com/funny-dog/SwiftFlash/releases/latest) 下载 `SwiftFlash.dmg`，拖入 `Applications`。当前版本为自签名、未经 Apple 公证，首次打开被拦截时，可在 **系统设置 → 隐私与安全性 → 仍要打开** 放行，或执行：

```bash
xattr -dr com.apple.quarantine /Applications/SwiftFlash.app
```

#### 方式三：从源码构建

```bash
bash scripts/build.sh
bash scripts/install-local.sh
```

> 开发者如需稳定证书签名，可先运行 `bash scripts/setup-signing.sh`。

### ⌨️ 常用快捷键

- `⌘⇧P`：命令面板
- `⌘P` / `⌘⇧O` / `⌘L`：快速打开文件 / 文件符号大纲 / 跳转到行
- `⌘⇧F` / `⌘F` / `⌥⌘F`：全局搜索替换 / 文件内查找 / 查找替换
- `⌘\` / `⌘⇧N`：左右分屏编辑 / 新建窗口
- `⌃-` / `⌃⇧-`：导航后退 / 前进
- `F12` / `⇧F12` / `⌘K` / `⌥⇧F`：跳转定义 / 查找引用 / 悬停文档 / 格式化文档
- 单击行号选中整行，拖动或按住 Shift 点击另一行可扩选
- ⌥ 单击增删光标，⌘⌥↑ / ↓ 向上或向下添加光标，Esc 回到单个选区
- ⌘D 从光标处按完整单词选取，手动框选后按选中文字匹配，⌘⇧L 选中所有匹配
- `⌥↑↓` / `⌥⇧↑↓` / `⌘⇧K`：移动行 / 复制行 / 删除行
- `⌘O` / `⌃⌘O` / `⌘⇧W` / `⌘⇧B`：打开文件夹 / 切换项目 / Worktree / 分支
- `⌘B` / `⌃⇧G` / `⌘J` / `⌃⌘D`：侧边栏 / Git 面板 / 集成终端 / Git Diff
- `⌘R` / `⌘U` / `⌘.`：运行 / 测试 / 停止任务
- `⌘,`：主题、字体、语言与 LSP 设置

---

## English

### ✨ Features

- ⚡ **CoreText High-Performance Editing** — Built natively with Swift, AppKit, and `CodeEditTextView` with syntax highlighting, line commenting (`⌘/`), multi-cursor selection (`⌘D`), and line editing actions.
- 🧠 **LSP Intelligence & Symbol Outline** — Auto-detects and installs 6 language servers with completion, hover docs (`⌘K`), go-to-definition (`F12`), find references (`⇧F12`), formatting (`⌥⇧F` & Format on Save), and symbol outline (`⌘⇧O`). Preview cross-file edits from symbol renames and code actions.
- 🪟 **Split Editor, Multi-Window & Session Persistence** — Side-by-side split editing (`⌘\`), multi-window support (`⌘⇧N`), Command Palette (`⌘⇧P`), navigation history (`⌃-` / `⌃⇧-`), FSEvents file watching, and persistent sessions. Auto-save after a delay or when focus changes. After an unexpected exit, recover drafts as separate copies.
- **File comparison** — Choose File → Compare Files or use a tab’s Compare With menu. Switch between side-by-side and unified views. Open files include unsaved edits from the current window.
- 🕘 **Local File History** — Use the tab context menu or Command Palette to compare and restore versions. You can undo a restore. The first edit captures the original text. Ordinary edits trigger at most one snapshot every 10 minutes, with none during idle time. Snapshots are stored locally in plain text. Common sensitive paths and files over 5 MiB are skipped. History keeps up to 20 versions per path for 30 days, capped at 200 MiB overall.
- 🗂 **Project, Worktree & Branch Switchers** — Quickly jump between projects (`⌃⌘O`), Git worktrees (`⌘⇧W`), and branches (`⌘⇧B`) from the titlebar.
- 🔀 **Integrated Git Panel & Diff Viewer** — Inspect staged/unstaged/untracked changes, inline gutter diff bars with hunk stage/revert, commit history, dynamic ahead/behind remote actions, and multi-provider AI commit message generation with macOS Keychain storage.
- **Git History and Line Blame** — Choose Open Git History in Editor from the Git sidebar’s History panel. Filter by message, hash, author or repository-relative path. Right-click code to enable Show Current Line Blame (off by default) or select text and choose Show Git History for Selection. If unsaved lines cannot be mapped reliably to HEAD, open the file’s Git history instead.
- 📝 **Native Markdown Live Preview** — Zero-dependency split or full-pane live preview with headings, tables, syntax-highlighted code blocks, task lists, and safe local/HTTPS image loading.
- 🔍 **Quick Open & Workspace Search/Replace** — Fuzzy file navigation (`⌘P`), workspace symbol search (`⌘T`), and streaming ripgrep search/replace (`⌘⇧F`) with regex, whole word, case sensitivity, and glob filters. Preview and select individual files or matches before replacing. Cancelling leaves completed edits in place.
- 💻 **Real PTY Multi-Tab Terminal, Tasks & User Scripts** — Full interactive PTY shell tabs (`⌘J` / `⌃⇧\``) with `⌘`-click path navigation, one-click project run & test (`⌘R` / `⌘U`), and zero-runtime User Scripts.
- 🎨 **Themes, Typography & Plugins** — Customize dark/light themes, community JSON theme plugins, custom `languages.json`, fonts (`⌘,`), and language packs such as Simplified Chinese from [swiftflash-plugins](https://github.com/funny-dog/swiftflash-plugins).

### Project settings

Use `.swiftflash/settings.json` for indentation, wrapping, save cleanup, format on save, and file filters. Project values override global settings. Matching `.editorconfig` rules take precedence when enabled. Saving a nonempty file adds a missing final newline by default. Set `"insertFinalNewline": false` to turn this off.

### 📥 Installation

Requires **macOS 14+ (Sonoma)** on **Apple Silicon (arm64)**.

#### Option 1: Homebrew (Recommended)

```bash
brew install --cask funny-dog/tap/swiftflash
```

> The cask removes the quarantine attribute after installation to skip the Gatekeeper first-launch prompt. Use the DMG installer if you prefer to keep Gatekeeper checks intact.

#### Option 2: Manual DMG Install

Download `SwiftFlash.dmg` from [GitHub Releases](https://github.com/funny-dog/SwiftFlash/releases/latest) and drag `SwiftFlash.app` into `/Applications`. Because the release is self-signed and not notarized by Apple, allow it under **System Settings → Privacy & Security → Open Anyway**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/SwiftFlash.app
```

#### Option 3: Build from Source

```bash
bash scripts/build.sh
bash scripts/install-local.sh
```

> Run `bash scripts/setup-signing.sh` once if you want to sign builds with a persistent self-signed certificate.

### 📄 License

[MIT License](LICENSE). Includes vendored [CodeEditTextView](Vendor/CodeEditTextView/LICENSE.md) (MIT) and the [Lilex](https://github.com/zed-industries/zed/tree/main/assets/fonts/lilex) Regular and Italic fonts ([SIL OFL 1.1](Sources/SwiftFlash/Resources/Fonts/Lilex-OFL.txt)).
