# ChatLingo V1.0 架构审计与风险评估报告

> 审计日期：2026-12-14  
> 项目路径：`/Users/apple_1/IdeaProjects/new/lanka/ChatLingo`  
> 基线版本：`v0.7.0 (build 7)`  
> 基线自测：`ChatLingoSelfTest` — **88 passed, 0 failed**  
> 目标：升级为 **在线 AI 优先 + 多 Provider 统一管理 + Argos 离线兜底 + 速度优先** 架构，严格保留既有 WhatsApp Accessibility、TCC 签名、悬浮窗、方向识别与自动翻译发送链路。

---

## 1. 当前架构

### 1.1 目录结构与构建体系

- **SwiftPM 多产物工程**（`Package.swift`，Swift 5 language mode，macOS 15.0+）：
  - `ChatLingoCore`：核心库（`ChatLingo/` 下除 `App/` 外的 23 个 Swift 文件，链接 `sqlite3`、`ApplicationServices`、`AppKit`、`Carbon`、`NaturalLanguage`、`Security`）。
  - `ChatLingo`：菜单栏应用入口（`ChatLingo/App/ChatLingoApp.swift`）。
  - `AccessibilityProbe`：AX 调试探针（`Probe/`）。
  - `ChatLingoSelfTest`：无 Xcode 环境下可独立执行的自测套件（`SelfTest/main.swift`，当前 88 项断言全部通过）。
- **打包与签名体系**（`scripts/`）：
  - `build.sh`：编译 `x86_64` release 二进制 → 暂存至 `.build/stage/ChatLingo.app` → 复制内置 Python 3.11 + Argos Translate 运行时（23,766 个已封签文件）与 `scripts/argos_bridge.py` → 调用 `sign_app.sh` 签名并用 `codesign --verify --verbose=2` 校验 → 原子替换 `dist/ChatLingo.app`。
  - `sign_app.sh`：固定 Bundle ID `com.chatlingo.macos`，本地开发使用 `ChatLingo Local Dev` 证书（SHA-1 `80214E04FA46FDF88D24D3ADD885B8A6C87FA669`），保持 `designated => identifier "com.chatlingo.macos" and certificate root = H"80214e04fa46fdf88d24d3add885b8a6c87fa669"` 不变以维持 TCC 辅助功能权限跨重编不失效。

### 1.2 模块职责清单（24 个 Swift 文件）

| 层级 | 文件 | 当前职责 |
|---|---|---|
| 应用入口 | `App/ChatLingoApp.swift` | `MenuBarExtra` 菜单栏应用、CLI 诊断参数、启动即开始监控 |
| 权限与签名 | `Accessibility/AccessibilityHelper.swift` | `AXIsProcessTrusted` 检查、WhatsApp 进程发现、运行时签名与 DR 诊断 |
| WhatsApp AX 采集 | `WhatsApp/WhatsAppInspector.swift` | 解析 Mac Catalyst WhatsApp Desktop (`26.x`) AX 树：`ChatMessagesTableView`、`WAMessageBubbleTableViewCell`、`NavigationBar_HeaderViewButton`、`ChatBar_ComposerTextView`、`ChatBar_SendButton`；裁剪左侧会话列表；识别收/发方向、群聊发送人、引用/编辑元数据剥离；稳定 `conversationID`；`<2ms` 快速读输入框与两级全量替换（AX 直写 + `⌘A`/`⌘V` 回退与读回校验） |
| 模型与语言 | `Models/Language.swift` | `LanguageCode`（`zh-CN`/`en`/`ja`/`ko`/`si`/`ta`）、`TranslationRole`、`OfflineLanguageDetector`（基于 `NaturalLanguage` `NLLanguageRecognizer` + 脚本与置信度门控） |
| 模型与配置 | `Models/ChatMessage.swift` | `WhatsAppMessage`（`conversationID`、`fingerprint`、`originalTextHash`、`occurrenceIndex`、`compositeKey`、`axFrame`）、`TranslationResult`、`TranslationCompletenessValidator`、`ManagedChatMessage`、`AppSettings` |
| 翻译引擎层 | `Translation/TranslationProvider.swift` | 旧版 `TranslationProvider` 协议（仅接受 `text/sourceLanguage/targetLanguage` 三个裸参数）与 `TranslationError` |
| 翻译引擎层 | `Translation/ArgosTranslateProvider.swift` | 调用内置 Python + `scripts/argos_bridge.py` 执行离线分段翻译、1 次失败重试、完整性统计与脱敏 `os.Logger` 诊断 |
| 翻译引擎层 | `Translation/AppleTranslationProvider.swift`、`LibreTranslateProvider.swift` | Apple 系统翻译（macOS 15 不可用自动跳过）、LibreTranslate HTTP 适配 |
| 翻译协调 | `Translation/TranslationService.swift` | 简单串联 `selectedEngine -> argos -> libreTranslate`，无 AI Provider、无上下文、无性能统计、无缓存/并发去重 |
| 消息监控 | `Services/IncomingMessageMonitor.swift` | `MessageTranslationPolicy`、`MessageTranslationPipeline`、`IncomingMessageMonitor`：AXObserver（80ms 节流）+ 1s 轮询 + 180ms 滚动布局追踪 + 发后增量扫描（`+250/+750/+1500ms`）；单调递增 `conversationGeneration` 防止跨会话串台 |
| 发送自动翻译 | `Services/OutgoingAutoSendInterceptor.swift` | `SentOriginalDraftRegistry`（内存 FIFO + 智能引号归一化 + `sendTaskID`）、`OutgoingSendState`（10 步状态机）、`CGEventTap` 拦截 `Return` 与发送按钮（保留 `Shift+Enter`、排除中文输入法候选词组字状态、翻译不完整阻断发送并保留草稿） |
| 手动草稿助手 | `Services/OutgoingTranslationAssistant.swift`、`HotkeyManager.swift` | `⌥⌘T` 全局快捷键草稿预览与手动替换/恢复 |
| 悬浮窗 UI | `Views/MessageTranslationOverlay.swift`、`FloatingOverlayPanel.swift` | 单一穿透 `NSPanel` 锚定 `messagesViewportFrame`，每条消息下方紧贴显示 32–48pt 1–2 行卡片（左收右发对齐、避障不遮挡其他消息与输入框），悬停按需展开可滚动完整译文与复制按钮，输入框上方错误 Toast |
| 设置与引导 UI | `Views/MenuBarContentView.swift`、`OnboardingView.swift`、`Services/AppViewModel.swift` | 菜单栏弹出控制面板、引导/模型下载、UserDefaults 配置持久化 |
| 存储与运行时 | `Storage/KeychainStore.swift`、`Storage/SQLiteStore.swift`、`Services/RuntimeManager.swift`、`ModelDownloadManager.swift`、`UpdateChecker.swift` | macOS Keychain 密钥存储、SQLite 联系人语言偏好与可选历史（默认关闭）、内置 Python 运行时解析与模型管理 |

---

## 2. 可以复用的模块（严禁推翻重写）

1. **`WhatsAppInspector.swift`**：WhatsApp Mac Catalyst AX 树解析、稳定 `conversationID`、私聊/群聊及发送人识别、引用消息/已编辑元数据清洗、消息 `axFrame` 与 `messagesViewportFrame`、`<2ms` 输入框读取与全量安全替换机制。
2. **`AccessibilityHelper.swift` & `scripts/sign_app.sh` & `scripts/build.sh`**：TCC 权限与 `ChatLingo Local Dev` 签名链路、内置 `runtime` 保留机制。
3. **`IncomingMessageMonitor.swift` 核心调度骨架**：`AXObserver` 节流、180ms 滚动追踪、发后增量扫描、`conversationGeneration` 跨会话隔离、`MessageTranslationPipeline` 生命周期管理。
4. **`OutgoingAutoSendInterceptor.swift` 核心事件拦截骨架**：单一 `CGEventTap`（不新增第二套拦截器）、`SentOriginalDraftRegistry`、`Shift+Enter` 放行、中文 IME 组字识别、合成单次回车发送。
5. **`MessageTranslationOverlay.swift`**：单 `NSPanel` 视口渲染、左/右对齐避障排布、悬停完整译文滚动与复制、输入框错误 Toast。
6. **`ArgosTranslateProvider.swift` & `scripts/argos_bridge.py`**：成熟的本地离线翻译引擎，升级后继续作为统一 `TranslationProvider` 下的离线兜底实现。
7. **`KeychainStore.swift` & `SQLiteStore.swift` & `OfflineLanguageDetector`**：分别复用为所有 AI Provider API Key 的钥匙串存储、可选历史/联系人偏好存储、以及 `NaturalLanguage` 本地语言识别底座。

---

## 3. 存在的问题

1. **翻译引擎层耦合与能力缺失**：
   - `TranslationProvider` 接口仅接受 `(text, sourceLanguage, targetLanguage)`，无法承载 `TranslationRequest`（请求 ID、消息 ID、会话 ID、聊天方向、对话上下文、翻译模式/风格、超时配置）。
   - `TranslationResult` 缺少 `modelID`、`duration`、`isFallback`、`errorInformation` 等路由与监控字段。
   - 不支持 OpenAI（及 OpenAI 兼容 Base URL）、Gemini、Claude、DeepL 等在线 AI 翻译引擎，导致复杂技术/商务长句仅依赖离线 Argos 时语义自然度不足。
2. **缺少智能路由、超时控制与性能统计**：
   - `TranslationService` 仅按固定顺序轮询，默认没有在线请求 3 秒超时与主→备→Argos 自动降级，也没有 EWMA / P50 / P95 响应耗时、连续失败数、健康状态统计与可选自动择优。
3. **缺少上下文感知与语义 Prompt 体系**：
   - 当前每条消息作为孤立字符串翻译，没有 `TranslationContextBuilder`（近 2–3 条消息上下文、私聊/群聊、发送方向、隐私脱敏），也没有版本化系统提示词和面向 LLM 输出的完整性/截断/数字金额日期/模型解释文本检测。
4. **缺少内存翻译缓存与并发请求合并（In-Flight Coalescing）**：
   - 相同消息或同会话重复触发会重复请求引擎；滚动/手动点击“立即翻译当前可见消息”时缺少缓存复用与在途任务合并。
5. **发送期间输入框变更未主动取消旧翻译任务**：
   - `OutgoingAutoSendInterceptor` 当前处于 `.translating` 时会吞掉重复发送，但若用户在 AI 请求的 0.5–3s 窗口内修改了输入框内容，应在写回与发送前校验草稿是否变化，若已修改则取消旧任务并中止发送旧译文，避免发错内容。
   - 现有 `OutgoingSendState` 为细粒度 10 步枚举，需要与 V1.0 要求的清晰核心阶段（`IDLE` / `TRANSLATING` / `READY_TO_SEND` / `SENDING` / `SENT` / `FAILED`）对齐并暴露轻量翻译中状态给 UI。
6. **设置界面缺少 AI 多 Provider 管理与运行态监控**：
   - `MenuBarContentView` 仅提供旧版 3 引擎下拉框，缺少独立设置窗口来管理 OpenAI/Gemini/Claude/DeepL/Argos 的启用开关、Base URL、Keychain API Key、Model ID、连通性与延迟测试、主/备引擎、超时时间、上下文条数、自动择优、缓存开关、以及实时健康与网络状态监控。
7. **离线模式与隐私约束需贯穿所有新 Provider**：
   - 必须在 `TranslationRouter` 与各在线 Provider 入口双重强制：开启离线模式后立即拦截所有新在线请求；只发送必要上下文，脱敏电话号码/联系人隐私；请求失败绝不发往未启用的备用 Provider；普通日志绝不打印聊天原文与译文。

---

## 4. 需要修改与新增的文件

### 4.1 新增文件（严格置于 `ChatLingo/Translation/` 与 `ChatLingo/Views/`）

- `ChatLingo/Translation/TranslationModels.swift`：`ProviderIdentifier`、`TranslationMode`、`TranslationStyle`、`TranslationChatType`、`TranslationContextMessage`、`TranslationContext`、`TranslationRequest`、增强版 `TranslationResult`、`ProviderConfig`、`ProviderHealthMetrics`、`TranslationSettings`、`ProviderConnectionTestResult`。
- `ChatLingo/Translation/TranslationPrompt.swift`：版本化语义翻译提示词构建器（`promptVersion = "v1.0"`），严格遵循 14 条语义翻译规范，严禁关键词替换。
- `ChatLingo/Translation/TranslationContextBuilder.swift`：基于当前会话最近 2–3 条消息构建上下文，严格限制长度并脱敏电话号码/个人敏感信息，不上传完整记录。
- `ChatLingo/Translation/TranslationCache.swift`：内存级 TTL + LRU 缓存（Key 含原文 Hash、源/目标语言、上下文 Hash、Provider/Model、Prompt 版本）与在途任务去重合并（in-flight coalescing），默认不落盘。
- `ChatLingo/Translation/OpenAITranslationProvider.swift`：OpenAI 及兼容 API Base URL 独立适配器（支持模型配置、Keychain 密钥、超时取消、连接与延迟测试）。
- `ChatLingo/Translation/GeminiTranslationProvider.swift`：Google Gemini `generateContent` 独立适配器。
- `ChatLingo/Translation/ClaudeTranslationProvider.swift`：Anthropic Claude Messages API 独立适配器。
- `ChatLingo/Translation/DeepLTranslationProvider.swift`：DeepL `/v2/translate` 独立适配器（自动处理 Free/Pro 域名及语言码映射）。
- `ChatLingo/Translation/TranslationRouter.swift`：多 Provider 路由、在线优先→备用→Argos 兜底、默认 3s 超时控制、EWMA + P50/P95 延迟与健康监控、可选自动选择最快可用引擎（绝不同时并发扣费）、完整性校验失败自动重试/降级、离线模式强阻断。
- `ChatLingo/Translation/TranslationCoordinator.swift`：统一翻译门面，编排语言检测、上下文组装、缓存与在途合并、路由执行、指标更新、网络可达性状态与运行时监控快照。
- `ChatLingo/Views/AISettingsWindow.swift`：原生 macOS 设置窗口（Provider 管理、Keychain API Key 配置、连接/延迟测试、翻译策略配置、实时引擎与健康状态监控、隐私说明）。

### 4.2 修改文件（最小必要修改）

- `ChatLingo/Models/Language.swift`：扩展 `LanguageDetector` 门面，增强低置信度交由在线 Provider 判断的能力（保留全部既有 `OfflineLanguageDetector` 行为与兼容测试）。
- `ChatLingo/Models/ChatMessage.swift`：扩展 `TranslationCompletenessValidator`（检测截断、缺失段落、数字/金额/日期异常变化、模型解释性废话而非译文，不依赖简单字符长度比例）；在 `AppSettings` 中集成向后兼容的 `TranslationSettings`（默认在线优先 + Argos 离线兜底；旧配置无缝解码）。
- `ChatLingo/Translation/TranslationProvider.swift`：升级 `TranslationProvider` 协议以支持 `translate(request: TranslationRequest) async throws -> TranslationResult`，保留便捷默认实现兼容旧调用；补充 `timeout`、`authenticationFailed`、`rateLimited`、`outputTruncated`、`incompleteTranslation` 错误类型。
- `ChatLingo/Translation/ArgosTranslateProvider.swift`：实现 `translate(request:)`，返回完整 `TranslationResult` 元数据，保留现有本地 Python 桥接与子进程清理。
- `ChatLingo/Translation/TranslationService.swift`：内部委托至 `TranslationCoordinator` / `TranslationRouter`，保留既有公开方法签名以确保现有调用方与 88 项基线测试零破坏，同时提供接受完整 `TranslationRequest` 的新入口。
- `ChatLingo/Services/IncomingMessageMonitor.swift`：维护每个会话最近消息缓冲供 `TranslationContextBuilder` 取近 2–3 条上下文；透传 `conversationID`/`messageID`/`direction`/`chatType`/`senderName` 到 `TranslationService`；保持 `conversationGeneration` 隔离与现有逻辑不变。
- `ChatLingo/Services/OutgoingAutoSendInterceptor.swift`：接入上下文与 `TranslationService`；映射明确核心发送状态（`IDLE`/`TRANSLATING`/`READY_TO_SEND`/`SENDING`/`SENT`/`FAILED`）；在翻译期间检测输入框变更并取消旧请求；展示轻量翻译中状态与失败保留草稿；复用单一 `CGEventTap`。
- `ChatLingo/Services/AppViewModel.swift`：暴露 AI 设置窗口控制、Provider Keychain 读写、连接/延迟测试、实时引擎状态监控、网络状态监控、发送中轻量状态。
- `ChatLingo/Views/MenuBarContentView.swift`：保留既有快捷开关，展示当前活跃引擎/模型/模式与最近耗时，新增“AI 翻译设置…”入口打开 `AISettingsWindow`。
- `ChatLingo/Views/MessageTranslationOverlay.swift`：增加输入框上方轻量翻译中状态提示（复用现有 Toast 面板，不弹出独立窗口）。
- `Resources/Info.plist` & `ChatLingo/Services/UpdateChecker.swift`：版本升级为 `1.0.0 (build 8)`，严格保持 `CFBundleIdentifier = com.chatlingo.macos` 不变。
- `SelfTest/main.swift`：保留全部 88 项原有测试，新增 V1.0 语义翻译、上下文、完整性、方向、性能（P50/P95）与可靠性/故障降级测试套件。

---

## 5. 可能影响的功能

1. **老用户配置兼容性**：`UserDefaults` 中已有 `v0.7.0` 编码的 `AppSettings`，新增 `TranslationSettings` 字段必须通过 `decodeIfPresent` 提供合理默认值，避免升级后配置重置。
2. **离线默认行为与无 API Key 首启体验**：新架构为“在线 AI 优先 + Argos 离线兜底”。当用户尚未配置任何在线 Provider 的 API Key 时，Router 必须快速、零等待地直接跳过未配置密钥的在线 Provider 并即时回退到 Argos，不能让用户白等 3 秒超时。
3. **自动翻译发送时延与状态机**：AI 在线请求一般耗时 400ms–1.5s，期间用户可能继续打字或反复按 Enter；必须确保重复 Enter 被吞掉、修改草稿能取消旧任务、且单条发送任务严格只进入一次 `SENDING`。
4. **群聊与私聊识别**：上下文携带发送人角色仅使用泛化标识或非隐私昵称（剥离手机号），避免把联系人手机号发送给第三方模型。
5. **macOS 签名与 TCC 权限**：新增 Swift 文件仅编译进 `Contents/MacOS/ChatLingo`，不改动 `CFBundleIdentifier` 与签名证书，但必须使用 `./scripts/build.sh` 确保内置 Python 运行时保留并重新封签通过 `codesign --verify --verbose=2`。

---

## 6. 风险及回滚方案

### 6.1 核心风险与缓解措施

| 风险 | 影响 | 缓解措施 |
|---|---|---|
| 在线 Provider 未配置密钥或网络异常导致聊天翻译卡顿 | 消息译文延迟、自动发送慢 | 1) 无密钥/未启用 Provider 跳过前直接过滤，0ms 降级 Argos；2) 严格 `URLSession` + Task 超时（默认 3s）；3) 连续失败触发健康熔断冷却期；4) 翻译全部异步执行，绝不阻塞 `AXObserver` 或 `CGEventTap` 回调线程 |
| AI 返回解释性文字或截断译文被自动发送 | 发送出错误内容给客户 | 1) 严格 `TranslationPrompt` 仅输出译文；2) 本地 `TranslationCompletenessValidator` 检测空译文、截断标记、段落缺失、关键数字/金额/日期异常变化、模型说明前缀；3) 异常自动重试一次或降级备用 Provider/Argos，全部失败则拦截发送并保留原文 |
| 隐私泄露（聊天记录/电话/API Key） | 安全合规事故 | 1) API Key 仅存 `KeychainStore`，绝不进 `UserDefaults`/源码/日志；2) 上下文限 2–3 条且脱敏手机号；3) 离线模式在 Router 与 Provider 双层拦截；4) 日志仅记录长度、语言、Provider、耗时与状态码 |
| 同一条消息重复扣费或跨会话串台 | 成本增加、译文错位 | 1) `TranslationCache` + In-Flight 请求合并；2) 默认串行主→备降级，绝不并发多引擎赛跑；3) 保留 `conversationGeneration` + `messageID` 二次校验 |
| 重编后 TCC 辅助功能权限失效 | 无法监听 WhatsApp | 严格沿用 `./scripts/build.sh` + `ChatLingo Local Dev` 签名，构建后校验 `Identifier`、`Authority` 与 `Designated Requirement` 与基线完全一致 |

### 6.2 回滚方案

1. **运行时即时回退**：用户可在菜单栏一键开启「离线模式」或在 AI 设置中禁用在线 Provider，系统在毫秒级切回纯本地 Argos 离线翻译，零网络请求。
2. **安装包原子回滚**：`./scripts/build.sh` 在 `.build/stage/ChatLingo.app` 编译并签名验证通过后才原子替换 `dist/ChatLingo.app`，任何编译或签名错误均不会破坏现有可用包。
3. **代码级回滚**：所有 V1.0 新增能力均封装在独立的 `ChatLingo/Translation/` 新文件与 `AISettingsWindow.swift` 中，未重写 `WhatsAppInspector`、`AccessibilityHelper`、`MessageTranslationOverlay` 与 `ArgosTranslateProvider` 核心，可通过 `git checkout` 精准回退至 `v0.7.0` 基线。
