import Foundation
import ChatLingoShared

/// Descriptor of an offline Argos translation model pack.
public struct OfflineModelPack: Identifiable, Equatable, Sendable {
    public let id: String
    public let source: LanguageCode
    public let target: LanguageCode
    public let title: String

    public init(source: LanguageCode, target: LanguageCode) {
        self.id = "\(source.argosCode)->\(target.argosCode)"
        self.source = source
        self.target = target
        self.title = "\(source.shortLabel) → \(target.shortLabel)"
    }
}

/// Download/install state for a single language model pack.
public enum ModelPackState: Equatable, Sendable {
    case notInstalled
    case downloading(progress: Double, stage: String)
    case installed
    case failed(message: String)
}

/// Manages first-launch and on-demand offline model downloads with progress reporting, caching, and retry.
@MainActor
public final class ModelDownloadManager: ObservableObject {
    public static let defaultPacks: [OfflineModelPack] = [
        OfflineModelPack(source: .en, target: .zhCN),
        OfflineModelPack(source: .zhCN, target: .en),
        OfflineModelPack(source: .ja, target: .en),
        OfflineModelPack(source: .en, target: .ja),
        OfflineModelPack(source: .ko, target: .en),
        OfflineModelPack(source: .en, target: .ko)
    ]

    @Published public var states: [String: ModelPackState] = [:]
    @Published public var runtimeReady: Bool = false
    @Published public var runtimeStatusMessage: String = "正在检测内置翻译运行时..."

    public init() {
        for pack in Self.defaultPacks {
            states[pack.id] = .notInstalled
        }
    }

    public func refreshInstalledModels() async {
        guard let runtime = RuntimeManager.resolveRuntime() else {
            runtimeReady = false
            runtimeStatusMessage = "未检测到内置 Python/Argos 运行时（请使用完整安装包或切换 Apple Translation）"
            return
        }

        let result = await runBridgeCommand(runtime: runtime, arguments: ["check"])
        guard let data = result.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["ok"] as? Bool) == true else {
            runtimeReady = false
            let err = (try? JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])?["error"] as? String
            runtimeStatusMessage = err ?? "Argos 运行时未就绪"
            return
        }

        runtimeReady = true
        runtimeStatusMessage = runtime.isBundledRuntime ? "内置离线运行时就绪" : "本地运行时就绪（开发模式）"

        let installedPairs = Set(
            (json["pairs"] as? [[String]] ?? [])
                .filter { $0.count == 2 }
                .map { "\($0[0])->\($0[1])" }
        )

        for pack in Self.defaultPacks {
            if installedPairs.contains(pack.id) {
                states[pack.id] = .installed
            } else if case .downloading = states[pack.id] {
                continue
            } else {
                states[pack.id] = .notInstalled
            }
        }
    }

    /// Downloads and installs a specific language model pack into ~/Library/Application Support/ChatLingo/models/.
    /// Supports retry when previous download failed.
    public func downloadModel(_ pack: OfflineModelPack, offlineMode: Bool) async {
        if offlineMode {
            states[pack.id] = .failed(message: "当前已开启离线模式，请先关闭离线模式以首次下载语言模型")
            return
        }

        guard let runtime = RuntimeManager.resolveRuntime() else {
            states[pack.id] = .failed(message: "未找到内置运行时，无法自动下载模型")
            return
        }

        states[pack.id] = .downloading(progress: 0.1, stage: "正在获取模型索引...")

        let outcome = await runBridgeCommandStreaming(
            runtime: runtime,
            arguments: ["install", pack.source.argosCode, pack.target.argosCode]
        ) { [weak self] progress, stage in
            Task { @MainActor [weak self] in
                self?.states[pack.id] = .downloading(progress: progress, stage: stage)
            }
        }

        if outcome.success {
            states[pack.id] = .installed
        } else {
            states[pack.id] = .failed(message: outcome.errorMessage ?? "模型下载失败，请点击重试")
        }
    }

    private func runBridgeCommand(runtime: RuntimeEnvironment, arguments: [String]) async -> (stdout: String, exitCode: Int32) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: runtime.pythonExecutable)
                process.arguments = [runtime.bridgeScriptPath] + arguments
                process.environment = runtime.processEnvironment

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = Pipe()

                do {
                    try process.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: (String(data: data, encoding: .utf8) ?? "", process.terminationStatus))
                } catch {
                    continuation.resume(returning: ("", -1))
                }
            }
        }
    }

    private func runBridgeCommandStreaming(
        runtime: RuntimeEnvironment,
        arguments: [String],
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async -> (success: Bool, errorMessage: String?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: runtime.pythonExecutable)
                process.arguments = [runtime.bridgeScriptPath] + arguments
                process.environment = runtime.processEnvironment

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                    var lastError: String?
                    var okResult = false

                    let handle = stdoutPipe.fileHandleForReading
                    var buffer = Data()
                    while true {
                        let chunk = handle.availableData
                        if chunk.isEmpty { break }
                        buffer.append(chunk)
                        while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                            let lineData = buffer.subdata(in: 0..<newlineIdx)
                            buffer.removeSubrange(0...newlineIdx)
                            if let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                                if let progress = json["progress"] as? Double {
                                    let stage = json["stage"] as? String ?? "正在下载模型..."
                                    onProgress(progress, stage)
                                }
                                if let ok = json["ok"] as? Bool {
                                    okResult = ok
                                    if !ok {
                                        lastError = json["error"] as? String
                                    }
                                }
                            }
                        }
                    }

                    process.waitUntilExit()
                    if !okResult && lastError == nil {
                        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        lastError = String(data: errData, encoding: .utf8)
                    }
                    continuation.resume(returning: (okResult, lastError))
                } catch {
                    continuation.resume(returning: (false, error.localizedDescription))
                }
            }
        }
    }
}
