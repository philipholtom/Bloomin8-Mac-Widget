import Foundation
import SQLite3

/// A face stored in the catalog.
public struct StoredFace: Identifiable, Equatable {
    public var id: Int64
    public var photoID: Int64
    public var path: String
    public var source: String
    /// x, y, width, height as fractions of the photo.
    public var box: [Double]
    public var score: Float
    public var photoWidth: Int
    public var photoHeight: Int
    public var personID: Int64?
    public var embedding: [Float]
    public var ignored = false

    /// Shorter side of the face in pixels of the analysed photo.
    public var pixelSize: Double { min(box[2] * Double(photoWidth), box[3] * Double(photoHeight)) }
}

public struct PersonSummary: Identifiable, Equatable {
    public var id: Int64
    public var name: String?
    public var faceCount: Int
    public var photoCount: Int
    /// The clearest face, for the picture shown for this person.
    public var coverFaceID: Int64?
    /// Kept out of captions and random picks.
    public var isPrivate: Bool = false
}

/// The catalog of scanned photos, faces and people, in a SQLite file on this Mac.
public final class PeopleStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    var undoStack: [PeopleSnapshot] = []
    let undoLock = NSLock()
    private var hiddenSources: Set<String> = []
    private var hiddenPrefixes: [String] = []

    public static var defaultURL: URL {
        let directory: URL
        if let override = ProcessInfo.processInfo.environment["BLOOMING8_DATA_DIR"] {
            directory = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            directory = base.appendingPathComponent("Blooming8", isDirectory: true)
        }
        return directory.appendingPathComponent("people.sqlite")
    }

    public init(url: URL = PeopleStore.defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw FaceError.failed("couldn't open the people catalog") }
        try exec("""
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS photos (
            id INTEGER PRIMARY KEY, source TEXT NOT NULL, path TEXT NOT NULL,
            mtime REAL NOT NULL, size INTEGER NOT NULL, width INTEGER NOT NULL, height INTEGER NOT NULL,
            scanned_at REAL NOT NULL, UNIQUE(source, path));
        CREATE TABLE IF NOT EXISTS people (
            id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE IF NOT EXISTS faces (
            id INTEGER PRIMARY KEY, photo_id INTEGER NOT NULL REFERENCES photos(id) ON DELETE CASCADE,
            x REAL, y REAL, w REAL, h REAL, score REAL, emb BLOB NOT NULL,
            person_id INTEGER REFERENCES people(id) ON DELETE SET NULL);
        CREATE TABLE IF NOT EXISTS rejected (
            face_id INTEGER NOT NULL REFERENCES faces(id) ON DELETE CASCADE,
            person_id INTEGER NOT NULL, PRIMARY KEY(face_id, person_id));
        CREATE TABLE IF NOT EXISTS apart (
            a INTEGER NOT NULL, b INTEGER NOT NULL, PRIMARY KEY(a, b));
        CREATE INDEX IF NOT EXISTS faces_photo ON faces(photo_id);
        CREATE INDEX IF NOT EXISTS faces_person ON faces(person_id);
        PRAGMA foreign_keys = ON;
        """)
        // Added after the first version: keep existing catalogs, add the columns.
        try addColumnIfMissing(table: "faces", column: "ignored", definition: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing(table: "people", column: "cover_face_id", definition: "INTEGER")
        try addColumnIfMissing(table: "people", column: "private", definition: "INTEGER NOT NULL DEFAULT 0")
    }

    private func addColumnIfMissing(table: String, column: String, definition: String) throws {
        let columns = (try? query("PRAGMA table_info(\(table))", []) { $0.text(1) }) ?? []
        if !columns.contains(column) { try exec("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)") }
    }

    deinit { sqlite3_close(db) }

    // MARK: - Photos

    /// Whether this photo, unchanged, has already been scanned.
    public func isScanned(source: String, path: String, mtime: Double, size: Int) -> Bool {
        locked {
            let rows = (try? query("SELECT 1 FROM photos WHERE source=? AND path=? AND mtime=? AND size=?",
                                   [.text(source), .text(path), .real(mtime), .int(Int64(size))]) { _ in 1 }) ?? []
            return !rows.isEmpty
        }
    }

    /// Whether this file has been scanned under any source.
    public func hasPath(_ path: String) -> Bool {
        locked { !((try? query("SELECT 1 FROM photos WHERE path=? LIMIT 1", [.text(path)]) { _ in 1 }) ?? []).isEmpty }
    }

    /// Records a scan, replacing any earlier one for the same photo.
    public func record(source: String, path: String, mtime: Double, size: Int, width: Int, height: Int, faces: [WorkerFace]) throws {
        try locked {
            try exec("BEGIN")
            do {
                try run("DELETE FROM photos WHERE source=? AND path=?", [.text(source), .text(path)])
                try run("INSERT INTO photos(source,path,mtime,size,width,height,scanned_at) VALUES(?,?,?,?,?,?,?)",
                        [.text(source), .text(path), .real(mtime), .int(Int64(size)), .int(Int64(width)), .int(Int64(height)),
                         .real(Date().timeIntervalSince1970)])
                let photoID = sqlite3_last_insert_rowid(db)
                for face in faces {
                    let blob = face.embedding.withUnsafeBufferPointer { Data(buffer: $0) }
                    try run("INSERT INTO faces(photo_id,x,y,w,h,score,emb) VALUES(?,?,?,?,?,?,?)",
                            [.int(photoID), .real(face.box[0]), .real(face.box[1]), .real(face.box[2]), .real(face.box[3]),
                             .real(Double(face.score)), .blob(blob)])
                }
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }
    }

    /// Forgets photos of `source` whose paths aren't in `keep` (deleted or moved files).
    public func prune(source: String, keeping keep: Set<String>) {
        locked {
            let paths = (try? query("SELECT path FROM photos WHERE source=?", [.text(source)]) { $0.text(0) }) ?? []
            for path in paths where !keep.contains(path) {
                try? run("DELETE FROM photos WHERE source=? AND path=?", [.text(source), .text(path)])
            }
        }
    }

    public func scannedPhotoCount() -> Int {
        locked { (try? query("SELECT COUNT(*) FROM photos", []) { Int($0.int(0)) })?.first ?? 0 }
    }


    // MARK: - Hidden (locked) photos

    /// Photos that are behind a lock right now: every photo of a whole source (such as "local"),
    /// and every photo under a folder path (such as one locked gallery's saved copies). They are
    /// left out of everything People shows, picks or counts, until they're unlocked.
    public func setHidden(sources: Set<String>, pathPrefixes: [String]) {
        locked {
            hiddenSources = sources
            hiddenPrefixes = pathPrefixes
        }
    }

    /// An `AND ...` for queries that name the photos table `p`; empty when nothing is locked.
    /// Always called with the lock held.
    var visibleClause: String {
        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }
        var parts: [String] = []
        if !hiddenSources.isEmpty { parts.append("p.source IN (\(hiddenSources.sorted().map(quote).joined(separator: ",")))") }
        for prefix in hiddenPrefixes { parts.append("substr(p.path,1,\(prefix.utf16.count))=\(quote(prefix))") }
        return parts.isEmpty ? "" : " AND NOT (" + parts.joined(separator: " OR ") + ")"
    }

    /// How many scanned photos aren't hidden by a lock right now.
    public func visiblePhotoCount() -> Int {
        locked { (try? query("SELECT COUNT(*) FROM photos p WHERE 1=1\(visibleClause)", []) { Int($0.int(0)) })?.first ?? 0 }
    }

    /// Whether this photo is hidden right now.
    public func isHidden(path: String, source: String) -> Bool {
        locked { hiddenSources.contains(source) || hiddenPrefixes.contains { path.hasPrefix($0) } }
    }

    // MARK: - Faces and people

    private static let faceColumns = """
        f.id, f.photo_id, p.path, p.source, f.x, f.y, f.w, f.h, f.score, p.width, p.height, f.person_id, f.emb, f.ignored
        """

    private func face(from row: Row) -> StoredFace {
        let blob = row.blob(12)
        let embedding = blob.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return StoredFace(id: row.int(0), photoID: row.int(1), path: row.text(2), source: row.text(3),
                          box: [row.real(4), row.real(5), row.real(6), row.real(7)], score: Float(row.real(8)),
                          photoWidth: Int(row.int(9)), photoHeight: Int(row.int(10)),
                          personID: row.isNull(11) ? nil : row.int(11), embedding: embedding, ignored: row.int(13) != 0)
    }

    /// Faces not yet in any person, best first.
    public func unassignedFaces() -> [StoredFace] {
        locked {
            (try? query("SELECT \(Self.faceColumns) FROM faces f JOIN photos p ON p.id=f.photo_id WHERE f.person_id IS NULL AND f.ignored=0\(visibleClause) ORDER BY f.score DESC", []) { face(from: $0) }) ?? []
        }
    }

    public func allAssignedFaces() -> [StoredFace] {
        locked {
            (try? query("SELECT \(Self.faceColumns) FROM faces f JOIN photos p ON p.id=f.photo_id WHERE f.person_id IS NOT NULL\(visibleClause)", []) { face(from: $0) }) ?? []
        }
    }

    public func faces(ofPerson id: Int64) -> [StoredFace] {
        locked {
            (try? query("SELECT \(Self.faceColumns) FROM faces f JOIN photos p ON p.id=f.photo_id WHERE f.person_id=?\(visibleClause) ORDER BY f.score DESC", [.int(id)]) { face(from: $0) }) ?? []
        }
    }

    /// Every face in one photo, left to right, including ignored ones.
    /// The centre of the faces in a photo (ignored ones left out), as fractions of it.
    public func faceCentre(inPhoto path: String) -> (x: Double, y: Double)? {
        let boxes = faces(inPhoto: path).filter { !$0.ignored }.map(\.box)
        guard !boxes.isEmpty else { return nil }
        let minX = boxes.map { $0[0] }.min()!, maxX = boxes.map { $0[0] + $0[2] }.max()!
        let minY = boxes.map { $0[1] }.min()!, maxY = boxes.map { $0[1] + $0[3] }.max()!
        return ((minX + maxX) / 2, (minY + maxY) / 2)
    }

    /// Names of the named people in a photo, left to right, each once. Ignored faces are left out.
    public func personNames(inPhoto path: String) -> [String] {
        locked {
            let rows = (try? query("""
                SELECT pe.name FROM faces f JOIN photos p ON p.id=f.photo_id JOIN people pe ON pe.id=f.person_id
                WHERE p.path=? AND f.ignored=0 AND pe.private=0 AND pe.name IS NOT NULL AND pe.name<>'' ORDER BY f.x
                """, [.text(path)]) { $0.text(0) }) ?? []
            var seen = Set<String>()
            return rows.filter { seen.insert($0).inserted }
        }
    }

    public func faces(inPhoto path: String) -> [StoredFace] {
        locked {
            (try? query("SELECT \(Self.faceColumns) FROM faces f JOIN photos p ON p.id=f.photo_id WHERE p.path=? ORDER BY f.x", [.text(path)]) { face(from: $0) }) ?? []
        }
    }

    /// Adds a face the scan missed (found by a close look at an area the user marked).
    public func addFace(inPhoto path: String, face: WorkerFace) throws -> Int64 {
        try locked {
            guard let photoID = (try query("SELECT id FROM photos WHERE path=? LIMIT 1", [.text(path)]) { $0.int(0) }).first else {
                throw FaceError.failed("that photo hasn't been scanned")
            }
            let blob = face.embedding.withUnsafeBufferPointer { Data(buffer: $0) }
            try run("INSERT INTO faces(photo_id,x,y,w,h,score,emb) VALUES(?,?,?,?,?,?,?)",
                    [.int(photoID), .real(face.box[0]), .real(face.box[1]), .real(face.box[2]), .real(face.box[3]),
                     .real(Double(face.score)), .blob(blob)])
            return sqlite3_last_insert_rowid(db)
        }
    }

    /// Takes a face out for good (a wrong detection).
    public func deleteFace(_ id: Int64) throws {
        try locked {
            try run("DELETE FROM faces WHERE id=?", [.int(id)])
            try run("DELETE FROM people WHERE name IS NULL AND id NOT IN (SELECT DISTINCT person_id FROM faces WHERE person_id IS NOT NULL)", [])
        }
    }

    /// Leaves a face with nobody, so grouping can place it again.
    public func unassign(faceID: Int64) throws {
        try locked { try run("UPDATE faces SET person_id=NULL WHERE id=?", [.int(faceID)]) }
    }

    public func createPerson(name: String? = nil) throws -> Int64 {
        try locked {
            try run("INSERT INTO people(name) VALUES(?)", [name.map { .text($0) } ?? .null])
            return sqlite3_last_insert_rowid(db)
        }
    }

    public func assign(faceIDs: [Int64], to personID: Int64) throws {
        try locked {
            try exec("BEGIN")
            for id in faceIDs { try run("UPDATE faces SET person_id=? WHERE id=?", [.int(personID), .int(id)]) }
            try exec("COMMIT")
        }
    }

    public func rename(person id: Int64, to name: String?) throws {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        try locked { try run("UPDATE people SET name=? WHERE id=?", [(trimmed?.isEmpty ?? true) ? .null : .text(trimmed!), .int(id)]) }
    }

    /// Says these faces are not `person`: they leave that person and won't be put back.
    public func reject(faceIDs: [Int64], from person: Int64) throws {
        try locked {
            try exec("BEGIN")
            for id in faceIDs {
                try run("INSERT OR IGNORE INTO rejected(face_id, person_id) VALUES(?,?)", [.int(id), .int(person)])
                try run("UPDATE faces SET person_id=NULL WHERE id=? AND person_id=?", [.int(id), .int(person)])
            }
            try exec("COMMIT")
        }
    }

    /// For each face, the people it has been ruled out of.
    public func rejections() -> [Int64: Set<Int64>] {
        locked {
            var result: [Int64: Set<Int64>] = [:]
            for (face, person) in (try? query("SELECT face_id, person_id FROM rejected", []) { ($0.int(0), $0.int(1)) }) ?? [] {
                result[face, default: []].insert(person)
            }
            return result
        }
    }

    /// Chooses which face is shown as the picture for `person`.
    public func setCover(person: Int64, faceID: Int64) throws {
        try locked { try run("UPDATE people SET cover_face_id=? WHERE id=?", [.int(faceID), .int(person)]) }
    }

    /// Leaves these faces out of grouping altogether: strangers, wrong detections,
    /// anything not wanted. They can be brought back from the ignored list.
    public func ignore(faceIDs: [Int64]) throws {
        try locked {
            try exec("BEGIN")
            for id in faceIDs { try run("UPDATE faces SET ignored=1, person_id=NULL WHERE id=?", [.int(id)]) }
            try run("DELETE FROM people WHERE name IS NULL AND id NOT IN (SELECT DISTINCT person_id FROM faces WHERE person_id IS NOT NULL)", [])
            try exec("COMMIT")
        }
    }

    /// Ignores every face in a group, and the group with it.
    public func ignorePerson(_ id: Int64) throws {
        try locked {
            try exec("BEGIN")
            try run("UPDATE faces SET ignored=1, person_id=NULL WHERE person_id=?", [.int(id)])
            try run("DELETE FROM people WHERE id=?", [.int(id)])
            try run("DELETE FROM apart WHERE a=? OR b=?", [.int(id), .int(id)])
            try exec("COMMIT")
        }
    }

    /// Brings ignored faces back; the next grouping places them again.
    public func restore(faceIDs: [Int64]) throws {
        try locked {
            try exec("BEGIN")
            for id in faceIDs { try run("UPDATE faces SET ignored=0 WHERE id=?", [.int(id)]) }
            try exec("COMMIT")
        }
    }

    public func ignoredFaces() -> [StoredFace] {
        locked {
            (try? query("SELECT \(Self.faceColumns) FROM faces f JOIN photos p ON p.id=f.photo_id WHERE f.ignored=1\(visibleClause) ORDER BY f.score DESC", []) { face(from: $0) }) ?? []
        }
    }

    public func ignoredCount() -> Int {
        locked { (try? query("SELECT COUNT(*) FROM faces WHERE ignored=1", []) { Int($0.int(0)) })?.first ?? 0 }
    }

    /// Moves every face of `from` into `into`.
    public func merge(_ from: Int64, into: Int64) throws {
        try locked {
            try run("UPDATE faces SET person_id=? WHERE person_id=?", [.int(into), .int(from)])
            try run("UPDATE OR IGNORE rejected SET person_id=? WHERE person_id=?", [.int(into), .int(from)])
            try run("DELETE FROM apart WHERE a=? OR b=?", [.int(from), .int(from)])
            try run("DELETE FROM people WHERE id=?", [.int(from)])
        }
    }

    /// People with their counts, biggest first. Singles (one face) are left out unless named.
    public func people(minFaces: Int = 2) -> [PersonSummary] {
        locked {
            (try? query("""
                SELECT pe.id, pe.name, COUNT(f.id), COUNT(DISTINCT f.photo_id), pe.private,
                       COALESCE((SELECT f3.id FROM faces f3 JOIN photos p ON p.id=f3.photo_id
                                 WHERE f3.id=pe.cover_face_id AND f3.person_id=pe.id\(visibleClause)),
                                (SELECT f2.id FROM faces f2 JOIN photos p ON p.id=f2.photo_id
                                 WHERE f2.person_id=pe.id\(visibleClause) ORDER BY (f2.w*f2.h*f2.score) DESC LIMIT 1))
                FROM people pe JOIN faces f ON f.person_id=pe.id JOIN photos p ON p.id=f.photo_id
                WHERE 1=1\(visibleClause)
                GROUP BY pe.id
                HAVING COUNT(f.id) >= ? OR (pe.name IS NOT NULL AND COUNT(f.id) >= 1)
                ORDER BY (pe.name IS NULL), COUNT(DISTINCT f.photo_id) DESC
                """, [.int(Int64(minFaces))]) { row in
                PersonSummary(id: row.int(0), name: row.isNull(1) ? nil : row.text(1), faceCount: Int(row.int(2)),
                              photoCount: Int(row.int(3)), coverFaceID: row.isNull(5) ? nil : row.int(5),
                              isPrivate: row.int(4) != 0)
            }) ?? []
        }
    }

    public func face(id: Int64) -> StoredFace? {
        locked {
            (try? query("SELECT \(Self.faceColumns) FROM faces f JOIN photos p ON p.id=f.photo_id WHERE f.id=?\(visibleClause)", [.int(id)]) { face(from: $0) })?.first
        }
    }

    /// Forgets everything: the photos, faces and names.
    public func deleteAll() throws {
        try locked {
            try exec("DELETE FROM faces; DELETE FROM people; DELETE FROM photos; DELETE FROM apart;")
            forgetUndo()
            try exec("VACUUM")
        }
    }

    // MARK: - SQLite plumbing

    enum Value { case int(Int64), real(Double), text(String), blob(Data), null }

    struct Row {
        let stmt: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
        func text(_ i: Int32) -> String { sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "" }
        func blob(_ i: Int32) -> Data {
            guard let bytes = sqlite3_column_blob(stmt, i) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, i)))
        }
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    private func exec(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &message) != SQLITE_OK {
            let text = message.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(message)
            throw FaceError.failed(text)
        }
    }

    private func bind(_ stmt: OpaquePointer, _ values: [Value]) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
            let i = Int32(index + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(stmt, i, v)
            case .real(let v): sqlite3_bind_double(stmt, i, v)
            case .text(let v): sqlite3_bind_text(stmt, i, v, -1, transient)
            case .blob(let v): v.withUnsafeBytes { _ = sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32(v.count), transient) }
            case .null: sqlite3_bind_null(stmt, i)
            }
        }
    }

    func run(_ sql: String, _ values: [Value]) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw FaceError.failed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw FaceError.failed(String(cString: sqlite3_errmsg(db))) }
    }

    func query<T>(_ sql: String, _ values: [Value], _ map: (Row) -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw FaceError.failed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, values)
        var rows: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { rows.append(map(Row(stmt: stmt))) }
        return rows
    }
}
