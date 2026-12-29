import Foundation
import PhotosCore

/// How closely the details of two different files must agree before the screen lists them together.
/// Every rule needs the same kind (photo or video) and a known camera, and leaves out a copy whose details are unknown.
/// The capture time of a node is the server's whole second; every rule but `sameMoment` compares it exactly. A video also
/// needs the same length within `PossibleDuplicatePolicy.durationTolerance`.
public enum PossibleDuplicateRule: Sendable, CaseIterable {
    /// The same camera and the same dimensions in either orientation. A place may be missing on one copy.
    case strict
    /// The same camera and the same aspect ratio in either orientation, within
    /// `PossibleDuplicatePolicy.aspectTolerancePercent` of the first copy's ratio, so a smaller copy counts. A place may
    /// be missing on one copy.
    case sameShape
    /// Nothing more: copies of another camera, place or size count too.
    case sameSecond
    /// The camera and the shape of `sameShape`, taken within `PossibleDuplicatePolicy.momentSeconds` and
    /// `PossibleDuplicatePolicy.momentMeters` of the first copy. Both places must be known.
    case sameMoment
}

/// The rule and the kinds of copies that a check of different files takes.
public struct PossibleDuplicatePolicy: Sendable, Equatable {
    public let rule: PossibleDuplicateRule
    public let includesVideos: Bool
    /// The most photos that one check reads, and whose details it holds at a time. The saved details carry the rest
    /// over to the next check.
    let readLimit: Int
    /// The number of listed photos at which a check stops, so a large library cannot fill the memory. Older photos
    /// follow when listed ones leave the library.
    let listLimit: Int

    /// The largest difference of the aspect ratio, in percent of the first copy's ratio. A difference of exactly this
    /// much counts.
    public static let aspectTolerancePercent = 1.0
    /// The largest difference of a video's length, in seconds.
    public static let durationTolerance = 0.5
    /// The longest time between two photos of the same moment, in seconds.
    static let momentSeconds = 10.0
    /// The longest distance between two photos of the same moment, in meters.
    static let momentMeters = 200.0
    /// The most photos in one candidate group of the same moment. It bounds the comparisons, one read, and the group.
    static let momentGroupSize = PhotoUID.nodeBatchSize

    /// The rule of the apps on every platform: the same shape, so a smaller copy counts, and videos too.
    public static let standard = PossibleDuplicatePolicy(rule: .sameShape, includesVideos: true)
    /// The rule of the apps for photos taken moments apart.
    public static let moments = PossibleDuplicatePolicy(
        rule: .sameMoment, includesVideos: true, readLimit: 2_000, listLimit: 10_000)

    public init(rule: PossibleDuplicateRule, includesVideos: Bool, readLimit: Int = .max, listLimit: Int = .max) {
        self.rule = rule
        self.includesVideos = includesVideos
        self.readLimit = readLimit
        self.listLimit = listLimit
    }

    /// The candidate groups of this rule, from the library alone, without a request.
    func candidates(of items: [PhotoItem], excluding known: [[PhotoUID]]) -> [[PhotoUID]] {
        rule == .sameMoment
            ? PossibleDuplicateCandidates.runs(of: items, excluding: known, includesVideos: includesVideos)
            : PossibleDuplicateCandidates.groups(of: items, sameBytes: known, includesVideos: includesVideos)
    }

    /// The groups of copies that match the first copy of their group, from candidate groups and the details that the
    /// reads found. A copy without read details, or with a detail that the rule needs unknown, is left out. The copies
    /// that do not match the first copy form the next group in the same way. With `pictures`, copies also need the same
    /// picture, and a copy without one is left out.
    public func groups(
        of candidates: [[PhotoUID]], fingerprints: [PhotoUID: ExactDuplicateFingerprint],
        pictures: [PhotoUID: PictureSignature]? = nil
    ) -> [PossibleDuplicateGroup] {
        comparedGroups(of: candidates, fingerprints: fingerprints, pictures: pictures) { true } ?? []
    }

    /// The anchor order matters. Only exact requirements can split a bucket. Tolerances
    /// (distance, aspect ratio and time for moments) are still measured from its first remaining photo.
    func comparedGroups(
        of candidates: [[PhotoUID]], fingerprints: [PhotoUID: ExactDuplicateFingerprint],
        pictures: [PhotoUID: PictureSignature]?, canContinue: () -> Bool
    ) -> [PossibleDuplicateGroup]? {
        struct Key: Hashable {
            let video: Bool
            let camera: String?
            let time: Date?
        }
        let slice = 256
        var groups: [PossibleDuplicateGroup] = []
        var comparisons = 0
        for candidate in candidates {
            var buckets: [Key: [Int]] = [:]
            for (index, uid) in candidate.enumerated() {
                if Task.isCancelled { return nil }
                guard pictures == nil || pictures?[uid] != nil,
                    let details = fingerprints[uid], isComparable(details)
                else { continue }
                let key = Key(
                    video: Self.isVideo(details) == true, camera: rule == .sameSecond ? nil : details.device,
                    time: rule == .sameMoment ? nil : details.captureTime)
                buckets[key, default: []].append(index)
            }
            var ordered: [(Int, PossibleDuplicateGroup)] = []
            for indices in buckets.values where indices.count > 1 {
                var used = Set<Int>()
                for (offset, start) in indices.enumerated() where !used.contains(start) {
                    let anchor = candidate[start]
                    guard let first = fingerprints[anchor] else { continue }
                    let left = pictures?[anchor]
                    var members = [anchor]
                    var differences = Set<ExactDuplicateDetail>()
                    for index in indices.dropFirst(offset + 1) where !used.contains(index) {
                        if comparisons.isMultiple(of: slice) && (Task.isCancelled || !canContinue()) { return nil }
                        comparisons += 1
                        let uid = candidate[index]
                        guard let other = fingerprints[uid], matches(first, other) else { continue }
                        if let pictures {
                            guard let left, let right = pictures[uid], left.isSamePicture(as: right) else { continue }
                        }
                        members.append(uid)
                        used.insert(index)
                        differences.formUnion(ExactDuplicateDetail.allCases.filter { !first.equals(other, in: $0) })
                    }
                    if members.count > 1 {
                        ordered.append(
                            (
                                start,
                                PossibleDuplicateGroup(
                                    members: members,
                                    differences: ExactDuplicateDetail.allCases.filter(differences.contains))
                            ))
                    }
                }
            }
            groups += ordered.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return groups
    }

    /// The details that every comparison needs are known.
    private func isComparable(_ details: ExactDuplicateFingerprint) -> Bool {
        guard !details.matchesOnlyItsNode, details.captureTime != nil, let isVideo = Self.isVideo(details),
            details.device?.isEmpty == false
        else { return false }
        if isVideo, !includesVideos || details.durationSeconds == nil { return false }
        if rule == .sameMoment, details.latitude == nil || details.longitude == nil { return false }
        return rule == .sameSecond || Self.sides(details) != nil
    }

    private func matches(_ first: ExactDuplicateFingerprint, _ other: ExactDuplicateFingerprint) -> Bool {
        guard Self.isVideo(first) == Self.isVideo(other),
            rule == .sameMoment ? Self.momentsAgree(first, other) : first.captureTime == other.captureTime
        else { return false }
        if Self.isVideo(first) == true,
            let length = first.durationSeconds, let otherLength = other.durationSeconds,
            abs(length - otherLength) > Self.durationTolerance
        {
            return false
        }
        switch rule {
        case .sameSecond:
            return true
        case .strict:
            return first.device == other.device && Self.placesAgree(first, other)
                && Self.sides(first).map { [$0.short, $0.long] } == Self.sides(other).map { [$0.short, $0.long] }
        case .sameShape:
            return Self.placesAgree(first, other) && Self.shapesAgree(first, other)
        case .sameMoment:
            return Self.shapesAgree(first, other)
        }
    }

    /// The same camera, and an aspect ratio within `aspectTolerancePercent` of the first copy's ratio.
    private static func shapesAgree(_ first: ExactDuplicateFingerprint, _ other: ExactDuplicateFingerprint) -> Bool {
        guard first.device == other.device, let sides = Self.sides(first), let otherSides = Self.sides(other)
        else { return false }
        // |long/short - otherLong/otherShort| <= percent/100 * long/short, multiplied out. A `Double` holds the products
        // of real dimensions exactly, and the products of damaged ones do not overflow.
        let crossed = Double(sides.long) * Double(otherSides.short)
        let difference = abs(crossed - Double(otherSides.long) * Double(sides.short))
        return 100 * difference <= Self.aspectTolerancePercent * crossed
    }

    /// Both copies were taken within `momentSeconds` and `momentMeters`. At this distance the Earth counts as flat.
    private static func momentsAgree(_ first: ExactDuplicateFingerprint, _ other: ExactDuplicateFingerprint) -> Bool {
        guard let time = first.captureTime, let otherTime = other.captureTime,
            let latitude = first.latitude, let longitude = first.longitude,
            let otherLatitude = other.latitude, let otherLongitude = other.longitude,
            abs(time.timeIntervalSince(otherTime)) <= momentSeconds
        else { return false }
        let metersPerDegree = 111_320.0
        let north = (otherLatitude - latitude) * metersPerDegree
        let east =
            (otherLongitude - longitude).remainder(dividingBy: 360) * metersPerDegree * cos(latitude * .pi / 180)
        return hypot(north, east) <= momentMeters
    }

    /// Nil while the file type is unknown.
    static func isVideo(_ details: ExactDuplicateFingerprint) -> Bool? {
        guard let type = details.mimeType, !type.isEmpty else { return nil }
        return type.hasPrefix("video/")
    }

    /// The shorter and the longer side, so the orientation does not count. Nil while a side is unknown or zero.
    private static func sides(_ details: ExactDuplicateFingerprint) -> (short: Int, long: Int)? {
        guard let width = details.pixelWidth, let height = details.pixelHeight, width > 0, height > 0 else {
            return nil
        }
        return (min(width, height), max(width, height))
    }

    /// The places are equal, or one copy has none.
    private static func placesAgree(_ first: ExactDuplicateFingerprint, _ other: ExactDuplicateFingerprint) -> Bool {
        guard let latitude = first.latitude, let longitude = first.longitude,
            let otherLatitude = other.latitude, let otherLongitude = other.longitude
        else { return true }
        return latitude == otherLatitude && longitude == otherLongitude
    }
}

/// Different files whose details say that they may show the same photo. The person compares them and moves the copy
/// that they do not need to the trash in the viewer; no merge takes them.
public struct PossibleDuplicateGroup: Sendable, Equatable, Identifiable {
    /// The first member, which every other member matches.
    public var id: String { members.first.map { "\($0.volumeID)/\($0.nodeID)" } ?? "" }
    public let members: [PhotoUID]
    /// The details that are not equal for every member, in `ExactDuplicateDetail` order.
    public let differences: [ExactDuplicateDetail]

    public init(members: [PhotoUID], differences: [ExactDuplicateDetail]) {
        self.members = members
        self.differences = differences
    }
}

/// The result of the check of possibly identical photos.
public struct PossibleDuplicateScan: Sendable, Equatable {
    public let groups: [PossibleDuplicateGroup]
    /// The file size of each member that its node states.
    public let byteSizes: [PhotoUID: Int64]
    /// The details of each member, so the groups can follow a copy that leaves without a new read.
    public let fingerprints: [PhotoUID: ExactDuplicateFingerprint]

    public init(
        groups: [PossibleDuplicateGroup] = [], byteSizes: [PhotoUID: Int64] = [:],
        fingerprints: [PhotoUID: ExactDuplicateFingerprint] = [:]
    ) {
        self.groups = groups
        self.byteSizes = byteSizes
        self.fingerprints = fingerprints
    }
}

/// Missing prerequisites defer the check. Only a failed read offers another attempt.
public enum PossibleDuplicateCheck: Sendable, Equatable {
    case checked(PossibleDuplicateScan)
    case deferred
    case failed
    case interrupted(FailureCause)

    var scan: PossibleDuplicateScan? {
        if case .checked(let scan) = self { return scan }
        return nil
    }
}

/// The candidates of the check of possibly identical photos, from the library alone, without a request.
public enum PossibleDuplicateCandidates {
    /// Groups of two or more library items with the same capture second and the same kind, in the order of `items`.
    /// Leaves out burst photos, the paired videos of Live Photos, videos unless `includesVideos`, and every copy of
    /// `sameBytes` after its first one, because the lists of identical copies already hold those pairs. Every member
    /// of a group has the same known moment within the second; a second with two or more known moments leaves out its
    /// items without a moment.
    public static func groups(of items: [PhotoItem], sameBytes: [[PhotoUID]], includesVideos: Bool) -> [[PhotoUID]] {
        var keys: [SecondAndKind] = []
        var itemsByKey: [SecondAndKind: [PhotoItem]] = [:]
        for item in eligible(items, excluding: sameBytes, includesVideos: includesVideos) {
            let key = SecondAndKind(
                second: Int64(item.captureTime.timeIntervalSince1970.rounded(.down)), isVideo: item.isVideo)
            if itemsByKey[key] == nil { keys.append(key) }
            itemsByKey[key, default: []].append(item)
        }
        return keys.flatMap { moments(of: itemsByKey[$0] ?? []) }.filter { $0.count > 1 }
    }

    /// Runs of two or more photos, or of videos, that each follow the one before within `momentSeconds`: the newest run
    /// first, and the earliest photo of a run first. A run ends after `momentGroupSize` photos, so a pair across that
    /// cut is not found. Leaves out what `groups` leaves out, and every copy of `known` after its first one.
    static func runs(of items: [PhotoItem], excluding known: [[PhotoUID]], includesVideos: Bool) -> [[PhotoUID]] {
        let sorted = eligible(items, excluding: known, includesVideos: includesVideos)
            .map { (time: $0.captureTime, uid: $0.uid, isVideo: $0.isVideo) }
            .sorted { ($0.time, $0.uid.nodeID) < ($1.time, $1.uid.nodeID) }
        var runs: [[(time: Date, uid: PhotoUID, isVideo: Bool)]] = []
        for isVideo in [false, true] {
            var run: [(time: Date, uid: PhotoUID, isVideo: Bool)] = []
            for photo in sorted where photo.isVideo == isVideo {
                if let last = run.last,
                    run.count == PossibleDuplicatePolicy.momentGroupSize
                        || photo.time.timeIntervalSince(last.time) > PossibleDuplicatePolicy.momentSeconds
                {
                    if run.count > 1 { runs.append(run) }
                    run.removeAll(keepingCapacity: run.count == 1)
                }
                run.append(photo)
            }
            if run.count > 1 { runs.append(run) }
        }
        return runs.sorted { $0[0].time > $1[0].time }.map { $0.map(\.uid) }
    }

    /// The items without burst photos, paired videos of Live Photos, videos unless `includesVideos`, and every copy of
    /// `known` after its first one.
    private static func eligible(
        _ items: [PhotoItem], excluding known: [[PhotoUID]], includesVideos: Bool
    ) -> some Sequence<PhotoItem> {
        let pairedVideos = Set(items.compactMap(\.relatedVideoUID))
        let laterCopies = Set(known.flatMap { $0.dropFirst() })
        return items.lazy.filter {
            !$0.isBurstCandidate && !pairedVideos.contains($0.uid) && !laterCopies.contains($0.uid)
                && (includesVideos || !$0.isVideo)
        }
    }

    private struct SecondAndKind: Hashable {
        let second: Int64
        let isVideo: Bool
    }

    /// Splits the items of one second by their known moment to the millisecond. With one known moment or none, every
    /// item of the second is one group. With two or more, an item without a moment could belong to either, so it is
    /// left out; the result never depends on the order of the items.
    private static func moments(of items: [PhotoItem]) -> [[PhotoUID]] {
        let known = Set(items.compactMap(millisecond))
        guard known.count > 1 else { return [items.map(\.uid)] }
        var keys: [Int64] = []
        var groups: [Int64: [PhotoUID]] = [:]
        for item in items {
            guard let key = millisecond(of: item) else { continue }
            if groups[key] == nil { keys.append(key) }
            groups[key, default: []].append(item.uid)
        }
        return keys.compactMap { groups[$0] }
    }

    /// The known moment of `item` in whole milliseconds, nil without one.
    private static func millisecond(of item: PhotoItem) -> Int64? {
        item.timelineOrder?.exactCaptureTime.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) }
    }
}
