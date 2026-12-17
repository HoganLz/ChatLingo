# Windows 客户端说明

Windows 客户端与 macOS 共用 `ChatLingoShared` 翻译提示词、Provider 和完整性校验。当前界面提供 OpenAI 兼容服务、Gemini、Claude、DeepL 和 Argos；各 Provider 的地址、模型、API Key 分别保存，密钥使用当前 Windows 用户的 DPAPI 加密。支持主引擎、一个备用在线引擎、失败时 Argos 兜底、纯离线开关、请求超时、翻译风格、术语表、可见消息上下文、内存缓存，以及收件/草稿独立目标语言。

WhatsApp 功能包括轮询当前窗口、方向可靠时自动翻译新收到的消息、手动翻译当前可见消息、消息附近浮窗、Ctrl+Alt+T 草稿翻译预览，以及确认后写回输入框或剪贴板。确认操作不会发送消息。API Key 和正文通过子进程标准输入传给共享翻译核心，不进入命令行参数或配置文件。在线 Provider 会收到待翻译正文及用户启用的有限上下文；纯离线模式只调用 Argos。设置还包括主备引擎失败切换、基于本机历史耗时的最快引擎选择、Argos 模型检查与下载、可选加密翻译历史、Provider 连接测试和 GitHub 版本检查。

Windows 使用 Argos 离线引擎对应 macOS 的本地翻译能力；Apple Translation Framework 只存在于 macOS，Windows 无法调用该系统框架。Windows UI Automation 与 macOS Accessibility 的节点结构不同，方向判断基于消息在窗口中的左右位置；无法识别两侧消息时会停止自动翻译。草稿写回需要 WhatsApp 暴露可写的 ValuePattern，失败时保留原草稿并可改用剪贴板。Windows UI 自动化、真实 WhatsApp 消息分类、图片说明节点、浮窗避让、热键、安装后运行和本地模型环境仍需在 Windows 桌面实测；当前环境完成了 Windows x64 云构建和安装包生成，没有可供实际桌面验证的 Windows WhatsApp。

## 构建

需要 Windows x64、Swift for Windows 开发工具链和 .NET 8 SDK。在 PowerShell 中运行：

```powershell
.\Windows\build.ps1
```

输出位于 `dist\windows`。客户端为依赖运行时的构建；运行环境需要 .NET 8 Windows Desktop Runtime 和与构建工具链匹配的 Swift 运行时。构建脚本及运行时部署尚未在 Windows 验证。

## 离线翻译

在安装了 `argostranslate` 的 Python 环境中，选择 Argos 模型语言对并点击“下载并安装所选模型”，可在客户端检查模型和查看安装进度。客户端使用构建输出中附带的 `argos_bridge.py`，不会自动安装 Python 或 `argostranslate` 依赖；首次下载模型需要联网。纯离线模式下不会发起翻译、模型下载或在线更新请求。Windows 真机上的 Python 依赖和模型仍需验证。

## 检查 WhatsApp 可访问性

先打开 Windows 版 WhatsApp 和测试会话，在 PowerShell 中运行：

```powershell
dotnet run --project .\Windows\WhatsAppProbe\WhatsAppProbe.csproj
```

工具仅读取界面树，默认不显示节点名称和自动化标识，不点击或发送消息。添加 `-- --show-text` 可显示这些信息以便诊断；输出可能包含聊天内容和联系人信息，应只在测试会话中使用并妥善处理。需要分别验证接收消息、自己的消息、输入框和切换会话，确认能否可靠识别方向及写入草稿后，才能设计自动化功能。

## 共享模块验证

```powershell
swift run --package-path SharedTests ChatLingoSharedTests
swift build --product ChatLingoSharedCommand
python SharedTests/provider_integration.py (Join-Path (swift build --show-bin-path) 'ChatLingoSharedCommand.exe')
```

第一项检查语言、提示词、完整性校验及离线拦截；第二项集成检查使用本地模拟 HTTP 服务和临时离线桥接，不调用线上翻译服务。这些检查已在 macOS 和 Windows 云端构建机运行。
