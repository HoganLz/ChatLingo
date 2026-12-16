import Foundation
import ChatLingoShared

public enum RuntimeManager {
    /// Application Support root: ~/Library/Application Support/ChatLingo
    public static func appSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("ChatLingo", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Persistent cache directory for downloaded offline translation models.
    public static func modelsDirectory() -> URL {
        let dir = appSupportDirectory().appendingPathComponent("models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Temporary download cache directory (allows resumable / cached model downloads).
    public static func cacheDirectory() -> URL {
        let dir = appSupportDirectory().appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Resolves the relocatable Python runtime bundled inside `ChatLingo.app/Contents/Resources/runtime/`,
    /// or a user-bootstrapped runtime in `~/Library/Application Support/ChatLingo/runtime/`.
    public static func resolveRuntime() -> RuntimeEnvironment? {
        guard let bridgePath = resolveBridgeScriptPath() else {
            return nil
        }

        let modelsDir = modelsDirectory()
        let cacheDir = cacheDirectory()

        // 1. Prefer standalone Python runtime bundled inside ChatLingo.app/Contents/Resources/runtime/
        if let resourceURL = Bundle.main.resourceURL {
            let bundledRoot = resourceURL.appendingPathComponent("runtime", isDirectory: true)
            let bundledPython = bundledRoot.appendingPathComponent("bin/python3").path
            if FileManager.default.isExecutableFile(atPath: bundledPython) {
                return buildEnvironment(
                    pythonPath: bundledPython,
                    runtimeRoot: bundledRoot,
                    bridgePath: bridgePath,
                    isBundled: true,
                    modelsDir: modelsDir,
                    cacheDir: cacheDir
                )
            }
        }

        // 2. Next prefer standalone runtime installed into ~/Library/Application Support/ChatLingo/runtime/
        let appSupportRoot = appSupportDirectory().appendingPathComponent("runtime", isDirectory: true)
        let appSupportPython = appSupportRoot.appendingPathComponent("bin/python3").path
        if FileManager.default.isExecutableFile(atPath: appSupportPython) {
            return buildEnvironment(
                pythonPath: appSupportPython,
                runtimeRoot: appSupportRoot,
                bridgePath: bridgePath,
                isBundled: true,
                modelsDir: modelsDir,
                cacheDir: cacheDir
            )
        }

        // 3. Development-only fallback via PATH lookup (`env python3`), never a hardcoded developer path
        if let pathPython = findPythonInSystemPath() {
            return buildEnvironment(
                pythonPath: pathPython,
                runtimeRoot: nil,
                bridgePath: bridgePath,
                isBundled: false,
                modelsDir: modelsDir,
                cacheDir: cacheDir
            )
        }

        return nil
    }

    public static func resolveBridgeScriptPath() -> String? {
        if let bundled = Bundle.main.path(forResource: "argos_bridge", ofType: "py") {
            return bundled
        }
        let relativeCandidates = [
            FileManager.default.currentDirectoryPath + "/scripts/argos_bridge.py",
            FileManager.default.currentDirectoryPath + "/ChatLingo/scripts/argos_bridge.py"
        ]
        return relativeCandidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    private static func buildEnvironment(
        pythonPath: String,
        runtimeRoot: URL?,
        bridgePath: String,
        isBundled: Bool,
        modelsDir: URL,
        cacheDir: URL
    ) -> RuntimeEnvironment {
        var env = ProcessInfo.processInfo.environment
        // Isolate Argos model storage and cache inside Application Support so zero env setup is required
        let argosDataDir = modelsDir.appendingPathComponent("argos-data", isDirectory: true)
        try? FileManager.default.createDirectory(at: argosDataDir, withIntermediateDirectories: true)

        env["XDG_DATA_HOME"] = argosDataDir.path
        env["XDG_CACHE_HOME"] = cacheDir.path
        env["ARGOS_PACKAGES_DIR"] = modelsDir.appendingPathComponent("argos-packages", isDirectory: true).path
        env["PYTHONUTF8"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        // Prevent OpenMP/libomp SIGSEGV on Intel macOS when ctranslate2 + onnxruntime/torch coexist
        env["KMP_DUPLICATE_LIB_OK"] = "TRUE"
        env["OMP_NUM_THREADS"] = "1"
        env["ARGOS_CHUNK_TYPE"] = "MINISBD"

        if let root = runtimeRoot {
            env["PYTHONHOME"] = root.path
            env["PYTHONNOUSERSITE"] = "1"
        }

        return RuntimeEnvironment(
            pythonExecutable: pythonPath,
            bridgeScriptPath: bridgePath,
            isBundledRuntime: isBundled,
            modelsDirectory: modelsDir,
            cacheDirectory: cacheDir,
            processEnvironment: env
        )
    }

    private static func findPythonInSystemPath() -> String? {
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        for dir in envPath.split(separator: ":") {
            let candidate = "\(dir)/python3"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}
