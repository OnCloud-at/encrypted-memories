import Foundation
import PhotosCore
import SQLite3

public struct FaceID: RawRepresentable, Hashable, Sendable, Codable {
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

    public enum Age: Equatable, Sendable {
        case months(Int)
        case years(Int)
    }

    /// Completed months until the second birthday, then completed years.
    public func age(at date: Date, in timeZone: TimeZone) -> Age? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = DateComponents(year: year, month: month, day: day)
        guard day.isValidDate(in: calendar), let birth = calendar.date(from: day), birth <= date else { return nil }
        let age = calendar.dateComponents([.year, .month], from: birth, to: date)
        guard let years = age.year, let months = age.month else { return nil }
        return years < 2 ? .months(years * 12 + months) : .years(years)
    }
}

/// What the user entered about a person.
public struct FacePersonDetails: Hashable, Sendable, Codable {
    public var name: String?
    public var birthDate: FaceBirthDate?
    public var contactIdentifier: String?
    public var coverID: FaceID?
    fileprivate var hidden: Bool?

    public init(
        name: String? = nil, birthDate: FaceBirthDate? = nil, contactIdentifier: String? = nil, coverID: FaceID? = nil
    ) {
        self.contactIdentifier = contactIdentifier
        self.coverID = coverID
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
    public let photoCount: Int
    /// The chosen face or the one with the best capture quality. Nil without a face, or when the face does not open.
    public let cover: StoredFace?
}

/// One face of a photo and the person that it belongs to.
public struct FaceInPhoto: Hashable, Sendable {
    public let face: StoredFace
    public let person: FacePersonID
    public let details: FacePersonDetails
}

public enum FaceStoreError: Error, Equatable {
    case unavailable
    case invalidFace
    case changed
    case choiceRequired
    case incompatibleDetails
}

/// One short-lived inverse, kept by the caller only while undo is available.
public struct PersonCorrection: Sendable {
    public let person: FacePersonID
    fileprivate let id = UUID()
    fileprivate var newConstraints = Set<Int64>()
    fileprivate var originals: [FacePersonID: Original] = [:]
    fileprivate var moved: [FacePersonID: [Int64]] = [:]
}

private struct Original: Sendable {
    var sealed: Data?
}

/// The faces and people of one account, on this device only. Face boxes, face vectors and names are sealed. Photo IDs,
/// capture quality and group links are not.
///
/// An analysis replaces all faces of a photo in one transaction. A new face takes the ID and the person of the old face
/// at the same place, so names survive a new detector and a new model. Only a merge or the person who uses the app
/// removes a name. To delete everything, close the store and remove its files.
package final class SQLiteFaceStore: @unchecked Sendable {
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
        CREATE INDEX faces_person ON faces(person_id, quality, volume_id, node_id);
        CREATE TABLE face_persons(
          person_id INTEGER PRIMARY KEY,
          details   BLOB NOT NULL
        );
        CREATE TABLE face_constraints(
          face_id INTEGER PRIMARY KEY,
          volume_id TEXT NOT NULL,
          node_id TEXT NOT NULL,
          person_id INTEGER NOT NULL,
          payload BLOB NOT NULL
        );
        CREATE INDEX constraints_photo ON face_constraints(volume_id, node_id);
        CREATE INDEX constraints_person ON face_constraints(person_id);
        """
    private static let version = SQLiteUserVersion(version: 1)

    private struct FacePayload {
        let box: MLNormalizedRect
        let vector: ContiguousArray<Float32>
    }

    /// An edit invalidates the previous undo. Background analysis does not.
    private var lastEdit: UUID?
    private let connection: SQLiteStoreConnection
    private let accountIdentifier: String
    private let cipher: any MLDerivedDataCipher
    /// Loaded by the first write of a pass. Nil after every change that it does not follow.
    private struct Sample {
        let version: FaceAnalysisVersion
        var value: FaceGroups
        var pending: [FacePersonID] = []
        var remaining = maximumLoadedFaces
    }
    private var groups: Sample?

    /// Nil when the file cannot be opened or has another schema. Such a file stays in place.
    package init?(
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

    package func close() { connection.close() }

    // MARK: - Analysis

    /// The analysed photos: all of them, or only those with this version.
    public func analyzedPhotos(version: FaceAnalysisVersion? = nil) throws -> Set<PhotoUID> {
        try connection.withLock {
            var sql = "SELECT volume_id, node_id FROM face_photos"
            var values: [Value] = []
            if let version {
                sql += " WHERE detector_revision=? AND model_identifier=? AND model_version=?"
                values = Self.values(of: version)
            } else {
                // A missing marker must not leave the faces or their corrections behind.
                sql +=
                    " UNION ALL SELECT volume_id, node_id FROM faces UNION ALL SELECT volume_id, node_id FROM face_constraints"
            }
            var uids: Set<PhotoUID> = []
            try run(sql, values) { uids.insert(Self.uid($0, 0)) }
            return uids
        }
    }

    /// Nil until the group sample is ready. A commit returns how many photos have unreadable corrections.
    package func writeBatch(_ analyses: [FaceAnalysis], version: FaceAnalysisVersion) throws -> Int? {
        try connection.withLock {
            if groups?.version != version { groups = nil }
            let hasFaces = analyses.contains { !$0.faces.isEmpty }
            var sample =
                groups ?? Sample(version: version, value: FaceGroups(dimension: version.model.embeddingDimension))
            let start = groups == nil
            groups = nil
            if hasFaces {
                try loadGroups(&sample, start: start)
                if !sample.pending.isEmpty {
                    groups = sample
                    return nil
                }
            }
            var deferred = 0
            try transaction {
                for analysis in analyses {
                    do {
                        try replaceFaces(of: analysis, version: version, groups: &sample.value)
                    } catch is UnreadableCorrection { deferred += 1 }
                }
            }
            if hasFaces || !start { groups = sample }
            return deferred
        }
    }

    /// One removal batch. Names stay.
    func removePhotos(_ uids: Set<PhotoUID>) throws {
        try changeMembership {
            for uid in uids {
                try run("DELETE FROM face_constraints WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
                try run("DELETE FROM faces WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
                try run("DELETE FROM face_photos WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
            }
        }
    }

    /// Frees the groups that a pass keeps in memory.
    public func releaseMemory() { connection.withLock { groups = nil } }

    private struct UnreadableCorrection: Error {}

    private func replaceFaces(
        of analysis: FaceAnalysis, version: FaceAnalysisVersion, groups: inout FaceGroups
    ) throws {
        var old: [(id: Int64, person: FacePersonID, box: MLNormalizedRect)] = []
        // A manual assignment outlives a missed detection. Never attach an unproven replacement to a
        // corrected group. An unreadable constraint keeps the photo pending instead of guessing.
        var corrected = Set<Int64>()
        let args = Self.values(of: analysis.uid)
        if !analysis.faces.isEmpty {
            try run("SELECT face_id, person_id, payload FROM face_constraints WHERE volume_id=? AND node_id=?;", args) {
                guard let payload = openPayload($0, 2, uid: analysis.uid) else { throw UnreadableCorrection() }
                let id = sqlite3_column_int64($0, 0)
                corrected.insert(id)
                old.append((id, Self.person($0, 1), payload.box))
            }
            try run("SELECT face_id, person_id, payload FROM faces WHERE volume_id=? AND node_id=?;", args) {
                let id = sqlite3_column_int64($0, 0)
                if !corrected.contains(id), let payload = openPayload($0, 2, uid: analysis.uid) {
                    old.append((id, Self.person($0, 1), payload.box))
                }
            }
        }
        try run("DELETE FROM faces WHERE volume_id=? AND node_id=?;", Self.values(of: analysis.uid))

        var taken: Set<FacePersonID> = []
        var added: [(face: DetectedFace, vector: ContiguousArray<Float32>)] = []
        for face in analysis.faces {
            guard face.vector.count == version.model.embeddingDimension,
                face.quality.isFinite, let vector = MLVectorNormalization.normalized(face.vector)
            else { throw FaceStoreError.invalidFace }
            let matches = old.indices.filter { old[$0].box.overlap(with: face.box) >= Self.sameFaceOverlap }
            guard matches.count == 1, let same = matches.first,
                analysis.faces.count(where: { old[same].box.overlap(with: $0.box) >= Self.sameFaceOverlap }) == 1
            else {
                added.append((face, vector))
                continue
            }
            let match = old.remove(at: same)
            taken.insert(match.person)
            groups.add(vector, to: match.person)
            try insert(face, vector, of: analysis.uid, id: match.id, person: match.person)
        }
        let unresolved = old.contains { corrected.contains($0.id) }
        for (face, vector) in added {
            let person = unresolved ? FacePersonID.new() : groups.bestMatch(for: vector, excluding: taken) ?? .new()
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

    /// Select only current groups, named and large ones first. Read the best faces in small batches so
    /// people edits can interrupt a cold start. A membership change discards even a partially loaded sample.
    private func loadGroups(_ sample: inout Sample, start: Bool) throws {
        let version = Self.values(of: sample.version)
        if start {
            try run(
                """
                SELECT person_id FROM faces JOIN face_photos USING(volume_id, node_id)
                WHERE detector_revision=? AND model_identifier=? AND model_version=?
                GROUP BY person_id ORDER BY person_id IN (SELECT person_id FROM face_persons) DESC,
                    COUNT(*) DESC, person_id LIMIT ?;
                """, version + [.integer(Int64(FaceGroups.maximumGroups))]
            ) { sample.pending.append(Self.person($0, 0)) }
            sample.pending.reverse()
        }
        var damaged: [PhotoUID] = []
        for _ in 0..<64 {
            guard let person = sample.pending.popLast() else { break }
            let limit = min(Self.facesPerGroup, sample.remaining)
            try run(
                """
                SELECT volume_id, node_id, payload FROM faces JOIN face_photos USING(volume_id, node_id)
                WHERE person_id=? AND detector_revision=? AND model_identifier=? AND model_version=?
                ORDER BY quality DESC LIMIT ?;
                """, [.integer(person.rawValue)] + version + [.integer(Int64(limit))]
            ) {
                sample.remaining -= 1
                let uid = Self.uid($0, 0)
                guard let payload = openPayload($0, 2, uid: uid),
                    payload.vector.count == sample.version.model.embeddingDimension
                else {
                    damaged.append(uid)
                    return
                }
                sample.value.add(payload.vector, to: person)
            }
            if sample.remaining == 0 {
                sample.pending.removeAll()
                break
            }
        }
        for uid in damaged {
            try run(
                "UPDATE face_photos SET detector_revision='' WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
        }
    }

    // MARK: - People

    private struct EnteredPerson {
        let details: FacePersonDetails?
        var isHidden: Bool { details == nil || details?.hidden == true }
    }

    /// Every person with a name, a birth date or a hidden mark. `details` is nil when it does not open.
    private func enteredPersons(matching id: FacePersonID? = nil) throws -> [FacePersonID: EnteredPerson] {
        var persons: [FacePersonID: EnteredPerson] = [:]
        let condition = id == nil ? "" : " WHERE person_id=?"
        try run("SELECT person_id, details FROM face_persons" + condition, id.map { [.integer($0.rawValue)] } ?? []) {
            let (id, sealed) = (Self.person($0, 0), Self.blob($0, 1))
            persons[id] = EnteredPerson(details: sealed.flatMap { openDetails($0, of: id) })
        }
        return persons
    }

    package static let minimumPhotos = 3

    /// A manual merge can put two faces from the same photo in one group. Count the photo once.
    /// Keep hidden people for the hidden list and names without photos for the name picker.
    package func persons(
        minimumPhotos: Int = SQLiteFaceStore.minimumPhotos, in library: Set<PhotoUID>? = nil,
        matching id: FacePersonID? = nil
    ) throws -> [FacePerson] {
        try connection.withLock {
            var entered = try enteredPersons(matching: id)
            var persons: [FacePerson] = []
            var current: FacePersonID?
            var photos = Set<PhotoUID>()
            var coverID: Int64?
            func append(_ id: FacePersonID) throws {
                let row = entered.removeValue(forKey: id)
                let details = row?.details ?? FacePersonDetails()
                let unreadable = row != nil && row?.details == nil
                let hidden = row?.isHidden ?? false
                guard photos.count >= minimumPhotos || details.name != nil || hidden else { return }
                let cover = try coverID.flatMap { try faces(where: "face_id=?", [.integer($0)]).first }
                persons.append(
                    FacePerson(
                        id: id, details: details, areDetailsUnreadable: unreadable, isHidden: hidden,
                        photoCount: photos.count, cover: cover))
            }
            // Scan the person index backwards, best face first. Open only one payload per listed person.
            let condition = id == nil ? "" : " WHERE person_id=?"
            try run(
                "SELECT person_id, face_id, volume_id, node_id FROM faces" + condition
                    + " ORDER BY person_id DESC, quality DESC;", id.map { [.integer($0.rawValue)] } ?? []
            ) {
                let uid = Self.uid($0, 2)
                guard library?.contains(uid) != false else { return }
                let id = Self.person($0, 0)
                if id != current {
                    if let current { try append(current) }
                    current = id
                    photos = []
                    coverID = nil
                }
                photos.insert(uid)
                let face = sqlite3_column_int64($0, 1)
                if coverID == nil || entered[id]?.details?.coverID?.rawValue == face { coverID = face }
            }
            if let current { try append(current) }
            photos.removeAll()
            coverID = nil
            for id in Array(entered.keys) { try append(id) }
            return persons.sorted {
                if $0.photoCount != $1.photoCount { return $0.photoCount > $1.photoCount }
                return $0.id.rawValue < $1.id.rawValue
            }
        }
    }

    private func photoIDs(of person: FacePersonID) throws -> Set<PhotoUID> {
        var photos = Set<PhotoUID>()
        try run("SELECT volume_id, node_id FROM faces WHERE person_id=?;", [.integer(person.rawValue)]) {
            photos.insert(Self.uid($0, 0))
        }
        return photos
    }

    /// The faces of a person, best capture quality first.
    public func faces(of person: FacePersonID) throws -> [StoredFace] {
        try connection.withLock {
            try faces(where: "person_id=? ORDER BY quality DESC", [.integer(person.rawValue)])
        }
    }

    /// One representative per person. Compare only embeddings from the same model revision.
    public func mergeCandidates(for person: FacePerson, among people: [FacePerson]) throws -> [FacePerson] {
        try connection.withLock {
            let candidates = people.filter { !$0.isHidden && $0.id != person.id && $0.photoCount > 0 }
            func vector(_ person: FacePerson) throws -> (String, Int64, ContiguousArray<Float>)? {
                guard let face = person.cover else { return nil }
                var result: (String, Int64, ContiguousArray<Float>)?
                try run(
                    """
                    SELECT model_identifier, model_version, payload FROM faces JOIN face_photos USING(volume_id,node_id)
                    WHERE face_id=? AND person_id=?;
                    """, [.integer(face.id.rawValue), .integer(person.id.rawValue)]
                ) {
                    if let payload = openPayload($0, 2, uid: face.uid) {
                        result = (
                            String(cString: sqlite3_column_text($0, 0)), sqlite3_column_int64($0, 1), payload.vector
                        )
                    }
                }
                return result
            }
            guard let (model, version, reference) = try vector(person) else { return candidates }
            return try candidates.map { candidate -> (FacePerson, Float) in
                guard let (key, revision, other) = try vector(candidate),
                    key == model, revision == version, reference.count == other.count
                else { return (candidate, -.infinity) }
                let score = zip(reference, other).reduce(Float.zero) { $0 + $1.0 * $1.1 }
                return (candidate, score)
            }.sorted { $0.1 > $1.1 }.map(\.0)
        }
    }

    /// Photo info includes small groups but never hidden people.
    public func faces(in uid: PhotoUID) throws -> [FaceInPhoto] {
        try connection.withLock {
            var result: [FaceInPhoto] = []
            try run(
                """
                SELECT face_id, person_id, payload, details FROM faces LEFT JOIN face_persons USING(person_id)
                WHERE volume_id=? AND node_id=?;
                """, Self.values(of: uid)
            ) {
                guard let payload = openPayload($0, 2, uid: uid) else { return }
                let id = Self.person($0, 1)
                let face = StoredFace(id: FaceID(rawValue: sqlite3_column_int64($0, 0)), uid: uid, box: payload.box)
                var details = FacePersonDetails()
                if let sealed = Self.blob($0, 3) {
                    guard let value = openDetails(sealed, of: id), value.hidden != true else { return }
                    details = value
                }
                result.append(FaceInPhoto(face: face, person: id, details: details))
            }
            return result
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
                uids.formUnion(try photoIDs(of: id))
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

    /// Reject a vanished group and never overwrite a row that cannot be read.
    private func original(_ person: FacePersonID) throws -> Original {
        var row: Original?
        try run(
            """
            SELECT details FROM face_persons WHERE person_id=?
            UNION ALL SELECT NULL WHERE EXISTS(SELECT 1 FROM faces WHERE person_id=?) LIMIT 1;
            """, [.integer(person.rawValue), .integer(person.rawValue)]
        ) {
            row = Original(sealed: Self.blob($0, 0))
        }
        guard let row, row.sealed?.isEmpty != true else { throw FaceStoreError.unavailable }
        return row
    }

    func visiblePhotos(of id: FacePersonID, in library: Set<PhotoUID>) throws -> Set<PhotoUID> {
        try connection.withLock {
            guard try record(original(id), of: id).details.hidden != true else { return [] }
            return try photoIDs(of: id).intersection(library)
        }
    }

    @discardableResult
    func apply(_ edit: PersonEdit, in library: Set<PhotoUID>) throws -> PersonCorrection? {
        switch edit {
        case .update(let expected, let fields):
            if !fields.isEmpty { try update(expected, fields: fields, in: library) }
            return nil
        case .hide(let person, let hidden):
            return try setHidden(hidden, person: person, in: library)
        case .separate(let person, let photos):
            return try separate(photos, from: person, in: library)
        case .merge(let people, let winner, let choices):
            return try merge(people, winner: winner, choices: choices, in: library)
        case .undo(let correction):
            try undo(correction)
            return nil
        }
    }

    /// Keep extension fields separate from the values this version understands.
    private struct Record {
        var details = FacePersonDetails()
        var extra: [String: Any] = [:]
        var extendedBirthday: FaceBirthDate?
        var birthExtra: [String: Any] = [:]

        init(_ data: Data?) throws {
            guard let data else { return }
            details = try JSONDecoder().decode(FacePersonDetails.self, from: data)
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw FaceStoreError.unavailable
            }
            if let date = object["birthDate"] as? [String: Any] {
                birthExtra = date.filter { !["year", "month", "day"].contains($0.key) }
                if !birthExtra.isEmpty { extendedBirthday = details.birthDate }
            }
            for key in ["name", "birthDate", "coverID", "contactIdentifier", "hidden"] { object[key] = nil }
            extra = object
        }

        mutating func keepExtensions(from other: Record) throws {
            func unique(_ a: Any, _ b: Any) throws -> Any {
                // Foundation equality treats JSON true and 1 as the same number.
                guard
                    try JSONSerialization.data(withJSONObject: [a], options: .sortedKeys)
                        == JSONSerialization.data(withJSONObject: [b], options: .sortedKeys)
                else { throw FaceStoreError.incompatibleDetails }
                return a
            }
            if let date = other.extendedBirthday {
                guard extendedBirthday == nil || extendedBirthday == date else {
                    throw FaceStoreError.incompatibleDetails
                }
                extendedBirthday = date
            }
            try extra.merge(other.extra, uniquingKeysWith: unique)
            try birthExtra.merge(other.birthExtra, uniquingKeysWith: unique)
        }

        func encoded() throws -> Data? {
            guard var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(details)) as? [String: Any]
            else { throw FaceStoreError.unavailable }
            if let extendedBirthday {
                guard details.birthDate == extendedBirthday, let date = object["birthDate"] as? [String: Any] else {
                    throw FaceStoreError.incompatibleDetails
                }
                object["birthDate"] = date.merging(birthExtra) { known, _ in known }
            }
            object.merge(extra) { known, _ in known }
            return object.isEmpty ? nil : try JSONSerialization.data(withJSONObject: object)
        }
    }

    private func record(_ row: Original, of person: FacePersonID) throws -> Record {
        do { return try Record(row.sealed.map { try cipher.open($0, context: context(of: person)) }) } catch {
            throw FaceStoreError.unavailable
        }
    }

    private func write(_ value: Record, of person: FacePersonID) throws {
        let sealed = try value.encoded().map { try cipher.seal($0, context: context(of: person)) }
        try save(Original(sealed: sealed), for: person)
    }

    private func update(_ person: FacePerson, fields: [PersonField], in library: Set<PhotoUID>) throws {
        try connection.withLock {
            try transaction {
                var value = try record(original(person.id), of: person.id)
                guard !person.isHidden, value.details.hidden != true, !person.areDetailsUnreadable,
                    try !photoIDs(of: person.id).isDisjoint(with: library)
                else { throw FaceStoreError.unavailable }
                for field in fields {
                    if case .cover(let id?) = field {
                        let arguments: [Value] = [.integer(person.id.rawValue), .integer(id.rawValue)]
                        guard let face = try faces(where: "person_id=? AND face_id=?", arguments).first,
                            library.contains(face.uid)
                        else { throw FaceStoreError.invalidFace }
                    }
                    try field.apply(to: &value.details, expecting: person.details)
                }
                try write(value, of: person.id)
            }
            lastEdit = nil
        }
    }

    private func save(_ row: Original, for person: FacePersonID) throws {
        guard let sealed = row.sealed else {
            try run("DELETE FROM face_persons WHERE person_id=?;", [.integer(person.rawValue)])
            return
        }
        try run(
            "INSERT OR REPLACE INTO face_persons(person_id, details) VALUES(?,?);",
            [.integer(person.rawValue), .blob(sealed)])
    }

    private func setHidden(_ hidden: Bool, person: FacePerson, in library: Set<PhotoUID>) throws -> PersonCorrection {
        try correct(person.id) { change in
            let row = try original(person.id)
            var value = try record(row, of: person.id)
            guard (value.details.hidden ?? false) == person.isHidden, hidden != person.isHidden,
                try !photoIDs(of: person.id).isDisjoint(with: library)
            else { throw FaceStoreError.changed }
            change.originals[person.id] = row
            value.details.hidden = hidden ? true : nil
            try write(value, of: person.id)
        }
    }

    /// An explicit choice resolves conflicting values. A sole value always survives.
    private static func resolve<T: Hashable>(_ values: [T?], choice: T?) throws -> T? {
        let distinct = Set(values.compactMap { $0 })
        guard distinct.count > 1 else { return distinct.first }
        guard let choice, distinct.contains(choice) else { throw FaceStoreError.choiceRequired }
        return choice
    }

    func merge(
        _ people: [FacePerson], winner: FacePersonID, choices: FacePersonDetails?, in library: Set<PhotoUID>
    ) throws -> PersonCorrection {
        guard people.count > 1, Set(people.map(\.id)).count == people.count else { throw FaceStoreError.invalidFace }
        return try correct(winner) { change in
            var result = try Record(nil)
            var largest: (id: FacePersonID, count: Int)?
            for person in people {
                let id = person.id
                let row = try original(id)
                let value = try record(row, of: id)
                let count = try photoIDs(of: id).intersection(library).count
                guard !person.isHidden, value.details.hidden != true, !person.areDetailsUnreadable,
                    value.details == person.details,
                    count > 0 || (person.photoCount == 0 && value.details.name != nil)
                else { throw FaceStoreError.changed }
                if count > (largest?.count ?? 0) { largest = (id, count) }
                try result.keepExtensions(from: value)
                change.originals[id] = row
            }
            guard largest?.id == winner else { throw FaceStoreError.changed }
            let values = people.map(\.details)
            result.details = try FacePersonDetails(
                name: Self.resolve(values.map(\.name), choice: choices?.name),
                birthDate: Self.resolve(values.map(\.birthDate), choice: choices?.birthDate),
                contactIdentifier: Self.resolve(values.map(\.contactIdentifier), choice: choices?.contactIdentifier),
                coverID: Self.resolve(values.map(\.coverID), choice: choices?.coverID))
            try write(result, of: winner)
            for person in people where person.id != winner {
                try move(from: person.id, to: &change)
                try save(Original(), for: person.id)
            }
        }
    }

    func separate(
        _ photos: Set<PhotoUID>, from person: FacePerson, in library: Set<PhotoUID>
    ) throws -> PersonCorrection {
        guard !photos.isEmpty, photos.isSubset(of: library) else { throw FaceStoreError.invalidFace }
        return try correct(.new()) { change in
            let source = person.id
            let row = try original(source)
            var value = try record(row, of: source)
            guard !person.isHidden, value.details.hidden != true, value.details == person.details else {
                throw FaceStoreError.changed
            }
            for uid in photos { try move(from: source, photo: uid, to: &change) }
            if let cover = value.details.coverID, change.moved[source]?.contains(cover.rawValue) == true {
                change.originals[source] = row
                value.details.coverID = nil
                try write(value, of: source)
            }
        }
    }

    /// Remember the original sealed box for every corrected face, including a face missed on a later pass.
    private func move(from source: FacePersonID, photo: PhotoUID? = nil, to change: inout PersonCorrection) throws {
        let clause = " WHERE person_id=?" + (photo == nil ? "" : " AND volume_id=? AND node_id=?")
        let args = [Value.integer(source.rawValue)] + (photo.map(Self.values) ?? [])
        try run(
            "INSERT OR IGNORE INTO face_constraints SELECT face_id,volume_id,node_id,person_id,payload FROM faces"
                + clause + " RETURNING face_id;", args
        ) {
            change.newConstraints.insert(sqlite3_column_int64($0, 0))
        }
        let values = [Value.integer(change.person.rawValue)] + args
        var assigned = Set<Int64>()
        try run("UPDATE face_constraints SET person_id=?" + clause + " RETURNING face_id;", values) {
            let id = sqlite3_column_int64($0, 0)
            assigned.insert(id)
            change.moved[source, default: []].append(id)
        }
        var moved = false
        try run("UPDATE faces SET person_id=?" + clause + " RETURNING face_id;", values) {
            guard assigned.contains(sqlite3_column_int64($0, 0)) else { throw FaceStoreError.changed }
            moved = true
        }
        if photo != nil, !moved { throw FaceStoreError.invalidFace }
    }

    func undo(_ change: PersonCorrection) throws {
        try connection.withLock {
            guard lastEdit == change.id else { throw FaceStoreError.unavailable }
            groups = nil
            try transaction {
                for (person, row) in change.originals { try save(row, for: person) }
                for (source, ids) in change.moved {
                    for id in ids {
                        let args: [Value] = [.integer(source.rawValue), .integer(change.person.rawValue), .integer(id)]
                        try run("UPDATE faces SET person_id=? WHERE person_id=? AND face_id=?;", args)
                        if change.newConstraints.contains(id) {
                            try run("DELETE FROM face_constraints WHERE face_id=?;", [.integer(id)])
                        } else {
                            try run("UPDATE face_constraints SET person_id=? WHERE person_id=? AND face_id=?;", args)
                        }
                    }
                }
            }
            lastEdit = nil
        }
    }

    private func correct(
        _ person: FacePersonID, _ body: (inout PersonCorrection) throws -> Void
    ) throws -> PersonCorrection {
        var change = PersonCorrection(person: person)
        try changeMembership(edit: change.id) { try body(&change) }
        return change
    }

    private func changeMembership(edit: UUID? = nil, _ body: () throws -> Void) throws {
        try connection.withLock {
            groups = nil
            try transaction(body)
            if let edit { lastEdit = edit }
        }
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

    /// Nil when the row is damaged. It still counts in `photoCount`. The next analysis of its photo replaces it.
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
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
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
