//
//  SQLiteKVStorage.swift
//  minip
//
//  Created by Codex on 2026/9/2.
//

import Foundation
import SQLite3

/// SQLite-backed storage for mini-app KV data and Minip permission state.
final class KVStorageManager {
    static let shared = KVStorageManager()
    static let privacyNamespace = ".privacy"

    private let lock = NSRecursiveLock()
    private let storage: SQLiteKVStorage?

    private init() {
        let directory = Global.shared.dataFolderURL
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            storage = try SQLiteKVStorage(url: directory.appendingPathComponent("kv-storage.sqlite3"))
        } catch {
            logger.error("[KVStorage] cannot initialize SQLite storage: \(error.localizedDescription)")
            storage = nil
        }
    }

    func string(forKey key: String, namespace: String) throws -> String? {
        try validate(key: key)
        return try withStorage { storage in
            guard let data = try storage.data(forKey: Data(key.utf8), namespace: namespace) else {
                return nil
            }
            guard let value = String(data: data, encoding: .utf8) else {
                throw ErrorMsg(errorDescription: "KV storage contains a value that is not valid UTF-8")
            }
            return value
        }
    }

    func set(_ value: String, forKey key: String, namespace: String) throws {
        try validate(key: key)
        try withStorage { storage in
            try storage.set(Data(value.utf8), forKey: Data(key.utf8), namespace: namespace)
        }
    }

    func bool(forKey key: String, namespace: String) throws -> Bool? {
        try validate(key: key)
        return try withStorage { storage in
            guard let data = try storage.data(forKey: Data(key.utf8), namespace: namespace) else {
                return nil
            }
            guard data.count == 1, let value = data.first else {
                throw ErrorMsg(errorDescription: "KV storage contains an invalid Boolean value")
            }
            return value != 0
        }
    }

    func set(_ value: Bool, forKey key: String, namespace: String) throws {
        try validate(key: key)
        try withStorage { storage in
            try storage.set(Data([value ? 1 : 0]), forKey: Data(key.utf8), namespace: namespace)
        }
    }

    func deleteValue(forKey key: String, namespace: String) throws {
        try validate(key: key)
        try withStorage { storage in
            try storage.deleteValue(forKey: Data(key.utf8), namespace: namespace)
        }
    }

    func clear(namespace: String) throws {
        try withStorage { storage in
            try storage.clear(namespace: namespace)
        }
    }

    private func validate(key: String) throws {
        if key.isEmpty {
            throw ErrorMsg(errorDescription: "KV storage key cannot be empty")
        }
    }

    private func withStorage<T>(_ operation: (SQLiteKVStorage) throws -> T) throws -> T {
        guard let storage else { throw ErrorMsg(errorDescription: "KV storage is unavailable") }
        lock.lock()
        defer { lock.unlock() }
        return try operation(storage)
    }
}

private final class SQLiteKVStorage {
    private let sqliteTransient = unsafeBitCast(OpaquePointer(bitPattern: -1), to: sqlite3_destructor_type.self)
    private var database: OpaquePointer?

    init(url: URL) throws {
        var database: OpaquePointer?
        let result = sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard result == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "Cannot open SQLite database"
            if let database {
                sqlite3_close_v2(database)
            }
            throw ErrorMsg(errorDescription: message)
        }

        self.database = database
        sqlite3_busy_timeout(database, 5_000)

        do {
            try execute("PRAGMA journal_mode = WAL")
            try execute("PRAGMA synchronous = FULL")
            try execute(
                """
                CREATE TABLE IF NOT EXISTS kv_storage (
                    namespace TEXT NOT NULL,
                    storage_key BLOB NOT NULL,
                    value BLOB NOT NULL,
                    PRIMARY KEY (namespace, storage_key)
                ) WITHOUT ROWID
                """)
        } catch {
            sqlite3_close_v2(database)
            self.database = nil
            throw error
        }
    }

    deinit {
        if let database {
            sqlite3_close_v2(database)
        }
    }

    func data(forKey key: Data, namespace: String) throws -> Data? {
        let statement = try prepare("SELECT value FROM kv_storage WHERE namespace = ? AND storage_key = ? LIMIT 1")
        defer { sqlite3_finalize(statement) }

        try bind(namespace, at: 1, to: statement)
        try bind(key, at: 2, to: statement)

        let result = sqlite3_step(statement)
        if result == SQLITE_DONE {
            return nil
        }
        guard result == SQLITE_ROW else {
            throw sqliteError("Cannot read KV entry")
        }

        let byteCount = Int(sqlite3_column_bytes(statement, 0))
        guard byteCount > 0 else {
            return Data()
        }
        guard let bytes = sqlite3_column_blob(statement, 0) else {
            throw sqliteError("Cannot read KV value")
        }
        return Data(bytes: bytes, count: byteCount)
    }

    func set(_ value: Data, forKey key: Data, namespace: String) throws {
        let statement = try prepare(
            """
            INSERT INTO kv_storage (namespace, storage_key, value)
            VALUES (?, ?, ?)
            ON CONFLICT(namespace, storage_key) DO UPDATE SET value = excluded.value
            """)
        defer { sqlite3_finalize(statement) }

        try bind(namespace, at: 1, to: statement)
        try bind(key, at: 2, to: statement)
        try bind(value, at: 3, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw sqliteError("Cannot write KV entry")
        }
    }

    func deleteValue(forKey key: Data, namespace: String) throws {
        let statement = try prepare("DELETE FROM kv_storage WHERE namespace = ? AND storage_key = ?")
        defer { sqlite3_finalize(statement) }

        try bind(namespace, at: 1, to: statement)
        try bind(key, at: 2, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw sqliteError("Cannot delete KV entry")
        }
    }

    func clear(namespace: String) throws {
        let statement = try prepare("DELETE FROM kv_storage WHERE namespace = ?")
        defer { sqlite3_finalize(statement) }

        try bind(namespace, at: 1, to: statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw sqliteError("Cannot clear KV storage")
        }
    }

    private func execute(_ sql: String) throws {
        guard let database else {
            throw ErrorMsg(errorDescription: "SQLite KV storage is closed")
        }

        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(database))
            sqlite3_free(errorMessage)
            throw ErrorMsg(errorDescription: message)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else {
            throw ErrorMsg(errorDescription: "SQLite KV storage is closed")
        }

        var rawStatement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &rawStatement, nil)
        guard result == SQLITE_OK, let statement = rawStatement else {
            if let rawStatement {
                sqlite3_finalize(rawStatement)
            }
            throw sqliteError("Cannot prepare KV storage query")
        }
        return statement
    }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) throws {
        let result = value.withCString { pointer in
            sqlite3_bind_text(statement, index, pointer, -1, sqliteTransient)
        }
        guard result == SQLITE_OK else {
            throw sqliteError("Cannot bind KV storage text")
        }
    }

    private func bind(_ value: Data, at index: Int32, to statement: OpaquePointer) throws {
        let result: Int32
        if value.isEmpty {
            result = sqlite3_bind_zeroblob(statement, index, 0)
        } else {
            result = value.withUnsafeBytes { bytes in
                sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count), sqliteTransient)
            }
        }
        guard result == SQLITE_OK else {
            throw sqliteError("Cannot bind KV storage data")
        }
    }

    private func sqliteError(_ prefix: String) -> ErrorMsg {
        guard let database else {
            return ErrorMsg(errorDescription: prefix)
        }
        return ErrorMsg(errorDescription: "\(prefix): \(String(cString: sqlite3_errmsg(database)))")
    }
}
