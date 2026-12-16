import Foundation
import os
import ChatLingoShared

/// Per-provider latency & failure tracker using EWMA smoothing and sliding-window P50/P95 percentiles.
public final class ProviderMetricsTracker: @unchecked Sendable {
    private struct Bucket {
        var samplesMs: [Int] = []
        var ewmaMs: Double?
        var lastLatencyMs: Int?
        var totalRequests: Int = 0
        var recentFailureCount: Int = 0
        var consecutiveFailureCount: Int = 0
        var lastFailureAt: Date?
        var lastErrorSummary: String?
        var lastUpdatedAt: Date?
    }

    private let lock = NSLock()
    private let maxSamples: Int
    private let ewmaAlpha: Double
    private let cooldownSeconds: TimeInterval
    private var buckets: [ProviderIdentifier: Bucket] = [:]

    public init(maxSamples: Int = 64, ewmaAlpha: Double = 0.30, cooldownSeconds: TimeInterval = 30.0) {
        self.maxSamples = max(8, maxSamples)
        self.ewmaAlpha = min(max(ewmaAlpha, 0.05), 0.95)
        self.cooldownSeconds = max(1.0, cooldownSeconds)
    }

    public func recordSuccess(provider: ProviderIdentifier, latencyMs: Int, now: Date = Date()) {
        let clamped = max(0, latencyMs)
        lock.lock()
        var b = buckets[provider] ?? Bucket()
        b.totalRequests += 1
        b.lastLatencyMs = clamped
        b.consecutiveFailureCount = 0
        b.lastErrorSummary = nil
        b.lastUpdatedAt = now
        b.samplesMs.append(clamped)
        if b.samplesMs.count > maxSamples {
            b.samplesMs.removeFirst(b.samplesMs.count - maxSamples)
        }
        if let prev = b.ewmaMs {
            b.ewmaMs = ewmaAlpha * Double(clamped) + (1.0 - ewmaAlpha) * prev
        } else {
            b.ewmaMs = Double(clamped)
        }
        buckets[provider] = b
        lock.unlock()
    }

    public func recordFailure(provider: ProviderIdentifier, errorSummary: String, now: Date = Date()) {
        lock.lock()
        var b = buckets[provider] ?? Bucket()
        b.totalRequests += 1
        b.recentFailureCount += 1
        b.consecutiveFailureCount += 1
        b.lastFailureAt = now
        b.lastErrorSummary = String(errorSummary.prefix(160))
        b.lastUpdatedAt = now
        buckets[provider] = b
        lock.unlock()
    }

    public func isInCooldown(provider: ProviderIdentifier, now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let b = buckets[provider],
              b.consecutiveFailureCount >= 3,
              let lastFail = b.lastFailureAt else {
            return false
        }
        return now.timeIntervalSince(lastFail) < cooldownSeconds
    }

    public func metrics(
        for provider: ProviderIdentifier,
        config: ProviderConfig,
        hasAPIKey: Bool
    ) -> ProviderHealthMetrics {
        lock.lock()
        let b = buckets[provider] ?? Bucket()
        lock.unlock()

        let status: ProviderHealthStatus
        if !config.isEnabled {
            status = .disabled
        } else if provider.isOnlineProvider && !hasAPIKey {
            status = .unconfigured
        } else if b.consecutiveFailureCount >= 3 {
            status = .unhealthy
        } else if b.consecutiveFailureCount >= 1 {
            status = .degraded
        } else if b.totalRequests > 0 {
            status = .healthy
        } else {
            status = .unknown
        }

        let avgMs: Int?
        let p50Ms: Int?
        let p95Ms: Int?
        if b.samplesMs.isEmpty {
            avgMs = nil
            p50Ms = nil
            p95Ms = nil
        } else {
            let sum = b.samplesMs.reduce(0, +)
            avgMs = sum / b.samplesMs.count
            let sorted = b.samplesMs.sorted()
            p50Ms = Self.percentile(sorted, p: 0.50)
            p95Ms = Self.percentile(sorted, p: 0.95)
        }

        return ProviderHealthMetrics(
            providerID: provider,
            status: status,
            lastLatencyMs: b.lastLatencyMs,
            averageLatencyMs: avgMs,
            ewmaLatencyMs: b.ewmaMs,
            p50LatencyMs: p50Ms,
            p95LatencyMs: p95Ms,
            totalRequests: b.totalRequests,
            recentFailureCount: b.recentFailureCount,
            consecutiveFailureCount: b.consecutiveFailureCount,
            lastErrorSummary: b.lastErrorSummary,
            lastUpdatedAt: b.lastUpdatedAt
        )
    }

    public func reset() {
        lock.lock()
        buckets.removeAll()
        lock.unlock()
    }

    public static func percentile(_ sortedValues: [Int], p: Double) -> Int? {
        guard !sortedValues.isEmpty else { return nil }
        let idx = Int(ceil(p * Double(sortedValues.count))) - 1
        let clamped = min(max(idx, 0), sortedValues.count - 1)
        return sortedValues[clamped]
    }
}

/// Multi-provider translation router implementing Online AI First -> Backup -> Argos Offline Fallback,
/// EWMA speed-first selection (never fanning out duplicate paid requests), timeout protection,
/// completeness validation with single retry, and strict offline-mode enforcement.
public final class TranslationRouter: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.chatlingo.macos", category: "TranslationRouter")

    private let providers: [ProviderIdentifier: any TranslationProvider]
    private let settingsProvider: @Sendable () -> AppSettings
    private let apiKeyResolver: @Sendable (ProviderIdentifier) -> String?
    public let metricsTracker: ProviderMetricsTracker

    public init(
        providers: [ProviderIdentifier: any TranslationProvider],
        settingsProvider: @escaping @Sendable () -> AppSettings,
        apiKeyResolver: @escaping @Sendable (ProviderIdentifier) -> String? = { id in
            guard id.isOnlineProvider else { return "local" }
            return KeychainStore.load(key: id.keychainAccountKey)
        },
        metricsTracker: ProviderMetricsTracker = ProviderMetricsTracker()
    ) {
        self.providers = providers
        self.settingsProvider = settingsProvider
        self.apiKeyResolver = apiKeyResolver
        self.metricsTracker = metricsTracker
    }

    public func provider(for id: ProviderIdentifier) -> (any TranslationProvider)? {
        providers[id]
    }

    public func hasAPIKey(for id: ProviderIdentifier) -> Bool {
        if !id.isOnlineProvider { return true }
        let key = (apiKeyResolver(id) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !key.isEmpty
    }

    public func isOnlineProviderReady(_ id: ProviderIdentifier, settings: TranslationSettings) -> Bool {
        guard id.isOnlineProvider else { return false }
        let cfg = settings.config(for: id)
        guard cfg.isEnabled else { return false }
        return hasAPIKey(for: id) && providers[id] != nil
    }

    /// Computes the ordered, sequential candidate list for a request.
    /// Guarantees:
    /// 1. Offline mode NEVER includes any online provider.
    /// 2. Disabled or unconfigured providers are never invoked.
    /// 3. Never dispatches concurrent duplicate requests across providers.
    public func resolveCandidateOrder(for request: TranslationRequest, appSettings: AppSettings) -> [ProviderIdentifier] {
        let tSettings = appSettings.translationSettings

        // Explicit single-provider override (e.g. connection test)
        if let overrideID = request.preferredProviderOverride {
            if appSettings.offlineMode && overrideID.isOnlineProvider {
                return []
            }
            return providers[overrideID] != nil ? [overrideID] : []
        }

        // Strict offline mode kill switch
        if appSettings.offlineMode || request.translationMode == .offlineOnly || !tSettings.onlineFirstEnabled {
            if tSettings.argosFallbackEnabled && tSettings.config(for: .argos).isEnabled && providers[.argos] != nil {
                return [.argos]
            }
            return []
        }

        // Online AI First mode: gather ONLY user-enabled AND configured online providers
        var onlineCandidates: [ProviderIdentifier] = []

        if tSettings.autoSelectFastestEnabled {
            // Rank enabled & configured online providers by measured EWMA latency
            var configured: [ProviderIdentifier] = []
            // Preserve priority tie-break order: primary, backup, then other user-enabled providers
            let priorityList: [ProviderIdentifier] = {
                var order: [ProviderIdentifier] = []
                if tSettings.primaryProvider.isOnlineProvider {
                    order.append(tSettings.primaryProvider)
                }
                if let backup = tSettings.backupProvider, backup.isOnlineProvider, !order.contains(backup) {
                    order.append(backup)
                }
                if tSettings.autoSwitchProviderEnabled {
                    for pid in ProviderIdentifier.onlineProviders where !order.contains(pid) {
                        order.append(pid)
                    }
                }
                return order
            }()

            for pid in priorityList where isOnlineProviderReady(pid, settings: tSettings) {
                configured.append(pid)
            }

            let healthyOrReady = configured.filter { !metricsTracker.isInCooldown(provider: $0) }
            let cooling = configured.filter { metricsTracker.isInCooldown(provider: $0) }

            let sortedHealthy = healthyOrReady.sorted { lhs, rhs in
                let lm = metricsTracker.metrics(for: lhs, config: tSettings.config(for: lhs), hasAPIKey: true).ewmaLatencyMs
                let rm = metricsTracker.metrics(for: rhs, config: tSettings.config(for: rhs), hasAPIKey: true).ewmaLatencyMs
                switch (lm, rm) {
                case let (l?, r?):
                    return l < r
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return (priorityList.firstIndex(of: lhs) ?? 99) < (priorityList.firstIndex(of: rhs) ?? 99)
                }
            }
            onlineCandidates = sortedHealthy + cooling
        } else {
            // Deterministic order: Primary -> Backup (if auto-switch enabled)
            if tSettings.primaryProvider.isOnlineProvider, isOnlineProviderReady(tSettings.primaryProvider, settings: tSettings) {
                onlineCandidates.append(tSettings.primaryProvider)
            }
            if tSettings.autoSwitchProviderEnabled,
               let backup = tSettings.backupProvider,
               backup.isOnlineProvider,
               backup != tSettings.primaryProvider,
               isOnlineProviderReady(backup, settings: tSettings) {
                onlineCandidates.append(backup)
            }
        }

        // Move providers currently in unhealthy circuit-breaker cooldown behind healthy online backups
        if onlineCandidates.count > 1 {
            let active = onlineCandidates.filter { !metricsTracker.isInCooldown(provider: $0) }
            let cooling = onlineCandidates.filter { metricsTracker.isInCooldown(provider: $0) }
            onlineCandidates = active + cooling
        }

        var chain = onlineCandidates
        if tSettings.argosFallbackEnabled && tSettings.config(for: .argos).isEnabled && providers[.argos] != nil {
            chain.append(.argos)
        }
        return chain
    }

    /// Returns the currently preferred provider & model for cache key construction before execution.
    public func predictedPrimaryProvider(for request: TranslationRequest, appSettings: AppSettings) -> (ProviderIdentifier, String) {
        let chain = resolveCandidateOrder(for: request, appSettings: appSettings)
        let id = chain.first ?? .argos
        let cfg = appSettings.translationSettings.config(for: id)
        let model = (request.modelOverride?.isEmpty == false) ? request.modelOverride! : cfg.modelID
        return (id, model)
    }

    /// Routes a translation request sequentially across candidates with timeout, completeness validation,
    /// single retry on anomaly, and automatic fallback to backup / Argos.
    public func route(request: TranslationRequest) async throws -> TranslationResult {
        let trimmed = request.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TranslationError.emptyInput }
        if let src = request.sourceLanguage, src == request.targetLanguage {
            throw TranslationError.sameLanguage(src)
        }

        let appSettings = settingsProvider()
        let tSettings = appSettings.translationSettings
        let candidates = resolveCandidateOrder(for: request, appSettings: appSettings)

        guard !candidates.isEmpty else {
            if appSettings.offlineMode || request.translationMode == .offlineOnly {
                throw TranslationError.offlineModeBlocked("离线模式已开启且本地 Argos 翻译已禁用或不可用")
            }
            throw TranslationError.providerUnavailable("没有已启用且可用的翻译引擎（请配置在线 API Key 或启用 Argos 离线兜底）")
        }

        let effectiveTimeout = request.timeoutSeconds ?? tSettings.clampedTimeoutSeconds
        let primaryCandidate = candidates.first
        var firstFailureReason: String?
        var lastError: Error = TranslationError.providerUnavailable("所有翻译引擎均不可用")

        for (index, candidateID) in candidates.enumerated() {
            // Re-check offline kill switch dynamically before EVERY online hop so toggling offline mode stops immediately
            let latestSettings = settingsProvider()
            if (latestSettings.offlineMode || request.translationMode == .offlineOnly) && candidateID.isOnlineProvider {
                let err = TranslationError.offlineModeBlocked("离线模式已开启，已停止新的在线翻译请求")
                lastError = err
                if firstFailureReason == nil { firstFailureReason = err.localizedDescription }
                continue
            }

            guard let provider = providers[candidateID] else { continue }
            let cfg = latestSettings.translationSettings.config(for: candidateID)

            let attemptRequest = TranslationRequest(
                requestID: request.requestID,
                messageID: request.messageID,
                conversationID: request.conversationID,
                sourceText: trimmed,
                sourceLanguage: request.sourceLanguage,
                targetLanguage: request.targetLanguage,
                direction: request.direction,
                context: request.context,
                translationMode: request.translationMode,
                timeoutSeconds: candidateID.isOnlineProvider ? effectiveTimeout : max(effectiveTimeout, 15.0),
                modelOverride: request.modelOverride ?? cfg.modelID,
                preferredProviderOverride: request.preferredProviderOverride,
                promptVersion: request.promptVersion
            )

            do {
                let rawResult = try await executeWithSingleCompletenessRetry(
                    provider: provider,
                    providerID: candidateID,
                    config: cfg,
                    request: attemptRequest
                )
                metricsTracker.recordSuccess(provider: candidateID, latencyMs: rawResult.latencyMs)

                let isFallback = (index > 0) || (candidateID == .argos && tSettings.onlineFirstEnabled && !latestSettings.offlineMode && primaryCandidate != .argos)
                let finalResult = isFallback
                    ? rawResult.markedAsFallback(errorInformation: firstFailureReason)
                    : rawResult

                Self.logger.notice("RouterDiag selected=\(candidateID.rawValue, privacy: .public) model=\(finalResult.modelID, privacy: .public) fallback=\(finalResult.isFallback) latencyMs=\(finalResult.latencyMs) src=\(finalResult.sourceLanguage.rawValue, privacy: .public) dst=\(finalResult.targetLanguage.rawValue, privacy: .public)")
                return finalResult
            } catch {
                if let tErr = error as? TranslationError {
                    switch tErr {
                    case .sameLanguage, .emptyInput:
                        throw tErr
                    default:
                        break
                    }
                }
                lastError = error
                let summary = error.localizedDescription
                if firstFailureReason == nil {
                    firstFailureReason = "\(candidateID.displayName): \(summary)"
                }
                metricsTracker.recordFailure(provider: candidateID, errorSummary: summary)
                Self.logger.warning("RouterDiag candidate=\(candidateID.rawValue, privacy: .public) failed: \(summary, privacy: .public)")
                continue
            }
        }

        throw lastError
    }

    /// Executes one provider and runs local completeness validation.
    /// If an online model returns truncated/incomplete output, retries ONCE (preferring backup model if set)
    /// before failing over to the next provider in the router chain.
    private func executeWithSingleCompletenessRetry(
        provider: any TranslationProvider,
        providerID: ProviderIdentifier,
        config: ProviderConfig,
        request: TranslationRequest
    ) async throws -> TranslationResult {
        do {
            let first = try await provider.translate(request: request)
            if !providerID.isOnlineProvider {
                return first
            }
            if case .incomplete(let reason) = TranslationCompletenessValidator.validateTranslation(originalText: request.sourceText, result: first) {
                throw TranslationError.incompleteTranslation(reason)
            }
            return first
        } catch let firstError as TranslationError {
            guard providerID.isOnlineProvider else { throw firstError }
            let backup = config.backupModelID
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? ""
            let hasDistinctBackupModel = !backup.isEmpty && backup != request.modelOverride

            let shouldRetryOnce: Bool
            switch firstError {
            case .incompleteTranslation, .outputTruncated:
                shouldRetryOnce = true
            case .providerUnavailable, .rateLimited, .timeout, .networkError:
                shouldRetryOnce = hasDistinctBackupModel
            default:
                shouldRetryOnce = false
            }
            guard shouldRetryOnce else { throw firstError }

            let retryModel: String = hasDistinctBackupModel ? backup : (request.modelOverride ?? config.modelID)

            let retryRequest = TranslationRequest(
                requestID: UUID(),
                messageID: request.messageID,
                conversationID: request.conversationID,
                sourceText: request.sourceText,
                sourceLanguage: request.sourceLanguage,
                targetLanguage: request.targetLanguage,
                direction: request.direction,
                context: request.context,
                translationMode: request.translationMode,
                timeoutSeconds: request.timeoutSeconds,
                modelOverride: retryModel,
                preferredProviderOverride: request.preferredProviderOverride,
                promptVersion: request.promptVersion
            )
            let second = try await provider.translate(request: retryRequest)
            if case .incomplete(let reason) = TranslationCompletenessValidator.validateTranslation(originalText: request.sourceText, result: second) {
                throw TranslationError.incompleteTranslation(reason)
            }
            return second
        }
    }

    public func allHealthMetrics() -> [ProviderIdentifier: ProviderHealthMetrics] {
        let tSettings = settingsProvider().translationSettings
        var out: [ProviderIdentifier: ProviderHealthMetrics] = [:]
        for id in ProviderIdentifier.allCases {
            out[id] = metricsTracker.metrics(
                for: id,
                config: tSettings.config(for: id),
                hasAPIKey: hasAPIKey(for: id)
            )
        }
        return out
    }
}
