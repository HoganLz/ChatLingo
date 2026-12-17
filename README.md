# ChatLingo — 跨平台翻译助手

ChatLingo 支持 macOS 和 Windows，共用 Swift 翻译核心。Windows 客户端提供与 Mac 对应的翻译 Provider、主备与最快引擎选择、离线模式与 Argos 模型管理、收发语言偏好、翻译风格、上下文、术语表、缓存、可选加密历史、更新检查和 WhatsApp 草稿/消息翻译。Apple Translation Framework 是 macOS 专属；两端的 WhatsApp 自动化依赖各自平台的辅助功能接口，具体差异及 Windows 实测范围见 [Windows 说明](Windows/README.md)。

macOS 客户端使用 SwiftUI、AppKit 和 macOS Accessibility API，支持 Intel `x86_64`；Windows 客户端的构建、离线翻译和功能限制详见 [Windows 说明](Windows/README.md)。

以下核心特性及操作说明描述 macOS 客户端；Windows 使用对应的 Argos 离线引擎，并通过 Windows UI Automation 实现桌面自动化。各平台差异和 Windows 构建说明见 [Windows 说明](Windows/README.md)。

## 核心特性

- **原生 macOS Menu Bar 应用**：无浏览器套壳，支持可拖动、可置顶、可调透明度的独立翻译悬浮窗，默认停靠屏幕右上方，不遮挡 WhatsApp 底部输入框。
- **可替换翻译引擎架构 (`TranslationProvider`)**：
  1. **Argos Translate（本地离线，推荐）**：通过本地 Python 桥接 `scripts/argos_bridge.py` 离线运行，无需购买任何商业 API。
  2. **Apple Translation Framework（系统离线）**：支持 macOS 15+ 系统离线语言包检测与调用，缺少语言包时明确提示下载路径。
  3. **LibreTranslate（可配置服务）**：支持自建本地或远程 LibreTranslate 服务；开启离线模式时自动阻止外网请求；可选 API Key 保存在 macOS Keychain。
- **多语言支持**：简体中文 (`zh-CN`)、英语 (`en`)、日语 (`ja`)、韩语 (`ko`)，并内置僧伽罗语 (`si`)、泰米尔语 (`ta`) 语言代码与本地离线语种识别。
- **接收消息自动翻译与安全降级**：结合 `AXObserver` 与受控轮询监听当前聊天窗口，自动按 SHA-256 指纹去重、不重复翻译历史消息、不误将自己发送的消息当作收到消息；当无法可靠区分收发方向时自动降级为手动翻译模式。
- **发送消息草稿翻译（`⌥⌘T`）**：读取选中文本或输入框草稿（或剪贴板降级），根据当前联系人常用语言（如日语联系人 → `中文→日语`，默认 `中文→英语`）生成预览；**必须经用户确认后才写入输入框或剪贴板，绝不自动发送消息**。
- **隐私优先**：默认不保存聊天正文、不上传聊天记录、不读取 WhatsApp 私有数据库、不记录键盘输入。

---

## 环境检查

```bash
cd ChatLingo
./scripts/check_environment.sh
```

检查项目包括：macOS 版本、CPU 架构 (`x86_64`)、Swift/Xcode 工具链（含自动检测 CommandLineTools `SwiftBridging` 冲突）、WhatsApp 安装与运行状态、辅助功能权限实测、以及 Argos / Apple / LibreTranslate 引擎状态。

---

## 安装与构建（Intel Mac `x86_64`）

### 1. 工具链前提

- 需要可用的 Swift 5.9+ 工具链（完整 Xcode 或健康的 CommandLineTools）。
- 如果 `./scripts/check_environment.sh` 提示存在 `/Library/Developer/CommandLineTools/usr/include/swift/module.modulemap` 冲突（macOS 增量升级 CommandLineTools 残留 bug），先执行一次修复：

```bash
sudo rm -f /Library/Developer/CommandLineTools/usr/include/swift/module.modulemap
```

或重装 CommandLineTools / 从 App Store 安装 Xcode：

```bash
sudo rm -rf /Library/Developer/CommandLineTools && xcode-select --install
```

### 2. 构建 `dist/ChatLingo.app`

```bash
./scripts/build.sh
```

输出产物：`dist/ChatLingo.app`（`x86_64` 架构，已完成 ad-hoc 签名）。

### 3. 启动与安装

```bash
# 直接运行
./scripts/run.sh

# 安装到 /Applications/ChatLingo.app
./scripts/install.sh
```

---

## 下载本地离线翻译模型（Argos Translate）

本机默认未预装 `argostranslate` 及离线语言包。如需完全离线翻译（例如英文 ↔ 简体中文、日语 ↔ 简体中文），执行：

```bash
pip3 install argostranslate
python3 - << 'EOF'
import argostranslate.package
argostranslate.package.update_package_index()
available = argostranslate.package.get_available_packages()
for src, dst in [("en", "zh"), ("zh", "en"), ("ja", "en"), ("en", "ja")]:
    pkg = next((p for p in available if p.from_code == src and p.to_code == dst), None)
    if pkg:
        argostranslate.package.install_from_path(pkg.download())
        print(f"Installed {src} -> {dst}")
EOF
```

或者使用 macOS 15 系统自带的 **Apple Translation**：前往「系统设置 → 通用 → 语言与地区 → 翻译语言」下载「中文（简体）」「英语」「日语」「韩语」等离线语言包，然后在 ChatLingo 菜单栏将引擎切换为 `Apple Translation (系统)`。

---

## 测试真实 WhatsApp 消息

1. 打开 WhatsApp Desktop 并登录，进入一个测试聊天窗口。
2. 在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 `ChatLingo.app`（及用于 CLI 探测的终端）。
3. 运行 `make probe` 验证 AX 节点读取结果（详见 `docs/ACCESSIBILITY_FEASIBILITY.md`）。
4. 启动 ChatLingo：
   - **测试接收翻译**：让对方发一条英文消息（例如 `Hello, are you free tomorrow?`），查看悬浮窗是否显示中文译文。若 WhatsApp 当前版本 AX 无法区分方向，应用会提示安全降级，可在悬浮窗底部粘贴手动翻译。
   - **测试发送翻译**：在 WhatsApp 输入框输入中文（例如 `明天下午三点开会可以吗？`），按快捷键 `Option + Command + T` (`⌥⌘T`)，在悬浮窗确认英文译文后点击「确认写入 / 复制」，确认消息**不会被自动发送**。

## License

MIT License — 详见 [LICENSE](LICENSE)。
