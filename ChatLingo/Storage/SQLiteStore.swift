import Foundation
import SQLite3
import ChatLingoShared

/// Stable composite key for persistent per-message translation caching.
public struct MessageTranslationCacheKey: Hashable, Sendable {
    public let conversationID: String
    public let messageID: String
    public let sourceTextHash: String
    public let targetLanguage: String
    public let provider: String
    public let modelID: String
    public let translationConfigVersion: String

    public init(
        conversationID: String,
        messageID: String,
        sourceTextHash: String,
        targetLanguage: String,
        provider: String,
        modelID: String,
        translationConfigVersion: String
    ) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.sourceTextHash = sourceTextHash
        self.targetLanguage = targetLanguage
        self.provider = provider
        self.modelID = modelID
        self.translationConfigVersion = translationConfigVersion
    }

    public var messageScopeKey: String {
        "\(conversationID)::\(messageID)::\(sourceTextHash)::\(targetLanguage)"
    }
}

/// Persistent per-message translation cache record stored in SQLite.
public struct MessageTranslationCacheRecord: Equatable, Sendable {
    public let conversationID: String
    public let messageID: String
    public let sourceTextHash: String
    public let sourceLanguage: String
    public let targetLanguage: String
    public let translationID: UUID
    public let provider: String
    public let modelID: String
    public let translationConfigVersion: String
    public let translationText: String
    public let providerName: String
    public let createdAt: Date

    public init(
        conversationID: String,
        messageID: String,
        sourceTextHash: String,
        sourceLanguage: String,
        targetLanguage: String,
        translationID: UUID = UUID(),
        provider: String,
        modelID: String,
        translationConfigVersion: String,
        translationText: String,
        providerName: String,
        createdAt: Date = Date()
    ) {
        self.conversationID = conversationID
        self.messageID = messageID
        self.sourceTextHash = sourceTextHash
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.translationID = translationID
        self.provider = provider
        self.modelID = modelID
        self.translationConfigVersion = translationConfigVersion
        self.translationText = translationText
        self.providerName = providerName
        self.createdAt = createdAt
    }

    public var key: MessageTranslationCacheKey {
        MessageTranslationCacheKey(
            conversationID: conversationID,
            messageID: messageID,
            sourceTextHash: sourceTextHash,
            targetLanguage: targetLanguage,
            provider: provider,
            modelID: modelID,
            translationConfigVersion: translationConfigVersion
        )
    }
}

/// Lightweight SQLite storage for per-contact language preferences, persistent message translation cache,
/// and opt-in translation history.
public final class SQLiteStore: @unchecked Sendable {
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.chatlingo.sqlite", qos: .utility)
    public let dbPath: String

    public init(dbPath: String? = nil) {
        if let customPath = dbPath {
            self.dbPath = customPath
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("ChatLingo", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.dbPath = dir.appendingPathComponent("chatlingo.sqlite3").path
        }
        openDatabase()
        createTables()
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    private func openDatabase() {
        queue.sync {
            if sqlite3_open(dbPath, &db) != SQLITE_OK {
                db = nil
            }
        }
    }

    private func createTables() {
        queue.sync {
            guard let db = db else { return }
            let sql = """
            CREATE TABLE IF NOT EXISTS contact_preferences (
                contact_key TEXT PRIMARY KEY,
                preferred_language TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS translation_history (
                id TEXT PRIMARY KEY,
                contact_name TEXT NOT NULL,
                source_lang TEXT NOT NULL,
                target_lang TEXT NOT NULL,
                source_text TEXT NOT NULL,
                translated_text TEXT NOT NULL,
                provider_name TEXT NOT NULL,
                direction TEXT NOT NULL,
                created_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS translation_cache (
                conversation_id TEXT NOT NULL,
                message_id TEXT NOT NULL,
                source_text_hash TEXT NOT NULL,
                source_language TEXT NOT NULL,
                target_language TEXT NOT NULL,
                translation_id TEXT NOT NULL DEFAULT '',
                provider TEXT NOT NULL,
                model_id TEXT NOT NULL,
                translation_config_version TEXT NOT NULL,
                translation_text TEXT NOT NULL,
                provider_name TEXT NOT NULL,
                created_at REAL NOT NULL,
                PRIMARY KEY (
                    conversation_id,
                    message_id,
                    source_text_hash,
                    target_language,
                    provider,
                    model_id,
                    translation_config_version
                )
            );
            CREATE INDEX IF NOT EXISTS idx_translation_cache_conv_msg
                ON translation_cache (conversation_id, message_id);
            """
            sqlite3_exec(db, sql, nil, nil, nil)
            // Safe idempotent migration for pre-existing databases created before translation_id column existed
            sqlite3_exec(db, "ALTER TABLE translation_cache ADD COLUMN translation_id TEXT NOT NULL DEFAULT '';", nil, nil, nil)
        }
    }

    // MARK: - Contact Language Preferences (non-sensitive metadata)

    public func setPreferredLanguage(_ language: LanguageCode, forContact contact: String) {
        let key = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        queue.sync {
            guard let db = db else { return }
            let sql = """
            INSERT INTO contact_preferences (contact_key, preferred_language, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(contact_key) DO UPDATE SET
                preferred_language = excluded.preferred_language,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 2, (language.rawValue as NSString).utf8String, -1, nil)
                sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    public func preferredLanguage(forContact contact: String) -> LanguageCode? {
        let key = contact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return queue.sync {
            guard let db = db else { return nil }
            let sql = "SELECT preferred_language FROM contact_preferences WHERE contact_key = ? LIMIT 1;"
            var stmt: OpaquePointer?
            var result: LanguageCode?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, nil)
                if sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) {
                    result = LanguageCode.from(code: String(cString: cStr))
                }
            }
            sqlite3_finalize(stmt)
            return result
        }
    }

    // MARK: - Opt-in Translation History

    /// Saves a translation record ONLY when the caller verifies `saveHistoryEnabled == true`.
    public func saveHistoryItem(_ item: TranslationDisplayItem, historyEnabled: Bool) {
        guard historyEnabled else { return }
        queue.sync {
            guard let db = db else { return }
            let sql = """
            INSERT OR REPLACE INTO translation_history
            (id, contact_name, source_lang, target_lang, source_text, translated_text, provider_name, direction, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, (item.id.uuidString as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 2, (item.contactName as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 3, (item.sourceLanguage.rawValue as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 4, (item.targetLanguage.rawValue as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 5, (item.sourceText as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 6, (item.translatedText as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 7, (item.providerName as NSString).utf8String, -1, nil)
                sqlite3_bind_text(stmt, 8, (item.direction.rawValue as NSString).utf8String, -1, nil)
                sqlite3_bind_double(stmt, 9, item.createdAt.timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    public func fetchRecentHistory(limit: Int = 50) -> [TranslationDisplayItem] {
        queue.sync {
            guard let db = db else { return [] }
            let sql = """
            SELECT id, contact_name, source_lang, target_lang, source_text, translated_text, provider_name, direction, created_at
            FROM translation_history
            ORDER BY created_at DESC
            LIMIT ?;
            """
            var stmt: OpaquePointer?
            var items: [TranslationDisplayItem] = []
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let idStr = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? UUID().uuidString
                    let contact = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
                    let srcCode = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "en"
                    let dstCode = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "zh-CN"
                    let srcText = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? ""
                    let dstText = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    let provider = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? ""
                    let dirStr = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? "unknown"
                    let ts = sqlite3_column_double(stmt, 8)

                    items.append(TranslationDisplayItem(
                        id: UUID(uuidString: idStr) ?? UUID(),
                        contactName: contact,
                        sourceText: srcText,
                        translatedText: dstText,
                        sourceLanguage: LanguageCode.from(code: srcCode) ?? .en,
                        targetLanguage: LanguageCode.from(code: dstCode) ?? .zhCN,
                        providerName: provider,
                        direction: MessageDirection(rawValue: dirStr) ?? .unknown,
                        createdAt: Date(timeIntervalSince1970: ts)
                    ))
                }
            }
            sqlite3_finalize(stmt)
            return items
        }
    }

    public func clearHistory() {
        queue.sync {
            guard let db = db else { return }
            sqlite3_exec(db, "DELETE FROM translation_history;", nil, nil, nil)
        }
    }

    // MARK: - Persistent Message Translation Cache

    public func saveTranslationCache(_ record: MessageTranslationCacheRecord) {
        let trimmed = record.translationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !record.messageID.isEmpty else { return }
        queue.sync {
            guard let db = db else { return }
            let sql = """
            INSERT OR REPLACE INTO translation_cache (
                conversation_id,
                message_id,
                source_text_hash,
                source_language,
                target_language,
                translation_id,
                provider,
                model_id,
                translation_config_version,
                translation_text,
                provider_name,
                created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, record.conversationID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, record.messageID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, record.sourceTextHash, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, record.sourceLanguage, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, record.targetLanguage, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 6, record.translationID.uuidString, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 7, record.provider, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 8, record.modelID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 9, record.translationConfigVersion, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 10, record.translationText, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 11, record.providerName, -1, Self.sqliteTransient)
                sqlite3_bind_double(stmt, 12, record.createdAt.timeIntervalSince1970)
                sqlite3_step(stmt)
            }
            sqlite3_finalize(stmt)
        }
    }

    public func loadTranslationCache(key: MessageTranslationCacheKey) -> MessageTranslationCacheRecord? {
        guard !key.messageID.isEmpty else { return nil }
        return queue.sync {
            guard let db = db else { return nil }
            let sql = """
            SELECT
                conversation_id,
                message_id,
                source_text_hash,
                source_language,
                target_language,
                translation_id,
                provider,
                model_id,
                translation_config_version,
                translation_text,
                provider_name,
                created_at
            FROM translation_cache
            WHERE conversation_id = ?
              AND message_id = ?
              AND source_text_hash = ?
              AND target_language = ?
              AND provider = ?
              AND model_id = ?
              AND translation_config_version = ?
            LIMIT 1;
            """
            var stmt: OpaquePointer?
            var record: MessageTranslationCacheRecord?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_text(stmt, 1, key.conversationID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 2, key.messageID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 3, key.sourceTextHash, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 4, key.targetLanguage, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 5, key.provider, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 6, key.modelID, -1, Self.sqliteTransient)
                sqlite3_bind_text(stmt, 7, key.translationConfigVersion, -1, Self.sqliteTransient)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    let convID = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? key.conversationID
                    let msgID = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? key.messageID
                    let srcHash = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? key.sourceTextHash
                    let srcLang = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "auto"
                    let dstLang = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? key.targetLanguage
                    let tidStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    let prov = sqlite3_column_text(stmt, 6).map { String(cString: $0) } ?? key.provider
                    let model = sqlite3_column_text(stmt, 7).map { String(cString: $0) } ?? key.modelID
                    let cfgVer = sqlite3_column_text(stmt, 8).map { String(cString: $0) } ?? key.translationConfigVersion
                    let transText = sqlite3_column_text(stmt, 9).map { String(cString: $0) } ?? ""
                    let provName = sqlite3_column_text(stmt, 10).map { String(cString: $0) } ?? prov
                    let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 11))
                    if !transText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        record = MessageTranslationCacheRecord(
                            conversationID: convID,
                            messageID: msgID,
                            sourceTextHash: srcHash,
                            sourceLanguage: srcLang,
                            targetLanguage: dstLang,
                            translationID: UUID(uuidString: tidStr) ?? UUID(),
                            provider: prov,
                            modelID: model,
                            translationConfigVersion: cfgVer,
                            translationText: transText,
                            providerName: provName,
                            createdAt: createdAt
                        )
                    }
                }
            }
            sqlite3_finalize(stmt)
            return record
        }
    }

    public func clearTranslationCache() {
        queue.sync {
            guard let db = db else { return }
            sqlite3_exec(db, "DELETE FROM translation_cache;", nil, nil, nil)
        }
    }
}
