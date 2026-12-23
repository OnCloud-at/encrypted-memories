import MLSearchFeature
import PhotosCore
import Testing

@MainActor @Suite struct SmartCollectionModelTests {
    private struct Unreadable: Error {}
    private static let photo = PhotoUID(volumeID: "v", nodeID: "cat")

    /// Follows one collection through `answers` and returns what it showed after each read.
    private func shown(_ answers: [Result<SmartCollectionContent, any Error>]) async -> [SmartCollectionContent] {
        var left = answers
        var shown: [SmartCollectionContent] = []
        var model: SmartCollectionModel!
        var follow: Task<Void, Never>!
        model = SmartCollectionModel(
            read: { _ in try left.removeFirst().get() },
            sleep: { _ in
                shown.append(model.content)
                if left.isEmpty { follow.cancel() }
            })
        follow = Task { await model.follow(.pets) }
        await follow.value
        return shown + [model.content]
    }

    @Test func aRunningAnalysisIsReadAgainUntilItIsComplete() async {
        let found = SmartCollectionContent.photos([Self.photo], isComplete: true)
        #expect(
            await shown([.success(.loading), .success(.photos([], isComplete: false)), .success(found)])
                == [.loading, .photos([], isComplete: false), found])
    }

    @Test func aFailedReadIsNeverEmptyAndKeepsThePhotosOnScreen() async {
        let some = SmartCollectionContent.photos([Self.photo], isComplete: false)
        #expect(
            await shown([.failure(Unreadable()), .success(some), .failure(Unreadable())]) == [
                .failed, some, some, some,
            ])
    }
}
