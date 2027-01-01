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
    public let year: Int?
    public let month: Int
    public let day: Int

    public init(year: Int?, month: Int, day: Int) {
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
        guard let year else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = DateComponents(year: year, month: month, day: day)
        guard day.isValidDate(in: calendar), let birth = calendar.date(from: day), birth <= date else { return nil }
        let age = calendar.dateComponents([.year, .month], from: birth, to: date)
        guard let years = age.year, let months = age.month else { return nil }
        return years < 2 ? .months(years * 12 + months) : .years(years)
    }
}

public struct FaceContact: Hashable, Sendable, Codable {
    public let name: String
    public let nickname: String?
    public let birthday: FaceBirthDate?

    public init(name: String, nickname: String? = nil, birthday: FaceBirthDate? = nil) {
        self.name = name
        self.nickname = nickname
        self.birthday = birthday
    }
}

/// What the user entered about a person.
public struct FacePersonDetails: Hashable, Sendable, Codable {
    public var name: String?
    public var birthDate: FaceBirthDate?
    public var contact: FaceContact?
    public var coverID: FaceID?
    fileprivate var hidden: Bool?
    public var birthday: FaceBirthDate? { birthDate ?? contact?.birthday }

    public init(
        name: String? = nil, birthDate: FaceBirthDate? = nil, contact: FaceContact? = nil, coverID: FaceID? = nil
    ) {
        self.contact = contact
        self.coverID = coverID
        self.name = name
        self.birthDate = birthDate
    }

    public mutating func selectContact(_ contact: FaceContact) {
        if name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true { name = nil }
        self.contact = contact
    }

    public func nameForSave(previousContact: FaceContact?) -> String? {
        guard name == nil, let contact, contact != previousContact, !contact.name.isEmpty else { return name }
        return contact.name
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
    fileprivate let store: UUID
    fileprivate let members: [FaceID: PhotoUID]
    var visiblePhotoUIDs: Set<PhotoUID> { Set(members.values) }

    public func coverFace(in photo: PhotoUID) -> FaceID? {
        let faces = Array(members.lazy.filter { $0.value == photo }.prefix(2))
        return faces.count == 1 ? faces.first?.key : nil
    }

    public func contains(_ face: FaceInPhoto) -> Bool {
        store == face.store && id == face.person && members[face.face.id] == face.face.uid
    }
}

/// One face of a photo and the person that it belongs to.
public struct FaceInPhoto: Hashable, Sendable {
    public let face: StoredFace
    public let person: FacePersonID
    public let details: FacePersonDetails
    fileprivate let store: UUID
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
    fileprivate let lease = MLNameRevision()
    public var canUndo: Bool { lease.valid }
    fileprivate var prior: [FaceID: (uid: PhotoUID, person: FacePersonID, decided: Bool)] = [:]
    fileprivate var restoresCachedMembers = false
    fileprivate var originals: [FacePersonID: Original] = [:]
    var affectedPeople: [FacePersonID] { Array(originals.keys) }
}

private struct Original: Sendable {
    var sealed: Data?
}

/// Photo identities, face geometry, embeddings, assignments and person details are sealed. Opaque photo keys,
/// the group index, capture quality and analysis versions are readable. Manual assignments survive a missed detection.
package final class SQLiteFaceStore: @unchecked Sendable {
    public static let databaseFileName = SmartSearchLocalFiles.faceDatabase

    /// Two boxes show the same face when their intersection is at least this part of their union.
    static let sameFaceOverlap = 0.5
    /// Photos for each transaction of a removal, so other writes do not wait for a large one.
    static let photosPerRemoval = 500
    /// Limits for sampling existing groups, in descending capture quality.
    static let facesPerGroup = 20
    static let maximumLoadedFaces = 50_000

    static let schema = """
        CREATE TABLE face_photos(
          photo_key         BLOB NOT NULL PRIMARY KEY,
          photo_identity    BLOB NOT NULL,
          detector_revision TEXT NOT NULL,
          model_identifier  TEXT NOT NULL,
          model_version     INTEGER NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE faces(
          face_id      INTEGER PRIMARY KEY,
          photo_key    BLOB NOT NULL,
          person_id    INTEGER NOT NULL,
          quality      REAL NOT NULL,
          payload      BLOB NOT NULL
        );
        CREATE INDEX faces_photo ON faces(photo_key);
        CREATE INDEX faces_person ON faces(person_id, face_id);
        CREATE INDEX faces_sample ON faces(quality, face_id);
        CREATE TABLE face_persons(
          person_id INTEGER PRIMARY KEY,
          details   BLOB NOT NULL
        );
        CREATE TABLE retained_faces(
          photo_key BLOB NOT NULL PRIMARY KEY,
          payload   BLOB NOT NULL
        ) WITHOUT ROWID;
        """
    private static let version = SQLiteUserVersion(version: 3)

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
    private struct RetainedFace: Codable {
        let id: FaceID
        var person: Int64
        let box: MLNormalizedRect
        var decided: Bool
        let quality: Double

        init(_ row: Member) {
            id = row.face.id
            person = row.person.rawValue
            box = row.face.box
            decided = row.decided
            quality = row.quality
        }

        func member(in uid: PhotoUID) -> Member {
            Member(
                face: StoredFace(id: id, uid: uid, box: box), person: FacePersonID(rawValue: person),
                decided: decided, quality: quality, embedding: Data())
        }
    }

    private struct RetainedPhoto: Codable {
        var rows: [RetainedFace] = []

        var hasManualAssignment: Bool { rows.contains(where: \.decided) }
    }

    private struct PriorPhoto {
        let key: Data
        var active: [Member] = []
        var retained = RetainedPhoto()
    }

    private static let facesPerPage = 500
    private static let columns = "face_id, person_id, faces.photo_key, quality, payload"

    private var observingPeople: (revision: MLNameRevision, changed: @Sendable () -> Void)?

    func observe(_ revision: MLNameRevision, changed: @escaping @Sendable () -> Void) throws {
        try connection.withLock {
            guard revision.valid else { throw FaceStoreError.changed }
            observingPeople = (revision, changed)
        }
    }

    private func invalidateObservedPeople(notify: Bool = false) {
        guard let observation = observingPeople, observation.revision.valid else { return }
        observation.revision.invalidate()
        if notify { observation.changed() }
    }

    /// An edit invalidates the previous undo. Background analysis does not.
    private var lastEdit: MLNameRevision? {
        didSet { oldValue?.invalidate() }
    }
    private let peopleStoreID = UUID()
    struct DirectorySnapshot: Sendable {
        let id = UUID()
        let people: [FacePerson]
    }

    struct DirectoryCheckpoint: Equatable, Sendable {
        let library: UInt64
        let bucket: Int
    }

    private var directoryCache:
        (
            revision: MLNameRevision, library: Set<PhotoUID>, checkpoint: DirectoryCheckpoint?,
            snapshot: DirectorySnapshot
        )?
    private var directoryEditGeneration: UInt64 = 0

    private func clearPeopleCache() {
        groups = nil
        directoryCache = nil
        directoryEditGeneration &+= 1
    }
    private let connection: SQLiteStoreConnection
    private let accountIdentifier: String
    private let cipher: any MLDerivedDataCipher
    /// Loaded by the first write of a pass. Nil after every change that it does not follow.
    private struct Sample {
        let version: FaceAnalysisVersion
        let library: Set<PhotoUID>?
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

    package func close() {
        connection.withLock { lastEdit = nil }
        connection.close()
    }

    // MARK: - Analysis

    /// Scan both key indexes once. Only an authenticated marker identifies a completed analysis.
    func photoPage(after cursor: Data?) throws -> (ids: Set<PhotoUID>, next: Data?, refused: Bool) {
        try connection.withLock {
            let range = cursor == nil ? "" : " WHERE photo_key>?"
            let args = cursor.map { [Value.blob($0)] } ?? []
            var ids = Set<PhotoUID>()
            var refused = false
            var count = 0
            var last: Data?
            try run(
                """
                SELECT page.photo_key, face_photos.photo_identity FROM (
                    SELECT photo_key FROM face_photos\(range)
                    UNION
                    SELECT photo_key FROM faces\(range)
                    ORDER BY 1 LIMIT ?
                ) AS page LEFT JOIN face_photos USING(photo_key)
                ORDER BY page.photo_key;
                """, args + args + [.integer(Int64(Self.photosPerRemoval))]
            ) {
                guard let key = Self.blob($0, 0) else { throw FaceStoreError.unavailable }
                count += 1
                last = key
                if let uid = markerUID($0, column: 1, key: key) {
                    ids.insert(uid)
                } else {
                    refused = true
                }
            }
            return (ids, count < Self.photosPerRemoval ? nil : last, refused)
        }
    }

    private func markerUID(_ statement: OpaquePointer, column: Int32, key: Data) -> PhotoUID? {
        Self.blob(statement, column).flatMap { openIdentity($0, context: photoContext(key))?.uid }
    }

    /// Check only a bounded slice of the current inventory, including every face behind a marker.
    func current(_ photos: ArraySlice<PhotoUID>, version: FaceAnalysisVersion) throws -> Set<PhotoUID> {
        guard !photos.isEmpty else { return [] }
        return try connection.withLock {
            var current = Set<PhotoUID>()
            var damaged = Set<PhotoUID>()
            var identities: [Data: PhotoUID] = [:]
            for uid in photos {
                if let previous = identities.updateValue(uid, forKey: try photoKey(uid)), previous != uid {
                    throw FaceStoreError.invalidFace
                }
            }
            let values = Array(repeating: "(?)", count: identities.count).joined(separator: ",")
            try run(
                """
                WITH input(photo_key) AS (VALUES \(values))
                SELECT \(Self.columns), face_photos.photo_key, photo_identity
                FROM input JOIN face_photos USING(photo_key) LEFT JOIN faces USING(photo_key)
                WHERE detector_revision=? AND model_identifier=? AND model_version=?;
                """, identities.keys.map { .blob($0) } + Self.values(of: version)
            ) {
                guard let key = Self.blob($0, 5), let uid = identities[key] else { throw FaceStoreError.unavailable }
                if !current.contains(uid), !damaged.contains(uid) {
                    if markerUID($0, column: 6, key: key) == uid {
                        current.insert(uid)
                    } else {
                        damaged.insert(uid)
                    }
                }
                if sqlite3_column_type($0, 0) != SQLITE_NULL && member($0) == nil { damaged.insert(uid) }
            }
            return current.subtracting(damaged)
        }
    }

    /// Nil while sampling groups. A commit reports photos deferred because a face could not be verified.
    package func writeBatch(
        _ analyses: [FaceAnalysis], version: FaceAnalysisVersion, in library: Set<PhotoUID>? = nil,
        access: FaceRecognitionAccess? = nil
    ) throws -> [PhotoUID]? {
        try connection.withLock {
            if groups?.version != version || groups?.library != library { groups = nil }
            var sample =
                groups
                ?? Sample(
                    version: version, library: library, value: FaceGroups(dimension: version.model.embeddingDimension))
            groups = nil
            // Avoid sampling for a batch that was already refused on this call.
            var refused = Set<PhotoUID>()
            let needsGroups = try analyses.contains { item in
                guard !item.faces.isEmpty else { return false }
                if sample.cursor?.0 != .infinity { return true }
                if try priorForAnalysis(item.uid) != nil { return true }
                refused.insert(item.uid)
                return false
            }
            if needsGroups, try !loadGroups(&sample) {
                groups = sample
                return nil
            }
            var deferred: [PhotoUID] = []
            var changesFaces = false
            do {
                var release: (() -> Void)?
                defer { release?() }
                try transaction {
                    for item in analyses {
                        guard !refused.contains(item.uid), let prior = try priorForAnalysis(item.uid) else {
                            deferred.append(item.uid)
                            continue
                        }
                        try replace(item, prior: prior, version: version, groups: &sample.value)
                        changesFaces =
                            changesFaces || !prior.active.isEmpty
                            || !prior.retained.rows.isEmpty || !item.faces.isEmpty
                    }
                    try Task.checkCancellation()
                    release = try access?.holdForCommit()
                }
            }
            groups = sample
            if changesFaces { invalidateObservedPeople(notify: true) }
            return deferred
        }
    }

    /// Keep a refusal pending even when this page safely removes other photos.
    @discardableResult
    func removePhotos(_ uids: Set<PhotoUID>) throws -> (changed: Bool, refused: Bool) {
        guard !uids.isEmpty else { return (false, false) }
        return try connection.withLock {
            let before = sqlite3_total_changes64(connection.database)
            var refused = false
            try transaction {
                for uid in uids {
                    guard let prior = try priorPhoto(uid) else {
                        refused = true
                        continue
                    }
                    guard !prior.active.isEmpty else {
                        try run("DELETE FROM face_photos WHERE photo_key=?;", [.blob(prior.key)])
                        continue
                    }
                    try saveRetained(
                        RetainedPhoto(rows: prior.active.map(RetainedFace.init)), for: uid, key: prior.key)
                    try run("DELETE FROM faces WHERE photo_key=?;", [.blob(prior.key)])
                    try run("DELETE FROM face_photos WHERE photo_key=?;", [.blob(prior.key)])
                }
            }
            let changed = sqlite3_total_changes64(connection.database) != before
            if changed {
                clearPeopleCache()
                // FaceIndex publishes the change after this transaction.
                invalidateObservedPeople()
            }
            return (changed, refused)
        }
    }

    func canAnalyze(_ uid: PhotoUID) throws -> Bool {
        try connection.withLock { try priorForAnalysis(uid) != nil }
    }

    private func priorForAnalysis(_ uid: PhotoUID) throws -> PriorPhoto? {
        guard let prior = try priorPhoto(uid) else { return nil }
        // Replace can delete an unmatched old face by ID. None of the dormant IDs may be active.
        for face in prior.retained.rows {
            var occupied = false
            try run("SELECT 1 FROM faces WHERE face_id=?", [.integer(face.id.rawValue)]) { _ in occupied = true }
            if occupied { return nil }
        }
        return prior
    }

    /// Frees the groups that a pass keeps in memory.
    public func releaseMemory() {
        connection.withLock { clearPeopleCache() }
    }

    private func priorPhoto(_ uid: PhotoUID) throws -> PriorPhoto? {
        let key = try photoKey(uid)
        var prior: PriorPhoto? = PriorPhoto(key: key)
        try run(
            """
            SELECT photo_identity,payload FROM (SELECT ? AS photo_key)
            LEFT JOIN face_photos USING(photo_key) LEFT JOIN retained_faces USING(photo_key)
            """, [.blob(key)]
        ) {
            if sqlite3_column_type($0, 0) != SQLITE_NULL, markerUID($0, column: 0, key: key) != uid {
                prior = nil
            } else if sqlite3_column_type($0, 1) != SQLITE_NULL {
                if sqlite3_column_type($0, 0) == SQLITE_NULL, let (owner, retained) = openRetained($0, key: key),
                    owner == uid
                {
                    prior?.retained = retained
                } else {
                    prior = nil
                }
            }
        }
        guard prior != nil else { return nil }
        try run("SELECT " + Self.columns + " FROM faces WHERE photo_key=?", [.blob(key)]) {
            guard prior != nil else { return }
            if let row = member($0, requireIndex: false), row.face.uid == uid, prior?.retained.rows.isEmpty == true {
                prior?.active.append(row)
            } else {
                prior = nil
            }
        }
        return prior
    }

    private func replace(
        _ analysis: FaceAnalysis, prior: PriorPhoto, version: FaceAnalysisVersion, groups: inout FaceGroups
    ) throws {
        let old = prior.active + prior.retained.rows.map { $0.member(in: analysis.uid) }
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
        let key = prior.key
        if !prior.retained.rows.isEmpty { try saveRetained(RetainedPhoto(), for: analysis.uid, key: key) }
        let identity = try cipher.seal(Self.encodeUID(analysis.uid), context: photoContext(key))
        try run(
            "INSERT OR REPLACE INTO face_photos VALUES(?,?,?,?,?);",
            [.blob(key), .blob(identity)] + Self.values(of: version))
    }

    /// Walk the quality index instead of sorting the entire library. Empty vectors are retained decisions only.
    private func loadGroups(_ sample: inout Sample) throws -> Bool {
        guard let (quality, id) = sample.cursor else { return true }
        var count = 0
        try run(
            """
            SELECT \(Self.columns), detector_revision,model_identifier,model_version
            FROM faces JOIN face_photos USING(photo_key) WHERE (quality,face_id)<(?,?)
            ORDER BY quality DESC,face_id DESC LIMIT 64
            """, [.real(quality), .integer(id)]
        ) {
            count += 1
            sample.cursor = (sqlite3_column_double($0, 3), sqlite3_column_int64($0, 0))
            guard sample.remaining > 0, let detector = sqlite3_column_text($0, 5),
                String(cString: detector) == sample.version.detectorRevision,
                String(cString: sqlite3_column_text($0, 6)) == sample.version.model.identifier,
                sqlite3_column_int64($0, 7) == sample.version.model.version,
                let row = member($0), sample.library?.contains(row.face.uid) != false,
                row.embedding.count == 2 * sample.version.model.embeddingDimension,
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
    private func enteredPersons(
        matching id: FacePersonID? = nil, withFaces: Bool = false
    ) throws -> [FacePersonID: EnteredPerson] {
        var persons: [FacePersonID: EnteredPerson] = [:]
        var conditions: [String] = []
        if id != nil { conditions.append("person_id=?") }
        if withFaces {
            conditions.append("EXISTS(SELECT 1 FROM faces WHERE faces.person_id=face_persons.person_id)")
        }
        let clause = conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND ")
        try run("SELECT person_id, details FROM face_persons" + clause, id.map { [.integer($0.rawValue)] } ?? []) {
            let (id, sealed) = (FacePersonID(rawValue: sqlite3_column_int64($0, 0)), Self.blob($0, 1))
            persons[id] = EnteredPerson(details: sealed.flatMap { openDetails($0, of: id) })
        }
        return persons
    }

    package static let minimumPhotos = 3

    /// The overview can share one scan across automatic analysis blocks. Edits and removal clear the cache.
    func directory(
        in library: Set<PhotoUID>, revision: MLNameRevision, checkpoint: DirectoryCheckpoint? = nil
    ) throws -> DirectorySnapshot {
        let (cached, generation) = connection.withLock { (directoryCache, directoryEditGeneration) }
        if let cached,
            cached.library == library,
            cached.revision === revision || (checkpoint != nil && cached.checkpoint == checkpoint)
        {
            return cached.snapshot
        }
        // A damaged face cannot prevent other readable people from being listed or merged.
        let people = try persons(minimumPhotos: 1, in: library).filter { !$0.areDetailsUnreadable }
        let snapshot = DirectorySnapshot(people: people)
        try connection.withLock {
            guard generation == directoryEditGeneration, revision.valid else { throw FaceStoreError.changed }
            directoryCache = (revision, library, checkpoint, snapshot)
        }
        return snapshot
    }

    /// A manual merge can put two faces from the same photo in one group. Count the photo once.
    package func persons(
        minimumPhotos: Int = SQLiteFaceStore.minimumPhotos, in library: Set<PhotoUID>? = nil,
        matching id: FacePersonID? = nil
    ) throws -> [FacePerson] {
        var entered = try connection.withLock { try enteredPersons(matching: id) }
        var result: [FacePerson] = []
        var current: FacePersonID?
        var photos = Set<PhotoUID>()
        var members: [FaceID: PhotoUID] = [:]
        var cover: StoredFace?
        var quality = -Double.infinity
        func append(_ id: FacePersonID) {
            let row = entered.removeValue(forKey: id)
            let details = row?.details ?? FacePersonDetails()
            guard photos.count >= minimumPhotos || details.name != nil || row?.isHidden == true else { return }
            result.append(
                FacePerson(
                    id: id, details: details, areDetailsUnreadable: row != nil && row?.details == nil,
                    isHidden: row?.isHidden ?? false, photoCount: photos.count, cover: cover, store: peopleStoreID,
                    members: members))
        }
        try pages(of: id, completeIn: id != nil ? library : nil) { page in
            for row in page where library?.contains(row.face.uid) != false {
                if current != row.person {
                    if let current { append(current) }
                    current = row.person
                    photos = []
                    members = [:]
                    cover = nil
                    quality = -.infinity
                }
                photos.insert(row.face.uid)
                members[row.face.id] = row.face.uid
                let priority = row.face.id == entered[row.person]?.details?.coverID ? Double.infinity : row.quality
                if priority > quality {
                    cover = row.face
                    quality = priority
                }
            }
        }
        if let current { append(current) }
        photos.removeAll()
        members.removeAll()
        cover = nil
        for id in Array(entered.keys) { append(id) }
        return result.sorted {
            if $0.photoCount != $1.photoCount { return $0.photoCount > $1.photoCount }
            return $0.id.rawValue < $1.id.rawValue
        }
    }

    /// Reads release the lock after each page. Edits already hold it for the whole transaction.
    private func pages(
        of id: FacePersonID?, editing: Bool = false, completeIn library: Set<PhotoUID>? = nil,
        _ visit: ([Member]) throws -> Void
    ) throws {
        var person = id?.rawValue ?? 0
        var face: Int64 = 0
        var scope = PeoplePhotoScope(library: library ?? [])
        let marker = library == nil ? "" : ",photo_identity"
        let source = library == nil ? "faces" : "faces LEFT JOIN face_photos USING(photo_key)"
        let select = "SELECT \(Self.columns)\(marker) FROM \(source)"
        let samePerson = select + " WHERE person_id=?1 AND face_id>?2"
        // A noninteger group cannot advance the grouped cursor or serve as membership evidence.
        let range =
            id == nil
            ? samePerson + " UNION ALL " + select + " WHERE person_id>?1 AND typeof(person_id)='integer'"
            : samePerson
        var count = 0
        func read() throws -> [Member] {
            var rows: [Member] = []
            count = 0
            try run(
                range + " ORDER BY person_id,face_id LIMIT ?3",
                [.integer(person), .integer(face), .integer(Int64(Self.facesPerPage))]
            ) {
                count += 1
                person = sqlite3_column_int64($0, 1)
                face = sqlite3_column_int64($0, 0)
                if library != nil, try !isInScope($0, keyColumn: 2, markerColumn: 5, scope: &scope) { return }
                if let row = member($0) {
                    rows.append(row)
                } else if library != nil {
                    throw FaceStoreError.unavailable
                }
            }
            return rows
        }
        repeat {
            try Task.checkCancellation()
            try visit(editing ? read() : connection.withLock(read))
        } while count == Self.facesPerPage
    }

    private func photoIDs(of id: FacePersonID) throws -> Set<PhotoUID> {
        var photos = Set<PhotoUID>()
        try pages(of: id) { rows in
            photos.formUnion(rows.map(\.face.uid))
        }
        return photos
    }

    /// One representative per person. Compare only embeddings from the same model revision.
    public func mergeCandidates(for person: FacePerson, among people: [FacePerson]) throws -> [FacePerson] {
        guard let person = people.first(where: { $0.id == person.id && !$0.isHidden && $0.photoCount > 0 })
        else { throw FaceStoreError.changed }
        let candidates = people.filter { !$0.isHidden && $0.id != person.id && $0.photoCount > 0 }
        typealias Vector = (model: String, version: Int64, values: ContiguousArray<Float>)
        func vectors(for people: ArraySlice<FacePerson>) throws -> [FacePersonID: Vector] {
            let covers = Dictionary(
                uniqueKeysWithValues: people.compactMap { person in
                    person.cover.map { ($0.id, (person.id, $0.uid)) }
                })
            guard !covers.isEmpty else { return [:] }
            try Task.checkCancellation()
            return try connection.withLock {
                var result: [FacePersonID: Vector] = [:]
                let placeholders = Array(repeating: "?", count: covers.count).joined(separator: ",")
                try run(
                    """
                    SELECT \(Self.columns), model_identifier, model_version
                    FROM faces JOIN face_photos USING(photo_key) WHERE face_id IN (\(placeholders));
                    """, covers.keys.map { .integer($0.rawValue) }
                ) {
                    if let row = member($0), let (person, uid) = covers[row.face.id],
                        row.person == person, row.face.uid == uid, !row.embedding.isEmpty
                    {
                        result[person] = (
                            String(cString: sqlite3_column_text($0, 5)), sqlite3_column_int64($0, 6), row.vector
                        )
                    }
                }
                return result
            }
        }
        guard let reference = try vectors(for: [person][...])[person.id] else { return candidates }
        var scores: [FacePersonID: Float] = [:]
        for offset in stride(from: 0, to: candidates.count, by: Self.photosPerRemoval) {
            let batch = candidates[offset..<min(offset + Self.photosPerRemoval, candidates.count)]
            for (id, other) in try vectors(for: batch)
            where reference.model == other.model && reference.version == other.version
                && reference.values.count == other.values.count
            {
                scores[id] = zip(reference.values, other.values).reduce(Float.zero) { $0 + $1.0 * $1.1 }
            }
        }
        return candidates.sorted { (scores[$0.id] ?? -.infinity) > (scores[$1.id] ?? -.infinity) }
    }

    /// Photo info includes small groups but never hidden people.
    public func faces(in uid: PhotoUID, complete: Bool = false) throws -> [FaceInPhoto] {
        try connection.withLock {
            var result: [FaceInPhoto] = []
            try run(
                """
                SELECT \(Self.columns), details FROM faces LEFT JOIN face_persons USING(person_id)
                WHERE photo_key=?;
                """, [.blob(try photoKey(uid))]
            ) {
                guard let row = member($0), row.face.uid == uid else {
                    if complete { throw FaceStoreError.unavailable }
                    return
                }
                let id = row.person
                var details = FacePersonDetails()
                if let sealed = Self.blob($0, 5) {
                    guard let value = openDetails(sealed, of: id) else {
                        if complete { throw FaceStoreError.unavailable }
                        return
                    }
                    guard value.hidden != true else { return }
                    details = value
                }
                result.append(FaceInPhoto(face: row.face, person: id, details: details, store: peopleStoreID))
            }
            return result
        }
    }

    /// Limit both the shortlisted names and the candidate portraits read for each name.
    func nameSuggestions(in library: Set<PhotoUID>, query: String) throws -> [PeopleSearchToken] {
        guard !library.isEmpty else { return [] }
        let entered = try connection.withLock { try enteredPersons(withFaces: true) }
        let limit = PeopleSearchToken.suggestionLimit
        var scope = PeoplePhotoScope(library: library)
        var matches: [(id: FacePersonID, name: String, coverID: FaceID?)] = []
        for (id, person) in entered {
            try Task.checkCancellation()
            guard !person.isHidden, let details = person.details, let name = details.name,
                query.isEmpty || name.localizedStandardContains(query)
                    || details.contact?.nickname?.localizedStandardContains(query) == true
            else { continue }
            let eligible = try connection.withLock {
                try !scopedFaceIDs("person_id", id.rawValue, limit: 1, scope: &scope).isEmpty
            }
            guard eligible else { continue }
            let position =
                matches.firstIndex {
                    let order = name.localizedStandardCompare($0.name)
                    return order == .orderedAscending || (order == .orderedSame && id.rawValue < $0.id.rawValue)
                } ?? matches.endIndex
            guard position < limit else { continue }
            if matches.count == limit { matches.removeLast() }
            matches.insert((id, name, details.coverID), at: position)
        }
        var result: [PeopleSearchToken] = []
        for (id, name, coverID) in matches {
            try Task.checkCancellation()
            do {
                let cover = try connection.withLock { () throws -> StoredFace? in
                    if let coverID,
                        try !scopedFaceIDs("face_id", coverID.rawValue, limit: 1, scope: &scope).isEmpty,
                        let row = try member(coverID), row.person == id, library.contains(row.face.uid)
                    {
                        return row.face
                    }

                    let ids = try scopedFaceIDs("person_id", id.rawValue, limit: limit, scope: &scope)
                    guard !ids.isEmpty else { return nil }
                    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                    var cover: StoredFace?
                    var quality = -Double.infinity
                    try run(
                        "SELECT \(Self.columns) FROM faces WHERE face_id IN (\(placeholders)) ORDER BY face_id",
                        ids.map(Value.integer)
                    ) {
                        guard let row = member($0), row.quality > quality, library.contains(row.face.uid) else {
                            return
                        }
                        cover = row.face
                        quality = row.quality
                    }
                    return cover
                }
                if let cover { result.append(.init(id: id, name: name, cover: cover)) }
            } catch FaceStoreError.unavailable where !result.isEmpty {
                break
            }
        }
        return result
    }

    /// Collect visible IDs using only analysis markers. Ineligible rows never spend the portrait budget.
    private func scopedFaceIDs(
        _ column: String, _ id: Int64, limit: Int, scope: inout PeoplePhotoScope
    ) throws -> [Int64] {
        var ids: [Int64] = []
        try run(
            "SELECT face_id,faces.photo_key,photo_identity FROM faces LEFT JOIN face_photos USING(photo_key) WHERE \(column)=? ORDER BY face_id",
            [.integer(id)], until: { ids.count == limit },
            row: {
                try Task.checkCancellation()
                if try isInScope($0, keyColumn: 1, markerColumn: 2, scope: &scope) {
                    ids.append(sqlite3_column_int64($0, 0))
                }
            })
        return ids
    }

    /// Find a person when every search word starts a word in their name or nickname.
    public func photos(ofPeopleNamed text: String) throws -> Set<PhotoUID> {
        let words = MLTextIndexNormalizer.tokens(in: text)
        guard !words.isEmpty else { return [] }
        var uids: Set<PhotoUID> = []
        let people = try connection.withLock { try enteredPersons() }
        func matches(_ name: String?) -> Bool {
            guard let name else { return false }
            let tokens = MLTextIndexNormalizer.tokens(in: name)
            return words.allSatisfy { word in tokens.contains { $0.hasPrefix(word) } }
        }
        for (id, person) in people where !person.isHidden {
            if matches(person.details?.name) || matches(person.details?.contact?.nickname) {
                uids.formUnion(try photoIDs(of: id))
            }
        }
        return uids
    }

    /// Reject a vanished group and never overwrite a row that cannot be read.
    private func original(
        _ person: FacePersonID, checkingMembership: Bool = true
    ) throws -> (row: Original, value: Record) {
        var row: Original? = checkingMembership ? nil : Original()
        let details = "SELECT details FROM face_persons WHERE person_id=?1"
        let query =
            checkingMembership
            ? details + " UNION ALL SELECT NULL WHERE EXISTS(SELECT 1 FROM faces WHERE person_id=?1) LIMIT 1"
            : details
        try run(query, [.integer(person.rawValue)]) { row = Original(sealed: Self.blob($0, 0)) }
        guard let row, row.sealed?.isEmpty != true else { throw FaceStoreError.unavailable }
        do {
            return (row, try Record(row.sealed.map { try cipher.open($0, context: context(of: person)) }))
        } catch { throw FaceStoreError.unavailable }
    }

    func visiblePhotos(of id: FacePersonID, in library: Set<PhotoUID>) throws -> Set<PhotoUID> {
        guard try connection.withLock({ try !isPersonHidden(id) }) else { return [] }
        return try photoIDs(of: id).intersection(library)
    }

    func permitsPerson(_ id: FacePersonID) throws -> Bool {
        try connection.withLock { try original(id).value.details.hidden != true }
    }

    func containsVisibleFace(_ face: FaceInPhoto) throws -> Bool {
        try connection.withLock {
            guard face.store == peopleStoreID, let row = try member(face.face.id),
                row.face.uid == face.face.uid, row.person == face.person
            else { return false }
            return try !isPersonHidden(face.person)
        }
    }

    private func isPersonHidden(_ id: FacePersonID) throws -> Bool {
        guard let person = try enteredPersons(matching: id)[id] else { return false }
        guard let details = person.details else { throw FaceStoreError.unavailable }
        return details.hidden == true
    }

    @discardableResult
    func apply(_ edit: PersonEdit, in library: Set<PhotoUID>) throws -> PersonCorrection? {
        switch edit {
        case .update(let expected, let fields, let face):
            guard !fields.isEmpty else { return nil }
            return try update(expected, fields: fields, in: library, face: face)
        case .hide(let person, let hidden, let face):
            return try update(person, hidden: hidden, in: library, face: face)
        case .separate(let person, let photos):
            return try separate(photos, from: person, in: library)
        case .separateFace(let person, let face):
            return try separate([face.face.uid], from: person, in: library, face: face)
        case .merge(let people, let winner, let choices, let progress, let draft):
            return try merge(people, winner: winner, choices: choices, in: library, progress: progress, draft: draft)
        case .undo(let correction):
            guard correction.canUndo else { throw FaceStoreError.unavailable }
            try undo(correction)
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
                !["name", "birthDate", "coverID", "contact", "hidden", "userEditedAt"].contains($0.key)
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

    /// Recheck the membership that was shown, inside the write transaction.
    private func checkedMembers(
        of person: FacePerson, in library: Set<PhotoUID>,
        photos: Set<PhotoUID>? = nil, face: FaceInPhoto? = nil, requirePhoto: Bool = false
    ) throws {
        guard person.store == peopleStoreID else { throw FaceStoreError.changed }
        var actual: [FaceID: PhotoUID] = [:]
        try pages(of: person.id, editing: true) { page in
            for row in page where library.contains(row.face.uid) && photos?.contains(row.face.uid) != false {
                actual[row.face.id] = row.face.uid
            }
        }
        if requirePhoto && actual.isEmpty { throw FaceStoreError.unavailable }
        let viewed = photos.map { scope in person.members.filter { scope.contains($0.value) } } ?? person.members
        let expected = photos != nil && face != nil ? viewed.filter { $0.key == face?.face.id } : viewed
        if let face {
            guard person.contains(face), actual[face.face.id] == face.face.uid
            else { throw FaceStoreError.changed }
        }
        guard expected.allSatisfy({ actual[$0.key] == $0.value }),
            photos == nil || face != nil || actual.count == expected.count
        else { throw FaceStoreError.changed }
    }

    private func update(
        _ person: FacePerson, fields: [PersonField] = [], hidden: Bool? = nil, in library: Set<PhotoUID>,
        face: FaceInPhoto? = nil
    ) throws -> PersonCorrection {
        try correct(person.id) { change in
            let original = try original(person.id)
            guard !person.areDetailsUnreadable else { throw FaceStoreError.unavailable }
            for case .cover(let id?) in fields {
                guard let photo = person.members[id], library.contains(photo) else { throw FaceStoreError.invalidFace }
            }
            try checkedMembers(of: person, in: library, face: face, requirePhoto: true)
            var value = original.value
            let old = value.details
            guard (old.hidden ?? false) == person.isHidden else { throw FaceStoreError.changed }
            if let hidden {
                guard hidden != person.isHidden else { throw FaceStoreError.changed }
                value.details.hidden = hidden ? true : nil
            } else {
                guard !person.isHidden else { throw FaceStoreError.unavailable }
                for field in fields {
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

    private static func checkMergeCancellation(_ progress: Progress?) throws {
        try Task.checkCancellation()
        if progress?.isCancelled == true { throw CancellationError() }
    }

    /// The immutable cursor advances before each page is written. Every sealed face opens once.
    private func mergeAssignments(
        _ people: [FacePerson], in library: Set<PhotoUID>, progress: Progress?, change: inout PersonCorrection
    ) throws -> Bool {
        let selections = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.members) })
        let selectedCount = people.reduce(0) { $0 + $1.members.count }
        progress?.totalUnitCount = Int64(selectedCount) + 1
        var encountered = 0
        var confirmed = Set<FacePersonID>()
        var hasUnreadable = false
        var cursor: Int64?
        var count = 0
        repeat {
            try Self.checkMergeCancellation(progress)
            let condition = cursor == nil ? "" : " WHERE face_id>?"
            let parameters = (cursor.map { [Value.integer($0)] } ?? []) + [.integer(Int64(Self.facesPerPage))]
            var page: [(Member, Bool)] = []
            count = 0
            try run("SELECT \(Self.columns) FROM faces\(condition) ORDER BY face_id LIMIT ?", parameters) { statement in
                count += 1
                let id = sqlite3_column_int64(statement, 0)
                cursor = id
                guard let row = member(statement, requireIndex: false) else {
                    hasUnreadable = true
                    if let key = Self.blob(statement, 2),
                        try people.contains(where: {
                            guard let uid = $0.members[FaceID(rawValue: id)], library.contains(uid) else {
                                return false
                            }
                            return try photoKey(uid) == key
                        })
                    {
                        encountered += 1
                    }
                    return
                }
                guard let shown = selections[row.person] else { return }
                if let uid = shown[row.face.id] {
                    guard uid == row.face.uid, library.contains(uid) else { throw FaceStoreError.changed }
                    encountered += 1
                    confirmed.insert(row.person)
                }
                page.append((row, !Self.index(statement, agreesWith: row.person)))
            }
            if let progress {
                progress.totalUnitCount = max(
                    progress.totalUnitCount, progress.completedUnitCount + Int64(page.count) + 1)
            }
            for (row, repairIndex) in page {
                try assign(row, to: change.person, repairIndex: repairIndex, change: &change)
            }
            progress?.completedUnitCount += Int64(page.count)
        } while count == Self.facesPerPage
        guard encountered == selectedCount, confirmed.count == people.count else { throw FaceStoreError.changed }
        return hasUnreadable
    }

    func merge(
        _ people: [FacePerson], winner: FacePersonID, choices: FacePersonDetails?, in library: Set<PhotoUID>,
        progress: Progress? = nil, draft: PersonMergeDraft? = nil
    ) throws -> PersonCorrection {
        guard draft == nil || people.contains(where: { $0.id == draft?.person }),
            people.count > 1, Set(people.map(\.id)).count == people.count
        else { throw FaceStoreError.invalidFace }
        let correction = try correct(winner) { change in
            var result = try Record(nil)
            guard PersonMergeProposal.winner(in: people) == winner else { throw FaceStoreError.changed }
            for person in people {
                guard person.store == peopleStoreID else { throw FaceStoreError.changed }
                if let draft, draft.person == person.id, let face = draft.face, !person.contains(face) {
                    throw FaceStoreError.changed
                }
                let (row, value) = try original(person.id, checkingMembership: false)
                guard !person.isHidden, value.details.hidden != true, !person.areDetailsUnreadable,
                    value.details == person.details
                else { throw FaceStoreError.changed }
                try result.keepExtensions(from: value)
                change.originals[person.id] = row
            }
            result.details = try PersonMergeProposal(people, draft: draft).resolved(choosing: choices)
            let hasUnreadable = try mergeAssignments(people, in: library, progress: progress, change: &change)
            let hasUnreadableRetained = try mergeRetained(
                Set(people.map(\.id)), progress: progress, change: &change)
            try write(result, of: winner)
            change.restoresCachedMembers = true
            if !hasUnreadable && !hasUnreadableRetained {
                for person in people where person.id != winner { try save(Original(), for: person.id) }
            }
            try Self.checkMergeCancellation(progress)
        }
        if let progress { progress.completedUnitCount = progress.totalUnitCount }
        return correction
    }

    func separate(
        _ photos: Set<PhotoUID>, from person: FacePerson, in library: Set<PhotoUID>, face: FaceInPhoto? = nil
    ) throws -> PersonCorrection {
        guard !photos.isEmpty, photos.isSubset(of: library) else { throw FaceStoreError.invalidFace }
        return try correct(.new()) { change in
            let source = person.id
            let original = try original(source)
            try checkedMembers(of: person, in: library, photos: photos, face: face)
            var value = original.value
            guard !person.isHidden, value.details.hidden != true, value.details == person.details else {
                throw FaceStoreError.changed
            }
            if try decide(
                source, in: library, moving: photos, onlyFace: face?.face.id,
                cover: value.details.coverID, change: &change)
            {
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
        _ source: FacePersonID, in library: Set<PhotoUID>, moving: Set<PhotoUID>? = nil, onlyFace: FaceID? = nil,
        cover: FaceID? = nil,
        change: inout PersonCorrection
    ) throws -> Bool {
        var remaining = moving ?? []
        var movedCover = false
        try pages(of: source, editing: true) { page in
            for row in page where library.contains(row.face.uid) && (onlyFace == nil || onlyFace == row.face.id) {
                let moves = moving?.contains(row.face.uid) != false
                if moves {
                    remaining.remove(row.face.uid)
                    if row.face.id == cover { movedCover = true }
                }
                try assign(row, to: moves ? change.person : source, change: &change)
            }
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
        change.prior[row.face.id] = (row.face.uid, row.person, row.decided)
        var updated = row
        updated.person = person
        updated.decided = true
        try save(updated)
    }

    private func undo(_ change: PersonCorrection) throws {
        try connection.withLock {
            guard lastEdit === change.lease else { throw FaceStoreError.unavailable }
            groups = nil
            try transaction {
                for person in change.originals.keys {
                    let current = try original(person, checkingMembership: false)
                    guard current.row.sealed != nil || (change.restoresCachedMembers && person != change.person)
                    else { throw FaceStoreError.changed }
                }
                for (uid, edits) in Dictionary(grouping: change.prior, by: { $0.value.uid }) {
                    let key = try photoKey(uid)
                    var saved = try retainedPhoto(for: uid, key: key)
                    var edited = false
                    for (id, prior) in edits {
                        if var row = try member(id) {
                            guard row.face.uid == uid else { throw FaceStoreError.unavailable }
                            (row.person, row.decided) = (prior.person, prior.decided)
                            try save(row)
                        } else if let index = saved?.rows.firstIndex(where: { $0.id == id }) {
                            saved?.rows[index].person = prior.person.rawValue
                            saved?.rows[index].decided = prior.decided
                            edited = true
                        }
                    }
                    if let saved, edited {
                        try saveRetained(saved, for: uid, key: key)
                    }
                }
                for (person, row) in change.originals { try save(row, for: person) }
            }
            lastEdit = nil
            clearPeopleCache()
        }
    }

    private func correct(
        _ person: FacePersonID, _ body: (inout PersonCorrection) throws -> Void
    ) throws -> PersonCorrection {
        var change = PersonCorrection(person: person)
        try connection.withLock {
            try transaction { try body(&change) }
            if !change.originals.isEmpty || !change.prior.isEmpty {
                clearPeopleCache()
                lastEdit = change.lease
            } else {
                change.lease.invalidate()
            }
        }
        return change
    }

    // MARK: - Retained decisions

    private func openRetained(_ statement: OpaquePointer, key: Data) -> (PhotoUID, RetainedPhoto)? {
        guard let payload = Self.blob(statement, 1),
            let decoded = openIdentity(payload, context: photoContext(key, namespace: "retained-faces")),
            let photo = try? JSONDecoder().decode(RetainedPhoto.self, from: decoded.data.dropFirst(decoded.offset)),
            !photo.rows.isEmpty, Set(photo.rows.map(\.id)).count == photo.rows.count
        else { return nil }
        return (decoded.uid, photo)
    }

    /// A missing record has no dormant rows. An unverified record cannot authorize an edit.
    private func retainedPhoto(for uid: PhotoUID, key: Data) throws -> RetainedPhoto? {
        var result: RetainedPhoto?
        try run("SELECT photo_key,payload FROM retained_faces WHERE photo_key=?", [.blob(key)]) {
            guard let (owner, record) = openRetained($0, key: key), owner == uid else {
                throw FaceStoreError.unavailable
            }
            result = record
        }
        return result
    }

    private func saveRetained(_ photo: RetainedPhoto, for uid: PhotoUID, key: Data) throws {
        guard photo.hasManualAssignment else {
            try run("DELETE FROM retained_faces WHERE photo_key=?", [.blob(key)])
            return
        }
        var content = Self.encodeUID(uid)
        try content.append(JSONEncoder().encode(photo))
        let sealed = try cipher.seal(content, context: photoContext(key, namespace: "retained-faces"))
        try run("INSERT OR REPLACE INTO retained_faces VALUES(?,?)", [.blob(key), .blob(sealed)])
    }

    /// An unreadable snapshot can refer to any group, so keep the losing groups' details in that case.
    private func mergeRetained(
        _ participants: Set<FacePersonID>, progress: Progress?, change: inout PersonCorrection
    ) throws -> Bool {
        var cursor: Data?
        var count = 0
        var hasUnreadable = false
        repeat {
            let after = cursor == nil ? "" : " WHERE photo_key>?"
            let parameters = (cursor.map { [Value.blob($0)] } ?? []) + [.integer(Int64(Self.facesPerPage))]
            var updates: [(key: Data, uid: PhotoUID, photo: RetainedPhoto)] = []
            count = 0
            try run("SELECT photo_key,payload FROM retained_faces\(after) ORDER BY photo_key LIMIT ?", parameters) {
                try Self.checkMergeCancellation(progress)
                guard let key = Self.blob($0, 0) else { throw FaceStoreError.unavailable }
                cursor = key
                count += 1
                guard let (uid, saved) = openRetained($0, key: key) else {
                    hasUnreadable = true
                    return
                }
                var photo = saved
                var edited = false
                for index in photo.rows.indices {
                    let row = photo.rows[index]
                    let person = FacePersonID(rawValue: row.person)
                    guard participants.contains(person), person != change.person || !row.decided else { continue }
                    guard change.prior.updateValue((uid, person, row.decided), forKey: row.id) == nil else {
                        throw FaceStoreError.unavailable
                    }
                    photo.rows[index].person = change.person.rawValue
                    photo.rows[index].decided = true
                    edited = true
                }
                if edited { updates.append((key, uid, photo)) }
            }
            for (key, uid, photo) in updates {
                try Self.checkMergeCancellation(progress)
                try saveRetained(photo, for: uid, key: key)
            }
        } while count == Self.facesPerPage
        return hasUnreadable
    }

    // MARK: - Sealing

    private func photoContext(_ key: Data, namespace: String = "face-photo-identity") -> MLDerivedDataCipherContext {
        MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier, uid: PhotoUID(volumeID: "", nodeID: key.base64EncodedString()),
            artifactNamespace: namespace)
    }

    private func faceContext(_ key: Data, _ id: FaceID) -> MLDerivedDataCipherContext {
        photoContext(key, namespace: "face-\(id.rawValue)")
    }

    private func photoKey(_ uid: PhotoUID) throws -> Data {
        try cipher.tokenDigest(
            normalizedToken: Self.encodeUID(uid).base64EncodedString(),
            accountIdentifier: accountIdentifier, artifactNamespace: "face-photo-lookup")
    }

    private static func encodeUID(_ uid: PhotoUID) -> Data {
        var data = Data()
        for field in [uid.volumeID, uid.nodeID] {
            withUnsafeBytes(of: UInt64(field.utf8.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: field.utf8)
        }
        return data
    }

    private func openIdentity(
        _ sealed: Data, context: MLDerivedDataCipherContext
    ) -> (uid: PhotoUID, offset: Int, data: Data)? {
        guard let data = try? cipher.open(sealed, context: context) else { return nil }
        var offset = 0
        let uid: PhotoUID? = data.withUnsafeBytes { bytes in
            func string() -> String? {
                guard bytes.count - offset >= MemoryLayout<UInt64>.size else { return nil }
                let raw = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                offset += MemoryLayout<UInt64>.size
                guard let length = Int(exactly: raw), length <= bytes.count - offset else { return nil }
                let end = offset + length
                let result = String(bytes: bytes[offset..<end], encoding: .utf8)
                offset = end
                return result
            }
            guard let volume = string(), let node = string() else { return nil }
            return PhotoUID(volumeID: volume, nodeID: node)
        }
        guard let uid else { return nil }
        return (uid, offset, data)
    }

    private struct PeoplePhotoScope {
        let library: Set<PhotoUID>
        var keys: Set<Data>?
    }

    /// For a large library, resolve only the markers visited by this read. A small scope or an unverified
    /// marker can use the library's opaque keys directly.
    private func isInScope(
        _ statement: OpaquePointer, keyColumn: Int32, markerColumn: Int32, scope: inout PeoplePhotoScope
    ) throws -> Bool {
        guard let key = Self.blob(statement, keyColumn) else { throw FaceStoreError.unavailable }
        if scope.keys == nil {
            if scope.library.count > PeopleSearchToken.suggestionLimit,
                let uid = markerUID(statement, column: markerColumn, key: key)
            {
                return scope.library.contains(uid)
            }
            scope.keys = try scope.library.reduce(into: Set<Data>()) { keys, uid in
                try Task.checkCancellation()
                keys.insert(try photoKey(uid))
            }
        }
        return scope.keys?.contains(key) == true
    }

    private func context(of person: FacePersonID) -> MLDerivedDataCipherContext {
        MLDerivedDataCipherContext(
            accountIdentifier: accountIdentifier,
            uid: PhotoUID(volumeID: "", nodeID: String(person.rawValue)), artifactNamespace: "face-person")
    }

    /// The indexed person is only a lookup aid. Bind the sealed assignment to this account, photo and face.
    private func save(_ row: Member) throws {
        let face = row.face
        let key = try photoKey(face.uid)
        var data = Self.encodeUID(face.uid)
        for side in [face.box.x, face.box.y, face.box.width, face.box.height] {
            withUnsafeBytes(of: side.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        withUnsafeBytes(of: row.person.rawValue.littleEndian) { data.append(contentsOf: $0) }
        data.append(row.decided ? 1 : 0)
        data.append(row.embedding)
        let sealed = try cipher.seal(data, context: faceContext(key, face.id))
        try run(
            """
            INSERT INTO faces VALUES(?,?,?,?,?) ON CONFLICT(face_id) DO UPDATE SET
            person_id=excluded.person_id,quality=excluded.quality,payload=excluded.payload
            WHERE photo_key=excluded.photo_key
            """,
            [
                .integer(face.id.rawValue), .blob(key),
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
        let id = FaceID(rawValue: sqlite3_column_int64(statement, 0))
        guard let key = Self.blob(statement, 2), let sealed = Self.blob(statement, 4),
            let decoded = openIdentity(sealed, context: faceContext(key, id)),
            decoded.data.count - decoded.offset >= 41, (decoded.data.count - decoded.offset) % 2 == 1
        else {
            PhotoDiagnostics.shared.increment("ml.faces.unreadable")
            return nil
        }
        return decoded.data.withUnsafeBytes { bytes in
            let start = decoded.offset
            guard bytes[start + 40] <= 1 else { return nil }
            let person = FacePersonID(
                rawValue: Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: start + 32, as: Int64.self)))
            guard !requireIndex || Self.index(statement, agreesWith: person) else { return nil }
            let sides = (0..<4).map {
                Double(
                    bitPattern: UInt64(
                        littleEndian: bytes.loadUnaligned(fromByteOffset: start + $0 * 8, as: UInt64.self)))
            }
            guard let box = try? MLNormalizedRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3]) else {
                return nil
            }
            return Member(
                face: StoredFace(id: id, uid: decoded.uid, box: box), person: person, decided: bytes[start + 40] == 1,
                quality: sqlite3_column_double(statement, 3), embedding: decoded.data.dropFirst(start + 41))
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
        guard committed else {
            if let failure { throw failure }
            if let code = connection.lastFailureResultCode, code & 0xFF == SQLITE_FULL { throw POSIXError(.ENOSPC) }
            throw FaceStoreError.unavailable
        }
    }

    /// Call inside `withLock`. Reads rows until the statement ends or the caller has enough.
    private func run(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        try run(sql, values, until: { false }, row: row)
    }

    private func run(
        _ sql: String, _ values: [Value], until complete: () -> Bool, row: (OpaquePointer) throws -> Void
    ) throws {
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
            if complete() { return }
            step = sqlite3_step(statement)
        }
        guard connection.requireOperationalRecordingSQLiteError(step == SQLITE_DONE) else {
            if step & 0xFF == SQLITE_FULL { throw POSIXError(.ENOSPC) }
            throw FaceStoreError.unavailable
        }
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
