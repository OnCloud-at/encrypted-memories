import MLSearchCore
import PhotosCore
import Testing

@testable import MLSearchFeature

@MainActor @Suite struct SmartCollectionModelTests {
    private struct Unreadable: Error {}
    private static let found = SmartCollectionContent.photos(
        [PhotoUID(volumeID: "v", nodeID: "cat")], isComplete: false)
    private static let nothingYet = SmartCollectionContent.photos([], isComplete: false)

    /// Smart Search as a script: one state for each interval, and one answer for each read.
    @MainActor private final class Script {
        var states: [MLSmartSearchIndexingState]
        var answers: [Result<SmartCollectionContent, any Error>]
        var shown: [SmartCollectionContent] = []
        lazy var model: SmartCollectionModel = SmartCollectionModel { [unowned self] _ in
            shown.append(model.collection(.pets).content)
            states.removeFirst()
            if states.count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }

        init(_ states: [MLSmartSearchIndexingState], _ answers: [Result<SmartCollectionContent, any Error>]) {
            self.states = states + [.idle]
            self.answers = answers
        }

        func run() async -> [SmartCollectionContent] {
            await Task {
                await model.follow(
                    .pets, in: .init(state: { self.states[0] }, read: { _ in try self.answers.removeFirst().get() }))
            }.value
            return shown
        }
    }

    private static func indexing(_ completed: Int) -> MLSmartSearchIndexingState {
        .indexing(
            MLSmartSearchAggregateProgress(
                totalWorkUnits: 9, settledWorkUnits: completed, permanentlyUnavailableAssets: 0))
    }

    @Test func onlyAStepOfTheAnalysisCausesAnotherRead() async {
        let script = Script(
            [Self.indexing(1), Self.indexing(1), Self.indexing(2), Self.indexing(2)],
            [.success(Self.nothingYet), .success(Self.found)])
        #expect(await script.run() == [Self.nothingYet, Self.nothingYet, Self.found, Self.found])
        #expect(script.answers.isEmpty)
        #expect(script.model.collection(.documents).content == .loading, "never the photos of another collection")
    }

    @Test func aReadWithoutAnAnswerIsRepeatedAndNeverLooksEmptyOrRemovesPhotos() async {
        let script = Script(
            Array(repeating: .idle, count: 5),
            [
                .success(.loading), .failure(Unreadable()), .success(Self.found), .failure(Unreadable()),
            ])
        // The fourth read never comes, because the third one got its answer and the analysis rests.
        #expect(await script.run() == [.loading, .failed, Self.found, Self.found, Self.found])
        #expect(script.answers.count == 1)

        await script.model.refresh(
            .pets, in: .init(state: { .idle }, read: { _ in throw Unreadable() }))
        #expect(script.model.collection(.pets).content == Self.found, "photos on screen survive a failed read")
        await script.model.follow(nil, in: .init(state: { .idle }, read: { _ in .loading }))
        #expect(script.model.collection(.pets).content == .loading, "a closed collection is forgotten")
    }

    @Test func aRunningAnalysisIsNeverDescribedAsNoPhotos() {
        func shown(_ content: SmartCollectionContent) -> ShownSmartCollection { .init(id: .pets, content: content) }
        let finished = shown(.photos([], isComplete: true))
        #expect(finished.emptyStateCopy == PhotoFilter.smartCollection(.pets).emptyStateCopy)
        #expect(shown(Self.nothingYet).emptyStateCopy != finished.emptyStateCopy)
        #expect(shown(Self.found).hint != nil && finished.hint == nil)
    }
}
