import DesignSystemCore
import PhotosCore
import SwiftUI
import UploadCore

/// The Duplicates route of macOS, iOS, and iPadOS: groups of exact copies, one section per group. The shared
/// `ExactDuplicatesModel` owns the groups, the photo to keep, and the merges; this view renders them with a native
/// list and dialogs. The host owns the Merge All toolbar button and sets `confirmsMergeAll`, draws each photo, and
/// opens a photo of a group in its viewer.
public struct ExactDuplicatesView<Cover: View>: View {
    private let model: ExactDuplicatesModel
    @Binding private var confirmsMergeAll: Bool
    private let accent: Color
    private let cornerRadius: CGFloat
    private let canOpen: (PhotoUID) -> Bool
    private let libraryRevision: UInt64
    private let onOpen: (PhotoUID, String) -> Void
    private let onShowReview: (ExactDuplicateReviewList) -> Void
    private let isCoveredByReview: Bool
    private let cover: (PhotoUID) -> Cover
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The load and the check of this screen, for its whole life. The end of the screen stops them.
    @State private var load: ExactDuplicatesScreenLoad?

    /// `accent` colors the checkmark and the border of the photo to keep.
    /// `cornerRadius` is the corner radius of `cover`. `canOpen` tells whether the library shows a photo yet, so
    /// the viewer can open it; a host whose library is not observed passes a `libraryRevision` that changes with the
    /// photos it shows, so a copy that was not ready redraws. `onOpen` receives a photo and the ID of its group.
    /// `onShowReview` shows `ExactDuplicatesReviewView` of a review list, such as the copies with the same bytes whose
    /// details differ. While `isCoveredByReview`, that list covers this screen: the screen keeps its load and check, so
    /// going back reads nothing again.
    public init(
        model: ExactDuplicatesModel, confirmsMergeAll: Binding<Bool>, accent: Color, cornerRadius: CGFloat,
        canOpen: @escaping (PhotoUID) -> Bool = { _ in true }, libraryRevision: UInt64 = 0,
        onOpen: @escaping (PhotoUID, String) -> Void, onShowReview: @escaping (ExactDuplicateReviewList) -> Void,
        isCoveredByReview: Bool, @ViewBuilder cover: @escaping (PhotoUID) -> Cover
    ) {
        self.model = model
        _confirmsMergeAll = confirmsMergeAll
        self.accent = accent
        self.cornerRadius = cornerRadius
        self.canOpen = canOpen
        self.libraryRevision = libraryRevision
        self.onOpen = onOpen
        self.onShowReview = onShowReview
        self.isCoveredByReview = isCoveredByReview
        self.cover = cover
    }

    public var body: some View {
        content
            .alert(model.mergeAllTitle, isPresented: $confirmsMergeAll) {
                Button(model.mergeAllConfirmTitle, role: .destructive) {
                    Task { await model.mergeAll() }
                }
                .disabled(!model.canMergeAll)
                .accessibilityIdentifier("duplicates.mergeAll.dialog")
                Button(L10n.string("action.cancel"), role: .cancel) {}
            } message: {
                Text(model.mergeAllMessage)
            }
            .alert(
                model.notice?.title ?? "",
                isPresented: Binding(
                    get: { !isCoveredByReview && model.notice != nil },
                    set: { if !$0, !isCoveredByReview { model.dismissNotice() } })
            ) {
                if model.canRetryFailedMerges {
                    Button(L10n.string("duplicates.retry_merge")) {
                        Task { await model.retryFailedMerges() }
                    }
                    .accessibilityIdentifier("duplicates.retryMerge")
                }
                Button(L10n.string("action.ok"), role: .cancel) { model.dismissNotice() }
            } message: {
                if let message = model.notice?.message, !message.isEmpty { Text(message) }
            }
            .onAppear {
                if load == nil { load = ExactDuplicatesScreenLoad(model: model) }
                load?.appear()
            }
            .onDisappear {
                // Under a review list the check goes on; the end of the screen stops it.
                if !isCoveredByReview { load?.stop() }
            }
    }

    /// The waiting and empty states keep a readable width, so a wide Mac window does not stretch their text.
    private static var readableWidth: CGFloat { 600 }

    @ViewBuilder private var content: some View {
        if model.isCheckingGroups {
            loadingContent(model.checkingGroupsLine)
        } else {
            checkedContent
        }
    }

    @ViewBuilder private var checkedContent: some View {
        switch model.content {
        case .loading:
            loadingContent(model.loadingLine)
        case .failed(let message):
            ContentUnavailableView {
                Label(message, systemImage: "exclamationmark.icloud")
            } actions: {
                RetryButton(.prominent) { Task { await model.load() } }
            }
            .frame(maxWidth: Self.readableWidth)
        case .noDuplicates:
            let copy = model.emptyStateCopy
            ContentUnavailableView {
                Label(copy.title, systemImage: copy.systemImage)
            } description: {
                Text(copy.description)
            } actions: {
                reviewButtons
            }
            .frame(maxWidth: Self.readableWidth)
        case .stillChecking:
            let copy = model.emptyStateCopy
            ContentUnavailableView {
                Label(copy.title, systemImage: copy.systemImage)
            } description: {
                Text(copy.description)
            } actions: {
                if let line = model.checkLine {
                    progressRow(line, showsTitle: false)
                        .accessibilityIdentifier("duplicates.checkProgress")
                }
                reviewButtons
            }
            .frame(maxWidth: Self.readableWidth)
        case .groups:
            // Progress of the check changes this view often; the list compares equal and keeps its rows.
            ExactDuplicatesGroupList(
                model: model, accent: accent, cornerRadius: cornerRadius, reduceMotion: reduceMotion, canOpen: canOpen,
                libraryRevision: libraryRevision, onOpen: onOpen, onShowReview: onShowReview, cover: cover
            )
            .equatable()
        }
    }

    /// Without identical copies, each review list with groups opens from a button under the empty state.
    @ViewBuilder private var reviewButtons: some View {
        ForEach(ExactDuplicateReviewList.allCases) { list in
            if let count = model.reviewRowCount(list) {
                Button("\(list.title) · \(count)") { onShowReview(list) }
                    .buttonStyle(.bordered)
                    .monospacedDigit()
                    .accessibilityIdentifier(list.identifier)
            }
        }
    }

    private func loadingContent(_ line: ExactDuplicatesModel.ProgressLine) -> some View {
        ContentUnavailableView {
            Label(line.title, systemImage: "square.on.square")
        } description: {
            Text(L10n.string("duplicates.loading_message"))
        } actions: {
            progressRow(line, showsTitle: false)
        }
        .frame(maxWidth: Self.readableWidth)
        .accessibilityIdentifier("duplicates.loading")
    }

    private func progressRow(_ line: ExactDuplicatesModel.ProgressLine, showsTitle: Bool = true) -> some View {
        ActivityProgressStateLayout {
            ExactDuplicatesProgressRow(line: line, showsTitle: showsTitle, alignment: .center)
        }
    }
}

/// Merge All in the toolbar of every platform. It opens the confirmation of the screen that shows: of the duplicates, or
/// with `list` of every suggested copy of that list. `item` and `libraryRevision` are those of the list's view.
public struct ExactDuplicatesMergeAllButton: View {
    private let model: ExactDuplicatesModel
    private let list: ExactDuplicateReviewList?
    private let item: (PhotoUID) -> PhotoItem?
    private let libraryRevision: UInt64
    @Binding private var confirms: Bool

    public init(
        model: ExactDuplicatesModel, list: ExactDuplicateReviewList? = nil,
        item: @escaping (PhotoUID) -> PhotoItem? = { _ in nil }, libraryRevision: UInt64 = 0, confirms: Binding<Bool>
    ) {
        self.model = model
        self.list = list
        self.item = item
        self.libraryRevision = libraryRevision
        _confirms = confirms
    }

    private var isEnabled: Bool {
        guard let list else { return model.canMergeAll }
        return model.canConfirmKeepSuggestions
            && !model.mergeAllSuggestions(in: list, libraryRevision: libraryRevision, item: item).isEmpty
    }

    public var body: some View {
        Button(L10n.string("duplicates.merge_all")) { confirms = true }
            .disabled(!isEnabled)
            .accessibilityIdentifier(list.map { "\($0.identifier).keepSuggestedAll" } ?? "duplicates.mergeAll")
    }
}

/// One progress line of the screen. Without its title, the surrounding view shows the title. With `stop`, a Stop
/// button follows the line; it stays disabled after the person stopped. `identifier` names the line only, so the Stop
/// button keeps its own.
private struct ExactDuplicatesProgressRow: View {
    let line: ExactDuplicatesModel.ProgressLine
    var showsTitle = true
    var alignment: HorizontalAlignment = .leading
    var identifier: String?
    var stop: (() -> Void)?
    var canStop = true

    var body: some View {
        let row = ActivityProgressRow(
            title: showsTitle ? line.title : nil, detail: line.detail, fraction: line.fraction,
            showsIndeterminateProgress: true, alignment: alignment, accessibilityName: line.title
        )
        .accessibilityIdentifier(identifier ?? "")
        if let stop {
            HStack(alignment: .center, spacing: 12) {
                row
                Button(L10n.string("duplicates.stop"), action: stop)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .disabled(!canStop)
                    .accessibilityIdentifier("duplicates.stopMerge")
            }
        } else {
            row
        }
    }
}

/// The progress of Merge All with its Stop, at the bottom of the list that started it: of the duplicates, or of `list`.
/// Before that, the check of the copies that Merge All of `list` waits for.
/// The bar observes the model on its own, so a step of the progress redraws only this bar.
private struct ExactDuplicatesMergeBar: View {
    let model: ExactDuplicatesModel
    var list: ExactDuplicateReviewList?

    var body: some View {
        let merge = model.mergeProgressLine(in: list)
        if let line = merge ?? (list == ExactDuplicatesModel.keepSuggestionList ? model.rankingLine : nil) {
            ExactDuplicatesProgressRow(
                line: line, identifier: "\(list?.identifier ?? "duplicates").mergeProgress",
                stop: merge == nil ? nil : { [model] in model.stopMergeAll() }, canStop: model.canStopMergeAll
            )
            .frame(maxWidth: DuplicatesLayout.maxWidth)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }
}

/// The groups in one lazy column on every platform: rounded cards on the grouped background on iPhone and iPad, as an
/// inset grouped list draws them, and a calm column with dividers on the Mac. A `List` with one section per group
/// compared every row on the main thread for each change of the model; on the Mac 1,500 groups stopped scrolling for
/// seconds, and on iPhone and iPad the list kept every section in memory and redrew more than the shown rows.
///
/// Only the groups and whether a merge can start make this list evaluate again; the progress rows and the summary
/// observe the model on their own, and each part of a group redraws only when its group changes.
private struct ExactDuplicatesGroupList<Cover: View>: View, Equatable {
    let model: ExactDuplicatesModel
    let accent: Color
    let cornerRadius: CGFloat
    let reduceMotion: Bool
    let canOpen: (PhotoUID) -> Bool
    let libraryRevision: UInt64
    let onOpen: (PhotoUID, String) -> Void
    let onShowReview: (ExactDuplicateReviewList) -> Void
    let cover: (PhotoUID) -> Cover
    /// The choice that the person confirms.
    @State private var confirming: KeepSuggestion?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.accent == rhs.accent && lhs.cornerRadius == rhs.cornerRadius
            && lhs.reduceMotion == rhs.reduceMotion && lhs.libraryRevision == rhs.libraryRevision
    }

    var body: some View {
        let canMerge = model.canMerge
        let groups = IndexedGroups(base: model.visibleGroups)
        DuplicatesColumn(refreshing: model) { margin in
            VStack(alignment: .leading, spacing: 12) {
                ExactDuplicatesSummary(model: model)
                    .padding(.horizontal, DuplicatesLayout.cards ? margin : 0)
                ForEach(ExactDuplicateReviewList.allCases) { list in
                    ExactDuplicatesReviewRow(model: model, list: list, margin: margin) { onShowReview(list) }
                }
                ExactDuplicatesStatusRows(model: model, margin: margin)
            }
            .padding(.bottom, DuplicatesLayout.cards ? 0 : 10)
            ForEach(groups, id: \.element.id) { index, group in
                section(group, at: index, canMerge: canMerge, margin: margin)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { ExactDuplicatesMergeBar(model: model) }
        .keepConfirmation($confirming, model: model, identifier: "duplicates") { choice in
            Task { await model.merge(confirming: choice) }
        }
    }

    /// One group: its header, its copies, and its footer. The headers scroll with their groups, so none of them
    /// stays under the bars.
    @ViewBuilder
    private func section(
        _ group: ExactDuplicatesModel.Group, at index: Int, canMerge: Bool, margin: CGFloat
    ) -> some View {
        if DuplicatesLayout.cards {
            VStack(alignment: .leading, spacing: 8) {
                part(.header, of: group, at: index, canMerge: canMerge)
                    .padding(.horizontal, margin)
                part(.members, of: group, at: index, canMerge: canMerge)
                    .padding(.horizontal, margin)
                    .padding(.vertical, 15)
                    .duplicatesCard()
                part(.footer, of: group, at: index, canMerge: canMerge)
                    .font(.footnote)
                    .padding(.horizontal, margin)
            }
            .padding(.top, 16)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                part(.header, of: group, at: index, canMerge: canMerge)
                    .padding(.top, 8)
                part(.members, of: group, at: index, canMerge: canMerge)
                part(.footer, of: group, at: index, canMerge: canMerge)
                    .font(.subheadline)
            }
            .padding(.bottom, 14)
        }
    }

    private func part(
        _ part: ExactDuplicateGroupPart<Cover>.Part, of group: ExactDuplicatesModel.Group, at index: Int,
        canMerge: Bool
    ) -> some View {
        let model = model
        return ExactDuplicateGroupPart(
            part: part, group: group, index: index, canMerge: canMerge, accent: accent, cornerRadius: cornerRadius,
            reduceMotion: reduceMotion, libraryRevision: libraryRevision,
            actions: ExactDuplicateGroupActions(
                canOpen: canOpen,
                open: onOpen,
                keep: { model.keep($0, inGroup: $1) },
                merge: { groupID in Task { await model.merge(groupID: groupID) } },
                confirm: { confirming = $0 },
                appeared: { model.groupAppeared($0) }),
            cover: cover
        )
        .equatable()
    }
}

/// The look of the column per platform: the inset grouped cards of iPhone and iPad, or the Mac column.
private enum DuplicatesLayout {
    #if os(iOS)
        static let cards = true
        /// The width of a readable line. An iPad and the open iPhone Duo add margins instead of wide, empty cards.
        static let maxWidth: CGFloat = 672
        /// The titles of the summary and of each group, as the headers of an inset grouped list show them.
        static let titleFont = Font.headline
        static let titleStyle = HierarchicalShapeStyle.secondary
        static let cardRadius: CGFloat = 26
        /// A large bordered button keeps a touch target of at least 44 points.
        static let actionSize = ControlSize.large
    #else
        static let cards = false
        static let maxWidth: CGFloat = 880
        static let titleFont = Font.headline
        static let titleStyle = HierarchicalShapeStyle.primary
        static let cardRadius: CGFloat = 0
        static let actionSize = ControlSize.regular
    #endif
}

extension View {
    /// A pull that reads the groups of `model` again, or no pull without a model.
    @ViewBuilder
    fileprivate func refreshable(_ model: ExactDuplicatesModel?) -> some View {
        if let model {
            refreshable { await model.load() }
        } else {
            self
        }
    }

    /// A rounded card on the grouped background, as an inset grouped list draws a section.
    fileprivate func duplicatesCard() -> some View {
        #if os(iOS)
            background(
                ProtonColor.groupedCard,
                in: RoundedRectangle(cornerRadius: DuplicatesLayout.cardRadius, style: .continuous))
        #else
            self
        #endif
    }
}

/// The scrolling column of both lists: rounded cards on the grouped background on iPhone and iPad, a calm column on the
/// Mac. `content` receives the margin of the cards, and of their content inside them, as an inset grouped list uses
/// it.
private struct DuplicatesColumn<Content: View>: View {
    /// A pull on iPhone and iPad reads the groups of this model again. Nil offers no pull.
    let refreshing: ExactDuplicatesModel?
    @ViewBuilder let content: (CGFloat) -> Content
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var margin: CGFloat {
        #if os(iOS)
            horizontalSizeClass == .regular ? 20 : 16
        #else
            24
        #endif
    }

    var body: some View {
        let list = ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                content(margin)
            }
            .padding(.horizontal, DuplicatesLayout.cards ? margin : 24)
            .padding(.vertical, 12)
            .frame(maxWidth: DuplicatesLayout.maxWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        #if os(iOS)
            return
                list
                .background(ProtonColor.groupedBackground.ignoresSafeArea())
                .refreshable(refreshing)
        #else
            return list
        #endif
    }
}

/// The row that opens a review list, with its group count. Hidden while the list has no group.
private struct ExactDuplicatesReviewRow: View {
    let model: ExactDuplicatesModel
    let list: ExactDuplicateReviewList
    let margin: CGFloat
    let action: () -> Void

    var body: some View {
        if let count = model.reviewRowCount(list) {
            Button(action: action) {
                HStack(spacing: 8) {
                    Text(list.title)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Text(count)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, DuplicatesLayout.cards ? margin : 0)
                .padding(.vertical, DuplicatesLayout.cards ? 12 : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .duplicatesCard()
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(list.identifier)
        }
    }
}

/// A review list, such as the copies with the same bytes whose details differ: an explanation, then each group with
/// the details that differ and its copies. A tap or click opens a copy in the viewer of the library, where the person
/// can move it to the trash. Nothing here merges a copy.
///
/// In the "Same Photo, Different Details" list the rule also marks, per group, the best copy, and offers to keep it: a
/// button per group, and Merge All in the toolbar for the groups that lose nothing, each with a confirmation.
/// The confirmation merges on the path of the Duplicates merge, which moves the other copies to Recently Deleted.
public struct ExactDuplicatesReviewView<Cover: View>: View {
    private let model: ExactDuplicatesModel
    private let list: ExactDuplicateReviewList
    /// Set by Merge All in the toolbar; the view opens the confirmation and resets it.
    @Binding private var confirmsMergeAll: Bool
    private let item: (PhotoUID) -> PhotoItem?
    /// Changes with the photos that the library shows, so a copy that was not ready redraws.
    private let libraryRevision: UInt64
    private let accent: Color
    private let cornerRadius: CGFloat
    private let onOpen: (PhotoUID, String) -> Void
    private let cover: (PhotoUID) -> Cover
    /// The per-group confirmation that the person opened.
    @State private var confirming: KeepSuggestion?
    /// The confirm-all dialog: the suggestions and the summary as they were when it opened.
    @State private var confirmingAll: (suggestions: [KeepSuggestion], summary: String)?

    /// `item` finds a copy in the library; a copy that it does not find yet cannot open. A host whose library is not
    /// observed passes a `libraryRevision` that changes with the photos it shows. `accent` colors the checkmark and
    /// the border of the suggested copy. `onOpen` receives a copy and the ID of its group, for
    /// `ExactDuplicatesModel.viewerItems(opening:in:groupID:item:)`.
    public init(
        model: ExactDuplicatesModel, list: ExactDuplicateReviewList, confirmsMergeAll: Binding<Bool>,
        item: @escaping (PhotoUID) -> PhotoItem?, libraryRevision: UInt64 = 0, accent: Color, cornerRadius: CGFloat,
        onOpen: @escaping (PhotoUID, String) -> Void, @ViewBuilder cover: @escaping (PhotoUID) -> Cover
    ) {
        self.model = model
        self.list = list
        _confirmsMergeAll = confirmsMergeAll
        self.item = item
        self.libraryRevision = libraryRevision
        self.accent = accent
        self.cornerRadius = cornerRadius
        self.onOpen = onOpen
        self.cover = cover
    }

    public var body: some View {
        // Read here, not in the lazy column, so a change of the groups redraws the list.
        let reviewGroups = model.reviewGroups(list)
        let groups = IndexedGroups(base: reviewGroups)
        let suggestionByGroup = model.presentedKeepSuggestions(
            in: list, libraryRevision: libraryRevision, item: item)
        let mergeAll = model.mergeAllSuggestions(in: list, libraryRevision: libraryRevision, item: item)
        DuplicatesColumn(refreshing: nil) { margin in
            Group {
                if let summary = model.suggestionSummary(of: list, suggested: mergeAll.count) {
                    DuplicatesHeader(
                        count: model.reviewCountText(list), info: (list.title, list.message), detail: summary,
                        identifier: list.identifier)
                } else {
                    Text(list.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("\(list.identifier).message")
                }
            }
            .padding(.horizontal, DuplicatesLayout.cards ? margin : 0)
            .padding(.bottom, DuplicatesLayout.cards ? 0 : 10)
            ForEach(groups, id: \.element.id) { index, group in
                section(group, at: index, margin: margin, suggestion: suggestionByGroup[group.id])
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { ExactDuplicatesMergeBar(model: model, list: list) }
        .onChange(of: confirmsMergeAll) {
            guard confirmsMergeAll else { return }
            confirmsMergeAll = false
            confirmingAll = (mergeAll, ExactDuplicatesModel.keepAllSummary(of: mergeAll))
        }
        .keepConfirmation($confirming, model: model, identifier: list.identifier) { confirm([$0]) }
        .alert(
            L10n.string("duplicates.keep_suggested_all_title \(confirmingAll?.suggestions.count ?? 0)"),
            isPresented: Binding(get: { confirmingAll != nil }, set: { if !$0 { confirmingAll = nil } })
        ) {
            Button(model.mergeAllConfirmTitle, role: .destructive) {
                guard let suggestions = confirmingAll?.suggestions else { return }
                confirm(suggestions)
            }
            .accessibilityIdentifier("\(list.identifier).keepSuggestedAll.dialog")
            Button(L10n.string("action.cancel"), role: .cancel) {}
        } message: {
            if let summary = confirmingAll?.summary { Text(summary) }
        }
        // A failure is available on either screen until the person dismisses it.
        .alert(
            model.keepResult(for: list)?.title ?? "",
            isPresented: Binding(
                get: { model.keepResult(for: list) != nil }, set: { [model] in if !$0 { model.dismissKeepResult() } })
        ) {
            Button(L10n.string("action.ok"), role: .cancel) {}
                .accessibilityIdentifier("\(list.identifier).keepResult.ok")
        } message: {
            if let message = model.keepResult(for: list)?.message, !message.isEmpty { Text(message) }
        }
    }

    /// Runs the confirmation. It ends on its own when the person leaves the list: a stop halfway would leave groups
    /// half confirmed, and Stop stays at hand for keeping every suggestion.
    private func confirm(_ suggestions: [KeepSuggestion]) {
        let model = model
        let list = list
        let item = item
        Task { _ = await model.confirm(suggestions, in: list, item: item) }
    }

    @ViewBuilder
    private func section(
        _ group: ExactDuplicateReviewGroup, at index: Int, margin: CGFloat, suggestion: KeepSuggestion?
    ) -> some View {
        // A group without a detail that differs has no line.
        let line = model.differenceLine(of: group, item: item).map {
            Text($0)
                .font(DuplicatesLayout.titleFont)
                .foregroundStyle(DuplicatesLayout.titleStyle)
                .accessibilityIdentifier("\(list.identifier).line.\(index)")
        }
        let model = model
        let confirmable = suggestion ?? model.chosenKeep(of: group, in: list, item: item)
        let members = ExactDuplicateReviewMembers(
            group: group, groupIndex: index, identifier: list.identifier, item: item,
            size: { [list] in model.byteSize(of: $0, in: list) },
            label: { [list] in
                model.accessibilityLabel(of: $0, in: group, of: list, suggested: $0 == suggestion?.keep)
            }, open: onOpen,
            choose: model.canChoose(in: group, of: list, item: item) ? { model.choose($0, in: group) } : nil,
            marked: confirmable?.keep, accent: accent, cornerRadius: cornerRadius, cover: cover)
        if DuplicatesLayout.cards {
            VStack(alignment: .leading, spacing: 8) {
                if let line { line.padding(.horizontal, margin) }
                members
                    .padding(.horizontal, margin)
                    .padding(.vertical, 15)
                    .duplicatesCard()
                action(of: group, at: index, suggestion: confirmable).padding(.horizontal, margin)
            }
            .padding(.top, 16)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                if let line { line.padding(.top, 8) }
                members
                action(of: group, at: index, suggestion: confirmable)
            }
            .padding(.bottom, 14)
        }
    }

    /// The one action below a group: keep its chosen or suggested copy, or compare its copies in the viewer, after the short
    /// sentence that says why it has no suggestion. The sentence follows the copies, so VoiceOver reads it with them.
    @ViewBuilder
    private func action(
        of group: ExactDuplicateReviewGroup, at index: Int, suggestion: KeepSuggestion?
    ) -> some View {
        if let suggestion {
            KeepCopyButton(suggestion: suggestion) { confirming = suggestion }
                .disabled(!model.canConfirmKeepSuggestions)
                .accessibilityIdentifier("\(list.identifier).keepSuggested.\(index)")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let reason = model.keepAbsenceLine(of: group, in: list, item: item) {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("\(list.identifier).noSuggestion.\(index)")
                }
                if let first = group.members.first {
                    Button(L10n.string("duplicates.compare")) { onOpen(first, group.id) }
                        .buttonStyle(.bordered)
                        .controlSize(DuplicatesLayout.actionSize)
                        .disabled(item(first) == nil)
                        .accessibilityIdentifier("\(list.identifier).compare.\(index)")
                }
            }
        }
    }
}

/// The copies of one group of a review list, side by side. A tap or click opens a copy that the library shows. The
/// copy to keep carries a checkmark and a thin accent border, and the circle of another copy chooses that one.
private struct ExactDuplicateReviewMembers<Cover: View>: View {
    let group: ExactDuplicateReviewGroup
    let groupIndex: Int
    /// The identifier of the list, which the identifiers of the copies and the group extend.
    let identifier: String
    let item: (PhotoUID) -> PhotoItem?
    /// The file size of a copy, shown on its tile.
    let size: (PhotoUID) -> Int64?
    /// The spoken label of a copy.
    let label: (PhotoUID) -> String
    let open: (PhotoUID, String) -> Void
    /// Marks a copy as the one to keep. Nil when the group allows no choice.
    let choose: ((PhotoUID) -> Void)?
    /// The chosen or suggested copy, marked on its tile. Nil when the group has neither.
    let marked: PhotoUID?
    let accent: Color
    let cornerRadius: CGFloat
    let cover: (PhotoUID) -> Cover

    var body: some View {
        ExactDuplicateTileRow {
            ForEach(Array(group.members.enumerated()), id: \.element) { index, uid in
                let found = item(uid)
                let isMarked = uid == marked
                Button {
                    if found != nil { open(uid, group.id) }
                } label: {
                    cover(uid)
                        .overlay {
                            if found == nil { ProgressView().controlSize(.small) }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if let size = size(uid) { ExactDuplicateSizeBadge(size: size) }
                        }
                        .modifier(KeptCopyBorder(isMarked: isMarked, accent: accent, cornerRadius: cornerRadius))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label(uid))
                .accessibilityAddTraits(isMarked ? .isSelected : [])
                .accessibilityIdentifier("\(identifier).member.\(groupIndex).\(index)")
                .overlay(alignment: .topTrailing) {
                    if let choose {
                        CopyCircle(
                            isMarked: isMarked, accent: accent,
                            label: ExactDuplicatesModel.keepLabel(of: uid, in: group.members)
                        ) { choose(uid) }
                        .accessibilityIdentifier("\(identifier).choose.\(groupIndex).\(index)")
                    }
                }
            }
        }
        .accessibilityIdentifier("\(identifier).group.\(groupIndex)")
    }
}

/// The groups with their positions, without copying them.
private struct IndexedGroups<Group>: RandomAccessCollection {
    let base: [Group]
    var startIndex: Int { base.startIndex }
    var endIndex: Int { base.endIndex }
    subscript(position: Int) -> (offset: Int, element: Group) { (position, base[position]) }
}

/// The count of the copies with its explanation, and the space that merging all frees.
private struct ExactDuplicatesSummary: View {
    let model: ExactDuplicatesModel

    var body: some View {
        if let count = model.copyCountText {
            DuplicatesHeader(
                count: count, info: (model.infoTitle, model.infoMessage), detail: model.totalFreedText,
                identifier: "duplicates")
        }
    }
}

/// The header of the lists that merge copies: the count with the explanation, and one line below it.
private struct DuplicatesHeader: View {
    let count: String
    let info: (title: String, message: String)
    let detail: String?
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(count)
                    .font(DuplicatesLayout.titleFont)
                    .foregroundStyle(DuplicatesLayout.titleStyle)
                    .monospacedDigit()
                    .accessibilityIdentifier("\(identifier).count")
                InfoButton(title: info.title, message: info.message)
                    .accessibilityIdentifier("\(identifier).info")
            }
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityIdentifier("\(identifier).summary")
            }
        }
    }
}

/// The state of the check and of the ranking above the groups: progress rows while they run, one line after a check
/// that could not read every photo, and a retry when the check stopped.
private struct ExactDuplicatesStatusRows: View {
    let model: ExactDuplicatesModel
    let margin: CGFloat

    private var hasRows: Bool {
        model.checkLine != nil || model.stillCheckingNote != nil || rankingLine != nil || model.metadataCheckNote != nil
            || model.uncheckedNote != nil || model.checkFailedNote != nil
    }

    var body: some View {
        if hasRows {
            if DuplicatesLayout.cards {
                VStack(alignment: .leading, spacing: 12) { rows }
                    .padding(.horizontal, margin)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .duplicatesCard()
            } else {
                VStack(alignment: .leading, spacing: 12) { rows }
            }
        }
    }

    /// The bar at the bottom shows the ranking of a Merge All that started here.
    private var rankingLine: ExactDuplicatesModel.ProgressLine? {
        model.isMergingAll && model.keepRunList == nil ? nil : model.rankingLine
    }

    @ViewBuilder private var rows: some View {
        if let line = model.checkLine {
            ExactDuplicatesProgressRow(line: line).accessibilityIdentifier("duplicates.checkProgress")
        }
        if let note = model.stillCheckingNote {
            Label(note, systemImage: "hourglass")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if let line = rankingLine {
            ExactDuplicatesProgressRow(line: line, identifier: "duplicates.rankingProgress")
        }
        if let note = model.metadataCheckNote {
            Text(note)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("duplicates.metadataCheck")
        }
        if let note = model.uncheckedNote {
            Label(note, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("duplicates.unchecked")
        }
        if let note = model.checkFailedNote {
            Label(note, systemImage: "exclamationmark.icloud")
                .font(.footnote)
                .foregroundStyle(.secondary)
            RetryButton(.compact) { Task { await model.load() } }
        }
    }
}

/// What a group can ask of the model. The parts of a group call these instead of reading the model, so a change of
/// another group never evaluates them again.
private struct ExactDuplicateGroupActions {
    /// The library shows the photo, so the viewer can open it.
    let canOpen: (PhotoUID) -> Bool
    let open: (PhotoUID, String) -> Void
    let keep: (PhotoUID, String) -> Void
    let merge: (String) -> Void
    /// Asks before the merge keeps the chosen copy.
    let confirm: (KeepSuggestion) -> Void
    let appeared: (String) -> Void
}

/// One part of a group, shared by both containers: its header with the date and Merge, its copies, or its footer.
/// It depends only on its own group, so it redraws when that group changes and stays when another one does.
private struct ExactDuplicateGroupPart<Cover: View>: View, Equatable {
    enum Part { case header, members, footer }

    let part: Part
    let group: ExactDuplicatesModel.Group
    let index: Int
    let canMerge: Bool
    let accent: Color
    let cornerRadius: CGFloat
    let reduceMotion: Bool
    /// Changes when the library shows other photos, so whether a copy can open is read again.
    let libraryRevision: UInt64
    let actions: ExactDuplicateGroupActions
    let cover: (PhotoUID) -> Cover

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.part == rhs.part && lhs.group == rhs.group && lhs.index == rhs.index && lhs.canMerge == rhs.canMerge
            && lhs.accent == rhs.accent && lhs.cornerRadius == rhs.cornerRadius && lhs.reduceMotion == rhs.reduceMotion
            && lhs.libraryRevision == rhs.libraryRevision
    }

    /// As checked facts arrive, the group's badges, its reason, and a moved checkmark fade in.
    /// Without motion, they appear at once.
    private var factsAnimation: Animation? { reduceMotion ? nil : .default }

    var body: some View {
        switch part {
        case .header: header
        case .members:
            // Readiness is a value of the copies, so they redraw when the library shows a copy that was not ready.
            ExactDuplicateMembers(
                group: group, groupIndex: index, ready: Set(group.members.filter(actions.canOpen)), accent: accent,
                cornerRadius: cornerRadius, actions: actions, cover: cover
            )
            .accessibilityIdentifier("duplicates.group.\(index)")
            // Only the groups that the person scrolls to read their facts.
            .onAppear { actions.appeared(group.id) }
            .animation(factsAnimation, value: group.isRanked)
            .animation(factsAnimation, value: group.kept)
        case .footer:
            footer.animation(factsAnimation, value: group.isRanked)
        }
    }

    /// The capture date of the group and its Merge button.
    private var header: some View {
        HStack(alignment: .center) {
            Text(group.title)
                .font(DuplicatesLayout.titleFont)
                .foregroundStyle(DuplicatesLayout.titleStyle)
                .monospacedDigit()
                .lineLimit(1)
                .accessibilityIdentifier("duplicates.date.\(index)")
            Spacer(minLength: 12)
            Button(L10n.string("duplicates.merge")) { actions.merge(group.id) }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .disabled(!canMerge)
                .accessibilityIdentifier("duplicates.merge.\(index)")
        }
        .textCase(nil)
    }

    /// Why the checked copy stays and what the merge frees, and after a merge why duplicates stayed.
    /// A choice of the person adds its button.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let footer = group.footerText {
                Text(footer)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("duplicates.footer.\(index)")
            }
            if let choice = ExactDuplicatesModel.chosenKeep(of: group) {
                KeepCopyButton(suggestion: choice) { actions.confirm(choice) }
                    .disabled(!canMerge)
                    .accessibilityIdentifier("duplicates.keepChosen.\(index)")
            }
        }
    }
}

/// The copies of one group, side by side. A tap or click opens the photo; its circle or the context menu keeps it.
private struct ExactDuplicateMembers<Cover: View>: View {
    let group: ExactDuplicatesModel.Group
    let groupIndex: Int
    /// The copies that the library shows, so the viewer can open them.
    let ready: Set<PhotoUID>
    let accent: Color
    let cornerRadius: CGFloat
    let actions: ExactDuplicateGroupActions
    let cover: (PhotoUID) -> Cover

    var body: some View {
        ExactDuplicateTileRow {
            ForEach(Array(group.members.enumerated()), id: \.element) { index, uid in
                let isKept = uid == group.kept
                let keepTitle = group.keepTitle(for: uid)
                member(uid, isKept: isKept, keepTitle: keepTitle)
                    .accessibilityLabel(group.accessibilityLabel(of: uid))
                    .accessibilityAddTraits(isKept ? .isSelected : [])
                    .accessibilityIdentifier("duplicates.member.\(groupIndex).\(index)")
                    .overlay(alignment: .topTrailing) {
                        CopyCircle(
                            isMarked: isKept, accent: accent,
                            label: ExactDuplicatesModel.keepLabel(of: uid, in: group.members)
                        ) { actions.keep(uid, group.id) }
                        .accessibilityIdentifier("duplicates.choose.\(groupIndex).\(index)")
                    }
            }
        }
    }

    /// A tap or click opens the photo; a long press or a secondary click offers Keep This Copy.
    @ViewBuilder private func member(_ uid: PhotoUID, isKept: Bool, keepTitle: String) -> some View {
        // Right after launch the library may not show a copy yet; its tile shows that it is not ready.
        let isReady = ready.contains(uid)
        let open = { if isReady { actions.open(uid, group.id) } }
        let tile = ExactDuplicateTile(
            group: group, member: uid, accent: accent, cornerRadius: cornerRadius, isReady: isReady,
            cover: cover(uid))
        let keep = Button {
            actions.keep(uid, group.id)
        } label: {
            Label(keepTitle, systemImage: "checkmark.circle")
        }
        .disabled(isKept)
        .accessibilityIdentifier("duplicates.keepMenu")
        #if os(iOS)
            // A context menu inside a List row becomes the menu of the whole row, so a long press on any copy showed
            // the menu of the first one. A menu with a primary action belongs to its own copy.
            Menu {
                keep
            } label: {
                tile
            } primaryAction: {
                open()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
        #else
            Button(action: open) {
                tile
            }
            .buttonStyle(.plain)
            .contextMenu { keep }
        #endif
    }
}

/// The border of the copy that stays, in both lists.
private struct KeptCopyBorder: ViewModifier {
    let isMarked: Bool
    let accent: Color
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content.overlay {
            if isMarked {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(accent, lineWidth: 2)
            }
        }
    }
}

/// The selection circle at the top right of a copy, in both lists. A tap or click chooses the copy; the rest of the
/// picture opens it.
private struct CopyCircle: View {
    let isMarked: Bool
    let accent: Color
    let label: String
    let choose: () -> Void

    /// The part of the picture that belongs to the circle: a touch target on iOS and iPadOS.
    private static var target: CGFloat {
        #if os(iOS)
            44
        #else
            28
        #endif
    }

    var body: some View {
        Button(action: choose) {
            Image(systemName: isMarked ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, accent)
                .shadow(color: .black.opacity(isMarked ? 0.3 : 0.55), radius: 1.5)
                .padding(5)
                .frame(width: Self.target, height: Self.target, alignment: .topTrailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isMarked ? .isSelected : [])
    }
}

/// The button below a group that asks before it keeps the suggested or chosen copy, in both lists.
private struct KeepCopyButton: View {
    let suggestion: KeepSuggestion
    let action: () -> Void

    var body: some View {
        Button(ExactDuplicatesModel.keepButtonTitle(for: suggestion), action: action)
            .buttonStyle(.bordered)
            .controlSize(DuplicatesLayout.actionSize)
            .font(.body)
            .accessibilityLabel(ExactDuplicatesModel.keepButtonAccessibilityLabel(for: suggestion))
    }
}

extension View {
    /// The confirmation of one group, in both lists. Nothing moves before it.
    fileprivate func keepConfirmation(
        _ confirming: Binding<KeepSuggestion?>, model: ExactDuplicatesModel, identifier: String,
        confirm: @escaping (KeepSuggestion) -> Void
    ) -> some View {
        alert(
            L10n.string("duplicates.keep_suggested_title"),
            isPresented: Binding(
                get: { confirming.wrappedValue != nil }, set: { if !$0 { confirming.wrappedValue = nil } }),
            presenting: confirming.wrappedValue
        ) { suggestion in
            Button(L10n.string("duplicates.keep_suggested_confirm"), role: .destructive) { confirm(suggestion) }
                .accessibilityIdentifier("\(identifier).keepSuggested.dialog")
            Button(L10n.string("action.cancel"), role: .cancel) {}
                .accessibilityIdentifier("\(identifier).keepSuggested.cancel")
        } message: {
            Text(model.keepConfirmationMessage(for: $0))
        }
    }
}

/// Copies side by side, in both lists.
private struct ExactDuplicateTileRow<Content: View>: View {
    @ViewBuilder let content: Content
    /// The width of the copies and of the space for them. The row scrolls only when the copies are wider.
    @State private var contentWidth: CGFloat = 0
    @State private var availableWidth: CGFloat = 0

    var body: some View {
        // A row that fits never takes a scroll gesture: a vertical one over it scrolls the list, not the row.
        // A lazy stack builds only the copies near the screen, so a group of 1,000 copies loads a few thumbnails.
        ScrollView(.horizontal) {
            LazyHStack(spacing: 10) {
                content
            }
            .padding(.vertical, 4)
            .onGeometryChange(for: CGFloat.self) {
                $0.size.width
            } action: {
                contentWidth = $0
            }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
        .scrollDisabled(contentWidth <= availableWidth + 0.5)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            availableWidth = $0
        }
        .accessibilityElement(children: .contain)
    }
}

/// One copy: equal to the others, its size at the bottom right and its badges at the bottom left.
/// The copy that a merge keeps carries a checkmark and a thin accent border.
private struct ExactDuplicateTile<Cover: View>: View {
    let group: ExactDuplicatesModel.Group
    let member: PhotoUID
    let accent: Color
    let cornerRadius: CGFloat
    /// The library shows the copy, so the viewer can open it.
    let isReady: Bool
    let cover: Cover

    /// A small thumbnail shows at most two badges; the rest is a count.
    private static var visibleBadges: Int { 2 }

    var body: some View {
        let isKept = member == group.kept
        cover
            .overlay {
                if !isReady { ProgressView().controlSize(.small) }
            }
            .overlay(alignment: .bottomLeading) { badges }
            .overlay(alignment: .bottomTrailing) {
                if let size = group.byteSize(of: member) { ExactDuplicateSizeBadge(size: size) }
            }
            .modifier(KeptCopyBorder(isMarked: isKept, accent: accent, cornerRadius: cornerRadius))
    }

    @ViewBuilder private var badges: some View {
        let badges = group.badges(of: member)
        if !badges.isEmpty {
            HStack(spacing: 3) {
                ForEach(badges.prefix(Self.visibleBadges), id: \.self) { badge in
                    Image(systemName: Self.systemImage(of: badge))
                }
                if badges.count > Self.visibleBadges {
                    Text(verbatim: "+\(badges.count - Self.visibleBadges)")
                        .monospacedDigit()
                }
            }
            .font(.caption2.weight(.semibold))
            .modifier(ThumbnailText())
        }
    }

    private static func systemImage(of badge: ExactDuplicateBadge) -> String {
        switch badge {
        case .shared: return "person.2.fill"
        case .album: return "rectangle.stack"
        case .favorite: return "heart.fill"
        case .backedUpHere:
            #if os(macOS)
                return "macbook"
            #else
                return "iphone"
            #endif
        }
    }
}

/// The file size at the bottom right of a tile, in every list of the Duplicates route.
private struct ExactDuplicateSizeBadge: View {
    let size: Int64

    var body: some View {
        Text(ExactDuplicatesModel.byteText(size))
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .modifier(ThumbnailText())
    }
}

/// White text on a photo with a subtle shadow, so the size stays readable on a thumbnail.
private struct ThumbnailText: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.55), radius: 2, y: 0.5)
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
    }
}
