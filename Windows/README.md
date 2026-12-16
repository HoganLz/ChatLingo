# Windows 客户端开发说明

当前 Windows 客户端提供手动输入、在线或 Argos 离线翻译和复制译文；翻译请求、提示词、引擎适配和完整性检查使用同一个 `ChatLingoShared` Swift 模块。API Key 和文本只通过子进程标准输入传递，不写入命令行参数或配置文件；关闭客户端后需重新输入密钥。在线翻译会把输入文本发送到所配置的翻译服务。

Windows 客户端尚未实现 WhatsApp 消息监听、草稿写入、自动发送拦截及持久设置；Windows 安装包已通过云端构建和模拟检查，但尚未完成 Windows 桌面真机验证。请勿将它视为与 macOS 功能对等或可直接发布的版本。

## 构建

需要 Windows x64、Swift for Windows 开发工具链和 .NET 8 SDK。在 PowerShell 中运行：

```powershell
.\Windows\build.ps1
```

输出位于 `dist\windows`。客户端为依赖运行时的构建；运行环境需要 .NET 8 Windows Desktop Runtime 和与构建工具链匹配的 Swift 运行时。构建脚本及运行时部署尚未在 Windows 验证。

## 离线翻译

在使用 Argos 的 Python 环境中安装 `argostranslate` 和所需语言模型，在客户端选择 Argos 后填写该环境的 `python.exe` 完整路径。客户端使用构建输出中附带的 `argos_bridge.py`，不会自动下载安装 Python 或模型。离线模式无需 API Key，也不会发起在线翻译请求；Windows 真机上的 Python 依赖和模型尚未验证。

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
