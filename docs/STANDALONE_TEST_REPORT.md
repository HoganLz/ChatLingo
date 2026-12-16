# ChatLingo 独立安装与分发验收测试报告

- **报告更新时间**：2026-12-11
- **实测环境**：
  - 系统：macOS `15.6` (`24G84`)
  - 架构：Intel `x86_64`
  - 工具链：Command Line Tools `26.3` / `Apple Swift version 6.2.4`
  - SDK：`/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk`
  - 签名证书：`0 valid identities found`（无 Apple Developer ID 证书）

---

## 1. P0–P4 联调修复与实测结果

### 1.1 P0：Argos 本地离线翻译引擎 & 消除 `127.0.0.1:5000` 误报错
- **架构确认**：Argos Translate 采用独立子进程桥接（`argos_bridge.py`），**无需启动 `localhost:5000` HTTP 服务**。
- **消除 `Connection refused`**：`TranslationService.checkAllAvailability()` 不再在默认启动时探测 `http://127.0.0.1:5000/languages`，仅当用户显式切换为 `LibreTranslate` 时才检测连接。
- **独立 Python + Argos 运行时打包**：
  - 通过 `./scripts/bundle_runtime.sh x86_64 dist/ChatLingo.app` 将可重定位 `python-build-standalone`（Python `3.11.10` `x86_64`）+ `argostranslate 1.11.0` + `sentencepiece 0.2.0` + `numpy 1.26.4`（锁定 `numpy<2` 以兼容 Intel `torch 2.2.2`）打入 `dist/ChatLingo.app/Contents/Resources/runtime/`。
  - 在 `RuntimeManager.swift` 与 `argos_bridge.py` 注入 `KMP_DUPLICATE_LIB_OK=TRUE`、`OMP_NUM_THREADS=1`、`ARGOS_CHUNK_TYPE=MINISBD`，修复了 Intel macOS 下 `ctranslate2`/`torch` OpenMP 冲突导致的 SIGSEGV（退出码 139）。
  - 新增 `ArgosTranslateProvider.healthCheck()` 与 `terminateActiveProcesses()`，并在 `AppViewModel.shutdown()` 监听 `NSApplication.willTerminateNotification` 退出时清理子进程。
- **真实离线中英互译实测（使用应用内嵌 `dist/ChatLingo.app/Contents/Resources/runtime/bin/python3`）**：
  - 模型下载：`en→zh`、`zh→en` 已下载并缓存至 `~/Library/Application Support/ChatLingo/models/`。
  - `EN → ZH`：`"Hello, are we still meeting tomorrow afternoon?"` → `"你好 我们明天下午还要开会吗?"`（通过）
  - `ZH → EN`：`"明天下午三点开会可以吗？"` → `"Can we meet tomorrow at 3:00?"`（通过）

### 1.2 P1：WhatsApp 活跃聊天与消息方向识别 (`WhatsAppInspector`)
- **修复无法检测活跃聊天**：在 AX 树深度优先遍历中对左侧会话列表侧边栏子树提前剪枝（`frame.maxX <= chatPaneMinX`），并将节点预算提升至 `2500`、深度 `24`，防止侧边栏耗尽节点预算导致右侧聊天窗口未被访问。
- **消息方向识别**：`WhatsAppInspector.classifyDirection` 仅依据已验证的 AX 元数据（`AXDescription`/`AXIdentifier`/`AXHelp` 中的收发/已送达/已读语义）或严格不重叠的左右对齐边界判定 `.incoming`/`.outgoing`，**绝不依据气泡颜色猜测**；无法可靠区分方向时保持 `.unknown` 并暂停自动翻译，并在 `diagnosticNote` 记录具体节点数与失败原因。

### 1.3 P2：语言支持与 Apple Translation `si`/`ta` 防护
- `AppleTranslationProvider` 新增显式支持白名单 `appleSupportedLanguages = [.zhCN, .en, .ja, .ko]`，不再向 Apple `LanguageAvailability` 传入 `si`/`ta`，彻底消除 `invalid locale` 报错。
- `TranslationService.translate` 在当前引擎返回 `.unsupportedLanguage` 时自动尝试回退至其他可用引擎，不会导致应用初始化失败。

### 1.4 P3 & P4：安全行为与验收自测 (`ChatLingoSelfTest`)
- **`swift run ChatLingoSelfTest`**：**`37 passed, 0 failed`**，端到端实测通过：
  - macOS 15 Apple Translation 返回 `isAvailable == false`（绝不假成功），且自动路由至 `Argos Translate (本地离线)`
  - 源语言与目标语言相同时抛出 `TranslationError.sameLanguage`，绝不把原文复制成假译文
  - Swift `TranslationService` 调用应用内嵌 `dist/ChatLingo.app/Contents/Resources/runtime` 完成真实离线中英互译：
    - `EN → ZH`：`"Good morning, let's review the contract today."` → `"早上好,让我们审查今天的合同。"`（引擎：`Argos Translate (本地离线)`）
    - `ZH → EN`：`"请帮我确认一下明天的会议时间。"` → `"Please confirm tomorrow's meeting time."`（引擎：`Argos Translate (本地离线)`）
  - 双向语言方向自动路由（输入中文 → `ZH → EN`；输入英文 → `EN → ZH`）
  - 底部按钮已明确命名为「智能翻译」与「翻译并替换草稿」，绝不自动点击发送、绝不模拟回车
  - 消息方向识别（incoming / outgoing / 左对齐 / 右对齐 / 模糊气泡降级 `.unknown`）
  - 历史消息屏蔽、滚动去重、不误译发出消息
  - 发送草稿整段替换、原始中文仅暂存内存、一键恢复中文原文
  - Apple Translation 对 `si`/`ta` 干净返回 `.unsupportedLanguage` 不崩溃
  - 默认启动不探测 `localhost:5000`、退出自动清理子进程
  - WhatsApp 窗口选择优化：优先选择面积最大的可见窗口（规避 Catalyst 隐藏辅助窗口）

---

## 2. `dist/ChatLingo.app` 打包审计结果 (`./scripts/audit_bundle.sh`)

- **二进制架构 (`lipo -info`)**：`x86_64`（Intel 原生 Mach-O）
- **动态库依赖 (`otool -L`)**：**PASS** — 仅链接 `/System/Library/Frameworks/*` 与 `/usr/lib/*`，零 `/usr/local/`、`/opt/homebrew/`、`/Users/` 依赖。
- **内置翻译资源**：
  - `Contents/Resources/argos_bridge.py`：**PASS**
  - `Contents/Resources/runtime/bin/python3`：**PASS**（已打包 23,766 个资源文件，无需用户安装 Python）
- **代码签名与公证**：`Signature=adhoc`、`TeamIdentifier=not set`、`spctl: rejected`（本地开发测试包，未伪造 Developer ID 签名或公证）。

---

## 3. 尚未完成的实机验收项

| 验收项 | 状态 | 说明 |
|---|---|---|
| 真实 WhatsApp 授权后的活跃聊天与收发方向端到端联调 | **待用户启动新版 `dist/ChatLingo.app` 实测** | 本次已重新构建并 ad-hoc 签名 `dist/ChatLingo.app`（因重新签名，需在「系统设置 → 隐私与安全性 → 辅助功能」重新勾选一次 `ChatLingo`）。 |
| 无 Python / 无开发工具的干净 Mac 实机运行 | **待外部机器实测** | 应用已内嵌完整 `x86_64` Python + Argos 运行时且 `otool -L` 零外部路径依赖。 |
| Universal 2 / Apple Silicon (`arm64`) DMG 与 M 系列实机验证 | **待构建与实机测试** | 尚未生成正式签名的三套 DMG 与 Apple Silicon 实机验证。 |
