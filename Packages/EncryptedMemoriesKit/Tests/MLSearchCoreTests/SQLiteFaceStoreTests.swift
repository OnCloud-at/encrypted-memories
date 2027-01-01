import Foundation
import PhotosCore
import SQLite3
import Synchronization
import Testing

@testable import MLSearchCore

extension SQLiteFaceStore {
    func analyzedPhotos(version: FaceAnalysisVersion? = nil) throws -> Set<PhotoUID> {
        var ids = Set<PhotoUID>()
        var cursor: Data?
        repeat {
            let page = try photoPage(after: cursor)
            if let version {
                ids.formUnion(try current(Array(page.ids)[...], version: version))
            } else {
                ids.formUnion(page.ids)
            }
            cursor = page.next
        } while cursor != nil
        return ids
    }

    /// Finish all parts of a small fixture before the next assertion.
    func replaceFaces(_ analyses: [FaceAnalysis], version: FaceAnalysisVersion) throws {
        while try writeBatch(analyses, version: version) == nil { try Task.checkCancellation() }
    }
}

@Suite struct SQLiteFaceStoreTests {
    private let version = FaceAnalysisVersion(
        detectorRevision: "r3", model: MLModelDescriptor(identifier: "faces", version: 1, embeddingDimension: 4))
    private let nextVersion = FaceAnalysisVersion(
        detectorRevision: "r4", model: MLModelDescriptor(identifier: "faces", version: 2, embeddingDimension: 4))
    private let anna: ContiguousArray<Float32> = [1, 0, 0, 0]
    private let ben: ContiguousArray<Float32> = [0, 1, 0, 0]

    private func uid(_ node: String) -> PhotoUID { PhotoUID(volumeID: "volume", nodeID: node) }

    private func face(
        _ vector: ContiguousArray<Float32>, x: Double = 0.1, quality: Float = 0.5
    ) throws -> DetectedFace {
        DetectedFace(box: try MLNormalizedRect(x: x, y: 0.2, width: 0.2, height: 0.3), quality: quality, vector: vector)
    }

    private func open(_ url: URL) -> SQLiteFaceStore? {
        SQLiteFaceStore(url: url, accountIdentifier: "account", cipher: TestDerivedCipher(key: 0x5A))
    }

    private func withStore(_ body: (SQLiteFaceStore, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("faces-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(SQLiteFaceStore.databaseFileName)
        let store = try #require(open(url))
        defer { store.close() }
        try body(store, url)
    }

    private func bytes(at url: URL) throws -> Data {
        try ["", "-wal"].reduce(into: Data()) { data, suffix in
            let file = URL(fileURLWithPath: url.path + suffix)
            if FileManager.default.fileExists(atPath: file.path) { data.append(try Data(contentsOf: file)) }
        }
    }

    private func group(_ id: FacePersonID, in store: SQLiteFaceStore) throws -> FacePerson {
        try #require(try store.persons(minimumPhotos: 1).first { $0.id == id })
    }

    private func faceID(of uid: PhotoUID, in store: SQLiteFaceStore) throws -> Int64 {
        try #require(try store.faces(in: uid).first).face.id.rawValue
    }

    private func name(_ name: String, _ id: FacePersonID, in store: SQLiteFaceStore) throws {
        try store.apply(.update(group(id, in: store), [.name(name)]), in: store.analyzedPhotos())
    }

    @Test func faceRowsDoNotExposeTimelinePhotoIdentifiers() throws {
        try withStore { store, url in
            let photo = PhotoUID(volumeID: "timeline-volume-97523", nodeID: "timeline-node-13579")
            let noFaces = PhotoUID(volumeID: photo.volumeID, nodeID: "timeline-node-86420")
            try store.replaceFaces(
                [FaceAnalysis(uid: photo, faces: [face(anna)]), FaceAnalysis(uid: noFaces, faces: [])],
                version: version)
            #expect(try store.analyzedPhotos(version: version) == [photo, noFaces])
            #expect(try store.persons(minimumPhotos: 1).first?.cover?.uid == photo)

            let persisted = try bytes(at: url)
            for identity in [photo.volumeID, photo.nodeID, noFaces.nodeID] {
                #expect(persisted.range(of: Data(identity.utf8)) == nil)
            }

            try execute(
                """
                UPDATE face_photos SET photo_identity=(
                    SELECT photo_identity FROM face_photos JOIN faces USING(photo_key) LIMIT 1
                ) WHERE photo_key NOT IN (SELECT photo_key FROM faces)
                """, at: url)
            #expect(try store.current([photo, noFaces][...], version: version) == [photo])
            #expect(try store.analyzedPhotos() == [photo])

            try execute(
                "UPDATE face_photos SET photo_identity=x'00' WHERE photo_key IN (SELECT photo_key FROM faces)",
                at: url)
            #expect(try store.current([photo, noFaces][...], version: version).isEmpty)
            let page = try store.photoPage(after: nil)
            #expect(page.ids.isEmpty, "a damaged marker must not count as a completed photo")
            let retry = FaceAnalysis(uid: photo, faces: [try face(anna)])
            #expect(try store.writeBatch([retry], version: version) == [photo])
            #expect(try store.faces(in: photo).count == 1, "re-analysis refuses an unreadable stored marker")
            #expect(try !store.removePhotos([photo]).changed)
            #expect(try store.faces(in: photo).count == 1)
        }
    }

    @Test func anOpenPersonDropsAPhotoWhenReanalysisRemovesItsFace() throws {
        try withStore { store, _ in
            let first = uid("first")
            let second = uid("second")
            let library: Set<PhotoUID> = [first, second]
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: first, faces: [face(anna, quality: 0.9)]),
                    FaceAnalysis(uid: second, faces: [face(anna)]),
                ],
                version: version)
            let id = try #require(try store.faces(in: first).first?.person)
            let before = try store.persons(minimumPhotos: 1, in: library, matching: id).first
            #expect(before?.visiblePhotoUIDs == library)

            let moved = try face(anna, x: 0.11, quality: 0.9)
            try store.replaceFaces([FaceAnalysis(uid: first, faces: [moved])], version: nextVersion)
            let updated = try store.persons(minimumPhotos: 1, in: library, matching: id)
                .first
            #expect(updated?.cover?.box == moved.box)

            try store.replaceFaces([FaceAnalysis(uid: second, faces: [])], version: nextVersion)
            let after = try store.persons(minimumPhotos: 1, in: library, matching: id).first
            #expect(after?.visiblePhotoUIDs == [first])
        }
    }

    @Test func aSimilarFaceJoinsItsGroupAlsoAfterAReopen() throws {
        try withStore { store, url in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                ], version: version)
            store.close()
            try execute("PRAGMA user_version=99;", at: url)
            #expect(open(url) == nil)
            try execute("PRAGMA user_version=1;", at: url)
            #expect(open(url) == nil)
            try execute("PRAGMA user_version=3;", at: url)
            let reopened = try #require(open(url))
            defer { reopened.close() }
            #expect(try reopened.persons(minimumPhotos: 1).count == 2)
            try reopened.replaceFaces(
                [FaceAnalysis(uid: uid("a2"), faces: [face([0.9, 0.1, 0, 0], quality: 0.9)])], version: version)
            let persons = try reopened.persons(minimumPhotos: 1)
            #expect(persons.map(\.photoCount) == [2, 1])
            #expect(persons.first?.cover?.uid == uid("a2"), "the face with the best quality is the cover")
            #expect(
                try reopened.visiblePhotos(of: persons[0].id, in: reopened.analyzedPhotos()) == [uid("a2"), uid("a1")])
            #expect(try reopened.persons(minimumPhotos: 3).isEmpty)
        }

        try withStore { store, _ in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            try store.replaceFaces(
                [FaceAnalysis(uid: uid("a2"), faces: [face(anna, x: 0.1), face(anna, x: 0.6)])], version: version)
            #expect(try store.persons(minimumPhotos: 1).map(\.photoCount) == [2, 1])
        }

        try withStore { store, _ in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b"), faces: [face(ben)]),
                    FaceAnalysis(uid: uid("c"), faces: [face([0.4, 0, 0.9, 0])]),
                ], version: version)
            let people = try store.persons(minimumPhotos: 1)
            let subject = try #require(people.first { $0.cover?.uid == uid("a") })
            let candidates = try store.mergeCandidates(for: subject, among: people)
            #expect(candidates.map { $0.cover?.uid } == [uid("c"), uid("b")])
            let remaining = people.filter { $0.id != subject.id }
            #expect(throws: FaceStoreError.changed) { try store.mergeCandidates(for: subject, among: remaining) }
        }
    }

    private func detection(_ vector: ContiguousArray<Float32>, x: Double) throws -> DetectedFace {
        DetectedFace(
            box: try MLNormalizedRect(x: x, y: 0.2, width: 0.30, height: 0.3),
            quality: 0.5, vector: vector)
    }

    @Test func restoringAWholePhotoUsesTheOrdinaryMatcherAndKeepsTheManualAssignment() throws {
        for undo in [false, true] {
            try withStore { store, url in
                let photo = uid("overlapping")
                let a = try detection(anna, x: 0)
                let b = try detection(ben, x: 0.18)
                try store.replaceFaces([FaceAnalysis(uid: photo, faces: [a, b])], version: version)
                let manual = try #require(try store.faces(in: photo).first { $0.face.box.x == 0 })
                let sibling = try #require(try store.faces(in: photo).first { $0.face.box.x == 0.18 })
                try name("Anna", manual.person, in: store)
                let key = try photoKey(of: manual.face.id.rawValue, at: url)
                if undo {
                    let edit = try store.separate([photo], from: group(sibling.person, in: store), in: [photo])
                    try store.removePhotos([photo])
                    try store.apply(.undo(edit), in: [])
                } else {
                    try store.removePhotos([photo])
                }
                #expect(try store.faces(in: photo).isEmpty)
                #expect(try store.current([photo][...], version: version).isEmpty)

                let saved = try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url)
                let ambiguous = FaceAnalysis(uid: photo, faces: [try detection(anna, x: 0.09)])
                let foreign = uid("foreign")
                try store.replaceFaces([FaceAnalysis(uid: foreign, faces: [face(ben)])], version: version)
                let foreignID = try faceID(of: foreign, in: store)
                let collision = sibling.face.id.rawValue
                try execute("UPDATE faces SET face_id=\(collision) WHERE face_id=\(foreignID)", at: url)
                #expect(try store.writeBatch([ambiguous], version: nextVersion) == [photo])
                #expect(try store.faces(in: photo).isEmpty)
                #expect(try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url) == saved)
                try execute("UPDATE faces SET face_id=\(foreignID) WHERE face_id=\(collision)", at: url)
                #expect(try faceID(of: foreign, in: store) == foreignID)
                try store.removePhotos([foreign])
                try execute(
                    """
                    CREATE TRIGGER reject_restore BEFORE INSERT ON face_photos
                    BEGIN SELECT RAISE(ABORT, 'reject restore'); END;
                    """, at: url)
                #expect(throws: (any Error).self) {
                    try store.replaceFaces([ambiguous], version: nextVersion)
                }
                #expect(try store.faces(in: photo).isEmpty)
                #expect(try store.analyzedPhotos().isEmpty)
                #expect(try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url) == saved)
                try execute("DROP TRIGGER reject_restore", at: url)

                store.close()
                let reopened = try #require(open(url))
                defer { reopened.close() }
                try reopened.replaceFaces([ambiguous], version: nextVersion)
                let faces = try reopened.faces(in: photo)
                try #require(faces.count == 1)
                let restored = try #require(faces.first)
                #expect(restored.face == manual.face)
                #expect(restored.person == manual.person)
                #expect(try reopened.current([photo][...], version: nextVersion) == [photo])
                #expect(try reopened.photos(ofPeopleNamed: "Anna") == [photo])
                try execute(
                    """
                    CREATE TEMP TABLE no_retained_photo(count INTEGER CHECK(count=0));
                    INSERT INTO no_retained_photo SELECT COUNT(*) FROM retained_faces WHERE photo_key=\(key);
                    """, at: url)
            }
        }

        try withStore { store, url in
            let photo = uid("last-manual-undo")
            let a = try detection(anna, x: 0)
            let automatic = try detection(ben, x: 0.18)
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [a, automatic])], version: version)
            let old = try #require(try store.faces(in: photo).first { $0.face.box.x == 0 })
            let correction = try store.separate([photo], from: group(old.person, in: store), in: [photo])
            let key = try photoKey(of: old.face.id.rawValue, at: url)
            try store.removePhotos([photo])
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [a])], version: nextVersion)
            #expect(try store.faces(in: photo).first?.person == correction.person)
            try store.apply(.undo(correction), in: [photo])
            #expect(try store.faces(in: photo).first?.person == old.person)
            #expect(try store.persons(minimumPhotos: 1, matching: correction.person).isEmpty)
            try execute(
                """
                CREATE TEMP TABLE no_retained_photo(count INTEGER CHECK(count=0));
                INSERT INTO no_retained_photo SELECT COUNT(*) FROM retained_faces WHERE photo_key=\(key);
                """, at: url)
        }

        try withStore { store, _ in
            let photo = uid("newer-correction")
            let a = try detection(anna, x: 0)
            let b = try detection(ben, x: 0.18)
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [a, b])], version: version)
            let original = try store.faces(in: photo)
            try name("Anna", try #require(original.first { $0.face.box.x == 0 }).person, in: store)
            try name("Ben", try #require(original.first { $0.face.box.x == 0.18 }).person, in: store)
            try store.removePhotos([photo])
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [b])], version: nextVersion)
            let restored = try #require(try store.faces(in: photo).first { $0.face.box == b.box })
            let correction = try store.separate([photo], from: group(restored.person, in: store), in: [photo])
            let changed = FaceAnalysisVersion(detectorRevision: "later", model: nextVersion.model)
            let ambiguous = FaceAnalysis(uid: photo, faces: [try detection(anna, x: 0.09)])
            try store.replaceFaces([ambiguous], version: changed)
            #expect(try store.faces(in: photo).contains { $0.person == correction.person })
            try store.removePhotos([photo])
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [a, b])], version: changed)
            #expect(try store.faces(in: photo).first { $0.face.id == restored.face.id }?.person == correction.person)
            #expect(try store.photos(ofPeopleNamed: "Anna") == [photo])
        }

        try withStore { store, _ in
            let named = uid("named")
            let later = uid("automatic")
            try store.replaceFaces([FaceAnalysis(uid: named, faces: [face(anna)])], version: version)
            let manual = try #require(try store.faces(in: named).first?.person)
            try name("Anna", manual, in: store)
            try store.replaceFaces([FaceAnalysis(uid: later, faces: [face(anna)])], version: version)
            #expect(try store.faces(in: later).first?.person == manual)
            try store.removePhotos([later])
            try store.replaceFaces([FaceAnalysis(uid: later, faces: [face(ben)])], version: nextVersion)
            #expect(try store.faces(in: later).first?.person != manual)
            #expect(try store.photos(ofPeopleNamed: "Anna") == [named])
        }

        try withStore { store, _ in
            let a = FaceAnalysis(uid: uid("a"), faces: [try face(anna)])
            let b = FaceAnalysis(uid: uid("b"), faces: [try face(anna)])
            try store.replaceFaces([a, b], version: version)
            let group = try #require(try store.persons(minimumPhotos: 1, in: [a.uid]).first)
            try store.apply(.update(group, [.name("Anna")]), in: [a.uid])
            // B returns before removal. A missed detection must retain only A's decision.
            try store.replaceFaces([a, b].map { FaceAnalysis(uid: $0.uid, faces: []) }, version: nextVersion)
            #expect(try store.photos(ofPeopleNamed: "Anna") == [a.uid])
            try store.replaceFaces([a, b], version: nextVersion)
            let split = try store.separate([b.uid], from: self.group(group.id, in: store), in: [a.uid, b.uid])
            try store.apply(.undo(split), in: [a.uid])
            #expect(try store.faces(in: b.uid).first?.person == group.id)
        }

        try withStore { store, url in
            let a = FaceAnalysis(uid: uid("a"), faces: [try face(anna)])
            let b = FaceAnalysis(uid: uid("b"), faces: [try face(anna)])
            try store.replaceFaces([a, b], version: version)
            let first = try #require(try store.faces(in: a.uid).first)
            try name("Anna", first.person, in: store)
            let split = try store.separate([b.uid], from: group(first.person, in: store), in: [a.uid, b.uid])
            try name("Ben", split.person, in: store)
            store.close()
            let reopened = try #require(open(url))
            defer { reopened.close() }
            let shifted = FaceAnalysis(uid: a.uid, faces: [try face(anna, x: 0.6)])
            try reopened.replaceFaces([b, shifted], version: nextVersion)
            #expect(try reopened.photos(ofPeopleNamed: "Anna") == [a.uid])
            #expect(try reopened.photos(ofPeopleNamed: "Ben") == [b.uid])
            try reopened.replaceFaces([FaceAnalysis(uid: a.uid, faces: [])], version: nextVersion)
            #expect(try reopened.faces(in: a.uid).map(\.person) == [first.person])
            try reopened.replaceFaces([a], version: nextVersion)
            #expect(try reopened.faces(in: a.uid).map(\.face.id) == [first.face.id])
            try reopened.removePhotos([b.uid])
            try reopened.replaceFaces([b], version: nextVersion)
            #expect(try reopened.photos(ofPeopleNamed: "Ben") == [b.uid])
            #expect(try reopened.faces(in: b.uid).map(\.person) == [split.person])
        }

        try withStore { store, _ in
            let photo = FaceAnalysis(uid: uid("only"), faces: [try face(anna)])
            try store.replaceFaces([photo], version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            try store.apply(.hide(person, true), in: [photo.uid])
            try store.replaceFaces([FaceAnalysis(uid: photo.uid, faces: [])], version: nextVersion)
            try store.replaceFaces([photo], version: nextVersion)
            #expect(try store.faces(in: photo.uid).isEmpty)
            #expect(try store.persons(minimumPhotos: 1).map(\.id) == [person.id])
        }

        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            let before = try #require(try store.persons(minimumPhotos: 1).first)
            try name("Anna", before.id, in: store)
            #expect(try store.analyzedPhotos(version: nextVersion).isEmpty)

            // The new model puts Anna elsewhere in its space, and the new detector moves the box a little.
            try store.replaceFaces(
                [FaceAnalysis(uid: uid("a1"), faces: [face(anna, x: 0.6), face(ben, x: 0.12)])], version: nextVersion)
            let named = try #require(try store.persons(minimumPhotos: 1).first { $0.details.name == "Anna" })
            #expect(named.id == before.id)
            #expect(named.cover?.id == before.cover?.id)
            #expect(named.cover?.box.x == 0.12)
            #expect(try store.analyzedPhotos(version: nextVersion) == [uid("a1")])
            #expect(try store.analyzedPhotos(version: version).isEmpty)
            // A separated face must not drift back when the next detector moves its box.
            try store.replaceFaces([FaceAnalysis(uid: uid("b"), faces: [face(ben)])], version: nextVersion)
            let updatedLibrary = try store.analyzedPhotos()
            #expect(throws: FaceStoreError.changed) {
                try store.separate([uid("b")], from: named, in: updatedLibrary)
            }
            let separate = try store.separate([uid("b")], from: group(named.id, in: store), in: updatedLibrary)
            store.close()
            let reopened = try #require(open(url))
            defer { reopened.close() }
            let changed = FaceAnalysisVersion(detectorRevision: "later", model: nextVersion.model)
            try reopened.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(ben, x: 0.12)]),
                    FaceAnalysis(uid: uid("b"), faces: [face(ben, x: 0.5)]),
                ], version: changed)
            #expect(try reopened.faces(in: uid("b")).map(\.person) == [separate.person])
            #expect(try reopened.photos(ofPeopleNamed: "Anna") == [uid("a1")])
            #expect(separate.person != named.id)
            let back = FaceAnalysis(uid: uid("b"), faces: [try face(ben)])
            try reopened.replaceFaces([FaceAnalysis(uid: uid("b"), faces: [])], version: changed)
            try reopened.replaceFaces([back], version: changed)
            #expect(try reopened.faces(in: uid("b")).first?.person == separate.person)
            try name("Ben", separate.person, in: reopened)
            let groups = try [group(named.id, in: reopened), group(separate.person, in: reopened)]
            let library = try reopened.analyzedPhotos()
            let joined = try reopened.merge(groups, winner: named.id, choices: named.details, in: library)
            try reopened.replaceFaces([back], version: changed)
            #expect(try reopened.faces(in: uid("b")).first?.person == named.id)
            let faceID = try faceID(of: uid("b"), in: reopened)
            try execute("UPDATE faces SET person_id=\(separate.person.rawValue) WHERE face_id=\(faceID)", at: url)
            #expect(throws: FaceStoreError.unavailable) { try reopened.apply(.undo(joined), in: library) }
            #expect(try reopened.persons().map(\.details.name) == ["Anna"])
            try reopened.replaceFaces([back], version: changed)
            #expect(try reopened.photos(ofPeopleNamed: "Anna") == library)
            try reopened.apply(.undo(joined), in: library)
            try reopened.replaceFaces([back], version: changed)
            #expect(try reopened.photos(ofPeopleNamed: "Anna") == [uid("a1")])
            #expect(try reopened.photos(ofPeopleNamed: "Ben") == [back.uid])
            #expect(try reopened.faces(in: uid("b")).first?.person == separate.person)
            // The assignment is part of the sealed face, even after moving it and undoing the move.
            try execute("UPDATE faces SET person_id=\(named.id.rawValue) WHERE face_id=\(faceID)", at: url)
            #expect(try reopened.faces(in: uid("b")).isEmpty)
            #expect(try reopened.photos(ofPeopleNamed: "Anna") == [uid("a1")])
            try name("Clara", named.id, in: reopened)
            #expect(try reopened.photos(ofPeopleNamed: "Clara") == [uid("a1")])
            let good = FaceAnalysis(uid: uid("healthy"), faces: [])
            while try reopened.writeBatch([back, good], version: nextVersion) == nil { try Task.checkCancellation() }
            #expect(try reopened.analyzedPhotos(version: nextVersion) == [uid("healthy"), back.uid])
            #expect(try reopened.faces(in: back.uid).first?.person == separate.person)
            try reopened.removePhotos([uid("healthy")])
            try reopened.removePhotos([uid("b")])
            #expect(try reopened.analyzedPhotos(version: nextVersion).isEmpty)
            #expect(try reopened.faces(in: uid("b")).isEmpty)
            try reopened.replaceFaces([back], version: nextVersion)
            #expect(try reopened.faces(in: uid("b")).first?.person == separate.person)
        }
    }

    @Test func aFailedBatchChangesNeitherTheFileNorTheGroups() throws {
        try withStore { store, _ in
            let crowd = FaceAnalysis(uid: uid("crowd"), faces: Array(repeating: try face(anna), count: 65))
            try store.replaceFaces([crowd], version: version)
            let previous = Set(try store.persons(minimumPhotos: 1).map(\.id))
            #expect(previous.count == 65)
            store.releaseMemory()
            let next = FaceAnalysis(uid: uid("next"), faces: [try face(anna)])
            #expect(try store.writeBatch([next], version: version) == nil)
            #expect(try store.analyzedPhotos() == [crowd.uid])
            store.releaseMemory()
            // An unreadable assignment must defer immediately, without sampling other faces.
            let deferred = try TestDerivedCipher.$beforeOpen.withValue(
                { throw FaceStoreError.unavailable }, operation: { try store.writeBatch([crowd], version: version) })
            #expect(deferred == [crowd.uid])
            #expect(try store.analyzedPhotos() == [crowd.uid])
            try store.removePhotos([crowd.uid])
            #expect(try store.writeBatch([next], version: version) == [])
            let fresh = try #require(try store.faces(in: next.uid).first)
            #expect(!previous.contains(fresh.person))
        }

        try withStore { store, _ in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            for invalid in [try face([0, 0, 0, 0]), try face(ben, quality: .nan)] {
                #expect(throws: FaceStoreError.invalidFace) {
                    try store.replaceFaces(
                        [
                            FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                            FaceAnalysis(uid: uid("b2"), faces: [invalid]),
                        ], version: version)
                }
            }
            #expect(try store.analyzedPhotos() == [uid("a1")])
            try store.replaceFaces([FaceAnalysis(uid: uid("a2"), faces: [face(anna)])], version: version)
            #expect(try store.persons(minimumPhotos: 1).map(\.photoCount) == [2])
            // A phantom Ben vector from the aborted batch would change this match from Anna to Ben.
            let probe = FaceAnalysis(uid: uid("probe"), faces: [try face([0.6, 0.8, 0, 0])])
            try store.replaceFaces([probe], version: version)
            #expect(try store.persons(minimumPhotos: 1).map(\.photoCount) == [3])
        }
    }

    @Test func mergeAndSeparateMoveFacesAndKeepOneName() throws {
        try withStore { store, _ in
            let a = uid("a")
            let b = uid("b")
            let retired = uid("retired")
            let winner = FaceAnalysis(uid: a, faces: [try face(anna)])
            try store.replaceFaces(
                [winner, FaceAnalysis(uid: b, faces: [face(anna)]), FaceAnalysis(uid: retired, faces: [face(ben)])],
                version: version)
            let named = try #require(try store.faces(in: retired).first?.person)
            try name("Ben", named, in: store)
            let shown = try store.persons(minimumPhotos: 1)
            let winnerID = try #require(shown.first?.id)
            try store.removePhotos([retired])
            #expect(try store.faces(in: retired).isEmpty)
            #expect(throws: FaceStoreError.changed) {
                try store.merge(shown, winner: winnerID, choices: nil, in: [a, b, retired])
            }
            #expect(try store.persons(minimumPhotos: 1).first { $0.id == named }?.details.name == "Ben")
        }

        for (cleanupFirst, undo) in [(false, false), (true, false), (true, true)] {
            try withStore { store, url in
                let visible = ["a1", "a2", "b1"].map(uid)
                let retired = uid("b2")
                let inputs = try visible.enumerated().map { index, photo in
                    FaceAnalysis(uid: photo, faces: [try face(index < 2 ? anna : ben)])
                }
                let example = FaceAnalysis(uid: retired, faces: [try face(ben)])
                let archive = FaceAnalysis(uid: retired, faces: example.faces + [try face(anna, x: 0.7)])
                try store.replaceFaces(inputs + [archive], version: version)
                let archived = try store.faces(in: retired)
                let chosen = try #require(archived.first { $0.face.box.x == 0.1 })
                let sibling = try #require(archived.first { $0.face.box.x == 0.7 })
                let losing = chosen.person
                try name("Ben", losing, in: store)
                let key = try photoKey(of: chosen.face.id.rawValue, at: url)
                let library = Set(visible)
                if cleanupFirst { try store.removePhotos([retired]) }
                let shown = try store.persons(minimumPhotos: 1, in: library)
                let winner = try #require(shown.first?.id)
                if cleanupFirst {
                    let record = try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url)
                    try execute("UPDATE retained_faces SET payload=x'00' WHERE photo_key=\(key)", at: url)
                    let independent = try store.merge(shown, winner: winner, choices: nil, in: library)
                    #expect(try store.visiblePhotos(of: winner, in: library) == library)
                    let dormant = try store.persons(minimumPhotos: 1, in: library, matching: losing)
                    #expect(dormant.first?.details.name == "Ben")
                    #expect(
                        try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url)
                            == Data([0]))
                    try store.apply(.undo(independent), in: library)
                    #expect(try store.persons(minimumPhotos: 1, in: library) == shown)
                    try execute(
                        "UPDATE retained_faces SET payload=\(sqlBlob(record)) WHERE photo_key=\(key)", at: url)
                    let progress = Progress(totalUnitCount: -1)
                    #expect(throws: CancellationError.self) {
                        try TestDerivedCipher.$didSeal.withValue({ context in
                            if context.artifactNamespace == "retained-faces" { progress.cancel() }
                        }) {
                            try store.merge(shown, winner: winner, choices: nil, in: library, progress: progress)
                        }
                    }
                    #expect(
                        try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url) == record)
                    #expect(try store.persons(minimumPhotos: 1, in: library) == shown)
                }
                let merged = try store.merge(shown, winner: winner, choices: nil, in: library)
                if !cleanupFirst { try store.removePhotos([retired]) }
                #expect(try store.faces(in: retired).isEmpty)
                if undo { try store.apply(.undo(merged), in: library) }
                store.close()
                let reopened = try #require(open(url))
                defer { reopened.close() }
                try reopened.replaceFaces([example], version: nextVersion)
                let restored = try reopened.faces(in: retired)
                #expect(restored.first { $0.face.id == chosen.face.id }?.person == (undo ? losing : winner))
                #expect(restored.first { $0.face.id == sibling.face.id }?.person == (undo ? nil : winner))
            }
        }

        try withStore { store, url in
            let inputs = try ["a1", "a2", "b1"].map {
                FaceAnalysis(uid: uid($0), faces: [try face($0.hasPrefix("a") ? anna : ben)])
            }
            try store.replaceFaces(inputs, version: version)
            let library = Set(inputs.map(\.uid))
            let shown = try store.persons(minimumPhotos: 1)
            let winner = try #require(shown.first).id
            let bFace = try faceID(of: uid("b1"), in: store)
            try execute("UPDATE faces SET person_id=person_id || 'x' WHERE face_id=\(bFace)", at: url)
            let repaired = try store.merge(shown, winner: winner, choices: nil, in: library)
            #expect(try store.faces(in: uid("b1")).first?.person == winner)
            try store.apply(.undo(repaired), in: library)
            #expect(try store.persons(minimumPhotos: 1) == shown)

            let progress = Progress(totalUnitCount: -1)
            #expect(throws: CancellationError.self) {
                try TestDerivedCipher.$didSeal.withValue({ context in
                    if context.artifactNamespace == "face-\(bFace)" { progress.cancel() }
                }) {
                    try store.merge(shown, winner: winner, choices: nil, in: library, progress: progress)
                }
            }
            #expect(!progress.isFinished)
            #expect(try store.persons(minimumPhotos: 1) == shown)

            try store.replaceFaces([FaceAnalysis(uid: uid("b2"), faces: [try face(ben)])], version: version)
            let beforeCleanup = try store.persons(minimumPhotos: 1)
            #expect(throws: FaceStoreError.changed) {
                try store.merge(shown, winner: winner, choices: nil, in: library.subtracting([uid("b1")]))
            }
            #expect(try store.persons(minimumPhotos: 1) == beforeCleanup)
            try store.removePhotos([uid("b1")])
            let current = try store.persons(minimumPhotos: 1)
            #expect(throws: FaceStoreError.changed) {
                try store.merge(shown, winner: winner, choices: nil, in: store.analyzedPhotos())
            }
            #expect(try store.persons(minimumPhotos: 1) == current)
        }

        try withStore { store, url in
            let inputs = try (0..<503).map { i in
                FaceAnalysis(uid: uid("page-\(i)"), faces: [try face(i < 501 ? anna : ben)])
            }
            try store.replaceFaces(inputs, version: version)
            let library = Set(inputs.map(\.uid))
            let small = try #require(try store.persons(minimumPhotos: 1).last)
            try name("Other", small.id, in: store)
            let before = try store.persons(minimumPhotos: 1)
            try #require(before.map(\.photoCount) == [501, 2])
            #expect(before[0].visiblePhotoUIDs == Set(inputs.prefix(501).map(\.uid)))
            #expect(before[1].visiblePhotoUIDs == Set(inputs.suffix(2).map(\.uid)))
            let winner = before[0].id
            // Fail while saving the final details, after the membership pages were written.
            try execute(
                """
                CREATE TRIGGER stop_move BEFORE INSERT ON face_persons
                BEGIN SELECT RAISE(ABORT,'stop'); END;
                """, at: url)
            let failed = Progress(totalUnitCount: -1)
            #expect(throws: FaceStoreError.unavailable) {
                try store.apply(.merge(before, winner: winner, choices: nil, progress: failed), in: library)
            }
            #expect(failed.completedUnitCount == 503 && !failed.isFinished)
            store.close()
            try execute("DROP TRIGGER stop_move", at: url)
            let reopened = try #require(open(url))
            defer { reopened.close() }
            let restored = try reopened.persons(minimumPhotos: 1)
            #expect(restored.count == before.count)
            for (fresh, saved) in zip(restored, before) {
                #expect(fresh.id == saved.id && fresh.details == saved.details)
                #expect(fresh.visiblePhotoUIDs == saved.visiblePhotoUIDs && fresh.cover == saved.cover)
                #expect(fresh.isHidden == saved.isHidden && fresh.areDetailsUnreadable == saved.areDetailsUnreadable)
            }
            #expect(throws: FaceStoreError.changed) {
                try reopened.merge(before, winner: winner, choices: nil, in: library)
            }
            #expect(try reopened.photos(ofPeopleNamed: "Other") == Set(inputs.suffix(2).map(\.uid)))
            let finished = Progress(totalUnitCount: -1)
            let joined = try reopened.merge(restored, winner: winner, choices: nil, in: library, progress: finished)
            #expect(finished.isFinished && finished.completedUnitCount == 504)
            #expect(try reopened.photos(ofPeopleNamed: "Other") == library)
            try reopened.apply(.undo(joined), in: reopened.analyzedPhotos())
            #expect(try reopened.persons(minimumPhotos: 1) == restored)
        }

        try withStore { store, _ in
            let a = uid("a")
            let b = uid("b")
            let c = uid("c")
            let extra = uid("extra")
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: a, faces: [face(anna)]), FaceAnalysis(uid: b, faces: [face(anna)]),
                    FaceAnalysis(uid: c, faces: [face(ben)]),
                ], version: version)
            let shown = try store.persons(minimumPhotos: 1)
            let winner = try #require(shown.first)
            try store.replaceFaces([FaceAnalysis(uid: extra, faces: [face(ben)])], version: version)
            let before = try store.persons(minimumPhotos: 1)
            #expect(before.count == 2 && before.allSatisfy { $0.photoCount == 2 })
            let merged = try store.merge(shown, winner: winner.id, choices: nil, in: [a, b, c, extra])
            #expect(try store.visiblePhotos(of: winner.id, in: [a, b, c, extra]) == [a, b, c, extra])
            try store.apply(.undo(merged), in: [a, b, c, extra])
            #expect(try store.persons(minimumPhotos: 1) == before)
        }

        try withStore { store, url in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("a2"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                ], version: version)
            let persons = try store.persons(minimumPhotos: 1)
            try #require(persons.count == 2)
            let (large, small) = (persons[0].id, persons[1].id)
            try name("Anna", small, in: store)
            let library = try store.analyzedPhotos()
            let merged = try store.merge(
                [group(small, in: store), persons[0]], winner: large, choices: nil, in: library)
            #expect(try store.persons(minimumPhotos: 1).map(\.details.name) == ["Anna"])
            #expect(try store.visiblePhotos(of: large, in: library) == library)

            #expect(merged.person == large)
            let split = try store.separate([uid("b1")], from: group(large, in: store), in: library)
            #expect(try store.visiblePhotos(of: split.person, in: library) == [uid("b1")])
            #expect(!merged.canUndo && split.canUndo)
            #expect(throws: FaceStoreError.unavailable) { try store.apply(.undo(merged), in: library) }
            #expect(try store.persons(minimumPhotos: 1).map(\.details.name) == ["Anna", nil])
            // The groups in memory follow the merge: no new face takes the ID of the merged group.
            try store.replaceFaces([FaceAnalysis(uid: uid("b2"), faces: [face(ben)])], version: version)
            let current = try store.persons(minimumPhotos: 1)
            #expect(current.map(\.photoCount) == [2, 2])
            let other = try #require(current.first { $0.id != large }).id
            let birthDate = FaceBirthDate(year: 2020, month: 2, day: 29)
            let all = try store.analyzedPhotos()
            try store.apply(.update(group(other, in: store), [.name("Ben"), .birthday(birthDate)]), in: all)
            let participants = try [group(large, in: store), group(other, in: store)]
            let bFace = try faceID(of: uid("b1"), in: store)
            for (index, scopedLibrary) in [("0", all.subtracting([uid("b1")])), ("person_id || 'x'", all)] {
                try execute("UPDATE faces SET person_id=\(index) WHERE face_id=\(bFace)", at: url)
                let shown = try store.persons(minimumPhotos: 1, in: scopedLibrary)
                let repaired = try store.merge(shown, winner: large, choices: .init(name: "Anna"), in: scopedLibrary)
                #expect(try store.faces(in: uid("b1")).first?.person == large)
                try store.apply(.undo(repaired), in: scopedLibrary)
                #expect(try store.faces(in: uid("b1")).first?.person == other)
                #expect(try store.photos(ofPeopleNamed: "Ben") == [uid("b1"), uid("b2")])
            }
            let contact = FaceContact(name: "Benny", birthday: .init(year: nil, month: 8, day: 2))
            let draft = PersonMergeDraft(person: other, fields: [.contact(contact)])
            let proposal = try PersonMergeProposal(participants, draft: draft)
            #expect(proposal.needsChoice)
            #expect(try group(other, in: store).details.contact == nil)
            #expect(throws: FaceStoreError.choiceRequired) {
                try store.merge(participants, winner: large, choices: nil, in: all, draft: draft)
            }
            #expect(try group(other, in: store).details.contact == nil)
            let joined = try store.merge(
                participants, winner: large, choices: .init(name: "Anna"), in: all, draft: draft)
            #expect(
                try store.persons(minimumPhotos: 1).map(\.details) == [
                    FacePersonDetails(name: "Anna", birthDate: birthDate, contact: contact)
                ], "the chosen name and the draft contact survive together")
            try store.replaceFaces([FaceAnalysis(uid: uid("b3"), faces: [face([0.3, 1, 0, 0])])], version: version)
            #expect(try store.persons(minimumPhotos: 1, matching: other).isEmpty)
            let scoped = try #require(try store.persons(minimumPhotos: 1, in: all, matching: large).first)
            try store.apply(.update(scoped, []), in: all)
            try store.apply(.update(scoped, [.name(" Anna ")]), in: all)
            #expect(joined.canUndo)
            try store.apply(.undo(joined), in: all)
            #expect(try store.visiblePhotos(of: other, in: all) == [uid("b1"), uid("b2")])
            #expect(
                try store.visiblePhotos(of: large, in: store.analyzedPhotos()) == [uid("a1"), uid("a2"), uid("b3")])
            #expect(try store.faces(in: uid("b1")).first?.details == .init(name: "Ben", birthDate: birthDate))
            #expect(try store.faces(in: uid("a1")).first?.details == .init(name: "Anna"))
            #expect(throws: FaceStoreError.unavailable) { try store.apply(.undo(joined), in: all) }
        }

        try withStore { store, url in
            let inputs = try ["a1", "a2", "b1", "b2"].map {
                FaceAnalysis(uid: uid($0), faces: [try face($0.hasPrefix("a") ? anna : ben)])
            }
            try store.replaceFaces(inputs, version: version)
            let library = Set(inputs.map(\.uid))
            let winner = try #require(try store.faces(in: uid("a1")).first?.person)
            let source = try #require(try store.faces(in: uid("b1")).first?.person)
            let bFace = try faceID(of: uid("b1"), in: store)
            try name("Other", source, in: store)
            let shown = try [group(winner, in: store), group(source, in: store)]
            try execute(
                """
                CREATE TABLE preserved_face AS SELECT payload FROM faces WHERE face_id=\(bFace);
                UPDATE faces SET payload=x'00' WHERE face_id=\(bFace);
                """, at: url)
            let candidates = try store.directory(in: library, revision: MLNameRevision()).people
            let target = try #require(candidates.first { $0.id == winner })
            #expect(try store.mergeCandidates(for: target, among: candidates).map(\.id) == [source])
            let progress = Progress(totalUnitCount: -1)
            let changed = try store.merge(shown, winner: winner, choices: nil, in: library, progress: progress)
            #expect(progress.isFinished)
            #expect(try store.faces(in: uid("b1")).isEmpty)
            #expect(try store.faces(in: uid("b2")).first?.person == winner)
            let directory = try PeopleDirectory(store.persons(in: library), progress: nil)
            #expect(directory.named.map(\.id) == [winner])
            #expect(try store.photos(ofPeopleNamed: "Other") == [uid("a1"), uid("a2"), uid("b2")])
            try execute(
                "UPDATE faces SET payload=(SELECT payload FROM preserved_face) WHERE face_id=\(bFace);",
                at: url)
            #expect(try store.faces(in: uid("b1")).first?.person == source)
            #expect(try store.faces(in: uid("b1")).first?.details.name == "Other")
            try store.apply(.undo(changed), in: library)
            #expect(try store.photos(ofPeopleNamed: "Other") == [uid("b1"), uid("b2")])
        }

        try withStore { store, _ in
            let all = ["a", "b", "c", "d", "e"]
            try store.replaceFaces(
                try all.enumerated().map { index, node in
                    FaceAnalysis(uid: uid(node), faces: [try face(index < 3 ? anna : ben)])
                }, version: version)
            let library = Set(["a", "d", "e"].map(uid))
            let groups = try store.persons(minimumPhotos: 1, in: library)
            try name("Same", groups[0].id, in: store)
            let contact = FaceContact(name: "Same")
            try store.apply(.update(groups[1], [.name("Same"), .contact(contact)]), in: library)
            let expected = try store.persons(in: library)
            #expect(throws: FaceStoreError.changed) {
                _ = try store.merge(expected, winner: groups[1].id, choices: nil, in: library)
            }
            let joined = try store.merge(expected, winner: groups[0].id, choices: nil, in: library)
            #expect(joined.person == groups[0].id)
            #expect(try store.persons().first?.details.contact == contact)
        }
    }

    @Test func aCoverFollowsOnlyItsPersonAndWrongPhotosLeaveTogether() throws {
        try withStore { store, _ in
            let library = ["a", "b", "c"].map(uid)
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a"), faces: [face(anna, quality: 1), face(ben, x: 0.6)]),
                    FaceAnalysis(uid: uid("b"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("c"), faces: [face(anna)]),
                ], version: version)
            let person = try #require(try store.persons().first)
            let other = try #require(try store.persons(minimumPhotos: 1).last?.cover)
            #expect(throws: FaceStoreError.invalidFace) {
                try store.apply(.update(person, [.cover(other.id)]), in: Set(library))
            }
            let chosen = try #require(try store.faces(in: uid("b")).first?.face)
            #expect(throws: FaceStoreError.invalidFace) {
                try store.apply(.update(person, [.cover(chosen.id)]), in: [uid("a")])
            }
            try store.apply(.update(person, [.cover(chosen.id)]), in: Set(library))
            let edited = try group(person.id, in: store)
            #expect(try store.persons().first?.cover == chosen)
            #expect(try store.persons(in: [uid("a"), uid("c")]).isEmpty)
            #expect(throws: FaceStoreError.invalidFace) {
                _ = try store.separate([uid("b"), uid("missing")], from: edited, in: Set(library))
            }
            #expect(try store.visiblePhotos(of: person.id, in: Set(library)) == Set(library))
            #expect(throws: FaceStoreError.invalidFace) {
                _ = try store.separate([uid("b")], from: edited, in: [uid("a")])
            }
            let split = try store.separate([uid("b"), uid("c")], from: edited, in: Set(library))
            #expect(try store.visiblePhotos(of: split.person, in: Set(library)) == [uid("b"), uid("c")])
            let remaining = try store.faces(in: uid("a"))
            #expect(remaining.count == 2 && remaining.allSatisfy { $0.details.coverID == nil })
            try store.apply(.undo(split), in: Set(library))
            #expect(try store.persons().first?.cover == chosen)

            let joined = try store.merge(
                store.persons(minimumPhotos: 1), winner: person.id, choices: nil, in: Set(library))
            #expect(try store.persons().first?.photoCount == 3)
            try store.removePhotos([uid("b")])
            let remainingLibrary = Set(library).subtracting([uid("b")])
            #expect(throws: FaceStoreError.invalidFace) {
                _ = try store.separate([uid("b")], from: edited, in: remainingLibrary)
            }
            try store.apply(.undo(joined), in: remainingLibrary)
            #expect(try store.visiblePhotos(of: person.id, in: remainingLibrary) == [uid("a"), uid("c")])
            let participants = try store.persons(minimumPhotos: 1, in: remainingLibrary)
            #expect(participants.first?.cover?.uid == uid("a"))
            let rejoined = try store.merge(participants, winner: person.id, choices: nil, in: remainingLibrary)
            let pair = try store.faces(in: uid("a"))
            try #require(pair.count == 2 && pair.allSatisfy { $0.person == person.id })
            let shown = try #require(
                try store.persons(minimumPhotos: 1, in: remainingLibrary, matching: person.id).first)
            let correction = try #require(try store.apply(.separateFace(shown, pair[0]), in: remainingLibrary))
            let after = try store.faces(in: uid("a"))
            #expect(after.first { $0.face.id == pair[0].face.id }?.person == correction.person)
            #expect(after.first { $0.face.id == pair[1].face.id }?.person == person.id)
            #expect(!rejoined.canUndo && correction.canUndo)
            #expect(throws: FaceStoreError.changed) {
                try store.apply(.update(shown, [.name("Wrong person")], face: pair[0]), in: remainingLibrary)
            }
            try store.apply(.undo(correction), in: remainingLibrary)
            #expect(!correction.canUndo)
            #expect(try store.faces(in: uid("a")).allSatisfy { $0.person == person.id })
        }

        try withStore { store, _ in
            try store.replaceFaces([FaceAnalysis(uid: uid("a"), faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            let library = try store.analyzedPhotos()
            try name("New", person.id, in: store)
            #expect(throws: FaceStoreError.changed) { try store.apply(.update(person, [.name("Old")]), in: library) }
            try store.apply(.update(person, [.cover(person.cover?.id)]), in: library)
            #expect(throws: FaceStoreError.changed) { try store.apply(.update(person, [.cover(nil)]), in: library) }
            #expect(try store.faces(in: uid("a")).first?.details.name == "New")
            let latest = try group(person.id, in: store)
            try store.apply(.hide(latest, true), in: library)
            #expect(throws: FaceStoreError.changed) { try store.apply(.hide(latest, true), in: library) }
            #expect(throws: FaceStoreError.changed) { _ = try store.separate(library, from: latest, in: library) }
            #expect(try store.visiblePhotos(of: person.id, in: library).isEmpty)
        }
    }

    @Test func anOlderNameOpensAndAnEditKeepsUnknownFields() throws {
        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a"), faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            let cipher = TestDerivedCipher(key: 0x5A)
            func context(_ id: FacePersonID) -> MLDerivedDataCipherContext {
                MLDerivedDataCipherContext(
                    accountIdentifier: "account", uid: PhotoUID(volumeID: "", nodeID: String(id.rawValue)),
                    artifactNamespace: "face-person")
            }
            let previous = Data(
                #"{"name":"Anna","birthDate":{"year":2000,"month":1,"day":3,"calendar":"later"},"future":{"list":[true,2]}}"#
                    .utf8)
            func seed(_ data: Data) throws -> Data {
                let sealed = try cipher.seal(data, context: context(person.id))
                let hex = sealed.map { String(format: "%02x", $0) }.joined()
                try execute("INSERT OR REPLACE INTO face_persons VALUES(\(person.id.rawValue), x'\(hex)');", at: url)
                return sealed
            }
            store.close()
            _ = try seed(previous)
            let reopened = try #require(open(url))
            defer { reopened.close() }
            var database: OpaquePointer?
            defer { sqlite3_close(database) }
            try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
            func record(_ id: FacePersonID) throws -> Data? {
                var statement: OpaquePointer?
                defer { sqlite3_finalize(statement) }
                let sql = "SELECT details FROM face_persons WHERE person_id=\(id.rawValue)"
                try #require(sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK)
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return nil }
                try #require(result == SQLITE_ROW)
                let blob = try #require(sqlite3_column_blob(statement, 0))
                return Data(bytes: blob, count: Int(sqlite3_column_bytes(statement, 0)))
            }
            func edited(_ id: FacePersonID) throws -> NSDictionary? {
                let data = try record(id).map { try cipher.open($0, context: context(id)) }
                let fields = try data.flatMap { try JSONSerialization.jsonObject(with: $0) as? NSDictionary }
                #expect((fields?["userEditedAt"] as? Double ?? 0) > 1)
                return fields
            }
            let birth = FaceBirthDate(year: 2000, month: 1, day: 3)
            let original = try #require(try reopened.persons().first)
            #expect(original.details == .init(name: "Anna", birthDate: birth))
            var known = try #require(try JSONSerialization.jsonObject(with: previous) as? [String: Any])
            known["userEditedAt"] = 1
            let old = try seed(JSONSerialization.data(withJSONObject: known))
            let one: Set<PhotoUID> = [uid("a")]
            let hide = try #require(try reopened.apply(.hide(original, true), in: one))
            _ = try edited(person.id)
            try reopened.apply(.undo(hide), in: one)
            #expect(try record(person.id) == old)
            let split = try reopened.separate(one, from: original, in: one)
            _ = try edited(person.id)
            _ = try edited(split.person)
            try reopened.apply(.undo(split), in: one)
            #expect(try record(person.id) == old)
            #expect(try record(split.person) == nil)
            let contact = FaceContact(name: "private-contact", nickname: "private-nickname", birthday: birth)
            let updated = FacePersonDetails(name: "Ann", birthDate: birth, contact: contact, coverID: person.cover?.id)
            try reopened.apply(
                .update(
                    group(person.id, in: reopened),
                    [.name("Ann"), .contact(contact), .cover(updated.coverID)]),
                in: [uid("a")])
            #expect(try reopened.persons().first?.details == updated)
            #expect(try bytes(at: url).range(of: Data("private-contact".utf8)) == nil)
            #expect(try bytes(at: url).range(of: Data("private-nickname".utf8)) == nil)
            try reopened.replaceFaces(
                [FaceAnalysis(uid: uid("b"), faces: [face(ben)]), FaceAnalysis(uid: uid("c"), faces: [face(ben)])],
                version: version)
            let people = try reopened.persons(minimumPhotos: 1)
            let winner = people[0].id
            _ = try reopened.merge(people, winner: winner, choices: nil, in: reopened.analyzedPhotos())
            #expect(try reopened.persons().first?.details == updated)
            let fields = try edited(winner)
            #expect((fields?["birthDate"] as? NSDictionary)?["calendar"] as? String == "later")
            #expect(fields?["future"] as? NSDictionary == ["list": [true, 2]] as NSDictionary)
        }

        for other in [#"{"future":[1]}"#, #"{"birthDate":{"year":2001,"month":1,"day":3}}"#] {
            try withStore { store, url in
                try store.replaceFaces(
                    [
                        FaceAnalysis(uid: uid("a"), faces: [face(anna)]),
                        FaceAnalysis(uid: uid("b"), faces: [face(ben)]),
                    ], version: version)
                let ids = try store.persons(minimumPhotos: 1).map(\.id)
                store.close()
                let first = #"{"future":[true],"birthDate":{"year":2000,"month":1,"day":3,"calendar":"later"}}"#
                for (id, json) in zip(ids, [first, other]) {
                    let context = MLDerivedDataCipherContext(
                        accountIdentifier: "account", uid: PhotoUID(volumeID: "", nodeID: String(id.rawValue)),
                        artifactNamespace: "face-person")
                    let data = try TestDerivedCipher(key: 0x5A).seal(Data(json.utf8), context: context)
                    let hex = data.map { String(format: "%02x", $0) }.joined()
                    try execute("INSERT INTO face_persons VALUES(\(id.rawValue), x'\(hex)');", at: url)
                }
                let reopened = try #require(open(url))
                defer { reopened.close() }
                let people = try reopened.persons(minimumPhotos: 1)
                #expect(throws: FaceStoreError.incompatibleDetails) {
                    _ = try reopened.merge(
                        people, winner: ids[0], choices: people[1].details, in: reopened.analyzedPhotos())
                }
                #expect(try reopened.persons(minimumPhotos: 1) == people)
                #expect(throws: FaceStoreError.incompatibleDetails) {
                    try reopened.apply(.update(people[0], [.birthday(nil)]), in: reopened.analyzedPhotos())
                }
            }
        }
    }

    @Test func aNameFindsThePhotosOfAPersonAndMarksTheFaceOnAPhoto() throws {
        try withStore { store, _ in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("both"), faces: [face(anna, x: 0.1), face(ben, x: 0.6)]),
                    FaceAnalysis(uid: uid("anna"), faces: [face(anna)]),
                ], version: version)
            let faces = try store.faces(in: uid("both")).sorted { $0.face.box.x < $1.face.box.x }
            try #require(faces.count == 2)
            try name("Änna Muster", faces[0].person, in: store)
            try name("Anna", faces[1].person, in: store)
            #expect(try store.photos(ofPeopleNamed: "anna") == [uid("both"), uid("anna")])
            #expect(try store.photos(ofPeopleNamed: "anna must") == [uid("both"), uid("anna")])
            let library = Set([uid("both"), uid("anna"), uid("later")])
            let checkpoint = SQLiteFaceStore.DirectoryCheckpoint(library: 0, bucket: 1)
            let first = try store.directory(in: library, revision: MLNameRevision(), checkpoint: checkpoint)
            try store.replaceFaces([FaceAnalysis(uid: uid("later"), faces: [face(ben)])], version: version)
            let retained = try store.directory(in: library, revision: MLNameRevision(), checkpoint: checkpoint)
            let refreshed = try store.directory(in: library, revision: MLNameRevision())
            #expect(first.people.first { $0.id == faces[1].person }?.photoCount == 1)
            #expect(retained.people.first { $0.id == faces[1].person }?.photoCount == 1)
            #expect(refreshed.people.first { $0.id == faces[1].person }?.photoCount == 2)
            try name("Ben", faces[1].person, in: store)
            _ = try store.directory(in: library, revision: MLNameRevision(), checkpoint: checkpoint)
            try store.apply(.hide(group(faces[1].person, in: store), true), in: store.analyzedPhotos())

            #expect(try store.photos(ofPeopleNamed: "must ann") == [uid("both"), uid("anna")])
            #expect(try store.photos(ofPeopleNamed: "anna beach").isEmpty)
            #expect(try store.photos(ofPeopleNamed: "Ben").isEmpty, "a hidden person is not found")
            let edited = try store.directory(in: library, revision: MLNameRevision(), checkpoint: checkpoint)
            #expect(edited.people.first { $0.id == faces[1].person }?.isHidden == true)
            #expect(try store.photos(ofPeopleNamed: " ").isEmpty)
            let named = try store.faces(in: uid("both")).sorted { $0.face.box.x < $1.face.box.x }
            #expect(named.map(\.details.name) == ["Änna Muster"])
        }

        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            try name("Annabelle", person.id, in: store)
            let hiddenChange = try #require(try store.apply(.hide(group(person.id, in: store), true), in: [uid("a1")]))
            let hidden = try #require(try store.persons(minimumPhotos: 1).first)
            #expect(hidden.isHidden && hidden.details.name == "Annabelle")
            try store.apply(.undo(hiddenChange), in: [uid("a1")])
            let restored = try #require(try store.persons().first)
            #expect(restored.id == person.id && restored.details == .init(name: "Annabelle"))
            #expect(!restored.areDetailsUnreadable && !restored.isHidden)
            #expect(restored.photoCount == 1 && restored.cover == person.cover)
            let file = try bytes(at: url)
            #expect(file.range(of: Data("Annabelle".utf8)) == nil)
            #expect(file.range(of: MLFloat16Codec.encodeLittleEndian(anna)) == nil)
        }

        for cleanupFirst in [false, true] {
            try withStore { store, url in
                let photo = uid("hidden-automatic")
                try store.replaceFaces([FaceAnalysis(uid: photo, faces: [face(anna)])], version: version)
                let person = try #require(try store.persons(minimumPhotos: 1).first)
                let correction = try #require(try store.apply(.hide(person, true), in: [photo]))
                if cleanupFirst { try store.removePhotos([photo]) }
                try store.apply(.undo(correction), in: [])
                if !cleanupFirst { try store.removePhotos([photo]) }
                store.close()
                let reopened = try #require(open(url))
                defer { reopened.close() }
                try reopened.replaceFaces([FaceAnalysis(uid: photo, faces: [face(ben)])], version: nextVersion)
                #expect(try reopened.faces(in: photo).first?.person != person.id)
            }
        }

        let zone = try #require(TimeZone(identifier: "Europe/Vienna"))
        let birth = FaceBirthDate(year: 2020, month: 5, day: 10)
        // 2024-05-09 22:00 UTC is already the birthday in Vienna.
        let birthday = Date(timeIntervalSince1970: 1_715_292_000)
        #expect(birth.age(at: birthday, in: zone) == .years(4))
        #expect(birth.age(at: birthday.addingTimeInterval(-1), in: zone) == .years(3))
        let toddler = FaceBirthDate(year: 2022, month: 5, day: 10)
        #expect(toddler.age(at: birthday.addingTimeInterval(-1), in: zone) == .months(23))
        #expect(toddler.age(at: birthday, in: zone) == .years(2))
        #expect(birth.age(at: Date(timeIntervalSince1970: 0), in: zone) == nil)
        #expect(FaceBirthDate(year: 2020, month: 2, day: 30).age(at: birthday, in: zone) == nil)
        #expect(FaceBirthDate(year: nil, month: 5, day: 10).age(at: birthday, in: zone) == nil)
    }

    @Test func dormantPeopleDoNotUseTheSlotsForVisibleNameSuggestions() throws {
        try withStore { store, _ in
            let visible = uid("visible")
            let dormant = (0...PeopleSearchToken.suggestionLimit).map { uid("dormant-\($0)") }
            let photos = [visible] + dormant
            try store.replaceFaces(
                try photos.map { FaceAnalysis(uid: $0, faces: [try face(anna)]) }, version: version)
            let original = try #require(try store.faces(in: visible).first?.person)
            for (index, photo) in dormant.enumerated() {
                try store.apply(.separate(group(original, in: store), [photo]), in: Set(photos))
                let separated = try #require(try store.faces(in: photo).first?.person)
                try name("Dormant \(index)", separated, in: store)
            }
            let cover = try #require(try store.faces(in: visible).first)
            try store.apply(
                .update(group(original, in: store), [.name("Zora"), .cover(cover.face.id)]), in: Set(photos))
            let before = try store.nameSuggestions(in: Set(photos), query: "")
            #expect(before.map(\.name) == dormant.indices.dropLast().map { "Dormant \($0)" })
            #expect(try store.nameSuggestions(in: [visible], query: "").map(\.name) == ["Zora"])
            try store.removePhotos(Set(dormant))
            let opens = Mutex(0)
            let active = try TestDerivedCipher.$beforeOpen.withValue(
                { opens.withLock { $0 += 1 } }, operation: { try store.nameSuggestions(in: [visible], query: "") })
            #expect(active.map(\.name) == ["Zora"])
            #expect(opens.withLock { $0 } == 2, "only the visible candidate's name and preferred cover open")

            let restored = try #require(dormant.first)
            #expect(try store.nameSuggestions(in: [visible, restored], query: "Dormant").isEmpty)
            try store.replaceFaces([FaceAnalysis(uid: restored, faces: [face(anna)])], version: version)
            #expect(try store.nameSuggestions(in: [visible, restored], query: "Dormant").first?.cover?.uid == restored)
        }
    }

    @Test func retiredAssignmentsDoNotUseTheEightFaceCoverWindow() throws {
        try withStore { store, _ in
            let photos = (0...PeopleSearchToken.suggestionLimit).map { uid("cover-\($0)") }
            try store.replaceFaces(
                try photos.map { FaceAnalysis(uid: $0, faces: [try face(anna)]) }, version: version)
            let faces = try photos.flatMap { try store.faces(in: $0) }
            let visible = try #require(faces.max { $0.face.id.rawValue < $1.face.id.rawValue })
            try name("Anna", visible.person, in: store)
            let library: Set<PhotoUID> = [visible.face.uid]
            #expect(try store.nameSuggestions(in: library, query: "Anna").first?.cover?.uid == visible.face.uid)
            try store.removePhotos(Set(photos).subtracting(library))
            #expect(try store.nameSuggestions(in: library, query: "Anna").first?.cover?.uid == visible.face.uid)
            // Restored inventory alone cannot spend the portrait budget of a still-retained face.
            #expect(try store.nameSuggestions(in: Set(photos), query: "Anna").first?.cover?.uid == visible.face.uid)
        }
    }

    @Test func aLaterUnreadablePersonKeepsTheConfirmedSuggestions() throws {
        try withStore { store, url in
            let a = uid("a")
            let b = uid("b")
            let library: Set<PhotoUID> = [a, b]
            try store.replaceFaces(
                [FaceAnalysis(uid: a, faces: [face(anna)]), FaceAnalysis(uid: b, faces: [face(ben)])], version: version)
            let first = try #require(try store.faces(in: a).first)
            let later = try #require(try store.faces(in: b).first)
            try name("Anna", first.person, in: store)
            try store.apply(
                .update(group(later.person, in: store), [.name("Ben"), .cover(later.face.id)]), in: library)
            try execute("UPDATE faces SET payload=x'00' WHERE face_id=\(later.face.id.rawValue)", at: url)

            let suggestions = try? store.nameSuggestions(in: library, query: "")
            #expect(suggestions?.map(\.name) == ["Anna"])
        }
    }

    @Test func undoingASeparationWhileItsPhotoIsRetiredSurvivesReanalysis() throws {
        for cleanupFirst in [false, true] {
            try withStore { store, url in
                let a = uid("a")
                let b = uid("b")
                let c = uid("c")
                let analysis = FaceAnalysis(uid: b, faces: [try face(anna)])
                try store.replaceFaces(
                    [FaceAnalysis(uid: a, faces: [face(anna)]), analysis, FaceAnalysis(uid: c, faces: [face(anna)])],
                    version: version)
                let original = try #require(try store.faces(in: a).first?.person)
                try name("Anna", original, in: store)
                let id = try faceID(of: b, in: store)
                let missing = try faceID(of: c, in: store)
                let split = try store.separate([b, c], from: group(original, in: store), in: [a, b, c])
                let repair: String
                if cleanupFirst {
                    let key = try photoKey(of: id, at: url)
                    let missingKey = try photoKey(of: missing, at: url)
                    try store.removePhotos([b, c])
                    let payload = try storedBlob("SELECT payload FROM retained_faces WHERE photo_key=\(key)", at: url)
                    try execute("UPDATE retained_faces SET payload=x'00' WHERE photo_key=\(key)", at: url)
                    try execute("DELETE FROM retained_faces WHERE photo_key=\(missingKey)", at: url)
                    repair = "UPDATE retained_faces SET payload=\(sqlBlob(payload)) WHERE photo_key=\(key)"
                } else {
                    try execute("UPDATE faces SET person_id='bad' WHERE face_id=\(id)", at: url)
                    try execute("DELETE FROM faces WHERE face_id=\(missing)", at: url)
                    repair = "UPDATE faces SET person_id=\(split.person.rawValue) WHERE face_id=\(id)"
                }

                let before = try bytes(at: url)
                #expect(throws: FaceStoreError.unavailable) { try store.apply(.undo(split), in: [a]) }
                #expect(split.canUndo)
                #expect(try bytes(at: url) == before)
                try execute(repair, at: url)

                try store.apply(.undo(split), in: [a])
                #expect(!split.canUndo)
                if !cleanupFirst { try store.removePhotos([b, c]) }
                #expect(try store.faces(in: b).isEmpty)
                try store.replaceFaces([analysis], version: nextVersion)
                #expect(try store.faces(in: b).first?.person == original)
            }
        }
    }

    @Test func unlinkingKeepsTheConfirmedNameAndTypedBirthday() throws {
        try withStore { store, url in
            let photo = uid("a")
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            let partial = FaceBirthDate(year: nil, month: 2, day: 29)
            let selected = FaceContact(name: "Anna", nickname: "Gran", birthday: partial)
            var draft = person.details
            draft.selectContact(.init(name: "Wrong"))
            draft.contact = nil
            #expect(draft.nameForSave(previousContact: nil) == nil)
            draft.selectContact(selected)
            try store.apply(
                .update(person, [.name(draft.nameForSave(previousContact: nil)), .contact(draft.contact)]), in: [photo])
            store.close()
            let reopened = try #require(open(url))
            defer { reopened.close() }

            let linked = try group(person.id, in: reopened)
            #expect(linked.details.name == "Anna" && linked.details.birthday == partial)
            #expect(linked.details.birthDate == nil)
            #expect(try reopened.photos(ofPeopleNamed: "gran") == [photo])
            #expect(try reopened.nameSuggestions(in: [photo], query: "gran").map(\.name) == ["Anna"])

            let typed = FaceBirthDate(year: 1990, month: 1, day: 3)
            try reopened.apply(.update(linked, [.birthday(typed)]), in: [photo])
            let withBirthday = try group(person.id, in: reopened)
            #expect(withBirthday.details.birthday == typed)
            draft = withBirthday.details
            draft.selectContact(.init(name: "Other"))
            #expect(draft.nameForSave(previousContact: selected) == "Anna" && draft.birthday == typed)
            try reopened.apply(.update(withBirthday, [.contact(nil)]), in: [photo])
            #expect(try group(person.id, in: reopened).details == .init(name: "Anna", birthDate: typed))
            #expect(try reopened.photos(ofPeopleNamed: "gran").isEmpty)
            #expect(try reopened.nameSuggestions(in: [photo], query: "gran").isEmpty)
        }
    }

    @Test(.serialized, arguments: ["", "00"])
    func aDamagedNameAndADamagedFaceAreReported(bytes: String) throws {
        try withStore { store, url in
            let a = uid("a")
            let b = uid("b")
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: a, faces: [face(anna)]),
                    FaceAnalysis(uid: b, faces: [face(ben)]),
                ], version: version)
            let first = try #require(try store.faces(in: a).first)
            let second = try #require(try store.faces(in: b).first)
            try name("Anna", first.person, in: store)
            let expected = try group(first.person, in: store)
            #expect(try store.containsVisibleFace(first))
            try execute("UPDATE faces SET payload=x'\(bytes)' WHERE face_id=\(first.face.id.rawValue)", at: url)
            #expect(throws: FaceStoreError.unavailable) { try store.containsVisibleFace(first) }
            #expect(throws: FaceStoreError.unavailable) {
                try store.persons(minimumPhotos: 1, in: [a], matching: first.person)
            }
            #expect(try store.photos(ofPeopleNamed: "Anna").isEmpty)
            #expect(try store.visiblePhotos(of: first.person, in: [a]).isEmpty)
            #expect(try group(first.person, in: store).photoCount == 0)
            #expect(throws: FaceStoreError.unavailable) {
                try store.apply(.update(expected, [.name("Lost")]), in: [a])
            }
            #expect(try store.analyzedPhotos(version: version) == [b])
            let retry = FaceAnalysis(uid: a, faces: [try face(anna)])
            #expect(try store.writeBatch([retry], version: version) == [a])
            #expect(
                try store.analyzedPhotos() == [a, b], "re-analysis keeps the marker when an assignment cannot be read")
            #expect(try store.faces(in: a).isEmpty)
            #expect(try group(first.person, in: store).details.name == "Anna")
            try execute(
                "UPDATE faces SET person_id=\(first.person.rawValue) WHERE face_id=\(second.face.id.rawValue)", at: url)
            #expect(try store.faces(in: b).isEmpty)
            #expect(try store.photos(ofPeopleNamed: "Anna").isEmpty)
            #expect(try store.analyzedPhotos() == [a, b], "readable markers still identify the damaged photos")
            try execute(
                "UPDATE faces SET person_id=\(second.person.rawValue), face_id=0 WHERE face_id=\(second.face.id.rawValue)",
                at: url)
            #expect(try store.faces(in: b).isEmpty)
            #expect(try !store.containsVisibleFace(second))
        }

        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first)
            try name("Anna", person.id, in: store)
            store.close()
            try execute("UPDATE face_persons SET details=x'\(bytes)'; UPDATE faces SET payload=x'00';", at: url)
            func reported() -> Int { PhotoDiagnostics.shared.supportSnapshot().counters["ml.faces.unreadable"] ?? 0 }
            let before = reported()
            let reopened = try #require(open(url))
            defer { reopened.close() }
            let damaged = try #require(try reopened.persons(minimumPhotos: 1).first)
            #expect(damaged.details.name == nil && damaged.areDetailsUnreadable)
            #expect(damaged.photoCount == 0 && damaged.cover == nil)
            #expect(damaged.isHidden)
            #expect(reported() == before + 1)
            #expect(try reopened.photos(ofPeopleNamed: "Anna").isEmpty)
            #expect(PeopleDirectory([damaged], progress: nil).hidden.isEmpty)
            #expect(throws: FaceStoreError.unavailable) {
                try reopened.apply(.update(person, [.name("New")]), in: [uid("a1")])
            }
            // A damaged face stays due and supplies no identity evidence.
            try reopened.replaceFaces([FaceAnalysis(uid: uid("b1"), faces: [face(ben)])], version: version)
            let other = try #require(try reopened.faces(in: uid("b1")).first?.person)
            #expect(throws: FaceStoreError.unavailable, "a merge must not replace a name that it cannot read") {
                _ = try reopened.merge(
                    [group(other, in: reopened), damaged], winner: other, choices: nil, in: reopened.analyzedPhotos())
            }
            #expect(try reopened.analyzedPhotos(version: version) == [uid("b1")])
            #expect(try reopened.analyzedPhotos() == [uid("a1"), uid("b1")], "a removal must still find the photo")
            try reopened.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(ben, x: 0.6)])], version: version)
            #expect(try reopened.faces(in: uid("a1")).isEmpty)
            #expect(try reopened.analyzedPhotos(version: version) == [uid("b1")])
            try name("Other", other, in: reopened)
            let directory = try reopened.directory(in: [uid("a1"), uid("b1")], revision: MLNameRevision())
            #expect(directory.people.map(\.id) == [other])
            let receipt = try #require(
                try reopened.apply(.update(group(other, in: reopened), [.name("Updated")]), in: [uid("b1")]))
            try execute("UPDATE face_persons SET details=x'\(bytes)'", at: url)
            #expect(throws: FaceStoreError.unavailable) {
                try reopened.apply(.undo(receipt), in: [uid("b1")])
            }
            #expect(receipt.canUndo)
            #expect(try reopened.faces(in: uid("b1")).isEmpty)
            #expect(try reopened.photos(ofPeopleNamed: "Other").isEmpty)
        }
    }

    @Test func groupLimitsKeepCurrentFacesAndPreferEstablishedPeople() throws {
        try withStore { store, _ in
            let detector = FaceAnalysisVersion(detectorRevision: "r4", model: version.model)
            let photos = try (0..<SQLiteFaceStore.facesPerGroup + 2).map {
                FaceAnalysis(uid: uid("a\($0)"), faces: [try face(anna, quality: 0.9)])
            }
            try store.replaceFaces(photos, version: version)
            let person = try #require(try store.persons(minimumPhotos: 1).first).id
            // The new detector no longer finds the face, so nothing shows how Anna looks.
            try store.replaceFaces([FaceAnalysis(uid: uid("a0"), faces: [])], version: detector)
            try store.replaceFaces([FaceAnalysis(uid: uid("new1"), faces: [face(anna)])], version: detector)
            let newFace = try #require(try store.faces(in: uid("new1")).first)
            #expect(newFace.person != person)
            // It finds one in another photo. The better faces of the earlier detector must not displace it after a load.
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(ben)])], version: detector)
            store.releaseMemory()
            try store.replaceFaces([FaceAnalysis(uid: uid("new2"), faces: [face(ben)])], version: detector)
            #expect(try store.faces(in: uid("new2")).map(\.person) == [person])
        }

        // At capacity, only a group with one face can yield its slot.
        var groups = FaceGroups(dimension: 4, maximumGroups: 2)
        let (first, second, third) = (FacePersonID.new(), FacePersonID.new(), FacePersonID.new())
        groups.add(ben, to: second)
        for _ in 0..<2 { groups.add(anna, to: first) }
        groups.add([0, 0, 1, 0], to: third)
        #expect(groups.bestMatch(for: anna, excluding: []) == first)
        #expect(groups.bestMatch(for: ben, excluding: []) == nil)
        #expect(groups.bestMatch(for: [0, 0, 1, 0], excluding: []) == third)

        let fourth = FacePersonID.new()
        let newVector: ContiguousArray<Float32> = [0, 0, 0, 1]
        groups.add([0, 0, 1, 0], to: third)
        groups.add(newVector, to: fourth)
        groups.add(newVector, to: fourth)
        #expect(groups.bestMatch(for: newVector, excluding: []) == nil)
        for _ in 0..<3 { groups.add(newVector, to: third) }
        #expect(groups.bestMatch(for: newVector, excluding: []) == third)

        groups = FaceGroups(dimension: 4, maximumGroups: 1)
        groups.add(ben, to: second)
        groups.add(newVector, to: fourth)
        #expect(groups.bestMatch(for: newVector, excluding: []) == fourth)
    }

    @Test func cleanupPreservesUnreadableAssignments() throws {
        try withStore { store, _ in
            let photo = uid("temporarily-unreadable")
            try store.replaceFaces([FaceAnalysis(uid: photo, faces: [face(anna)])], version: version)
            let assigned = try #require(try store.faces(in: photo).first)
            try name("Anna", assigned.person, in: store)

            let changed = try TestDerivedCipher.$beforeOpen.withValue(
                { throw FaceStoreError.unavailable }, operation: { try store.removePhotos([photo]) })
            #expect(!changed.changed && changed.refused)
            #expect(try store.faces(in: photo).first?.person == assigned.person)
            #expect(try store.analyzedPhotos() == [photo])

            store.releaseMemory()
            let attempts = Mutex(0)
            let deferred = try TestDerivedCipher.$beforeOpen.withValue(
                {
                    if attempts.withLock({ count in
                        count += 1
                        return count
                    }) == 1 {
                        throw FaceStoreError.unavailable
                    }
                },
                operation: {
                    try store.writeBatch([FaceAnalysis(uid: photo, faces: [face(ben)])], version: nextVersion)
                })
            #expect(deferred == [photo])
            #expect(try store.analyzedPhotos(version: version) == [photo])
        }

        try withStore { store, url in
            let preferred = uid("preferred")
            let fallback = uid("fallback")
            let library: Set<PhotoUID> = [preferred, fallback]
            try store.replaceFaces(
                [FaceAnalysis(uid: preferred, faces: [face(anna)]), FaceAnalysis(uid: fallback, faces: [face(anna)])],
                version: version)
            let cover = try #require(try store.faces(in: preferred).first)
            try store.apply(
                .update(group(cover.person, in: store), [.name("Anna"), .cover(cover.face.id)]), in: library)
            try execute("UPDATE faces SET payload=x'00' WHERE face_id=\(cover.face.id.rawValue)", at: url)

            #expect(throws: FaceStoreError.unavailable) {
                try store.nameSuggestions(in: library, query: "Anna")
            }
            #expect(throws: FaceStoreError.unavailable) {
                try store.persons(minimumPhotos: 1, in: library, matching: cover.person)
            }
            func checkAbsentCover() throws {
                let unrelated = (0..<PeopleSearchToken.suggestionLimit).map { uid("unanalysed-\($0)") }
                for scope in [[fallback], Set(unrelated + [fallback])] {
                    #expect(try store.nameSuggestions(in: scope, query: "Anna").first?.cover?.uid == fallback)
                    let detail = try store.persons(minimumPhotos: 1, in: scope, matching: cover.person).first
                    #expect(detail?.cover?.uid == fallback && detail?.visiblePhotoUIDs == [fallback])
                }
            }
            try checkAbsentCover()
            let before = try bytes(at: url)
            #expect(try !store.removePhotos([preferred]).changed)
            #expect(try bytes(at: url) == before)
            #expect(try store.analyzedPhotos() == library)
            try checkAbsentCover()
            #expect(throws: FaceStoreError.unavailable) {
                try store.nameSuggestions(in: library, query: "Anna")
            }
            try execute(
                "UPDATE face_photos SET photo_identity=x'00' WHERE photo_key="
                    + "(SELECT photo_key FROM faces WHERE face_id=\(cover.face.id.rawValue))", at: url)
            try checkAbsentCover()
            #expect(throws: FaceStoreError.unavailable) {
                try store.persons(minimumPhotos: 1, in: library, matching: cover.person)
            }
            #expect(try !store.removePhotos([preferred]).changed)
            let retry = FaceAnalysis(uid: preferred, faces: [try face(anna)])
            #expect(try store.writeBatch([retry], version: nextVersion) == [preferred])
            try execute(
                "DELETE FROM face_photos WHERE photo_key=(SELECT photo_key FROM faces WHERE face_id=\(cover.face.id.rawValue))",
                at: url)
            let retained = try bytes(at: url)
            #expect(try store.nameSuggestions(in: [fallback], query: "Anna").first?.cover?.uid == fallback)
            #expect(try !store.removePhotos([preferred]).changed)
            #expect(try store.writeBatch([retry], version: nextVersion) == [preferred])
            #expect(try bytes(at: url) == retained)
        }
    }

    @Test func cleanupRestoresTheIndexForAReadableRetainedAssignment() throws {
        try withStore { store, url in
            let current = uid("current")
            let removed = uid("removed")
            try store.replaceFaces(
                [FaceAnalysis(uid: current, faces: [face(anna)]), FaceAnalysis(uid: removed, faces: [face(ben)])],
                version: version)
            let anna = try #require(try store.faces(in: current).first)
            let ben = try #require(try store.faces(in: removed).first)
            try name("Anna", anna.person, in: store)
            try name("Ben", ben.person, in: store)
            try execute(
                "UPDATE faces SET person_id=\(anna.person.rawValue) WHERE face_id=\(ben.face.id.rawValue)", at: url)
            #expect(
                try store.persons(minimumPhotos: 1, in: [current], matching: anna.person).first?.cover?.uid == current)

            let revision = MLNameRevision()
            try store.observe(revision, changed: {})
            #expect(try store.photos(ofPeopleNamed: "Ben").isEmpty)
            #expect(try store.removePhotos([removed]).changed)
            #expect(!revision.valid)
            #expect(try store.faces(in: removed).isEmpty)
            try store.replaceFaces([FaceAnalysis(uid: removed, faces: [face(self.ben)])], version: version)
            #expect(try store.photos(ofPeopleNamed: "Ben") == [removed])
            let detail = try store.persons(minimumPhotos: 1, in: [current], matching: anna.person)
            #expect(detail.first?.cover?.uid == current)
            #expect(try store.faces(in: removed).first?.person == ben.person)
        }
    }

    @Test func aRemovedPhotoLeavesNoTraceInTheMainFile() throws {
        try withStore { store, url in
            let marker = "node-that-must-disappear"
            try store.replaceFaces([FaceAnalysis(uid: uid(marker), faces: [face(anna)])], version: version)
            store.close()
            try execute("PRAGMA wal_checkpoint(TRUNCATE);", at: url)
            let payload = try storedBlob("SELECT payload FROM faces LIMIT 1", at: url)
            #expect(try Data(contentsOf: url).range(of: payload) != nil)

            let reopened = try #require(open(url))
            #expect(try reopened.photoPage(after: nil).ids == [uid(marker)])
            try reopened.removePhotos([uid(marker)])
            reopened.close()
            try execute("PRAGMA wal_checkpoint(TRUNCATE);", at: url)
            #expect(try Data(contentsOf: url).range(of: payload) == nil)
            // A photo without a manual assignment leaves no saved record behind.
            try execute(
                """
                CREATE TEMP TABLE no_retained_photo(count INTEGER CHECK(count=0));
                INSERT INTO no_retained_photo SELECT COUNT(*) FROM retained_faces;
                """, at: url)
        }

        try withStore { store, _ in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                ], version: version)
            for person in try store.persons(minimumPhotos: 1) {
                try name(person.cover?.uid == uid("a1") ? "Anna" : "Ben", person.id, in: store)
            }
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [])], version: nextVersion)
            try store.removePhotos([uid("b1")])

            let persons = try store.persons(minimumPhotos: 3, in: [uid("a1")])
            #expect(Set(persons.map(\.details.name)) == ["Anna", "Ben"])
            #expect(persons.first?.cover?.uid == uid("a1"))
            #expect(persons.last?.photoCount == 0 && persons.last?.cover == nil)
            #expect(try store.analyzedPhotos(version: nextVersion) == [uid("a1")])
        }
    }

    private func storedBlob(_ query: String, at url: URL) throws -> Data {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        try #require(sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK)
        try #require(sqlite3_step(statement) == SQLITE_ROW)
        let bytes = try #require(sqlite3_column_blob(statement, 0))
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
    }

    private func sqlBlob(_ data: Data) -> String {
        "x'" + data.map { String(format: "%02x", $0) }.joined() + "'"
    }

    private func photoKey(of face: Int64, at url: URL) throws -> String {
        try sqlBlob(storedBlob("SELECT photo_key FROM faces WHERE face_id=\(face)", at: url))
    }

    private func execute(_ sql: String, at url: URL) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }
}
