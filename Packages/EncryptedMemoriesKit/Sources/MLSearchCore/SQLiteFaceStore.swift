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
    private let unitVector: ContiguousArray<Float32>?

    func normalized(for version: FaceAnalysisVersion) -> ContiguousArray<Float32>? {
        guard quality.isFinite, unitVector?.count == version.model.embeddingDimension else { return nil }
        return unitVector
    }

    public init(box: MLNormalizedRect, quality: Float, vector: ContiguousArray<Float32>) {
        self.box = box
        self.quality = quality
        unitVector = MLVectorNormalization.normalized(vector)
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
    fileprivate var prior: [FaceID: (FacePersonID, Bool)] = [:]
    fileprivate var restoresCachedMembers = false
    fileprivate var originals: [FacePersonID: Original] = [:]
}

private struct Original: Sendable {
    var sealed: Data?
}

/// The account's boxes, embeddings, assignments and person details are sealed. The group index, photo IDs,
/// capture quality and analysis versions are readable. Manual assignments survive a missed detection.
package final class SQLiteFaceStore: @unchecked Sendable {
    public static let databaseFileName = "ml-face-index-v1.sqlite"

    /// Two boxes show the same face when their intersection is at least this part of their union.
    static let sameFaceOverlap = 0.5
    /// Photos for each transaction of a removal, so other writes do not wait for a large one.
    static let photosPerRemoval = 500
    /// Limits for sampling existing groups, in descending capture quality.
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
        CREATE INDEX faces_person ON faces(person_id, face_id);
        CREATE INDEX faces_sample ON faces(quality, face_id);
        CREATE TABLE face_persons(
          person_id INTEGER PRIMARY KEY,
          details   BLOB NOT NULL
        );
        """
    private static let version = SQLiteUserVersion(version: 1)

    /// An empty vector keeps a manual assignment when the detector missed the face.
    private struct Member {
        let face: StoredFace
        var person: FacePersonID
        var decided: Bool
        let quality: Double
        var embedding: Data
        var vector: ContiguousArray<Float32> {
            var result: ContiguousArray<Float32> = []
            embedding.withUnsafeBytes { MLFloat16Codec.decodeLittleEndian($0, into: &result) }
            return result
        }
    }
    private static let facesPerPage = 500
    private static let columns = "face_id, person_id, volume_id, node_id, quality, payload"

    /// An edit invalidates the previous undo. Background analysis does not.
    private var lastEdit: UUID?
    private let connection: SQLiteStoreConnection
    private let accountIdentifier: String
    private let cipher: any MLDerivedDataCipher
    /// Loaded by the first write of a pass. Nil after every change that it does not follow.
    private struct Sample {
        let version: FaceAnalysisVersion
        var value: FaceGroups
        var cursor: (Double, Int64)? = (.infinity, .max)
        var counts: [FacePersonID: Int] = [:]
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

    /// Includes faces without a marker. A cursor only advances after the caller commits this page.
    func photoPage(after cursor: PhotoUID?) throws -> (ids: Set<PhotoUID>, next: PhotoUID?) {
        try connection.withLock {
            let suffix = cursor == nil ? "" : " WHERE (volume_id,node_id) > (?,?)"
            let args = cursor.map(Self.values) ?? []
            var ids: [PhotoUID] = []
            let select = "SELECT volume_id,node_id FROM "
            try run(
                select + "face_photos" + suffix + " UNION ALL " + select + "faces" + suffix
                    + " ORDER BY 1,2 LIMIT ?;", args + args + [.integer(Int64(Self.photosPerRemoval))]
            ) {
                ids.append(Self.uid($0, 0))
            }
            return (Set(ids), ids.count < Self.photosPerRemoval ? nil : ids.last)
        }
    }

    /// Check only a bounded slice of the current inventory, including every face behind a marker.
    func current(_ photos: ArraySlice<PhotoUID>, version: FaceAnalysisVersion) throws -> Set<PhotoUID> {
        guard !photos.isEmpty else { return [] }
        return try connection.withLock {
            var current = Set<PhotoUID>()
            var damaged = Set<PhotoUID>()
            let pairs = Array(repeating: "(?,?)", count: photos.count).joined(separator: ",")
            try run(
                """
                WITH input(volume_id,node_id) AS (VALUES \(pairs))
                SELECT \(Self.columns) FROM input JOIN face_photos USING(volume_id,node_id)
                LEFT JOIN faces USING(volume_id,node_id)
                WHERE detector_revision=? AND model_identifier=? AND model_version=?;
                """, photos.flatMap(Self.values) + Self.values(of: version)
            ) {
                let uid = Self.uid($0, 2)
                current.insert(uid)
                if sqlite3_column_type($0, 0) != SQLITE_NULL && member($0) == nil { damaged.insert(uid) }
            }
            return current.subtracting(damaged)
        }
    }

    /// Nil while sampling groups. A commit reports photos deferred because a face could not be verified.
    package func writeBatch(_ analyses: [FaceAnalysis], version: FaceAnalysisVersion) throws -> [PhotoUID]? {
        try connection.withLock {
            if groups?.version != version { groups = nil }
            var sample =
                groups ?? Sample(version: version, value: FaceGroups(dimension: version.model.embeddingDimension))
            groups = nil
            // Before starting a cold sample, check that at least one photo can take a new assignment.
            let needsGroups = try analyses.contains {
                try !$0.faces.isEmpty && (sample.cursor?.0 != .infinity || priorFaces($0.uid) != nil)
            }
            if needsGroups, try !loadGroups(&sample) {
                groups = sample
                return nil
            }
            var deferred: [PhotoUID] = []
            try transaction {
                for item in analyses {
                    if let prior = try priorFaces(item.uid) {
                        try replace(item, prior: prior, version: version, groups: &sample.value)
                    } else {
                        deferred.append(item.uid)
                    }
                }
            }
            groups = sample
            return deferred
        }
    }

    /// One removal batch. Names stay.
    func removePhotos(_ uids: Set<PhotoUID>) throws {
        try connection.withLock {
            try transaction {
                for uid in uids {
                    try run("DELETE FROM faces WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
                    try run("DELETE FROM face_photos WHERE volume_id=? AND node_id=?;", Self.values(of: uid))
                }
            }
            groups = nil
        }
    }

    /// Frees the groups that a pass keeps in memory.
    public func releaseMemory() { connection.withLock { groups = nil } }

    private func priorFaces(_ uid: PhotoUID) throws -> [Member]? {
        var old: [Member]? = []
        try run("SELECT " + Self.columns + " FROM faces WHERE volume_id=? AND node_id=?", Self.values(of: uid)) {
            if let row = member($0, requireIndex: false) { old?.append(row) } else { old = nil }
        }
        return old
    }

    private func replace(
        _ analysis: FaceAnalysis, prior old: [Member], version: FaceAnalysisVersion, groups: inout FaceGroups
    ) throws {
        let matches = analysis.faces.map { face in
            old.filter { $0.face.box.overlap(with: face.box) >= Self.sameFaceOverlap }
        }
        let replacements: [Member?] = matches.map { options in
            guard options.count == 1, let row = options.first,
                matches.count(where: { $0.contains { $0.face.id == row.face.id } }) == 1
            else { return nil }
            return row
        }
        let matched = Set(replacements.compactMap { $0?.face.id })
        var taken = Set(replacements.compactMap { $0?.person })
        var ambiguous = false
        for var row in old where !matched.contains(row.face.id) {
            if row.decided {
                ambiguous = true
                row.embedding = Data()
                try save(row)
            } else {
                try run("DELETE FROM faces WHERE face_id=?", [.integer(row.face.id.rawValue)])
            }
        }
        for (face, prior) in zip(analysis.faces, replacements) {
            guard let vector = face.normalized(for: version) else { throw FaceStoreError.invalidFace }
            if ambiguous && prior == nil { continue }
            let person = prior?.person ?? groups.bestMatch(for: vector, excluding: taken) ?? .new()
            taken.insert(person)
            groups.add(vector, to: person)
            let id = prior?.face.id ?? FaceID(rawValue: .random(in: 1...Int64.max))
            try save(
                Member(
                    face: StoredFace(id: id, uid: analysis.uid, box: face.box), person: person,
                    decided: prior?.decided ?? false, quality: Double(face.quality),
                    embedding: MLFloat16Codec.encodeLittleEndian(vector)))
        }
        try run(
            "INSERT OR REPLACE INTO face_photos VALUES(?,?,?,?,?);",
            Self.values(of: analysis.uid) + Self.values(of: version))
    }

    /// Walk the quality index instead of sorting the entire library. Empty vectors are retained decisions only.
    private func loadGroups(_ sample: inout Sample) throws -> Bool {
        guard let (quality, id) = sample.cursor else { return true }
        var count = 0
        try run(
            """
            SELECT \(Self.columns), detector_revision,model_identifier,model_version FROM faces
            LEFT JOIN face_photos USING(volume_id,node_id) WHERE (quality,face_id)<(?,?)
            ORDER BY quality DESC,face_id DESC LIMIT 64
            """, [.real(quality), .integer(id)]
        ) {
            count += 1
            sample.cursor = (sqlite3_column_double($0, 4), sqlite3_column_int64($0, 0))
            guard sample.remaining > 0, let detector = sqlite3_column_text($0, 6),
                String(cString: detector) == sample.version.detectorRevision,
                String(cString: sqlite3_column_text($0, 7)) == sample.version.model.identifier,
                sqlite3_column_int64($0, 8) == sample.version.model.version,
                let row = member($0), row.embedding.count == 2 * sample.version.model.embeddingDimension,
                sample.counts[row.person, default: 0] < Self.facesPerGroup
            else { return }
            sample.counts[row.person, default: 0] += 1
            sample.remaining -= 1
            sample.value.add(row.vector, to: row.person)
        }
        if count < 64 || sample.remaining == 0 { sample.cursor = nil }
        return sample.cursor == nil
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
            let (id, sealed) = (FacePersonID(rawValue: sqlite3_column_int64($0, 0)), Self.blob($0, 1))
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
        var entered = try connection.withLock { try enteredPersons(matching: id) }
        var result: [FacePerson] = []
        var current: FacePersonID?
        var photos = Set<PhotoUID>()
        var cover: StoredFace?
        var quality = -Double.infinity
        func append(_ id: FacePersonID) {
            let row = entered.removeValue(forKey: id)
            let details = row?.details ?? FacePersonDetails()
            guard photos.count >= minimumPhotos || details.name != nil || row?.isHidden == true else { return }
            result.append(
                FacePerson(
                    id: id, details: details, areDetailsUnreadable: row != nil && row?.details == nil,
                    isHidden: row?.isHidden ?? false, photoCount: photos.count, cover: cover))
        }
        try pages(of: id) { page in
            for row in page where library?.contains(row.face.uid) != false {
                if current != row.person {
                    if let current { append(current) }
                    current = row.person
                    photos.removeAll(keepingCapacity: true)
                    cover = nil
                    quality = -.infinity
                }
                photos.insert(row.face.uid)
                let priority = row.face.id == entered[row.person]?.details?.coverID ? Double.infinity : row.quality
                if priority > quality {
                    cover = row.face
                    quality = priority
                }
            }
        }
        if let current { append(current) }
        photos.removeAll()
        cover = nil
        for id in Array(entered.keys) { append(id) }
        return result.sorted {
            if $0.photoCount != $1.photoCount { return $0.photoCount > $1.photoCount }
            return $0.id.rawValue < $1.id.rawValue
        }
    }

    /// Reads release the lock after each page. Edits already hold it for the whole transaction.
    private func pages(of id: FacePersonID?, editing: Bool = false, _ visit: ([Member]) throws -> Void) throws {
        var person = id?.rawValue ?? 0
        var face: Int64 = 0
        // A noninteger group cannot advance the grouped cursor or serve as membership evidence.
        let condition =
            id == nil
            ? "(person_id,face_id)>(?,?) AND typeof(person_id)='integer'"
            : "person_id=? AND face_id>?"
        var count = 0
        func read() throws -> [Member] {
            var rows: [Member] = []
            count = 0
            try run(
                "SELECT \(Self.columns) FROM faces WHERE \(condition) ORDER BY person_id,face_id LIMIT ?",
                [.integer(person), .integer(face), .integer(Int64(Self.facesPerPage))]
            ) {
                count += 1
                person = sqlite3_column_int64($0, 1)
                face = sqlite3_column_int64($0, 0)
                if let row = member($0) { rows.append(row) }
            }
            return rows
        }
        repeat {
            try Task.checkCancellation()
            try visit(editing ? read() : connection.withLock(read))
        } while count == Self.facesPerPage
    }

    private func photoIDs(of id: FacePersonID, editing: Bool = false) throws -> Set<PhotoUID> {
        var photos = Set<PhotoUID>()
        try pages(of: id, editing: editing) { photos.formUnion($0.lazy.map(\.face.uid)) }
        return photos
    }

    /// One representative per person. Compare only embeddings from the same model revision.
    public func mergeCandidates(for person: FacePerson, among people: [FacePerson]) throws -> [FacePerson] {
        guard let person = people.first(where: { $0.id == person.id && !$0.isHidden && $0.photoCount > 0 })
        else { throw FaceStoreError.changed }
        let candidates = people.filter { !$0.isHidden && $0.id != person.id && $0.photoCount > 0 }
        func vector(_ person: FacePerson) throws -> (String, Int64, ContiguousArray<Float>)? {
            guard let face = person.cover else { return nil }
            try Task.checkCancellation()
            return try connection.withLock {
                var result: (String, Int64, ContiguousArray<Float>)?
                try run(
                    """
                    SELECT \(Self.columns), model_identifier, model_version FROM faces JOIN face_photos USING(volume_id,node_id)
                    WHERE face_id=? AND person_id=?;
                    """, [.integer(face.id.rawValue), .integer(person.id.rawValue)]
                ) {
                    if let row = member($0), row.face.uid == face.uid, !row.embedding.isEmpty {
                        result = (
                            String(cString: sqlite3_column_text($0, 6)), sqlite3_column_int64($0, 7), row.vector
                        )
                    }
                }
                return result
            }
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

    /// Photo info includes small groups but never hidden people.
    public func faces(in uid: PhotoUID) throws -> [FaceInPhoto] {
        try connection.withLock {
            var result: [FaceInPhoto] = []
            try run(
                """
                SELECT \(Self.columns), details FROM faces LEFT JOIN face_persons USING(person_id)
                WHERE volume_id=? AND node_id=?;
                """, Self.values(of: uid)
            ) {
                guard let row = member($0) else { return }
                let id = row.person
                var details = FacePersonDetails()
                if let sealed = Self.blob($0, 6) {
                    guard let value = openDetails(sealed, of: id), value.hidden != true else { return }
                    details = value
                }
                result.append(FaceInPhoto(face: row.face, person: id, details: details))
            }
            return result
        }
    }

    /// The photos of every person whose name has, for each word of `text`, a word that starts with it. Hidden people
    /// stay out.
    public func photos(ofPeopleNamed text: String) throws -> Set<PhotoUID> {
        let words = MLTextIndexNormalizer.tokens(in: text)
        guard !words.isEmpty else { return [] }
        var uids: Set<PhotoUID> = []
        let people = try connection.withLock { try enteredPersons() }
        for (id, person) in people where !person.isHidden {
            let name = MLTextIndexNormalizer.tokens(in: person.details?.name ?? "")
            if words.allSatisfy({ word in name.contains { $0.hasPrefix(word) } }) {
                uids.formUnion(try photoIDs(of: id))
            }
        }
        return uids
    }

    /// Reject a vanished group and never overwrite a row that cannot be read.
    private func original(_ person: FacePersonID) throws -> (row: Original, value: Record) {
        var row: Original?
        let query = """
            SELECT details FROM face_persons WHERE person_id=?1
            UNION ALL SELECT NULL WHERE EXISTS(SELECT 1 FROM faces WHERE person_id=?1) LIMIT 1;
            """
        try run(query, [.integer(person.rawValue)]) { row = Original(sealed: Self.blob($0, 0)) }
        guard let row, row.sealed?.isEmpty != true else { throw FaceStoreError.unavailable }
        do {
            return (row, try Record(row.sealed.map { try cipher.open($0, context: context(of: person)) }))
        } catch { throw FaceStoreError.unavailable }
    }

    func visiblePhotos(of id: FacePersonID, in library: Set<PhotoUID>) throws -> Set<PhotoUID> {
        guard try connection.withLock({ try original(id).value.details.hidden != true }) else { return [] }
        return try photoIDs(of: id).intersection(library)
    }

    @discardableResult
    func apply(_ edit: PersonEdit, in library: Set<PhotoUID>) throws -> PersonCorrection? {
        switch edit {
        case .update(let expected, let fields):
            if !fields.isEmpty { _ = try update(expected, fields: fields, in: library) }
        case .hide(let person, let hidden):
            return try update(person, hidden: hidden, in: library)
        case .separate(let person, let photos):
            return try separate(photos, from: person, in: library)
        case .merge(let people, let winner, let choices, let progress):
            return try merge(people, winner: winner, choices: choices, in: library, progress: progress)
        case .undo(let correction):
            try undo(correction, in: library)
        }
        return nil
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
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw FaceStoreError.unavailable
            }
            if let date = object["birthDate"] as? [String: Any] {
                birthExtra = date.filter { !["year", "month", "day"].contains($0.key) }
                if !birthExtra.isEmpty { extendedBirthday = details.birthDate }
            }
            extra = object.filter {
                !["name", "birthDate", "coverID", "contactIdentifier", "hidden", "userEditedAt"].contains($0.key)
            }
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

        func encoded() throws -> Data {
            guard var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(details)) as? [String: Any]
            else { throw FaceStoreError.unavailable }
            if let extendedBirthday {
                guard details.birthDate == extendedBirthday, let date = object["birthDate"] as? [String: Any] else {
                    throw FaceStoreError.incompatibleDetails
                }
                object["birthDate"] = date.merging(birthExtra) { known, _ in known }
            }
            object.merge(extra) { known, _ in known }
            object["userEditedAt"] = Date().timeIntervalSince1970
            return try JSONSerialization.data(withJSONObject: object)
        }
    }

    private func write(_ value: Record, of person: FacePersonID) throws {
        let sealed = try cipher.seal(value.encoded(), context: context(of: person))
        try save(Original(sealed: sealed), for: person)
    }

    private func update(
        _ person: FacePerson, fields: [PersonField] = [], hidden: Bool? = nil, in library: Set<PhotoUID>
    ) throws -> PersonCorrection {
        try correct(person.id) { change in
            let original = try original(person.id)
            var value = original.value
            let old = value.details
            guard (old.hidden ?? false) == person.isHidden else { throw FaceStoreError.changed }
            guard !person.areDetailsUnreadable, try !photoIDs(of: person.id, editing: true).isDisjoint(with: library)
            else { throw FaceStoreError.unavailable }
            if let hidden {
                guard hidden != person.isHidden else { throw FaceStoreError.changed }
                value.details.hidden = hidden ? true : nil
            } else {
                guard !person.isHidden else { throw FaceStoreError.unavailable }
                for field in fields {
                    if case .cover(let id?) = field {
                        guard let row = try member(id), row.person == person.id, library.contains(row.face.uid)
                        else { throw FaceStoreError.invalidFace }
                    }
                    try field.apply(to: &value.details, expecting: person.details)
                }
            }
            guard value.details != old else { return }
            change.originals[person.id] = original.row
            try decide(person.id, in: library, change: &change)
            try write(value, of: person.id)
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

    /// An explicit choice resolves conflicting values. A sole value always survives.
    private static func resolve<T: Hashable>(_ values: [T?], choice: T?) throws -> T? {
        let distinct = Set(values.compactMap { $0 })
        guard distinct.count > 1 else { return distinct.first }
        guard let choice, distinct.contains(choice) else { throw FaceStoreError.choiceRequired }
        return choice
    }

    private struct MergeMembers {
        var faces: [FaceID] = []
        var photos: Set<PhotoUID> = []
    }

    /// The sealed assignment decides which merges include each face.
    private func mergeMembers(
        of participants: Set<FacePersonID>, in library: Set<PhotoUID>, progress: Progress?
    ) throws -> (members: [FacePersonID: MergeMembers], hasUnreadable: Bool, repairsIndex: Bool) {
        var members: [FacePersonID: MergeMembers] = [:]
        var hasUnreadable = false
        var repairsIndex = false
        try run("SELECT \(Self.columns) FROM faces ORDER BY face_id") { statement in
            try Task.checkCancellation()
            if progress?.isCancelled == true { throw CancellationError() }
            guard let row = member(statement, requireIndex: false) else {
                hasUnreadable = true
                return
            }
            guard participants.contains(row.person) else { return }
            members[row.person, default: MergeMembers()].faces.append(row.face.id)
            if library.contains(row.face.uid) {
                members[row.person, default: MergeMembers()].photos.insert(row.face.uid)
                repairsIndex = repairsIndex || !Self.index(statement, agreesWith: row.person)
            }
        }
        return (members, hasUnreadable, repairsIndex)
    }

    private func mergeAssignments(
        _ ids: [FaceID], from source: FacePersonID, progress: Progress?, change: inout PersonCorrection
    ) throws {
        for start in stride(from: 0, to: ids.count, by: Self.facesPerPage) {
            try Task.checkCancellation()
            if progress?.isCancelled == true { throw CancellationError() }
            let batch = ids[start..<min(start + Self.facesPerPage, ids.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            var rows: [(Member, Bool)] = []
            try run(
                "SELECT \(Self.columns) FROM faces WHERE face_id IN (\(placeholders)) ORDER BY face_id",
                batch.map { .integer($0.rawValue) }
            ) { statement in
                guard let row = member(statement, requireIndex: false), row.person == source else {
                    throw FaceStoreError.changed
                }
                rows.append((row, !Self.index(statement, agreesWith: row.person)))
            }
            guard rows.count == batch.count else { throw FaceStoreError.changed }
            for (row, repairIndex) in rows {
                try assign(row, to: change.person, repairIndex: repairIndex, change: &change)
            }
            progress?.completedUnitCount += Int64(rows.count)
        }
    }

    func merge(
        _ people: [FacePerson], winner: FacePersonID, choices: FacePersonDetails?, in library: Set<PhotoUID>,
        progress: Progress? = nil
    ) throws -> PersonCorrection {
        let participants = Set(people.map(\.id))
        guard people.count > 1, participants.count == people.count else { throw FaceStoreError.invalidFace }
        progress?.totalUnitCount = 1
        let correction = try correct(winner) { change in
            let proof = try mergeMembers(of: participants, in: library, progress: progress)
            progress?.totalUnitCount += proof.members.values.reduce(0) { $0 + Int64($1.faces.count) }
            var result = try Record(nil)
            var largest: (id: FacePersonID, count: Int)?
            for person in people {
                let id = person.id
                let (row, value) = try original(id)
                let count = proof.members[id]?.photos.count ?? 0
                guard !person.isHidden, value.details.hidden != true, !person.areDetailsUnreadable,
                    value.details == person.details,
                    count > 0 || (person.photoCount == 0 && value.details.name != nil)
                else { throw FaceStoreError.changed }
                let shownCount = proof.repairsIndex || proof.hasUnreadable ? person.photoCount : count
                if shownCount > (largest?.count ?? 0) { largest = (id, shownCount) }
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
            change.restoresCachedMembers = true
            for source in [winner] + people.map(\.id).filter({ $0 != winner }) {
                try mergeAssignments(
                    proof.members[source]?.faces ?? [], from: source, progress: progress, change: &change)
                if source != winner, !proof.hasUnreadable { try save(Original(), for: source) }
            }
        }
        progress?.completedUnitCount += 1
        return correction
    }

    func separate(
        _ photos: Set<PhotoUID>, from person: FacePerson, in library: Set<PhotoUID>
    ) throws -> PersonCorrection {
        guard !photos.isEmpty, photos.isSubset(of: library) else { throw FaceStoreError.invalidFace }
        return try correct(.new()) { change in
            let source = person.id
            let original = try original(source)
            var value = original.value
            guard !person.isHidden, value.details.hidden != true, value.details == person.details else {
                throw FaceStoreError.changed
            }
            if try decide(source, in: library, moving: photos, cover: value.details.coverID, change: &change) {
                value.details.coverID = nil
            }
            change.originals[source] = original.row
            change.originals[change.person] = Original()
            try write(value, of: source)
            try write(Record(nil), of: change.person)
        }
    }

    /// Mark both sides, including faces that stay. Remember only prior assignments, never old biometrics.
    @discardableResult
    private func decide(
        _ source: FacePersonID, in library: Set<PhotoUID>, moving: Set<PhotoUID>? = nil, cover: FaceID? = nil,
        progress: Progress? = nil, change: inout PersonCorrection
    ) throws -> Bool {
        var remaining = moving ?? []
        var movedCover = false
        try pages(of: source, editing: true) { page in
            if progress?.isCancelled == true { throw CancellationError() }
            for row in page where library.contains(row.face.uid) {
                let moves = moving?.contains(row.face.uid) != false
                if moves {
                    remaining.remove(row.face.uid)
                    if row.face.id == cover { movedCover = true }
                }
                try assign(row, to: moves ? change.person : source, change: &change)
            }
            progress?.completedUnitCount += Int64(page.count)
        }
        guard remaining.isEmpty else { throw FaceStoreError.invalidFace }
        return movedCover
    }

    private func assign(
        _ row: Member, to person: FacePersonID, repairIndex: Bool = false, change: inout PersonCorrection
    ) throws {
        if row.person == person, row.decided {
            if repairIndex { try save(row) }
            return
        }
        change.prior[row.face.id] = (row.person, row.decided)
        var updated = row
        updated.person = person
        updated.decided = true
        try save(updated)
    }

    private func undo(_ change: PersonCorrection, in library: Set<PhotoUID>) throws {
        try connection.withLock {
            guard lastEdit == change.id else { throw FaceStoreError.unavailable }
            groups = nil
            try transaction {
                for (person, row) in change.originals { try save(row, for: person) }
                for (id, prior) in change.prior {
                    guard var row = try member(id),
                        change.restoresCachedMembers || library.contains(row.face.uid)
                    else { continue }
                    (row.person, row.decided) = prior
                    try save(row)
                }
            }
            lastEdit = nil
        }
    }

    private func correct(
        _ person: FacePersonID, _ body: (inout PersonCorrection) throws -> Void
    ) throws -> PersonCorrection {
        var change = PersonCorrection(person: person)
        try connection.withLock {
            try transaction { try body(&change) }
            if !change.originals.isEmpty || !change.prior.isEmpty {
                groups = nil
                lastEdit = change.id
            }
        }
        return change
    }

    // MARK: - Sealing

    private func context(_ uid: PhotoUID, _ id: FaceID) -> MLDerivedDataCipherContext {
        MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier, uid: uid, artifactNamespace: "face-\(id.rawValue)")
    }

    private func context(of person: FacePersonID) -> MLDerivedDataCipherContext {
        MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier,
            uid: PhotoUID(volumeID: "", nodeID: String(person.rawValue)), artifactNamespace: "face-person")
    }

    /// The indexed person is only a lookup aid. Bind the sealed assignment to this account, photo and face.
    private func save(_ row: Member) throws {
        let face = row.face
        var data = Data()
        for side in [face.box.x, face.box.y, face.box.width, face.box.height] {
            withUnsafeBytes(of: side.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        withUnsafeBytes(of: row.person.rawValue.littleEndian) { data.append(contentsOf: $0) }
        data.append(row.decided ? 1 : 0)
        data.append(row.embedding)
        let sealed = try cipher.seal(data, context: context(face.uid, face.id))
        try run(
            """
            INSERT INTO faces VALUES(?,?,?,?,?,?) ON CONFLICT(face_id) DO UPDATE SET
            person_id=excluded.person_id,quality=excluded.quality,payload=excluded.payload
            WHERE volume_id=excluded.volume_id AND node_id=excluded.node_id
            """,
            [.integer(face.id.rawValue)] + Self.values(of: face.uid) + [
                .integer(row.person.rawValue), .real(row.quality), .blob(sealed),
            ])
        guard sqlite3_changes(connection.database) == 1 else { throw FaceStoreError.invalidFace }
    }

    private func member(_ id: FaceID) throws -> Member? {
        var result: Member?
        let query = "SELECT \(Self.columns) FROM faces WHERE face_id=?"
        try run(query, [.integer(id.rawValue)]) {
            // A missing face can be skipped. A damaged assignment must roll back the edit.
            guard let row = member($0) else { throw FaceStoreError.unavailable }
            result = row
        }
        return result
    }

    private static func index(_ statement: OpaquePointer, agreesWith person: FacePersonID) -> Bool {
        sqlite3_column_type(statement, 1) == SQLITE_INTEGER && sqlite3_column_int64(statement, 1) == person.rawValue
    }

    /// The only membership reader. An unreadable row supplies neither a match nor identity evidence.
    private func member(_ statement: OpaquePointer, requireIndex: Bool = true) -> Member? {
        let uid = Self.uid(statement, 2)
        let id = FaceID(rawValue: sqlite3_column_int64(statement, 0))
        guard let sealed = Self.blob(statement, 5),
            let data = try? cipher.open(sealed, context: context(uid, id)), data.count >= 41,
            data.count % 2 == 1, data[40] <= 1
        else {
            PhotoDiagnostics.shared.increment("ml.faces.unreadable")
            return nil
        }
        return data.withUnsafeBytes { bytes in
            let person = FacePersonID(
                rawValue: Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: 32, as: Int64.self)))
            guard !requireIndex || Self.index(statement, agreesWith: person) else { return nil }
            let sides = (0..<4).map {
                Double(bitPattern: UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self)))
            }
            guard let box = try? MLNormalizedRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3]) else {
                return nil
            }
            return Member(
                face: StoredFace(id: id, uid: uid, box: box), person: person, decided: data[40] == 1,
                quality: sqlite3_column_double(statement, 4), embedding: data.dropFirst(41))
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
