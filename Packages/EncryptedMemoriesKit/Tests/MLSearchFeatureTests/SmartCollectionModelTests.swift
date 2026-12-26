import PhotosCore
import Testing

@testable import MLSearchFeature

@MainActor @Suite struct SmartCollectionModelTests {
    private struct Unreadable: Error {}
    private static let found = SmartCollectionContent.photos(
        [PhotoUID(volumeID: "v", nodeID: "cat")], isComplete: false)
    private static let nothingYet = SmartCollectionContent.photos([], isComplete: false)

    /// Smart Search as a script: one analysis step for each interval, and one answer for each read.
    @MainActor private final class Script {
        var steps: [UInt64]
        var answers: [Result<SmartCollectionContent, any Error>]
        var shown: [SmartCollectionContent] = []
        lazy var model: SmartCollectionModel = SmartCollectionModel { [unowned self] _ in
            shown.append(model.collection(.pets).content)
            steps.removeFirst()
            if steps.count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }

        init(_ steps: [UInt64], _ answers: [Result<SmartCollectionContent, any Error>]) {
            self.steps = steps + [0]
            self.answers = answers
        }

        private func nextAnswer() throws -> SmartCollectionContent {
            guard !answers.isEmpty else { throw Unreadable() }  // one read too many
            return try answers.removeFirst().get()
        }

        func run() async -> [SmartCollectionContent] {
            await Task {
                await model.follow(
                    .pets,
                    in: .init(revision: { self.steps[0] }, isPaused: { false }, read: { _ in try self.nextAnswer() }))
            }.value
            return shown
        }
    }

    @Test func onlyAStepOfTheAnalysisCausesAnotherRead() async {
        let script = Script(
            [1, 1, 2, 2],
            [.success(Self.nothingYet), .success(Self.found)])
        #expect(await script.run() == [Self.nothingYet, Self.nothingYet, Self.found, Self.found])
        #expect(script.answers.isEmpty)
        #expect(script.model.collection(.documents).content == .loading, "never the photos of another collection")
    }

    @Test func aReadWithoutAnAnswerIsRepeatedAndNeverLooksEmptyOrRemovesPhotos() async {
        let script = Script(
            Array(repeating: 1, count: 5),
            [
                .success(.loading), .failure(Unreadable()), .success(Self.found), .failure(Unreadable()),
            ])
        // The fourth read never comes, because the third one got its answer and the analysis rests.
        #expect(await script.run() == [.loading, .failed, Self.found, Self.found, Self.found])
        #expect(script.answers.count == 1)

        let complete = SmartCollectionContent.photos([PhotoUID(volumeID: "v", nodeID: "cat")], isComplete: true)
        func refresh(_ answer: SmartCollectionContent) async {
            await script.model.refresh(
                .pets, in: .init(revision: { 2 }, isPaused: { true }, read: { _ in answer }))
        }
        await refresh(.photos([], isComplete: true))
        await refresh(.loading)
        #expect(script.model.collection(.pets).content == Self.nothingYet)
        await refresh(complete)
        await refresh(.loading)
        #expect(script.model.collection(.pets).content == Self.found)
        #expect(script.model.collection(.pets).hint == L10n.string("mlsearch.status_waiting"))
        await refresh(complete)
        await script.model.refresh(
            .pets, in: .init(revision: { 1 }, isPaused: { false }, read: { _ in throw Unreadable() }))
        #expect(script.model.collection(.pets).content == Self.found, "photos on screen survive a failed read")
        await script.model.follow(nil, in: .init(revision: { 1 }, isPaused: { false }, read: { _ in .loading }))
        #expect(script.model.collection(.pets).content == .loading, "a closed collection is forgotten")
    }

    @Test func aRunningAnalysisIsNeverDescribedAsNoPhotos() {
        func shown(_ content: SmartCollectionContent) -> ShownSmartCollection { .init(id: .pets, content: content) }
        let finished = shown(.photos([], isComplete: true))
        #expect(finished.emptyStateCopy == PhotoFilter.smartCollection(.pets).emptyStateCopy)
        #expect(shown(Self.nothingYet).emptyStateCopy != finished.emptyStateCopy)
        #expect(shown(Self.found).hint != nil && finished.hint == nil)
        let paused = ShownSmartCollection(id: .pets, content: Self.nothingYet, isPaused: true)
        #expect(paused.emptyStateCopy.title != shown(Self.nothingYet).emptyStateCopy.title)
    }
}
