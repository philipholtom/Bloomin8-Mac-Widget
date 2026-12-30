import Foundation

/// A copy of everything about the groups that an edit can change: who is named what,
/// which face belongs to whom, which are ignored, and the "not this person" choices.
/// Pictures and the faces found in them are never part of it.
struct PeopleSnapshot {
    var label: String
    var people: [(id: Int64, name: String?, cover: Int64?, isPrivate: Bool)]
    var faces: [(id: Int64, person: Int64?, ignored: Bool)]
    var rejected: [(face: Int64, person: Int64)]
    var apart: [(a: Int64, b: Int64)]
}

extension PeopleStore {
    private static let undoLimit = 25

    /// Remembers the groups as they are now, under a short name like "Merge", so the edit
    /// about to happen can be undone.
    public func rememberForUndo(_ label: String) {
        let snapshot = locked { () -> PeopleSnapshot in
            PeopleSnapshot(
                label: label,
                people: (try? query("SELECT id, name, cover_face_id, private FROM people", []) {
                    ($0.int(0), $0.isNull(1) ? nil : $0.text(1), $0.isNull(2) ? nil : $0.int(2), $0.int(3) != 0)
                }) ?? [],
                faces: (try? query("SELECT id, person_id, ignored FROM faces", []) {
                    ($0.int(0), $0.isNull(1) ? nil : $0.int(1), $0.int(2) != 0)
                }) ?? [],
                rejected: (try? query("SELECT face_id, person_id FROM rejected", []) { ($0.int(0), $0.int(1)) }) ?? [],
                apart: (try? query("SELECT a, b FROM apart", []) { ($0.int(0), $0.int(1)) }) ?? [])
        }
        undoLock.lock()
        undoStack.append(snapshot)
        if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
        undoLock.unlock()
    }

    /// The name of the edit that Undo would take back, if any.
    public var undoLabel: String? {
        undoLock.lock(); defer { undoLock.unlock() }
        return undoStack.last?.label
    }

    public func forgetUndo() {
        undoLock.lock(); undoStack.removeAll(); undoLock.unlock()
    }

    /// Takes back the latest edit. Returns its name, or nil if there was nothing to undo.
    @discardableResult
    public func undo() -> String? {
        undoLock.lock()
        let snapshot = undoStack.popLast()
        undoLock.unlock()
        guard let snapshot else { return nil }
        try? locked {
            try run("DELETE FROM people", [])
            for person in snapshot.people {
                try run("INSERT INTO people(id, name, cover_face_id, private) VALUES(?,?,?,?)",
                        [.int(person.id), person.name.map { .text($0) } ?? .null, person.cover.map { .int($0) } ?? .null,
                         .int(person.isPrivate ? 1 : 0)])
            }
            for face in snapshot.faces {
                try run("UPDATE faces SET person_id=?, ignored=? WHERE id=?",
                        [face.person.map { .int($0) } ?? .null, .int(face.ignored ? 1 : 0), .int(face.id)])
            }
            try run("DELETE FROM rejected", [])
            for item in snapshot.rejected {
                try run("INSERT OR IGNORE INTO rejected(face_id, person_id) SELECT ?, ? WHERE EXISTS (SELECT 1 FROM faces WHERE id=?)",
                        [.int(item.face), .int(item.person), .int(item.face)])
            }
            try run("DELETE FROM apart", [])
            for pair in snapshot.apart { try run("INSERT OR IGNORE INTO apart(a, b) VALUES(?, ?)", [.int(pair.a), .int(pair.b)]) }
        }
        return snapshot.label
    }
}
