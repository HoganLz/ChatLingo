import Foundation
import ChatLingoShared

/// Composite cache key isolating translations by content, languages, context, provider/model, and prompt version.
public struct TranslationCacheKey: Hashable, Sendable {
    public let sourceTextHash: String
    public let sourceLanguage: String
    public let targetLanguage: String
    public let contextHash: String
    public let providerID: String
    public let modelID: String
    public let promptVersion: String

    public init(
        sourceText: String,
        sourceLanguage: LanguageCode?,
        targetLanguage: LanguageCode,
        context: TranslationContext?,
        providerID: String,
        modelID: String,
        promptVersion: String
    ) {
        self.sourceTextHash = WhatsAppMessage.sha256Hex(sourceText.trimmingCharacters(in: .whitespacesAndNewlines))
        self.sourceLanguage = sourceLanguage?.rawValue ?? "auto"
        self.targetLanguage = targetLanguage.rawValue
        self.contextHash = context?.contextHash ?? "no_context"
        self.providerID = providerID
        self.modelID = modelID
        self.promptVersion = promptVersion
    }
}

/// Translation cache combining:
/// 1. Persistent per-message cache (`MessageTranslationCacheKey` backed by SQLite + in-memory LRU)
///    so identical messages with unchanged config never re-call AI across scrolls, hovers, chat switches, or restarts.
/// 2. Memory-only TTL + LRU cache (`TranslationCacheKey`) for ad-hoc/manual drafts without a WhatsApp messageID.
/// 3. Strict In-flight Request Deduplication (both per-messageID and per-key) so at most one AI request runs at a time.
public final class TranslationCache: @unchecked Sendable {
    private struct Entry {
        let result: TranslationResult
        let storedAt: Date
        var lastAccessedAt: Date
    }

    private let lock = NSLock()
    private let persistentStore: SQLiteStore?
    private var entries: [TranslationCacheKey: Entry] = [:]
    private var messageEntries: [MessageTranslationCacheKey: MessageTranslationCacheRecord] = [:]
    private var inFlightTasks: [TranslationCacheKey: Task<TranslationResult, Error>] = [:]
    private var inFlightByMessageScope: [String: Task<TranslationResult, Error>] = [:]
    private var apiRequestCountByMessageScope: [String: Int] = [:]
    private var latestSequenceByMessageScope: [String: UInt64] = [:]
    private var nextSequence: UInt64 = 0
    private var hitCount: Int = 0
    private var missCount: Int = 0
    private var coalescedCount: Int = 0

    public init(persistentStore: SQLiteStore? = nil) {
        self.persistentStore = persistentStore
    }

    /// Validates that only successful, non-empty, complete translations can enter formal cache.
    public static func isCacheable(sourceText: String, result: TranslationResult) -> Bool {
        let trimmed = result.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, result.allSegmentsSucceeded else { return false }
        return TranslationCompletenessValidator.validateTranslation(originalText: sourceText, result: result) == .complete
    }

    /// Computes a deterministic translationConfigVersion string from prompt version, style, and glossary.
    /// Changes only when user upgrades prompt version, changes style, or edits glossary (never on scroll/context drift).
    public static func makeConfigVersion(
        promptVersion: String,
        style: TranslationStyle,
        customGlossary: [String: String]
    ) -> String {
        if customGlossary.isEmpty {
            return "\(promptVersion)|\(style.rawValue)"
        }
        let sorted = customGlossary.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
        let glossaryHash = String(WhatsAppMessage.sha256Hex(sorted).prefix(12))
        return "\(promptVersion)|\(style.rawValue)|g:\(glossaryHash)"
    }

    /// Looks up a stable per-message cached translation (in-memory first, then SQLite persistent store).
    public func getMessageRecord(for key: MessageTranslationCacheKey) -> MessageTranslationCacheRecord? {
        if let mem = lock.withLock({ messageEntries[key] }) {
            lock.withLock { hitCount += 1 }
            return mem
        }
        if let persisted = persistentStore?.loadTranslationCache(key: key) {
            lock.withLock {
                messageEntries[key] = persisted
                hitCount += 1
            }
            return persisted
        }
        lock.withLock { missCount += 1 }
        return nil
    }

    /// Persists a verified, complete per-message translation record immediately to memory and SQLite.
    public func saveMessageRecord(_ record: MessageTranslationCacheRecord, sourceText: String, result: TranslationResult) {
        guard Self.isCacheable(sourceText: sourceText, result: result) else { return }
        lock.withLock {
            messageEntries[record.key] = record
        }
        persistentStore?.saveTranslationCache(record)
    }

    /// Returns the total number of external API requests executed for a given message scope key.
    public func apiRequestCount(for scopeKey: String) -> Int {
        lock.withLock { apiRequestCountByMessageScope[scopeKey] ?? 0 }
    }

    /// Executes per-message lookup + strict per-`(conversationID, messageID, sourceTextHash, targetLanguage)`
    /// in-flight deduplication + monotonic late-result guard + immediate SQLite persistence.
    /// Returns `(result, cacheHit, calledExternalAPI)`.
    public func getOrTranslateMessage(
        key: MessageTranslationCacheKey,
        sourceText: String,
        targetLanguage: LanguageCode,
        cacheEnabled: Bool,
        bypassCache: Bool,
        operation: @escaping @Sendable () async throws -> TranslationResult
    ) async throws -> (result: TranslationResult, cacheHit: Bool, calledExternalAPI: Bool) {
        let scopeKey = key.messageScopeKey
        if cacheEnabled && !bypassCache, let record = getMessageRecord(for: key) {
            let srcLang = LanguageCode.from(code: record.sourceLanguage) ?? .en
            let reqCount = apiRequestCount(for: scopeKey)
            let cachedResult = TranslationResult(
                sourceText: sourceText,
                translatedText: record.translationText,
                sourceLanguage: srcLang,
                targetLanguage: targetLanguage,
                providerID: record.provider,
                providerName: record.providerName,
                modelID: record.modelID,
                translationID: record.translationID,
                apiRequestCount: reqCount,
                latencyMs: 0,
                duration: 0,
                isFallback: false,
                fromCache: true
            )
            return (cachedResult, true, false)
        }

        let (task, isOwner, requestSeq): (Task<TranslationResult, Error>, Bool, UInt64) = lock.withLock {
            if let existing = inFlightByMessageScope[scopeKey] {
                coalescedCount += 1
                let currentSeq = latestSequenceByMessageScope[scopeKey] ?? 0
                return (existing, false, currentSeq)
            }
            nextSequence += 1
            let seq = nextSequence
            let newTask = Task<TranslationResult, Error> {
                try await operation()
            }
            inFlightByMessageScope[scopeKey] = newTask
            return (newTask, true, seq)
        }

        do {
            let rawResult = try await task.value
            if isOwner {
                let calledAPI = !rawResult.fromCache && (rawResult.providerID != ProviderIdentifier.argos.rawValue)
                let (shouldCommit, updatedCount, tid): (Bool, Int, UUID) = lock.withLock {
                    inFlightByMessageScope.removeValue(forKey: scopeKey)
                    if calledAPI {
                        apiRequestCountByMessageScope[scopeKey] = (apiRequestCountByMessageScope[scopeKey] ?? 0) + 1
                    }
                    let count = apiRequestCountByMessageScope[scopeKey] ?? 0
                    let prevCommitted = latestSequenceByMessageScope[scopeKey] ?? 0
                    if requestSeq < prevCommitted {
                        // Late-arriving older request MUST NOT overwrite a newer committed version
                        return (false, count, rawResult.translationID)
                    }
                    latestSequenceByMessageScope[scopeKey] = requestSeq
                    return (true, count, rawResult.translationID)
                }

                let trackedResult = rawResult.withTrackingMetadata(
                    translationID: tid,
                    apiRequestCount: updatedCount,
                    fromCache: false
                )

                if shouldCommit && cacheEnabled && Self.isCacheable(sourceText: sourceText, result: trackedResult) {
                    let record = MessageTranslationCacheRecord(
                        conversationID: key.conversationID,
                        messageID: key.messageID,
                        sourceTextHash: key.sourceTextHash,
                        sourceLanguage: trackedResult.sourceLanguage.rawValue,
                        targetLanguage: key.targetLanguage,
                        translationID: tid,
                        provider: trackedResult.providerID,
                        modelID: trackedResult.modelID,
                        translationConfigVersion: key.translationConfigVersion,
                        translationText: trackedResult.translatedText,
                        providerName: trackedResult.providerName,
                        createdAt: Date()
                    )
                    saveMessageRecord(record, sourceText: sourceText, result: trackedResult)
                }
                return (trackedResult, false, calledAPI)
            } else {
                // Coalesced follower returns the exact committed translationID & text from the owner task
                let count = apiRequestCount(for: scopeKey)
                let record = lock.withLock { messageEntries[key] }
                let merged = rawResult.withTrackingMetadata(
                    translationID: record?.translationID ?? rawResult.translationID,
                    apiRequestCount: count,
                    fromCache: true
                )
                return (merged, false, false)
            }
        } catch {
            if isOwner {
                _ = lock.withLock { inFlightByMessageScope.removeValue(forKey: scopeKey) }
            }
            // Failure NEVER overwrites any existing valid cache record
            throw error
        }
    }

    public func get(
        for key: TranslationCacheKey,
        ttlSeconds: TimeInterval,
        now: Date = Date()
    ) -> TranslationResult? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[key] else {
            missCount += 1
            return nil
        }
        if now.timeIntervalSince(entry.storedAt) > ttlSeconds {
            entries.removeValue(forKey: key)
            missCount += 1
            return nil
        }
        entry.lastAccessedAt = now
        entries[key] = entry
        hitCount += 1
        return entry.result.markedFromCache()
    }

    public func set(
        _ result: TranslationResult,
        for key: TranslationCacheKey,
        maxEntries: Int,
        now: Date = Date()
    ) {
        let limit = max(maxEntries, 1)
        lock.lock()
        defer { lock.unlock() }
        entries[key] = Entry(result: result, storedAt: now, lastAccessedAt: now)
        if entries.count > limit {
            evictOldestLocked(targetCount: limit)
        }
    }

    /// Executes `operation` once for concurrent identical keys, returning cached values when valid
    /// and coalescing duplicate concurrent requests into the same in-flight task.
    public func getOrCoalesce(
        key: TranslationCacheKey,
        cacheEnabled: Bool,
        ttlSeconds: TimeInterval,
        maxEntries: Int,
        bypassCache: Bool = false,
        operation: @escaping @Sendable () async throws -> TranslationResult
    ) async throws -> TranslationResult {
        if cacheEnabled && !bypassCache, let cached = get(for: key, ttlSeconds: ttlSeconds) {
            return cached
        }

        let (task, isOwner): (Task<TranslationResult, Error>, Bool) = acquireOrCreateInFlightTask(
            for: key,
            operation: operation
        )

        do {
            let result = try await task.value
            if isOwner {
                removeInFlightTask(for: key)
                if cacheEnabled && Self.isCacheable(sourceText: result.sourceText, result: result) {
                    set(result, for: key, maxEntries: maxEntries)
                }
            }
            return result
        } catch {
            if isOwner {
                removeInFlightTask(for: key)
            }
            throw error
        }
    }

    private func acquireOrCreateInFlightTask(
        for key: TranslationCacheKey,
        operation: @escaping @Sendable () async throws -> TranslationResult
    ) -> (Task<TranslationResult, Error>, Bool) {
        lock.withLock {
            if let existing = inFlightTasks[key] {
                coalescedCount += 1
                return (existing, false)
            }
            let newTask = Task<TranslationResult, Error> {
                try await operation()
            }
            inFlightTasks[key] = newTask
            return (newTask, true)
        }
    }

    private func removeInFlightTask(for key: TranslationCacheKey) {
        _ = lock.withLock {
            inFlightTasks.removeValue(forKey: key)
        }
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    public func stats() -> (count: Int, hits: Int, misses: Int, coalesced: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (entries.count, hitCount, missCount, coalescedCount)
    }

    private func evictOldestLocked(targetCount: Int) {
        let overflow = entries.count - targetCount
        guard overflow > 0 else { return }
        let sortedKeys = entries
            .sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }
            .prefix(overflow)
            .map { $0.key }
        for k in sortedKeys {
            entries.removeValue(forKey: k)
        }
    }
}
