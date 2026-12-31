import Foundation
import GridCore
import Testing
import TimelineCore

@testable import TimelineFeature

@Suite struct TimelineGridProfileConfigurationTests {
    @Test func invalidDefaultLevelIsRejected() throws {
        let data = try plistData([
            "defaultProfileID": "broken",
            "profiles": [
                [
                    "id": "broken",
                    "defaultLevel": 3,
                    "levels": [level(id: 0, columns: 1)],
                ]
            ],
        ])

        do {
            _ = try TimelineGridProfileConfiguration.load(data: data)
            Issue.record("invalid default level must be rejected")
        } catch let error as TimelineGridProfileConfigurationError {
            #expect(error.description.contains("default level"))
        }
    }

    @Test func unknownSelectionProfileIsRejected() throws {
        let data = try plistData(
            validConfig(selectionRules: [
                [
                    "profileID": "missing",
                    "maxLayoutWidth": 640,
                ]
            ]))

        do {
            _ = try TimelineGridProfileConfiguration.load(data: data)
            Issue.record("selection rules must reference a configured profile")
        } catch let error as TimelineGridProfileConfigurationError {
            #expect(error.description.contains("unknown profile id missing"))
        }
    }

    @Test func invalidSelectionRangeIsRejected() throws {
        let data = try plistData(
            validConfig(selectionRules: [
                [
                    "profileID": "regular",
                    "minLayoutWidth": 800,
                    "maxLayoutWidth": 640,
                ]
            ]))

        do {
            _ = try TimelineGridProfileConfiguration.load(data: data)
            Issue.record("selection rule min/max ranges must be validated")
        } catch let error as TimelineGridProfileConfigurationError {
            #expect(error.description.contains("minLayoutWidth 800.0 above maxLayoutWidth 640.0"))
        }
    }

    private func plistData(_ object: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }

    private func validConfig(selectionRules: [[String: Any]]) -> [String: Any] {
        [
            "defaultProfileID": "regular",
            "selectionRules": selectionRules,
            "profiles": [
                [
                    "id": "regular",
                    "defaultLevel": 0,
                    "levels": [level(id: 0, columns: 1)],
                ]
            ],
        ]
    }

    private func level(id: Int, columns: Int) -> [String: Any] {
        [
            "id": id,
            "nominalColumns": columns,
            "gap": 0,
            "monthLabels": false,
            "supportedContentModes": ["squareFillCrop"],
        ]
    }
}
