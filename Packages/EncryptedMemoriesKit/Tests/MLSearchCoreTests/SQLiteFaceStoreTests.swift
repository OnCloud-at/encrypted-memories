import Foundation
import PhotosCore
import SQLite3
import Testing

@testable import MLSearchCore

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

    @Test func aSimilarFaceJoinsItsGroupAlsoAfterAReopen() throws {
        try withStore { store, url in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                ], version: version)
            store.close()

            let reopened = try #require(open(url))
            defer { reopened.close() }
            try reopened.replaceFaces(
                [FaceAnalysis(uid: uid("a2"), faces: [face([0.9, 0.1, 0, 0], quality: 0.9)])], version: version)
            let persons = try reopened.persons(minimumFaces: 1)
            #expect(persons.map(\.faceCount) == [2, 1])
            #expect(persons.first?.cover?.uid == uid("a2"), "the face with the best quality is the cover")
            #expect(try reopened.faces(of: persons[0].id).map(\.uid) == [uid("a2"), uid("a1")])
            #expect(try reopened.persons(minimumFaces: 3).isEmpty)
        }
    }

    @Test func twoFacesOfOnePhotoNeverShareAPerson() throws {
        try withStore { store, _ in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            try store.replaceFaces(
                [FaceAnalysis(uid: uid("a2"), faces: [face(anna, x: 0.1), face(anna, x: 0.6)])], version: version)
            #expect(try store.persons(minimumFaces: 1).map(\.faceCount) == [2, 1])
        }
    }

    @Test func aNewDetectorAndModelKeepTheNameOfAFaceAtTheSamePlace() throws {
        try withStore { store, _ in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            let before = try #require(try store.persons(minimumFaces: 1).first)
            try store.setDetails(FacePersonDetails(name: "Anna"), of: before.id)
            #expect(try store.analyzedPhotos(version: nextVersion).isEmpty)

            // The new model puts Anna elsewhere in its space, and the new detector moves the box a little.
            try store.replaceFaces(
                [FaceAnalysis(uid: uid("a1"), faces: [face(anna, x: 0.6), face(ben, x: 0.12)])], version: nextVersion)
            let named = try #require(try store.persons(minimumFaces: 1).first { $0.details.name == "Anna" })
            #expect(named.id == before.id)
            #expect(named.cover?.id == before.cover?.id)
            #expect(named.cover?.box.x == 0.12)
            #expect(try store.analyzedPhotos(version: nextVersion) == [uid("a1")])
            #expect(try store.analyzedPhotos(version: version).isEmpty)
        }
    }

    @Test func aNameStaysWhenItsFaceIsNotFoundAgainOrItsPhotoIsGone() throws {
        try withStore { store, _ in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                ], version: version)
            for person in try store.persons(minimumFaces: 1) {
                try store.setDetails(
                    FacePersonDetails(name: person.cover?.uid == uid("a1") ? "Anna" : "Ben"), of: person.id)
            }
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [])], version: nextVersion)
            try store.removePhotos([uid("b1")])

            let persons = try store.persons(minimumFaces: 3)
            #expect(Set(persons.map(\.details.name)) == ["Anna", "Ben"])
            #expect(persons.allSatisfy { $0.faceCount == 0 && $0.cover == nil })
            #expect(try store.analyzedPhotos() == [uid("a1")])
        }
    }

    @Test func aFailedBatchChangesNeitherTheFileNorTheGroups() throws {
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
            #expect(try store.persons(minimumFaces: 1).map(\.faceCount) == [2])
        }
    }

    @Test func mergeAndSeparateMoveFacesAndKeepOneName() throws {
        try withStore { store, _ in
            try store.replaceFaces(
                [
                    FaceAnalysis(uid: uid("a1"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("a2"), faces: [face(anna)]),
                    FaceAnalysis(uid: uid("b1"), faces: [face(ben)]),
                ], version: version)
            let persons = try store.persons(minimumFaces: 1)
            try #require(persons.count == 2)
            let (large, small) = (persons[0].id, persons[1].id)
            try store.setDetails(FacePersonDetails(name: "Anna"), of: small)
            try store.merge(small, into: large)
            #expect(try store.persons(minimumFaces: 1).map(\.details.name) == ["Anna"])
            #expect(try store.faces(of: large).count == 3)

            let wrong = try #require(try store.faces(of: large).first { $0.uid == uid("b1") })
            try store.separate(wrong.id)
            #expect(try store.persons(minimumFaces: 1).map(\.details.name) == ["Anna", nil])
            // The groups in memory follow the merge: no new face takes the ID of the merged group.
            try store.replaceFaces([FaceAnalysis(uid: uid("b2"), faces: [face(ben)])], version: version)
            let current = try store.persons(minimumFaces: 1)
            #expect(current.map(\.faceCount) == [2, 2])
            let other = try #require(current.first { $0.id != large }).id
            let birthDate = FaceBirthDate(year: 2020, month: 2, day: 29)
            try store.setDetails(FacePersonDetails(name: "Ben", birthDate: birthDate), of: other)
            try store.merge(other, into: large)
            #expect(
                try store.persons(minimumFaces: 1).map(\.details) == [
                    FacePersonDetails(name: "Anna", birthDate: birthDate)
                ], "the name of the target wins, and it takes the birth date that it lacks")
            try store.replaceFaces([FaceAnalysis(uid: uid("b3"), faces: [face(ben)])], version: version)
            #expect(try store.faces(of: other).isEmpty)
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
            try store.setDetails(FacePersonDetails(name: "Änna Muster"), of: faces[0].person)
            try store.setDetails(FacePersonDetails(name: "Ben"), of: faces[1].person)
            try store.setHidden(true, person: faces[1].person)

            #expect(try store.photos(ofPeopleNamed: "must ann") == [uid("both"), uid("anna")])
            #expect(try store.photos(ofPeopleNamed: "anna beach").isEmpty)
            #expect(try store.photos(ofPeopleNamed: "Ben").isEmpty, "a hidden person is not found")
            #expect(try store.photos(ofPeopleNamed: " ").isEmpty)
            let named = try store.faces(in: uid("both")).sorted { $0.face.box.x < $1.face.box.x }
            #expect(named.map(\.details.name) == ["Änna Muster", "Ben"])
            #expect(named.map(\.isHidden) == [false, true])
        }
    }

    @Test func anAgeCountsFullYearsOnTheDayOfThePhoto() throws {
        let zone = try #require(TimeZone(identifier: "Europe/Vienna"))
        let birth = FaceBirthDate(year: 2020, month: 5, day: 10)
        // 2024-05-09 22:00 UTC is already the birthday in Vienna.
        let birthday = Date(timeIntervalSince1970: 1_715_292_000)
        #expect(birth.age(at: birthday, in: zone) == 4)
        #expect(birth.age(at: birthday.addingTimeInterval(-1), in: zone) == 3)
        #expect(birth.age(at: Date(timeIntervalSince1970: 0), in: zone) == nil)
        #expect(FaceBirthDate(year: 2020, month: 2, day: 30).age(at: birthday, in: zone) == nil)
    }

    @Test func namesAndFacesAreSealedAndHiddenPeopleAreMarked() throws {
        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumFaces: 1).first)
            try store.setDetails(FacePersonDetails(name: "Annabelle"), of: person.id)
            try store.setHidden(true, person: person.id)
            let hidden = try #require(try store.persons(minimumFaces: 1).first)
            #expect(hidden.isHidden && hidden.details.name == "Annabelle")
            let file = try bytes(at: url)
            #expect(file.range(of: Data("Annabelle".utf8)) == nil)
            #expect(file.range(of: MLFloat16Codec.encodeLittleEndian(anna)) == nil)
        }
    }

    @Test func aDamagedNameAndADamagedFaceAreReported() throws {
        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            let person = try #require(try store.persons(minimumFaces: 1).first)
            try store.setDetails(FacePersonDetails(name: "Anna"), of: person.id)
            store.close()
            try execute("UPDATE face_persons SET details=x'00'; UPDATE faces SET payload=x'00';", at: url)
            func reported() -> Int { PhotoDiagnostics.shared.supportSnapshot().counters["ml.faces.unreadable"] ?? 0 }
            let before = reported()
            let reopened = try #require(open(url))
            defer { reopened.close() }
            let damaged = try #require(try reopened.persons(minimumFaces: 1).first)
            #expect(damaged.details.name == nil && damaged.areDetailsUnreadable)
            #expect(damaged.faceCount == 1 && damaged.cover == nil)
            #expect(reported() == before + 1)
            #expect(throws: FaceStoreError.unavailable, "a merge must not replace a name that it cannot read") {
                try reopened.merge(.new(), into: person.id)
            }
            // Loading the groups finds the damaged face and makes its photo due. The new analysis keeps the person.
            try reopened.replaceFaces([FaceAnalysis(uid: uid("b1"), faces: [face(ben)])], version: version)
            #expect(try reopened.analyzedPhotos(version: version) == [uid("b1")])
            #expect(try reopened.analyzedPhotos() == [uid("a1"), uid("b1")], "a removal must still find the photo")
            try reopened.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            #expect(try reopened.faces(of: person.id).map(\.uid) == [uid("a1")])
        }
    }

    @Test func facesOfAnEarlierDetectorNeitherNameANewFaceNorHideACurrentOne() throws {
        try withStore { store, _ in
            let detector = FaceAnalysisVersion(detectorRevision: "r4", model: version.model)
            let photos = try (0..<SQLiteFaceStore.facesPerGroup + 2).map {
                FaceAnalysis(uid: uid("a\($0)"), faces: [try face(anna, quality: 0.9)])
            }
            try store.replaceFaces(photos, version: version)
            let person = try #require(try store.persons(minimumFaces: 1).first).id
            // The new detector no longer finds the face, so nothing shows how Anna looks.
            try store.replaceFaces([FaceAnalysis(uid: uid("a0"), faces: [])], version: detector)
            try store.replaceFaces([FaceAnalysis(uid: uid("new1"), faces: [face(anna)])], version: detector)
            #expect(try !store.faces(of: person).map(\.uid).contains(uid("new1")))
            // It finds one in another photo. The better faces of the earlier detector must not displace it after a load.
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(ben)])], version: detector)
            store.releaseMemory()
            try store.replaceFaces([FaceAnalysis(uid: uid("new2"), faces: [face(ben)])], version: detector)
            #expect(try store.faces(of: person).map(\.uid).contains(uid("new2")))
        }
    }

    @Test func fullGroupsGiveUpAPersonWithOneFaceAndKeepTheOthers() {
        var groups = FaceGroups(dimension: 4, maximumGroups: 2)
        let (first, second, third) = (FacePersonID.new(), FacePersonID.new(), FacePersonID.new())
        groups.add(ben, to: second)
        for _ in 0..<2 { groups.add(anna, to: first) }
        groups.add([0, 0, 1, 0], to: third)
        #expect(groups.bestMatch(for: anna, excluding: []) == first)
        #expect(groups.bestMatch(for: ben, excluding: []) == nil)
        #expect(groups.bestMatch(for: [0, 0, 1, 0], excluding: []) == third)
    }

    @Test func aRemovedPhotoLeavesNoTraceInTheMainFile() throws {
        try withStore { store, url in
            let marker = "node-that-must-disappear"
            try store.replaceFaces([FaceAnalysis(uid: uid(marker), faces: [face(anna)])], version: version)
            store.close()
            try execute("PRAGMA wal_checkpoint(TRUNCATE);", at: url)
            #expect(try Data(contentsOf: url).range(of: Data(marker.utf8)) != nil)

            let reopened = try #require(open(url))
            try reopened.removePhotos([uid(marker)])
            reopened.close()
            try execute("PRAGMA wal_checkpoint(TRUNCATE);", at: url)
            #expect(try Data(contentsOf: url).range(of: Data(marker.utf8)) == nil)
        }
    }

    @Test func aFileOfAnotherVersionIsRefusedAndStays() throws {
        try withStore { store, url in
            try store.replaceFaces([FaceAnalysis(uid: uid("a1"), faces: [face(anna)])], version: version)
            store.close()
            try execute("PRAGMA user_version=99;", at: url)
            #expect(open(url) == nil)
            try execute("PRAGMA user_version=1;", at: url)
            let kept = try #require(open(url))
            defer { kept.close() }
            #expect(try kept.persons(minimumFaces: 1).count == 1)
        }
    }

    private func execute(_ sql: String, at url: URL) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(url.path, &database) == SQLITE_OK)
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }
}
