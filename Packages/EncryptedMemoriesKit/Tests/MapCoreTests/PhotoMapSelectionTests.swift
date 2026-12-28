import Foundation
import PhotosCore
import Testing

@testable import MapCore

@Suite struct PhotoMapSelectionTests {
    private func cell(members: [String], hero: String, latitudeIndex: Int = 10) -> AggregatedCoordinate {
        let uid = { PhotoUID(volumeID: "v", nodeID: $0) }
        return AggregatedCoordinate(
            cellID: PhotoLocationCellID(
                latitudeStepExponent: -2, longitudeCellCountExponent: 10,
                latitudeIndex: latitudeIndex, longitudeIndex: 20),
            memberUIDs: members.map(uid), latitude: 47, longitude: 13, uid: uid(hero))
    }

    @Test func aCellOfOnePhotoOpensThatPhoto() {
        let pin = PhotoMapAnnotation(cell(members: ["a"], hero: "a"))

        guard case .photo(let photo) = pin.selection else {
            Issue.record("a cell of one photo must open that photo")
            return
        }
        #expect(photo == PhotoUID(volumeID: "v", nodeID: "a"))
    }

    @Test func aCellOfSeveralPhotosOpensTheClusterWithEveryMemberAndItsCoordinate() {
        let pin = PhotoMapAnnotation(cell(members: ["a", "b", "c"], hero: "b"))

        guard case .cluster(let members, let coordinate) = pin.selection else {
            Issue.record("a cell of three photos must open the cluster")
            return
        }
        #expect(members == ["a", "b", "c"].map { PhotoUID(volumeID: "v", nodeID: $0) })
        #expect(coordinate.latitude == pin.coordinate.latitude && coordinate.longitude == pin.coordinate.longitude)
    }

    @Test func onlyTheAnimatedSplitMapsTransitionEndpoints() {
        let old = cell(members: ["a", "b"], hero: "b")
        let first = cell(members: ["a"], hero: "a")
        let second = cell(members: ["b"], hero: "b", latitudeIndex: 11)
        let current = [old.cellID: old]
        let desired = [first, second]

        let ordinary = PhotoMapAnnotationDiff.make(current: current, desired: desired, animated: false)
        let animated = PhotoMapAnnotationDiff.make(current: current, desired: desired, animated: true)

        #expect(ordinary.removedCellIDs == animated.removedCellIDs)
        #expect(ordinary.addedCells == animated.addedCells)
        #expect(ordinary.sourceCellIDByAddedCellID.isEmpty)
        #expect(ordinary.destinationCellIDByRemovedCellID.isEmpty)
        #expect(ordinary.desiredCellByID.isEmpty)
        #expect(animated.sourceCellIDByAddedCellID == [first.cellID: old.cellID, second.cellID: old.cellID])
        #expect(animated.destinationCellIDByRemovedCellID == [old.cellID: second.cellID])
        #expect(animated.desiredCellByID == [first.cellID: first, second.cellID: second])
    }
}
