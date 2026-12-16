import Foundation
import AppKit
import ApplicationServices
import Security

/// Runtime code-signing & Accessibility diagnostics (contains zero chat content).
public struct RuntimeSigningDiagnostics: Equatable, Sendable {
    public let bundleIdentifier: String
    public let executablePath: String
    public let isAccessibilityTrusted: Bool
    public let signingType: String
    public let teamIdentifier: String
    public let cdHash: String
    public let designatedRequirement: String
    public let diagnosisHint: String

    public init(
        bundleIdentifier: String,
        executablePath: String,
        isAccessibilityTrusted: Bool,
        signingType: String,
        teamIdentifier: String,
        cdHash: String,
        designatedRequirement: String,
        diagnosisHint: String
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.executablePath = executablePath
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.signingType = signingType
        self.teamIdentifier = teamIdentifier
        self.cdHash = cdHash
        self.designatedRequirement = designatedRequirement
        self.diagnosisHint = diagnosisHint
    }

    public var formattedSummary: String {
        """
        BundleID=\(bundleIdentifier) | AXTrusted=\(isAccessibilityTrusted) | SignType=\(signingType) | TeamID=\(teamIdentifier) | CDHash=\(cdHash) | DR=\(designatedRequirement)
        """
    }
}

/// Metadata describing a discovered WhatsApp desktop application instance.
public struct WhatsAppAppInfo: Sendable {
    public let bundleIdentifier: String
    public let localizedName: String
    public let processIdentifier: pid_t
    public let bundleURL: URL?
    public let isActive: Bool

    public init(
        bundleIdentifier: String,
        localizedName: String,
        processIdentifier: pid_t,
        bundleURL: URL?,
        isActive: Bool
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.processIdentifier = processIdentifier
        self.bundleURL = bundleURL
        self.isActive = isActive
    }
}

/// Snapshot of a single AXUIElement node (safe for diagnostics; never stores full message text in logs).
public struct AXNodeSummary: Sendable {
    public let depth: Int
    public let role: String
    public let subrole: String
    public let title: String
    public let description: String
    public let identifier: String
    public let valueSummary: String
    public let valueLength: Int
    public let frame: CGRect?
    public let childCount: Int

    public init(
        depth: Int,
        role: String,
        subrole: String,
        title: String,
        description: String,
        identifier: String,
        valueSummary: String,
        valueLength: Int,
        frame: CGRect?,
        childCount: Int
    ) {
        self.depth = depth
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.identifier = identifier
        self.valueSummary = valueSummary
        self.valueLength = valueLength
        self.frame = frame
        self.childCount = childCount
    }
}

/// Low-level macOS Accessibility helpers for discovering WhatsApp and reading AX attributes safely.
public enum AccessibilityHelper {

    /// Returns whether the current process has macOS Accessibility permission.
    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options: CFDictionary = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Collects real code-signing identity, CDHash, TeamIdentifier, Designated Requirement,
    /// and Accessibility trust status for the running process. Never logs chat content.
    public static func collectRuntimeSigningDiagnostics() -> RuntimeSigningDiagnostics {
        let trusted = isAccessibilityTrusted(prompt: false)
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "unknown"

        var signingType = "Unsigned/Unknown"
        var teamID = "not set"
        var cdHash = "unknown"
        var designatedReq = "unavailable"

        var selfCode: SecCode?
        if SecCodeCopySelf(SecCSFlags(), &selfCode) == errSecSuccess, let code = selfCode {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let sCode = staticCode {
                var infoDict: CFDictionary?
                let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
                if SecCodeCopySigningInformation(sCode, flags, &infoDict) == errSecSuccess,
                   let info = infoDict as? [String: Any] {
                    if let t = info[kSecCodeInfoTeamIdentifier as String] as? String, !t.isEmpty {
                        teamID = t
                    }
                    if let uniqueData = info[kSecCodeInfoUnique as String] as? Data {
                        cdHash = uniqueData.map { String(format: "%02x", $0) }.joined()
                    }
                    if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
                        let summary = SecCertificateCopySubjectSummary(leaf) as String? ?? "Certificate"
                        if summary.hasPrefix("Developer ID Application:") {
                            signingType = "Developer ID (\(summary))"
                        } else {
                            signingType = "Local Self-Signed (\(summary))"
                        }
                    } else if let rawFlags = info[kSecCodeInfoFlags as String] as? UInt32,
                              (rawFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0 {
                        signingType = "Ad-hoc"
                    }
                }

                var req: SecRequirement?
                if SecCodeCopyDesignatedRequirement(sCode, SecCSFlags(), &req) == errSecSuccess, let r = req {
                    var reqStr: CFString?
                    if SecRequirementCopyString(r, SecCSFlags(), &reqStr) == errSecSuccess, let str = reqStr as String? {
                        designatedReq = str
                    }
                }
            }
        }

        let hint: String
        if trusted {
            hint = "辅助功能权限正常（\(signingType)）"
        } else if signingType == "Ad-hoc" {
            hint = "当前为 Ad-hoc 签名，重编后 CDHash 变更会导致系统设置里的旧勾选失效；请使用本地固定证书 ChatLingo Local Dev 重签，并在系统设置移除旧条目后重新添加 ChatLingo。"
        } else {
            hint = "未授予辅助功能权限：请在“系统设置 → 隐私与安全性 → 辅助功能”中勾选当前路径的 ChatLingo（若之前授权过旧版 Ad-hoc 包，请先选中旧条目点减号移除再重新添加）。"
        }

        return RuntimeSigningDiagnostics(
            bundleIdentifier: bundleID,
            executablePath: execPath,
            isAccessibilityTrusted: trusted,
            signingType: signingType,
            teamIdentifier: teamID,
            cdHash: cdHash,
            designatedRequirement: designatedReq,
            diagnosisHint: hint
        )
    }

    /// Dynamically discovers a running WhatsApp macOS desktop client.
    public static func findRunningWhatsApp() -> WhatsAppAppInfo? {
        let running = NSWorkspace.shared.runningApplications
        // Prefer main GUI app whose bundle ID contains whatsapp and is a regular activation policy app
        if let app = running.first(where: { app in
            guard app.activationPolicy == .regular else { return false }
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            return bid.contains("whatsapp") || name == "whatsapp"
        }) {
            return WhatsAppAppInfo(
                bundleIdentifier: app.bundleIdentifier ?? discoverInstalledWhatsAppBundleID() ?? "unknown",
                localizedName: app.localizedName ?? "WhatsApp",
                processIdentifier: app.processIdentifier,
                bundleURL: app.bundleURL,
                isActive: app.isActive
            )
        }
        return nil
    }

    /// Dynamically discovers installed WhatsApp.app bundle identifier from disk without hardcoding.
    public static func discoverInstalledWhatsAppBundleID() -> String? {
        let candidatePaths = [
            "/Applications/WhatsApp.app",
            NSHomeDirectory() + "/Applications/WhatsApp.app"
        ]
        for path in candidatePaths {
            let url = URL(fileURLWithPath: path)
            if let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier {
                return bid
            }
        }
        return nil
    }

    /// Returns the main or largest visible AXUIElement window for a given PID.
    /// Avoids selecting tiny hidden Catalyst helper windows when kAXMainWindowAttribute is absent.
    public static func mainWindow(for pid: pid_t) -> (appElement: AXUIElement, window: AXUIElement?) {
        let appElement = AXUIElementCreateApplication(pid)

        if let mainWin = copyElementAttribute(appElement, attribute: kAXMainWindowAttribute),
           let frame = copyFrame(mainWin), frame.width > 300, frame.height > 200 {
            return (appElement, mainWin)
        }
        if let focusedWin = copyElementAttribute(appElement, attribute: kAXFocusedWindowAttribute),
           let frame = copyFrame(focusedWin), frame.width > 300, frame.height > 200 {
            return (appElement, focusedWin)
        }
        if let windows = copyElementArrayAttribute(appElement, attribute: kAXWindowsAttribute), !windows.isEmpty {
            let best = windows.max { a, b in
                let fa = copyFrame(a) ?? .zero
                let fb = copyFrame(b) ?? .zero
                return (fa.width * fa.height) < (fb.width * fb.height)
            }
            return (appElement, best)
        }
        if let mainWin = copyElementAttribute(appElement, attribute: kAXMainWindowAttribute) {
            return (appElement, mainWin)
        }
        return (appElement, nil)
    }

    public static func copyStringAttribute(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let value = value else { return nil }
        if let str = value as? String {
            return str
        }
        if let attrStr = value as? NSAttributedString {
            return attrStr.string
        }
        if let num = value as? NSNumber {
            return num.stringValue
        }
        return nil
    }

    public static func copyElementAttribute(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let value = value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value as AnyObject, to: AXUIElement.self)
    }

    public static func copyElementArrayAttribute(_ element: AXUIElement, attribute: String) -> [AXUIElement]? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let arr = value as? [AXUIElement] else { return nil }
        return arr
    }

    public static func copyFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let posErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        let sizeErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)
        guard posErr == .success, sizeErr == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    public static func children(of element: AXUIElement) -> [AXUIElement] {
        if let kids = copyElementArrayAttribute(element, attribute: kAXChildrenAttribute), !kids.isEmpty {
            return kids
        }
        if let visibleKids = copyElementArrayAttribute(element, attribute: kAXVisibleChildrenAttribute), !visibleKids.isEmpty {
            return visibleKids
        }
        return []
    }

    /// Redacts sensitive text for safe diagnostic logging (never prints full chat bodies).
    public static func redactForLog(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        if trimmed.count <= 4 {
            return "<len:\(trimmed.count)>"
        }
        let prefix = String(trimmed.prefix(2))
        return "\(prefix)***<len:\(trimmed.count)>"
    }

    /// Traverses the AXUIElement tree up to maxDepth / maxNodes and returns redacted summaries.
    public static func traverseTree(
        root: AXUIElement,
        maxDepth: Int = 14,
        maxNodes: Int = 600
    ) -> [AXNodeSummary] {
        var results: [AXNodeSummary] = []

        func visit(_ element: AXUIElement, depth: Int) {
            if results.count >= maxNodes || depth > maxDepth { return }

            let role = copyStringAttribute(element, attribute: kAXRoleAttribute) ?? ""
            let subrole = copyStringAttribute(element, attribute: kAXSubroleAttribute) ?? ""
            let title = copyStringAttribute(element, attribute: kAXTitleAttribute) ?? ""
            let desc = copyStringAttribute(element, attribute: kAXDescriptionAttribute) ?? ""
            let identifier = copyStringAttribute(element, attribute: kAXIdentifierAttribute) ?? ""
            let rawValue = copyStringAttribute(element, attribute: kAXValueAttribute) ?? ""
            let frame = copyFrame(element)
            let kids = children(of: element)

            let summary = AXNodeSummary(
                depth: depth,
                role: role,
                subrole: subrole,
                title: redactForLog(title),
                description: redactForLog(desc),
                identifier: identifier,
                valueSummary: redactForLog(rawValue),
                valueLength: rawValue.count,
                frame: frame,
                childCount: kids.count
            )
            results.append(summary)

            for child in kids {
                if results.count >= maxNodes { break }
                visit(child, depth: depth + 1)
            }
        }

        visit(root, depth: 0)
        return results
    }
}
