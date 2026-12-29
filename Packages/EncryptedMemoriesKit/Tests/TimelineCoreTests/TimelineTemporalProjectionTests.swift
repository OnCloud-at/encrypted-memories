import Foundation
import PhotosCore
import Testing

@testable import TimelineCore

@Suite struct TimelineTemporalProjectionTests {
    @Test func anEventIDCarriesItsLabelAsLowercaseHexOfItsUTF8Bytes() {
        let first = item("first", date: date(2026, 3, 4, 10, 0))
        let second = item("second", date: date(2026, 3, 4, 11, 0))
        let third = item("third", date: date(2026, 3, 4, 12, 0))
        let enrichment = TimelineTemporalEnrichment(
            placeLabelsByUID: [:],
            eventLabelsByUID: [first.uid: "Café Zürich", third.uid: "Café Zürich"]
        )

        let projection = TimelineTemporalProjection(
            mode: .months,
            sections: [section("March", [second, first, third])],
            calendar: Self.calendar,
            enrichment: enrichment
        )

        let day = projection.monthGroups.single.dayGroups[0]
        let labeled = day.events.first { $0.eventLabel == "Café Zürich" }
        let unlabeled = day.events.first { $0.eventLabel == nil }
        #expect(labeled?.id == "\(day.id)-event-436166c3a9205ac3bc72696368")
        #expect(labeled?.itemUIDs == [first.uid, third.uid])
        #expect(labeled?.representativeItemUID == third.uid)
        #expect(unlabeled?.id == "\(day.id)-event-unlabeled")
    }

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 3_600)!
        return calendar
    }

    private func item(
        _ id: String,
        date: Date,
        mediaType: String = "image/jpeg",
        tags: Set<PhotoTag> = []
    ) -> PhotoItem {
        PhotoItem(
            uid: PhotoUID(volumeID: "volume", nodeID: id),
            captureTime: date,
            mediaType: mediaType,
            tags: tags
        )
    }

    private func section(_ title: String, _ items: [PhotoItem]) -> TimelineSection {
        TimelineSection(
            id: title,
            date: items.first?.captureTime ?? .distantPast,
            title: title,
            items: items
        )
    }

    private func date(
        _ year: Int,
        _ month: Int,
        _ day: Int,
        _ hour: Int = 0,
        _ minute: Int = 0
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.timeZone = TimeZone(secondsFromGMT: 0)!
        return Calendar(identifier: .gregorian).date(from: components)!
    }
}

private extension Collection {
    var single: Element {
        precondition(count == 1)
        return first!
    }
}
