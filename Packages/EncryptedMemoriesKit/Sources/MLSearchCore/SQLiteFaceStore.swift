import Foundation
import PhotosCore
import SQLite3

public struct FaceID: RawRepresentable, Hashable, Sendable {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// The detector and the embedder that analysed a photo. A photo with another version is analysed again.
public struct FaceAnalysisVersion: Hashable, Sendable {
    public let detectorRevision: String
    public let model: MLModelDescriptor

    public init(detectorRevision: String, model: MLModelDescriptor) {
        self.detectorRevision = detectorRevision
        self.model = model
    }
}

/// One face that the face pass found. `quality` is the capture quality from 0 to 1.
public struct DetectedFace: Sendable {
    public let box: MLNormalizedRect
    public let quality: Float
    public let vector: ContiguousArray<Float32>

    public init(box: MLNormalizedRect, quality: Float, vector: ContiguousArray<Float32>) {
        self.box = box
        self.quality = quality
        self.vector = vector
    }
}

/// The complete result for one photo; `faces` is empty when the photo shows none.
public struct FaceAnalysis: Sendable {
    public let uid: PhotoUID
    public let faces: [DetectedFace]

    public init(uid: PhotoUID, faces: [DetectedFace]) {
        self.uid = uid
        self.faces = faces
    }
}

public struct StoredFace: Hashable, Sendable {
    public let id: FaceID
    public let uid: PhotoUID
    public let box: MLNormalizedRect
}

public struct FaceBirthDate: Hashable, Sendable, Codable {
    public let year: Int
    public let month: Int
    public let day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    /// Full years at `date`. Nil before the birth and for a day that does not exist.
    public func age(at date: Date, in timeZone: TimeZone) -> Int? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = DateComponents(year: year, month: month, day: day)
        guard day.isValidDate(in: calendar), let birth = calendar.date(from: day), birth <= date else { return nil }
        return calendar.dateComponents([.year], from: birth, to: date).year
    }
}

/// What the user entered about a person.
public struct FacePersonDetails: Hashable, Sendable, Codable {
    public var name: String?
    public var birthDate: FaceBirthDate?

    public init(name: String? = nil, birthDate: FaceBirthDate? = nil) {
        self.name = name
        self.birthDate = birthDate
    }
}

public struct FacePerson: Hashable, Sendable {
    public let id: FacePersonID
    public let details: FacePersonDetails
    /// Details exist, but they do not open on this device.
    public let areDetailsUnreadable: Bool
    public let isHidden: Bool
    public let faceCount: Int
    /// The face with the best capture quality. Nil without a face, or when the face does not open.
    public let cover: StoredFace?
}

/// One face of a photo and the person that it belongs to.
public struct FaceInPhoto: Hashable, Sendable {
    public let face: StoredFace
    public let person: FacePersonID
    public let details: FacePersonDetails
    public let isHidden: Bool
}

public enum FaceStoreError: Error, Equatable {
    case unavailable
    case invalidFace
}

/// The faces and people of one account, on this device only. Face boxes, face vectors and names are sealed. Photo IDs,
/// capture quality and group links are not.
///
/// An analysis replaces all faces of a photo in one transaction. A new face takes the ID and the person of the old face
/// at the same place, so names survive a new detector and a new model. Only a merge or the person who uses the app
/// removes a name. To delete everything, close the store and remove its files.
public final class SQLiteFaceStore: @unchecked Sendable {
    public static let databaseFileName = "ml-face-index-v1.sqlite"

    /// Two boxes show the same face when their intersection is at least this part of their union.
    static let sameFaceOverlap = 0.5
    /// Photos for each transaction of a removal, so other writes do not wait for a large one.
    static let photosPerRemoval = 500
    /// The best faces of a person that describe the group, and the limit for all groups together. They bound the time
    /// to load the groups: a sealed face opens in about 4 microseconds on a Mac.
    static let facesPerGroup = 20
    static let maximumLoadedFaces = 50_000

    static let schema = """
        CREATE TABLE face_photos(
          volume_id         TEXT NOT NULL,
          node_id           TEXT NOT NULL,
          detector_revision TEXT NOT NULL,
          model_identifier  TEXT NOT NULL,
          model_version     INTEGER NOT NULL,
          PRIMARY KEY(volume_id, node_id)
        ) WITHOUT ROWID;
        CREATE TABLE faces(
          face_id      INTEGER PRIMARY KEY,
          volume_id    TEXT NOT NULL,
          node_id      TEXT NOT NULL,
          person_id    INTEGER NOT NULL,
          quality      REAL NOT NULL,
          payload      BLOB NOT NULL
        );
        CREATE INDEX faces_photo ON faces(volume_id, node_id);
        CREATE INDEX faces_person ON faces(person_id, quality);
        CREATE TABLE face_persons(
          person_id INTEGER PRIMARY KEY,
          details   BLOB,
          is_hidden INTEGER NOT NULL
        );
        """
    private static let version = SQLiteUserVersion(version: 1)

    private struct FacePayload {
        let box: MLNormalizedRect
        let vector: ContiguousArray<Float32>
    }

    private let connection: SQLiteStoreConnection
    private let accountIdentifier: String
    private let cipher: any MLDerivedDataCipher
    /// Loaded by the first write of a pass. Nil after every change that it does not follow.
    private var groups: (version: FaceAnalysisVersion, value: FaceGroups)?

    /// Nil when the file cannot be opened or has another schema. Such a file stays in place.
    public init?(
        url: URL, accountIdentifier: String, policy: LibraryDatabasePolicy = .conservative,
        cipher: any MLDerivedDataCipher
    ) {
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard
            let handle = SQLiteStoreSchemaGate.openCurrentStore(
                at: url, schemaSQL: Self.schema, policy: policy,
                verifyVersion: Self.version.verify, stampVersion: Self.version.stamp)
        else { return nil }
        // Deleted faces must not stay readable in free pages.
        guard sqlite3_exec(handle, "PRAGMA secure_delete=ON;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return nil
        }
        connection = SQLiteStoreConnection(database: handle)
        self.accountIdentifier = accountIdentifier
        self.cipher = cipher
    }

    public func close() { connection.close() }

    // MARK: - Analysis

    /// The analysed photos: all of them, or only those with this version.
    public func analyzedPhotos(version: FaceAnalysisVersion? = nil) throws -> Set<PhotoUID> {
        try connection.withLock {
            var sql = "SELECT volume_id, node_id FROM face_photos"
            var values: [Value] = []
            if let version {
                sql += " WHERE detector_revision=? AND model_identifier=? AND model_version=?"
                values = Self.values(of: version)
            }
            var uids: Set<PhotoUID> = []
            try run(sql, values) { uids.insert(Self.uid($0, 0)) }
            return uids
        }
    }

    /// Replaces the faces of these photos and puts each new face into a group.
    public func replaceFaces(_ analyses: [FaceAnalysis], version: FaceAnalysisVersion) throws {
        try connection.withLock {
            var current = try groups.flatMap { $0.version == version ? $0.value : nil } ?? loadGroups(version)
            // One owner, so the changes below do not copy the sums. A failed transaction loads them again.
            groups = nil
            try transaction {
                for analysis in analyses { try replaceFaces(of: analysis, version: version, groups: &current) }
            }
            groups = (version, current)
        }
    }

    /// Removes the faces of photos that left the library. Names stay.
    public func removePhotos(_ uids: Set<PhotoUID>) throws {
        let uids = Array(uids)
        for start in stride(from: 0, to: uids.count, by: Self.photosPerRemoval) {
            try moveFaces {
                for uid in uids[start..<min(start + Self.photosPerRemoval, uids.count)] {
                    try run("DELETE FROM faces WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
                    try run("DELETE FROM face_photos WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
                }
            }
        }
    }

    /// Frees the groups that a pass keeps in memory.
    public func releaseMemory() { connection.withLock { groups = nil } }

    private func replaceFaces(
        of analysis: FaceAnalysis, version: FaceAnalysisVersion, groups: inout FaceGroups
    ) throws {
        var old: [(id: Int64, person: FacePersonID, box: MLNormalizedRect)] = []
        var damaged: [(id: Int64, person: FacePersonID)] = []
        try run(
            "SELECT face_id, person_id, payload FROM faces WHERE volume_id=? AND node_id=?;",
            Self.values(of: analysis.uid)
        ) {
            let (id, person) = (sqlite3_column_int64($0, 0), Self.person($0, 1))
            if let payload = openPayload($0, 2, uid: analysis.uid) {
                old.append((id, person, payload.box))
            } else {
                damaged.append((id, person))
            }
        }
        try run("DELETE FROM faces WHERE volume_id=? AND node_id=?;", Self.values(of: analysis.uid))

        var taken: Set<FacePersonID> = []
        var added: [(face: DetectedFace, vector: ContiguousArray<Float32>)] = []
        for face in analysis.faces {
            guard face.vector.count == version.model.embeddingDimension,
                face.quality.isFinite, let vector = MLVectorNormalization.normalized(face.vector)
            else { throw FaceStoreError.invalidFace }
            let same = old.indices.max { old[$0].box.overlap(with: face.box) < old[$1].box.overlap(with: face.box) }
            guard let same, old[same].box.overlap(with: face.box) >= Self.sameFaceOverlap else {
                added.append((face, vector))
                continue
            }
            let match = old.remove(at: same)
            taken.insert(match.person)
            groups.add(vector, to: match.person)
            try insert(face, vector, of: analysis.uid, id: match.id, person: match.person)
        }
        // One damaged face and one new face are the same face, although its old place is not known.
        if added.count == 1, damaged.count == 1, taken.insert(damaged[0].person).inserted {
            let (face, vector) = added.removeFirst()
            groups.add(vector, to: damaged[0].person)
            try insert(face, vector, of: analysis.uid, id: damaged[0].id, person: damaged[0].person)
        }
        for (face, vector) in added {
            let person = groups.bestMatch(for: vector, excluding: taken) ?? .new()
            taken.insert(person)
            groups.add(vector, to: person)
            try insert(face, vector, of: analysis.uid, id: .random(in: 1...Int64.max), person: person)
        }
        try run(
            "INSERT OR REPLACE INTO face_photos VALUES(?,?,?,?,?);",
            Self.values(of: analysis.uid) + Self.values(of: version))
    }

    private func insert(
        _ face: DetectedFace, _ vector: ContiguousArray<Float32>, of uid: PhotoUID, id: Int64, person: FacePersonID
    ) throws {
        try run(
            "INSERT INTO faces(volume_id, node_id, face_id, person_id, quality, payload) VALUES(?,?,?,?,?,?);",
            Self.values(of: uid) + [
                .integer(id), .integer(person.rawValue), .real(Double(face.quality)),
                .blob(try seal(FacePayload(box: face.box, vector: vector), uid: uid)),
            ])
    }

    /// Only faces of this version: a face of an earlier one is about to be replaced. It must neither name a new face nor
    /// use up the limits. People with a name come first, then the largest groups.
    private func loadGroups(_ version: FaceAnalysisVersion) throws -> FaceGroups {
        var loaded = FaceGroups(dimension: version.model.embeddingDimension)
        var damaged: [PhotoUID] = []
        try run(
            """
            SELECT volume_id, node_id, person_id, payload FROM (
              SELECT face_id FROM (
                SELECT face_id, details IS NOT NULL AS is_named, COUNT(*) OVER person AS size,
                  ROW_NUMBER() OVER (PARTITION BY faces.person_id ORDER BY quality DESC) AS place
                FROM faces JOIN face_photos USING(volume_id, node_id) LEFT JOIN face_persons USING(person_id)
                WHERE detector_revision=? AND model_identifier=? AND model_version=?
                WINDOW person AS (PARTITION BY faces.person_id)
              ) WHERE place <= ? ORDER BY is_named DESC, size DESC LIMIT ?
            ) CROSS JOIN faces USING(face_id);
            """,
            Self.values(of: version) + [.integer(Int64(Self.facesPerGroup)), .integer(Int64(Self.maximumLoadedFaces))]
        ) {
            let uid = Self.uid($0, 0)
            guard let payload = openPayload($0, 3, uid: uid),
                payload.vector.count == version.model.embeddingDimension
            else {
                damaged.append(uid)
                return
            }
            if !loaded.isFull { loaded.add(payload.vector, to: Self.person($0, 2)) }
        }
        // A photo with a damaged face is analysed again. Its marker stays, so a removal still finds the photo.
        for uid in damaged {
            try run(
                "UPDATE face_photos SET detector_revision='' WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
        }
        return loaded
    }

    // MARK: - People

    private typealias EnteredPerson = (hasDetails: Bool, details: FacePersonDetails?, isHidden: Bool)

    /// Every person with a name, a birth date or a hidden mark. `details` is nil when it does not open.
    private func enteredPersons() throws -> [FacePersonID: EnteredPerson] {
        var persons: [FacePersonID: EnteredPerson] = [:]
        try run("SELECT person_id, details, is_hidden FROM face_persons;") {
            let (id, sealed) = (Self.person($0, 0), Self.blob($0, 1))
            persons[id] = (sealed != nil, sealed.flatMap { openDetails($0, of: id) }, sqlite3_column_int64($0, 2) != 0)
        }
        return persons
    }

    /// The people with at least `minimumFaces` faces and every named person, hidden people included, largest first.
    public func persons(minimumFaces: Int) throws -> [FacePerson] {
        try connection.withLock {
            var entered = try enteredPersons()
            var persons: [FacePerson] = []
            func append(_ id: FacePersonID, faceCount: Int, cover: StoredFace?) {
                let row = entered.removeValue(forKey: id)
                persons.append(
                    FacePerson(
                        id: id, details: row?.details ?? FacePersonDetails(),
                        areDetailsUnreadable: row?.hasDetails == true && row?.details == nil,
                        isHidden: row?.isHidden ?? false, faceCount: faceCount, cover: cover))
            }
            // SQLite takes `face_id` from the row with the maximum. The index alone answers this query.
            try run(
                """
                SELECT person_id, COUNT(*), face_id, MAX(quality) FROM faces
                GROUP BY person_id ORDER BY COUNT(*) DESC, person_id;
                """
            ) {
                let id = Self.person($0, 0)
                let count = Int(sqlite3_column_int64($0, 1))
                guard count >= minimumFaces || entered[id]?.hasDetails == true else { return }
                let cover = try faces(where: "face_id=?", [.integer(sqlite3_column_int64($0, 2))]).first
                append(id, faceCount: count, cover: cover)
            }
            for (id, row) in entered.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where row.hasDetails {
                append(id, faceCount: 0, cover: nil)
            }
            return persons
        }
    }

    /// The faces of a person, best capture quality first.
    public func faces(of person: FacePersonID) throws -> [StoredFace] {
        try connection.withLock {
            try faces(where: "person_id=? ORDER BY quality DESC", [.integer(person.rawValue)])
        }
    }

    /// The faces of a photo with their people, hidden people included.
    public func faces(in uid: PhotoUID) throws -> [FaceInPhoto] {
        try connection.withLock {
            let entered = try enteredPersons()
            var persons: [FaceID: FacePersonID] = [:]
            try run("SELECT face_id, person_id FROM faces WHERE volume_id=? AND node_id=?;", Self.values(of: uid)) {
                persons[FaceID(rawValue: sqlite3_column_int64($0, 0))] = Self.person($0, 1)
            }
            return try faces(where: "volume_id=? AND node_id=?", Self.values(of: uid)).compactMap { face in
                guard let id = persons[face.id] else { return nil }
                return FaceInPhoto(
                    face: face, person: id, details: entered[id]?.details ?? FacePersonDetails(),
                    isHidden: entered[id]?.isHidden ?? false)
            }
        }
    }

    /// The photos of every person whose name has, for each word of `text`, a word that starts with it. Hidden people
    /// stay out.
    public func photos(ofPeopleNamed text: String) throws -> Set<PhotoUID> {
        let words = MLTextIndexNormalizer.tokens(in: text)
        guard !words.isEmpty else { return [] }
        return try connection.withLock {
            var uids: Set<PhotoUID> = []
            for (id, person) in try enteredPersons() where !person.isHidden {
                let name = MLTextIndexNormalizer.tokens(in: person.details?.name ?? "")
                guard words.allSatisfy({ word in name.contains { $0.hasPrefix(word) } }) else { continue }
                try run("SELECT volume_id, node_id FROM faces WHERE person_id=?;", [.integer(id.rawValue)]) {
                    uids.insert(Self.uid($0, 0))
                }
            }
            return uids
        }
    }

    private func faces(where condition: String, _ values: [Value]) throws -> [StoredFace] {
        var faces: [StoredFace] = []
        try run("SELECT face_id, volume_id, node_id, payload FROM faces WHERE \(condition);", values) {
            let uid = Self.uid($0, 1)
            guard let payload = openPayload($0, 3, uid: uid) else { return }
            faces.append(StoredFace(id: FaceID(rawValue: sqlite3_column_int64($0, 0)), uid: uid, box: payload.box))
        }
        return faces
    }

    /// Replaces the name and the birth date. Empty details remove both.
    public func setDetails(_ details: FacePersonDetails, of person: FacePersonID) throws {
        try connection.withLock { try transaction { try writeDetails(details, of: person) } }
    }

    public func setHidden(_ isHidden: Bool, person: FacePersonID) throws {
        try connection.withLock {
            try run(
                """
                INSERT INTO face_persons(person_id, is_hidden) VALUES(?,?)
                ON CONFLICT(person_id) DO UPDATE SET is_hidden=excluded.is_hidden;
                """, [.integer(person.rawValue), .integer(isHidden ? 1 : 0)])
        }
    }

    /// Moves every face of `source` to `target`. The name and the birth date of `target` win; what it lacks comes from
    /// `source`.
    public func merge(_ source: FacePersonID, into target: FacePersonID) throws {
        guard source != target else { return }
        try moveFaces {
            var details = try readDetails(of: target)
            let other = try readDetails(of: source)
            details.name = details.name ?? other.name
            details.birthDate = details.birthDate ?? other.birthDate
            if details != FacePersonDetails() { try writeDetails(details, of: target) }
            try run(
                "UPDATE faces SET person_id=? WHERE person_id=?;",
                [.integer(target.rawValue), .integer(source.rawValue)])
            try run("DELETE FROM face_persons WHERE person_id=?;", [.integer(source.rawValue)])
        }
    }

    /// Takes one face out of its group. The face starts a new group.
    public func separate(_ face: FaceID) throws {
        try moveFaces {
            try run(
                "UPDATE faces SET person_id=? WHERE face_id=?;",
                [.integer(FacePersonID.new().rawValue), .integer(face.rawValue)])
        }
    }

    /// Runs `body` in one transaction and drops the groups in memory, which do not follow it.
    private func moveFaces(_ body: () throws -> Void) throws {
        try connection.withLock {
            groups = nil
            try transaction(body)
        }
    }

    private func readDetails(of person: FacePersonID) throws -> FacePersonDetails {
        var details = FacePersonDetails()
        try run("SELECT details FROM face_persons WHERE person_id=?;", [.integer(person.rawValue)]) {
            guard let sealed = Self.blob($0, 0) else { return }
            guard let opened = openDetails(sealed, of: person) else { throw FaceStoreError.unavailable }
            details = opened
        }
        return details
    }

    private func writeDetails(_ details: FacePersonDetails, of person: FacePersonID) throws {
        let sealed =
            details == FacePersonDetails()
            ? nil : try cipher.seal(JSONEncoder().encode(details), context: context(of: person))
        try run(
            """
            INSERT INTO face_persons(person_id, details, is_hidden) VALUES(?,?,0)
            ON CONFLICT(person_id) DO UPDATE SET details=excluded.details;
            """, [.integer(person.rawValue), .blob(sealed)])
    }

    // MARK: - Sealing

    private func context(of uid: PhotoUID) -> MLDerivedDataCipherContext {
        MLDerivedDataCipherContext(accountIdentifier: accountIdentifier, uid: uid, artifactNamespace: "face")
    }

    private func context(of person: FacePersonID) -> MLDerivedDataCipherContext {
        MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier,
            uid: PhotoUID(volumeID: "", nodeID: String(person.rawValue)), artifactNamespace: "face-person")
    }

    /// Four little-endian doubles for the box, then the vector in half precision.
    private func seal(_ payload: FacePayload, uid: PhotoUID) throws -> Data {
        var data = Data()
        for side in [payload.box.x, payload.box.y, payload.box.width, payload.box.height] {
            withUnsafeBytes(of: side.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(MLFloat16Codec.encodeLittleEndian(payload.vector))
        return try cipher.seal(data, context: context(of: uid))
    }

    /// Nil when the row is damaged. It still counts in `faceCount`. The next analysis of its photo replaces it.
    private func openPayload(_ statement: OpaquePointer, _ column: Int32, uid: PhotoUID) -> FacePayload? {
        guard let sealed = Self.blob(statement, column),
            let data = try? cipher.open(sealed, context: context(of: uid)), let payload = Self.payload(from: data)
        else {
            PhotoDiagnostics.shared.increment("ml.faces.unreadable")
            return nil
        }
        return payload
    }

    private static func payload(from data: Data) -> FacePayload? {
        guard data.count >= 32 else { return nil }
        return data.withUnsafeBytes { bytes in
            let sides = (0..<4).map {
                Double(bitPattern: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self)))
            }
            guard let box = try? MLNormalizedRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3]) else {
                return nil
            }
            var vector: ContiguousArray<Float32> = []
            MLFloat16Codec.decodeLittleEndian(UnsafeRawBufferPointer(rebasing: bytes[32...]), into: &vector)
            return FacePayload(box: box, vector: vector)
        }
    }

    private func openDetails(_ sealed: Data, of person: FacePersonID) -> FacePersonDetails? {
        guard let data = try? cipher.open(sealed, context: context(of: person)) else { return nil }
        return try? JSONDecoder().decode(FacePersonDetails.self, from: data)
    }

    // MARK: - SQLite

    private enum Value {
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data?)
    }

    private static func values(of uid: PhotoUID) -> [Value] { [.text(uid.volumeID), .text(uid.nodeID)] }

    private static func values(of version: FaceAnalysisVersion) -> [Value] {
        [.text(version.detectorRevision), .text(version.model.identifier), .integer(Int64(version.model.version))]
    }

    /// Call inside `withLock`.
    private func transaction(_ body: () throws -> Void) throws {
        var failure: (any Error)?
        let committed = connection.immediateTransaction {
            do {
                try body()
                return true
            } catch {
                failure = error
                return false
            }
        }
        guard committed else { throw failure ?? FaceStoreError.unavailable }
    }

    /// Call inside `withLock`. Runs one statement to its end and calls `row` for each result row.
    private func run(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        guard let statement = connection.prepare(sql) else { throw FaceStoreError.unavailable }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .integer(let integer):
                try connection.requireReadableBinding(resultCode: sqlite3_bind_int64(statement, index, integer))
            case .real(let real):
                try connection.requireReadableBinding(resultCode: sqlite3_bind_double(statement, index, real))
            case .text(let text): try connection.bindText(statement, index, text)
            case .blob(let data): try connection.bindBlob(statement, index, data)
            }
        }
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            try row(statement)
            step = sqlite3_step(statement)
        }
        guard connection.requireOperationalRecordingSQLiteError(step == SQLITE_DONE) else {
            throw FaceStoreError.unavailable
        }
    }

    private static func person(_ statement: OpaquePointer, _ column: Int32) -> FacePersonID {
        FacePersonID(rawValue: sqlite3_column_int64(statement, column))
    }

    /// Reads a photo ID from two columns that start at `column`.
    private static func uid(_ statement: OpaquePointer, _ column: Int32) -> PhotoUID {
        PhotoUID(
            volumeID: String(cString: sqlite3_column_text(statement, column)),
            nodeID: String(cString: sqlite3_column_text(statement, column + 1)))
    }

    private static func blob(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        sqlite3_column_blob(statement, column).map {
            Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, column)))
        }
    }
}

extension MLNormalizedRect {
    /// The area that both boxes share, divided by the area that they cover together.
    func overlap(with other: MLNormalizedRect) -> Double {
        let shared =
            max(0, min(x + width, other.x + other.width) - max(x, other.x))
            * max(0, min(y + height, other.y + other.height) - max(y, other.y))
        let covered = width * height + other.width * other.height - shared
        return covered > 0 ? shared / covered : 0
    }
}
