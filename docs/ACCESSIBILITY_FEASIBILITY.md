# WhatsApp macOS Desktop Accessibility 可行性验证报告

- **测试时间**：2026-12-11
- **测试环境**：macOS 15.6 (Build `24G84`)，Intel `x86_64`
- **WhatsApp Desktop 版本**：`26.41.28`（`/Applications/WhatsApp.app`）
- **动态发现的 Bundle Identifier**：`net.whatsapp.WhatsApp`（注意：WhatsApp 的 `localizedName` 包含前导不可见字符 U+200E `‎WhatsApp`，因此代码采用 `bundleIdentifier` 不区分大小写匹配 `whatsapp`，不硬编码名称）
- **实测工具**：`scripts/probe_ax.m`（编译为原生 `x86_64` 可执行文件运行）与 `Probe/main.swift`

---

## 1. 本机实测结果

在当前测试终端执行 `AccessibilityProbe` 的真实输出：

```text
[1] Running WhatsApp: YES
    Bundle ID : net.whatsapp.WhatsApp
    Name      : ‎WhatsApp
    PID       : 78983
[2] AXIsProcessTrusted(): NO
[3] MainWindow err=-25211, Windows err=-25211
[3] Could not obtain WhatsApp window.
```

### 各项能力验证结论

| 能力项 | 当前验证结论 | 说明 |
|---|---|---|
| 检测 WhatsApp 是否运行 | **已验证可用** | 通过 `NSWorkspace.shared.runningApplications` 动态发现 `net.whatsapp.WhatsApp`（PID `78983`）。 |
| 动态发现 Bundle Identifier | **已验证可用** | 运行时从 `NSRunningApplication.bundleIdentifier` 与 `/Applications/WhatsApp.app/Contents/Info.plist` 动态读取。 |
| 请求 / 检测辅助功能权限 | **已验证可用** | `AXIsProcessTrusted()` 返回 `NO`，访问主窗口返回标准错误码 `-25211` (`kAXErrorAPIDisabled`)。严格遵守 macOS 权限机制，不绕过权限。 |
| 读取当前聊天联系人名称 | **待授权后复测** | 当前终端进程未授予辅助功能权限，无法读取 WhatsApp AX 窗口树。 |
| 读取聊天消息列表与正文 | **待授权后复测** | 未获取窗口树，不能伪称已验证自动读取。 |
| 区分接收与发送消息 | **待授权后复测** | `WhatsAppInspector` 仅在 AX 元数据（`AXDescription`/`AXIdentifier`）或气泡左右对齐特征明确时才判定 `directionReliable = true`。 |
| 监听新消息 (`AXObserver` + 轮询) | **待授权后复测** | 需在授予辅助功能权限后，运行 `make probe` 或 `./scripts/check_environment.sh` 实测 `AXObserverCreate` 与通知回调。 |
| 读取 / 写入消息输入框 | **待授权后复测** | 已实现 AX 读写与剪贴板降级双链路。 |

---

## 2. 已知 WhatsApp macOS (Catalyst / AppKit Bridge) UI 限制与风险

WhatsApp macOS 原生客户端（26.x，含 `WAAppKitBridge.framework`）在 macOS Accessibility 树上存在以下常见限制：

1. **权限门禁**：未在「系统设置 → 隐私与安全性 → 辅助功能」勾选宿主应用时，所有 `AXUIElementCopyAttributeValue` 均返回 `-25211`。
2. **Catalyst 消息列表虚拟化**：消息列表通常仅暴露当前可视区域内的节点；滚动列表会导致节点回收与重建，因此必须使用消息指纹（联系人 + 方向 + 文本 SHA-256）去重，并在首次进入会话时将历史消息全部加入已见集合，防止历史消息被重复翻译。
3. **收发方向识别不确定性**：部分 WhatsApp 版本不在 `AXStaticText` 上暴露明确的 `incoming/outgoing` 标识。如果几何位置也无法稳定区分，必须判定 `directionReliable = false`。
4. **输入框 AX 写入限制**：部分 Catalyst 富文本输入框会拒绝 `AXUIElementSetAttributeValue(kAXValueAttribute)`。

---

## 3. 安全降级策略（已内置于代码）

为确保在无法稳定读取 AX 树或无法可靠区分收发方向时 **绝不误译、绝不伪装自动监听成功**：

1. **方向不可靠时自动降级**：`IncomingMessageMonitor` 检测到 `directionReliable == false` 时，自动暂停自动翻译，在菜单栏和悬浮窗展示明确提示。
2. **手动翻译降级入口**：悬浮窗底部提供「译中文」与「译发送」手动输入/粘贴框，用户选中或复制消息后即可一键翻译。
3. **发送草稿剪贴板降级**：当 AX 无法直接读取或写入 WhatsApp 输入框时，`OutgoingTranslationAssistant` 自动回退为读取剪贴板草稿、预览译文、用户确认后写入系统剪贴板（由用户手动 `⌘V` 粘贴并自行决定是否发送）。
4. **绝不自动发送**：代码不包含任何模拟回车或点击发送按钮的逻辑。

---

## 4. 授权后如何复测真实 WhatsApp

1. 打开「系统设置 → 隐私与安全性 → 辅助功能」。
2. 允许当前终端（Terminal / iTerm / Cursor）或打包后的 `ChatLingo.app`。
3. 在 WhatsApp 中打开一个任意测试会话，然后运行：

```bash
cd ChatLingo
make probe
```

观察 `[2] AXIsProcessTrusted(): YES`、`[4] Traversed N nodes`、`TextInputs`、`StaticText samples` 以及 `[5] AXObserverCreate AXError=0` 的真实输出。日志已自动脱敏（仅输出前 2 字符与长度 `<len:N>`），不会记录完整聊天正文。
