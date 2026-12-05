import Foundation
import KeychainTestSupport
import OnThisDayWidgetWriter
import Testing

@testable import OnThisDayWidgetCore
@testable import PhotosCore

/// The photos of the last stored day stay in the widget, with their capture date, until the app writes the folder
/// again; every other state keeps its rule.
@Suite struct OnThisDayWidgetEarlierDayTests {
    private static let vienna = TimeZone(identifier: "Europe/Vienna")!
    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = vienna
        return calendar
    }

    private static func day(_ year: Int, _ month: Int, _ day: Int) -> DateInterval {
        let start = calendar.date(from: DateComponents(year: year, month: month, day: day))!
        return calendar.dateInterval(of: .day, for: start)!
    }

    private static let english = Locale(identifier: "en_US")
    private static let german = Locale(identifier: "de_DE")

    // MARK: Capture day

    @Test func theCaptureDayIsTheStoredDayYearsEarlier() throws {
        let stored = Self.day(2026, 12, 4)
        let captureDay = try #require(
            OnThisDayWidgetCaptureDay(storedDay: stored.start, yearsAgo: 3, calendar: Self.calendar))
        #expect(captureDay.knowsDay)
        #expect(captureDay.yearLabel(locale: Self.english) == "2023")
        #expect(captureDay.start == Self.day(2023, 12, 4).start)
        #expect(captureDay.label(locale: Self.english) == "Dec 4, 2023")
        #expect(captureDay.label(locale: Self.german) == "4. Dez. 2023")
    }

    /// On February 28 of a common year the widget also shows February 29 of earlier leap years. Their day is not
    /// certain, so they show the month and the year only; every other year keeps its day.
    @Test func february28OfACommonYearShowsOnlyTheMonthForALeapYear() throws {
        let stored = Self.day(2027, 2, 28)
        let leap = try #require(
            OnThisDayWidgetCaptureDay(storedDay: stored.start, yearsAgo: 3, calendar: Self.calendar))
        #expect(!leap.knowsDay)
        #expect(leap.label(locale: Self.english) == "February 2024")
        #expect(leap.label(locale: Self.german) == "Februar 2024")
        let common = try #require(
            OnThisDayWidgetCaptureDay(storedDay: stored.start, yearsAgo: 1, calendar: Self.calendar))
        #expect(common.knowsDay)
        #expect(common.label(locale: Self.english) == "Feb 28, 2026")

        let leapDay = try #require(
            OnThisDayWidgetCaptureDay(storedDay: Self.day(2028, 2, 29).start, yearsAgo: 4, calendar: Self.calendar))
        #expect(leapDay.label(locale: Self.english) == "Feb 29, 2024")
        let leapYearFebruary28 = try #require(
            OnThisDayWidgetCaptureDay(storedDay: Self.day(2028, 2, 28).start, yearsAgo: 4, calendar: Self.calendar))
        #expect(leapYearFebruary28.label(locale: Self.english) == "Feb 28, 2024", "February 28 of a leap year")
        let monthEnd = try #require(
            OnThisDayWidgetCaptureDay(storedDay: Self.day(2027, 4, 30).start, yearsAgo: 3, calendar: Self.calendar))
        #expect(monthEnd.label(locale: Self.english) == "Apr 30, 2024", "a month of the same length")
    }

    /// The capture year is written as its calendar and locale write it, never as a bare number of another calendar's
    /// count: the Japanese calendar shows its era, the Chinese calendar its cycle name, Arabic its own digits.
    @Test func theCaptureYearFollowsTheCalendarAndTheLocale() throws {
        func year(_ identifier: Calendar.Identifier, _ locale: String) throws -> String {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = Self.vienna
            let stored = try #require(
                calendar.date(byAdding: .year, value: 3, to: Self.day(2023, 12, 4).start.addingTimeInterval(3_600)))
            let captureDay = try #require(
                OnThisDayWidgetCaptureDay(storedDay: stored, yearsAgo: 3, calendar: calendar))
            return captureDay.yearLabel(locale: Locale(identifier: locale))
        }
        #expect(try year(.gregorian, "en_US") == "2023")
        #expect(try year(.gregorian, "ar_EG") == "٢٠٢٣")
        let japanese = try year(.japanese, "ja_JP")
        #expect(japanese.contains("令和"), "\(japanese)")
        #expect(japanese != "5")
        let chinese = try year(.chinese, "zh_CN")
        #expect(!chinese.contains("40"), "\(chinese)")
        #expect(chinese.contains("卯"), "\(chinese)")
    }

    @Test func noCaptureDayWithoutAnEarlierYear() {
        let stored = Self.day(2026, 12, 4).start
        #expect(OnThisDayWidgetCaptureDay(storedDay: stored, yearsAgo: 0, calendar: Self.calendar) == nil)
        #expect(OnThisDayWidgetCaptureDay(storedDay: stored, yearsAgo: -1, calendar: Self.calendar) == nil)
    }

    /// At the lower limit of its dates a calendar does not go back a year (it keeps the day or jumps to a later date),
    /// so the "capture day" would not be earlier. Such a photo gets no capture day and therefore shows no photo.
    @Test func noCaptureDayWhenTheCalendarCannotGoBack() throws {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = Self.vienna
        let limit = try #require(calendar.date(byAdding: .year, value: -100_000, to: Self.day(2026, 12, 4).start))
        let stored = calendar.startOfDay(for: limit)
        let back = try #require(calendar.date(byAdding: .year, value: -1, to: stored))
        #expect(calendar.startOfDay(for: back) >= stored, "the calendar does not go back at its limit")
        #expect(OnThisDayWidgetCaptureDay(storedDay: stored, yearsAgo: 1, calendar: calendar) == nil)
    }

    /// The reader gives the photos of a stored February 28 their capture day in the stored time zone, with the month
    /// only for a leap year.
    @Test func theReaderLabelsTheStoredFebruary28() throws {
        let world = try World()
        let stored = Self.day(2027, 2, 28)
        #expect(world.write(stored, years: [1, 3]))
        let content = world.folder.read(
            now: stored.end.addingTimeInterval(3_600), timeZone: Self.vienna, calendar: Self.calendar
        ).content
        guard case .otherDayPhotos(let photos) = content else {
            Issue.record("expected the photos of an earlier day, got \(content)")
            return
        }
        #expect(photos.map { $0.captureDay?.label(locale: Self.english) } == ["Feb 28, 2026", "February 2024"])
    }

    /// A manifest of another version shows no photo, neither as today nor as an earlier day.
    @Test func aManifestOfAnotherVersionShowsNoPhoto() throws {
        let world = try World()
        let stored = Self.day(2026, 12, 4)
        #expect(world.write(stored, years: [1]))
        let keys = try #require(try world.folder.storedKeys())
        let name = OnThisDayWidgetFolder.manifestName
        let url = try #require(world.folder.url).appendingPathComponent(name)
        let plain = try #require(OnThisDayWidgetFolder.open(try Data(contentsOf: url), name: name, keys: keys))
        var json = try #require(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        json["version"] = OnThisDayWidgetManifest.currentVersion + 1
        try OnThisDayWidgetFolder.seal(try JSONSerialization.data(withJSONObject: json), name: name, keys: keys)
            .write(to: url)
        for now in [stored.start.addingTimeInterval(3_600), stored.end.addingTimeInterval(3_600)] {
            #expect(world.folder.read(now: now, timeZone: Self.vienna, calendar: Self.calendar).content == .openApp)
        }
    }

    /// A manifest whose time zone this device does not know takes the reader's time zone for its capture days.
    @Test func anUnknownStoredTimeZoneFallsBackToTheReadersTimeZone() throws {
        let world = try World()
        let stored = Self.day(2026, 12, 4)
        #expect(world.write(stored, years: [3]))
        let keys = try #require(try world.folder.storedKeys())
        let name = OnThisDayWidgetFolder.manifestName
        let url = try #require(world.folder.url).appendingPathComponent(name)
        let plain = try #require(OnThisDayWidgetFolder.open(try Data(contentsOf: url), name: name, keys: keys))
        var json = try #require(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        json["timeZoneIdentifier"] = "Nowhere/Unknown"
        try OnThisDayWidgetFolder.seal(try JSONSerialization.data(withJSONObject: json), name: name, keys: keys)
            .write(to: url)
        let content = world.folder.read(
            now: stored.end.addingTimeInterval(3_600), timeZone: Self.vienna, calendar: Self.calendar
        ).content
        guard case .otherDayPhotos(let photos) = content else {
            Issue.record("expected the photos of another day, got \(content)")
            return
        }
        #expect(photos.first?.captureDay?.start == Self.day(2023, 12, 4).start)
    }

    /// A day without memories in a library without a photo from an earlier year reads as `.noEarlierPhotos`; another
    /// day of such a library shows the open-app text, and a manifest written before the field existed reads as a
    /// library with earlier photos.
    @Test func aLibraryWithoutAnEarlierYearReadsAsNoEarlierPhotos() throws {
        let world = try World()
        let stored = Self.day(2026, 12, 4)
        let inside = stored.start.addingTimeInterval(3_600)
        #expect(world.write(stored, years: [], hasMemories: false, hasEarlierPhotos: false))
        #expect(
            world.folder.read(now: inside, timeZone: Self.vienna, calendar: Self.calendar).content == .noEarlierPhotos)
        let later = stored.end.addingTimeInterval(3_600)
        #expect(world.folder.read(now: later, timeZone: Self.vienna, calendar: Self.calendar).content == .openApp)
        #expect(world.write(stored, years: [], hasMemories: false, hasEarlierPhotos: true))
        #expect(world.folder.read(now: inside, timeZone: Self.vienna, calendar: Self.calendar).content == .noMemories)

        // The manifest of an earlier build has no such field.
        #expect(world.write(stored, years: [], hasMemories: false, hasEarlierPhotos: false))
        let keys = try #require(try world.folder.storedKeys())
        let name = OnThisDayWidgetFolder.manifestName
        let url = try #require(world.folder.url).appendingPathComponent(name)
        let plain = try #require(OnThisDayWidgetFolder.open(try Data(contentsOf: url), name: name, keys: keys))
        var json = try #require(try JSONSerialization.jsonObject(with: plain) as? [String: Any])
        #expect(json["hasEarlierPhotos"] as? Bool == false, "the field is stored")
        json.removeValue(forKey: "hasEarlierPhotos")
        try OnThisDayWidgetFolder.seal(try JSONSerialization.data(withJSONObject: json), name: name, keys: keys)
            .write(to: url)
        #expect(world.folder.read(now: inside, timeZone: Self.vienna, calendar: Self.calendar).content == .noMemories)
    }

    /// A manifest exactly as the build before this field wrote it, a day without memories: the widget shows "No
    /// memories on this day", never the text for a library without earlier photos.
    @Test func aManifestOfTheEarlierBuildReadsAsALibraryWithEarlierPhotos() throws {
        let world = try World()
        let stored = Self.day(2026, 12, 4)
        #expect(world.write(stored, years: [], hasMemories: false, hasEarlierPhotos: false))
        let keys = try #require(try world.folder.storedKeys())
        let name = OnThisDayWidgetFolder.manifestName
        let url = try #require(world.folder.url).appendingPathComponent(name)
        let earlierBuild = """
            {"version":1,"isPreparing":false,"validFrom":\(stored.start.timeIntervalSinceReferenceDate),\
            "validUntil":\(stored.end.timeIntervalSinceReferenceDate),"timeZoneIdentifier":"Europe/Vienna",\
            "hasMemories":false,"photos":[]}
            """
        try OnThisDayWidgetFolder.seal(Data(earlierBuild.utf8), name: name, keys: keys).write(to: url)
        let now = stored.start.addingTimeInterval(3_600)
        #expect(world.folder.read(now: now, timeZone: Self.vienna, calendar: Self.calendar).content == .noMemories)
    }

    // MARK: Presentation

    /// A photo of an earlier day shows its capture date on the Home Screen and the Lock Screen, never a number of
    /// years; without a capture day it shows no photo.
    @Test func anEarlierPhotoNeverShowsANumberOfYears() throws {
        let captureDay = try #require(
            OnThisDayWidgetCaptureDay(storedDay: Self.day(2026, 12, 4).start, yearsAgo: 2, calendar: Self.calendar))
        let photo = OnThisDayWidgetPhoto(yearsAgo: 2, jpeg: Data([2]), linkToken: "token", captureDay: captureDay)
        let earlier = OnThisDayWidgetContent.otherDayPhotos([photo])
        #expect(
            OnThisDayWidgetPresentation(content: earlier, photoIndex: 0, surface: .homeScreen)
                == .otherDayPhoto(photo, captureDay))
        #expect(
            OnThisDayWidgetPresentation(content: earlier, photoIndex: 0, surface: .lockScreen)
                == .captureDay(captureDay))
        #expect(
            OnThisDayWidgetPresentation(content: earlier, photoIndex: 0, surface: .homeScreen).route
                == .onThisDayPhoto(token: "token"))

        let undated = OnThisDayWidgetContent.otherDayPhotos([OnThisDayWidgetPhoto(yearsAgo: 2, jpeg: Data([2]))])
        for surface in [OnThisDayWidgetPresentation.Surface.homeScreen, .lockScreen] {
            #expect(
                OnThisDayWidgetPresentation(content: undated, photoIndex: 0, surface: surface) == .message(.openApp))
        }
        let unread = OnThisDayWidgetContent.otherDayPhotos([
            OnThisDayWidgetPhoto(yearsAgo: 2, jpeg: nil, captureDay: captureDay)
        ])
        #expect(OnThisDayWidgetPresentation(content: unread, photoIndex: 0, surface: .homeScreen) == .message(.openApp))
    }

    /// The photos of an earlier day turn hourly, one round, and then the widget reads the folder again.
    @Test func theEarlierPhotosTurnOneRoundAndThenAskAgain() {
        let photos = (1...3).map { OnThisDayWidgetPhoto(yearsAgo: $0, jpeg: Data([UInt8($0)])) }
        let now = Self.day(2026, 12, 6).start.addingTimeInterval(600)
        let entries = OnThisDayWidgetTimeline.entries(content: .otherDayPhotos(photos), validUntil: nil, now: now)
        #expect(entries.map(\.date) == [0, 1, 2].map { now.addingTimeInterval(Double($0) * 3_600) })
        #expect(Set(entries.compactMap(\.photoIndex)) == [0, 1, 2])
        #expect(entries.allSatisfy { $0.content == .otherDayPhotos(photos) })
        #expect(
            OnThisDayWidgetTimeline.nextReload(content: .otherDayPhotos(photos), now: now)
                == now.addingTimeInterval(3 * 3_600))
        #expect(
            OnThisDayWidgetTimeline.entries(content: .otherDayPhotos([]), validUntil: nil, now: now) == [
                .init(date: now, content: .openApp)
            ])
    }

    // MARK: Timeline guarantee

    /// Every folder state at every time point, for the Home Screen and the Lock Screen:
    /// - off, signed out and without an App Group: every entry is off;
    /// - the states that cannot tell (locked, a Keychain error, half a folder, a manifest that cannot be read or does
    ///   not open, the placeholder that hides a memory): no entry carries a photo;
    /// - stored photos: every entry carries a photo, also after several midnights without the app; inside the stored
    ///   day it shows its number of years, outside it its capture date, never a number of years;
    /// - a day without memories: no photo; a day whose photo files are gone: no drawn photo, the Lock Screen keeps its
    ///   years or dates from the manifest;
    /// - every entry has a link, and every state with photos asks again by itself.
    @Test func everyFolderStateAtEveryTimePointKeepsItsRule() throws {
        let stored = Self.day(2026, 12, 4)
        let timePoints = [
            stored.start.addingTimeInterval(3_600), stored.end.addingTimeInterval(-60), stored.end,
            stored.end.addingTimeInterval(3 * 86_400), stored.end.addingTimeInterval(40 * 86_400),
        ]
        for state in FolderState.allCases {
            let world = try World(state: state, day: stored)
            for now in timePoints {
                for surface in [OnThisDayWidgetPresentation.Surface.homeScreen, .lockScreen] {
                    let timeline = OnThisDayWidgetTimeline.timeline(
                        folder: world.folder, surface: surface, now: now, timeZone: Self.vienna,
                        calendar: Self.calendar)
                    let label = "\(state) at \(now.timeIntervalSince(stored.start) / 3_600) h, \(surface)"
                    #expect(!timeline.entries.isEmpty, "\(label)")
                    for entry in timeline.entries {
                        Self.expectRule(of: state, for: entry, surface: surface, storedDay: stored, label: label)
                    }
                    if state.hasPhotos {
                        #expect(timeline.nextReload != nil, "\(label): the photos keep turning")
                    }
                }
            }
        }
    }

    private static func expectRule(
        of state: FolderState, for entry: OnThisDayWidgetTimeline.Entry,
        surface: OnThisDayWidgetPresentation.Surface, storedDay: DateInterval, label: String
    ) {
        let presentation = OnThisDayWidgetPresentation(
            content: entry.content, photoIndex: entry.photoIndex, surface: surface)
        let carriesPhoto: Bool
        switch entry.content {
        case .photos, .otherDayPhotos: carriesPhoto = true
        case .off, .locked, .preparing, .openApp, .noMemories, .noEarlierPhotos: carriesPhoto = false
        }
        #expect(AppRouteURL.url(for: presentation.route).scheme == "encryptedmemories", "\(label)")
        switch state {
        case .noAppGroup, .off, .signedOut:
            #expect(entry.content == .off, "\(label): \(entry.content)")
        case .locked, .keychainError, .keyWithoutManifest, .manifestWithoutKey, .unreadableManifest, .corruptManifest,
            .hiddenMemoryPlaceholder:
            #expect(!carriesPhoto, "\(label): \(entry.content)")
        case .noMemories, .noEarlierPhotos:
            #expect(!carriesPhoto, "\(label): \(entry.content)")
        case .photoFilesGone:
            // The Lock Screen reads the manifest only and shows the years or the dates; nothing draws a photo.
            switch presentation {
            case .photo, .otherDayPhoto: Issue.record("\(label): a photo whose file is gone")
            case .years, .captureDay: #expect(surface == .lockScreen, "\(label)")
            case .message: break
            }
        case .photos:
            #expect(carriesPhoto, "\(label): \(entry.content) at \(entry.date)")
            let isInsideTheStoredDay = storedDay.start <= entry.date && entry.date < storedDay.end
            switch presentation {
            case .photo, .years:
                #expect(isInsideTheStoredDay, "\(label): a number of years at \(entry.date)")
            case .otherDayPhoto, .captureDay:
                #expect(!isInsideTheStoredDay, "\(label): a capture date at \(entry.date)")
            case .message:
                Issue.record("\(label): no photo at \(entry.date)")
            }
        }
    }

    // MARK: Fixture

    enum FolderState: CaseIterable {
        case noAppGroup, off, signedOut, locked, keychainError, keyWithoutManifest, manifestWithoutKey
        case unreadableManifest, corruptManifest, hiddenMemoryPlaceholder, noMemories, noEarlierPhotos, photoFilesGone
        case photos

        var hasPhotos: Bool { self == .photos }
    }

    private struct World {
        let root: URL
        let keychain = MemoryKeychainStore()
        let store: OnThisDayWidgetStore
        private(set) var folder: OnThisDayWidgetFolder

        init(state: FolderState? = nil, day: DateInterval? = nil) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let url = root.appendingPathComponent(OnThisDayWidgetLocation.folderName)
            store = OnThisDayWidgetStore(folder: OnThisDayWidgetFolder(url: url, keychain: keychain))
            let manifestURL = url.appendingPathComponent(OnThisDayWidgetFolder.manifestName)
            folder = OnThisDayWidgetFolder(url: url, keychain: keychain)
            guard let state, let day else { return }
            switch state {
            case .noAppGroup:
                folder = OnThisDayWidgetFolder(url: nil, keychain: keychain)
            case .off:
                break
            case .signedOut:
                _ = write(day, years: [1, 2])
                _ = store.erase()
            case .locked:
                _ = write(day, years: [1, 2])
                keychain.failure = -25308  // errSecInteractionNotAllowed: before the first unlock
            case .keychainError:
                _ = write(day, years: [1, 2])
                keychain.failure = -34018  // errSecMissingEntitlement
            case .keyWithoutManifest:
                _ = try keychain.dataOrInsert(Data(repeating: 3, count: 32), for: OnThisDayWidgetFolder.keyItem)
            case .manifestWithoutKey:
                _ = write(day, years: [1, 2])
                try keychain.removeData(for: OnThisDayWidgetFolder.keyItem)
            case .unreadableManifest:
                _ = write(day, years: [1, 2])
                folder = OnThisDayWidgetFolder(url: url, keychain: keychain) { file in
                    if file.lastPathComponent == OnThisDayWidgetFolder.manifestName {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    return try Data(contentsOf: file)
                }
            case .corruptManifest:
                _ = write(day, years: [1, 2])
                try Data("not sealed".utf8).write(to: manifestURL)
            case .hiddenMemoryPlaceholder:
                _ = write(day, years: [1, 2])
                _ = store.writePreparing(generation: store.newWriteGeneration())
            case .noMemories:
                _ = write(day, years: [], hasMemories: false)
            case .noEarlierPhotos:
                _ = write(day, years: [], hasMemories: false, hasEarlierPhotos: false)
            case .photoFilesGone:
                _ = write(day, years: [1, 2])
                for name in try FileManager.default.contentsOfDirectory(atPath: url.path)
                where name != OnThisDayWidgetFolder.manifestName {
                    try FileManager.default.removeItem(at: url.appendingPathComponent(name))
                }
            case .photos:
                _ = write(day, years: [1, 2, 5])
            }
        }

        func write(
            _ day: DateInterval, years: [Int], hasMemories: Bool = true, hasEarlierPhotos: Bool = true
        ) -> Bool {
            store.write(
                day: day, timeZone: OnThisDayWidgetEarlierDayTests.vienna, hasMemories: hasMemories,
                hasEarlierPhotos: hasEarlierPhotos,
                photos: years.map {
                    OnThisDayWidgetStore.Photo(
                        yearsAgo: $0, uid: PhotoUID(volumeID: "v", nodeID: "photo-\($0)"),
                        jpeg: Data(repeating: UInt8($0), count: 500))
                },
                generation: store.newWriteGeneration())
        }
    }
}
