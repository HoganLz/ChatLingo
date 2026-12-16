import Foundation

/// Resolves the self-contained runtime and model cache directories for standalone distribution.
/// Never hardcodes developer paths like /usr/local/bin or /Users/<dev>.
public struct RuntimeEnvironment: Sendable {
    public let pythonExecutable: String
    public let bridgeScriptPath: String
    public let isBundledRuntime: Bool
    public let modelsDirectory: URL
    public let cacheDirectory: URL
    public let processEnvironment: [String: String]

    public init(
        pythonExecutable: String,
        bridgeScriptPath: String,
        isBundledRuntime: Bool,
        modelsDirectory: URL,
        cacheDirectory: URL,
        processEnvironment: [String: String]
    ) {
        self.pythonExecutable = pythonExecutable
        self.bridgeScriptPath = bridgeScriptPath
        self.isBundledRuntime = isBundledRuntime
        self.modelsDirectory = modelsDirectory
        self.cacheDirectory = cacheDirectory
        self.processEnvironment = processEnvironment
    }
}

