import CryptoKit
import Foundation
import CSQLite

public enum PhotoError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

public struct Fingerprint: Equatable, Sendable {
    let hash: String
    let size: Int64

    public static func read(_ url: URL, copyingTo destination: URL? = nil) throws -> Self {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let output = try destination.map { try FileHandle(forWritingTo: $0) }
        defer { try? output?.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            size += Int64(chunk.count)
            try output?.write(contentsOf: chunk)
        }
        return Self(hash: hash.finalize().map { String(format: "%02x", $0) }.joined(), size: size)
    }
}

public struct Entry: Identifiable, Sendable {
    public let id: String
    let hash: String
    public let locations: [URL]
}

public actor Registry {
    private let connection: Database

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        connection = try Database(url)
        try Self.configure(connection)
    }

    private static func configure(_ db: Database) throws {
        try db.run("PRAGMA foreign_keys = ON")
        try db.run("PRAGMA trusted_schema = OFF")
        switch try db.query("PRAGMA user_version").first?.first {
        case "0":
            try db.transaction {
                try db.run("CREATE TABLE IF NOT EXISTS images (id TEXT PRIMARY KEY NOT NULL, hash TEXT UNIQUE NOT NULL, size INTEGER NOT NULL, created INTEGER NOT NULL DEFAULT (unixepoch()))")
                try db.run("CREATE TABLE IF NOT EXISTS locations (image TEXT NOT NULL REFERENCES images(id), path TEXT NOT NULL, volume TEXT NOT NULL DEFAULT '', verified INTEGER NOT NULL DEFAULT (unixepoch()), PRIMARY KEY(image, path))")
                try db.run("PRAGMA user_version = 1")
            }
        case "1": break
        default: throw PhotoError.message("Unsupported registry version.")
        }
    }

    public func register(_ url: URL, fingerprint: Fingerprint, knownOnly: Bool = false) throws -> String? {
        let parts = url.pathComponents
        let volume = parts.count > 2 && parts[1] == "Volumes" ? "/Volumes/" + parts[2] : ""
        return try connection.transaction {
            let existing = try connection.query("SELECT id FROM images WHERE hash = ?", [fingerprint.hash]).first?.first
            if knownOnly && existing == nil { return nil }
            let id = existing ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            if existing == nil {
                try connection.run("INSERT INTO images (id, hash, size) VALUES (?, ?, ?)", [id, fingerprint.hash, String(fingerprint.size)])
            }
            try connection.run("""
                INSERT INTO locations (image, path, volume) VALUES (?, ?, ?)
                ON CONFLICT(image, path) DO UPDATE SET volume = excluded.volume, verified = unixepoch()
                """, [id, url.path, volume])
            return id
        }
    }

    public func entries() throws -> [Entry] {
        let rows = try connection.query("""
            SELECT images.id, images.hash, coalesce(locations.path, '')
            FROM images LEFT JOIN locations ON images.id = locations.image
            ORDER BY images.created DESC, images.id, locations.verified DESC
            """)
        return Dictionary(grouping: rows.indices, by: { rows[$0][0] }).values
            .sorted { $0[0] < $1[0] }.map { indices in
                let row = rows[indices[0]]
                return Entry(id: row[0], hash: row[1], locations: indices.map { rows[$0][2] }
                    .filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) })
            }
    }

    public func entry(_ id: String) throws -> Entry {
        guard let row = try connection.query("SELECT hash FROM images WHERE id = ?", [id]).first else {
            throw PhotoError.message("Unknown PhotoQR ID.")
        }
        let locations = try connection.query("SELECT path FROM locations WHERE image = ? ORDER BY verified DESC", [id])
        return Entry(id: id, hash: row[0], locations: locations.map { URL(fileURLWithPath: $0[0]) })
    }

    public func backup(to url: URL) throws {
        try publish(in: url.deletingLastPathComponent(), named: url.lastPathComponent, alternate: false) { staged in
            let destination = try Database(staged)
            try destination.snapshot(from: connection)
        }
    }

    public func restore(from url: URL) throws {
        let source = try Database(url, readOnly: true)
        guard try source.query("PRAGMA user_version") == [["1"]],
              try source.query("PRAGMA quick_check") == [["ok"]],
              try source.query("PRAGMA foreign_key_check").isEmpty else {
            throw PhotoError.message("The file is not a valid PhotoQR registry backup.")
        }
        _ = try source.query("SELECT id, hash, size, created FROM images LIMIT 1")
        _ = try source.query("SELECT image, path, volume, verified FROM locations LIMIT 1")
        try connection.snapshot(from: source)
    }
}

private final class Database {
    private var handle: OpaquePointer?
    private var error: PhotoError { .message(String(cString: sqlite3_errmsg(handle))) }

    init(_ url: URL, readOnly: Bool = false) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            let failure = error
            sqlite3_close(handle)
            handle = nil
            throw failure
        }
        sqlite3_busy_timeout(handle, 5000)
    }

    deinit { sqlite3_close(handle) }

    func query(_ sql: String, _ values: [String] = []) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw error }
        defer { sqlite3_finalize(statement) }
        for (index, value) in values.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                throw error
            }
        }
        var rows: [[String]] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return rows
            case SQLITE_ROW:
                rows.append((0..<sqlite3_column_count(statement)).map {
                    sqlite3_column_text(statement, $0).map { String(cString: $0) } ?? ""
                })
            default: throw error
            }
        }
    }

    func run(_ sql: String, _ values: [String] = []) throws { _ = try query(sql, values) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    func snapshot(from source: Database) throws {
        guard let backup = sqlite3_backup_init(handle, "main", source.handle, "main") else { throw error }
        let step = sqlite3_backup_step(backup, -1)
        let finish = sqlite3_backup_finish(backup)
        guard step == SQLITE_DONE, finish == SQLITE_OK else { throw error }
    }
}
