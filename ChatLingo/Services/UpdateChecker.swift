import Foundation

/// App version information and optional update check (never sends requests in offline mode).
public struct UpdateInfo: Equatable, Sendable {
    public let currentVersion: String
    public let latestVersion: String
    public let hasUpdate: Bool
    public let releaseURL: URL?
    public let notes: String?
}

public enum UpdateChecker {
    /// Unified short version read from Info.plist (`CFBundleShortVersionString`).
    public static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    /// Unified build number read from Info.plist (`CFBundleVersion`).
    public static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    /// Unified UI display version string (e.g. "v1.0.0").
    public static var displayVersion: String {
        "v\(currentVersion)"
    }

    /// Checks a configurable JSON release manifest (`{"version": "0.2.0", "url": "...", "notes": "..."}`).
    /// Strictly refuses network calls when `offlineMode == true`.
    public static func checkForUpdates(manifestURLString: String, offlineMode: Bool) async throws -> UpdateInfo {
        if offlineMode {
            throw TranslationError.offlineModeBlocked("离线模式下不检查在线更新")
        }
        guard let url = URL(string: manifestURLString), !manifestURLString.isEmpty else {
            throw TranslationError.providerUnavailable("未配置更新检查地址")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let latest = json["version"] as? String else {
            throw TranslationError.invalidResponse("更新清单解析失败")
        }

        let current = currentVersion
        let hasNewer = latest.compare(current, options: .numeric) == .orderedDescending
        let urlObj = (json["url"] as? String).flatMap { URL(string: $0) }
        return UpdateInfo(
            currentVersion: current,
            latestVersion: latest,
            hasUpdate: hasNewer,
            releaseURL: urlObj,
            notes: json["notes"] as? String
        )
    }
}
