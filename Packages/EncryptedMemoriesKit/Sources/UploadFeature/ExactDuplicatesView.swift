import DesignSystemCore
import PhotosCore
import SwiftUI
import UploadCore

private let duplicateBarWidth: CGFloat = 672

/// The shared Duplicates screen. The host opens the viewer and owns the toolbar.
public struct ExactDuplicatesView: View {
    private let model: ExactDuplicatesModel
    @Binding private var route: ExactDuplicatesRoute
    @Binding private var confirmsMergeAll: Bool
    private let accent: Color
    private let tile: ExactDuplicateTileLayout
    private let item: (PhotoUID) -> PhotoItem?
    private let libraryRevision: UInt64
    private let onOpen: (PhotoUID, String, ExactDuplicateReviewList?) -> Void
    private let thumbnails: ExactDuplicateThumbnails
    @State private var plan: ExactDuplicatesModel.MergePlan?
    /// The load and the check of this screen, for its whole life. The end of the screen stops them.
    @State private var load: ExactDuplicatesScreenLoad?

    /// `accent` colors the checkmark and the border of the photo to keep. `tile` is the shape of a photo. `item` finds a
    /// photo in the library; a photo that it does not find yet cannot open. `libraryRevision` changes with the photos
    /// that the library shows, so a copy that was not ready redraws. `onOpen` receives a photo, the ID of its group, and
    /// the review list of the group, nil for the identical copies.
    public init(
        model: ExactDuplicatesModel, route: Binding<ExactDuplicatesRoute>, confirmsMergeAll: Binding<Bool>,
        accent: Color, tile: ExactDuplicateTileLayout, item: @escaping (PhotoUID) -> PhotoItem?,
        thumbnails: ExactDuplicateThumbnails, libraryRevision: UInt64,
        onOpen: @escaping (PhotoUID, String, ExactDuplicateReviewList?) -> Void
    ) {
        self.model = model
        _route = route
        _confirmsMergeAll = confirmsMergeAll
        self.accent = accent
        self.tile = tile
        self.item = item
        self.libraryRevision = libraryRevision
        self.onOpen = onOpen
        self.thumbnails = thumbnails
    }

    public var body: some View {
        content
            #if os(iOS)
                .safeAreaBar(edge: .top) {
                    ExactDuplicatesListPicker(model: model, route: $route)
                    .frame(maxWidth: duplicateBarWidth)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                }
            #endif
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) { ExactDuplicatesMergeBar(model: model, item: item) }
            }
            .onChange(of: route.hasSimilar(in: model)) {
                route.update(in: model)
            }
            .onChange(of: NetworkMonitor.shared.isOnline) {
                guard NetworkMonitor.shared.isOnline, model.canRetryRead else { return }
                if case .failed = model.content {
                    Task { await model.load() }
                } else if model.checkFailedNote != nil {
                    Task { await model.load() }
                }
            }
            .onChange(of: confirmsMergeAll) {
                guard confirmsMergeAll else { return }
                confirmsMergeAll = false
                plan = model.mergePlan(libraryRevision: libraryRevision, item: item)
            }
            .alert(
                plan?.title ?? "",
                isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }),
                presenting: plan
            ) { selected in
                Button(model.mergeAllConfirmTitle, role: .destructive) {
                    Task { await model.mergeAll(selected, item: item) }
                }
                .disabled(!model.canConfirmKeepSuggestions)
                .accessibilityIdentifier("duplicates.mergeAll.dialog")
                Button(L10n.string("action.cancel"), role: .cancel) {}
            } message: {
                Text($0.message)
            }
            .onAppear {
                if load == nil { load = ExactDuplicatesScreenLoad(model: model) }
                load?.appear()
            }
            .onDisappear { load?.stop() }
    }

    /// The waiting and empty states keep a readable width, so a wide Mac window does not stretch their text.
    private static var readableWidth: CGFloat { 600 }

    @ViewBuilder private var content: some View {
        if model.isCheckingGroups {
            loadingContent(model.checkingGroupsLine)
        } else {
            if route.similar && route.hasSimilar(in: model) {
                cardList(similar: true)
            } else {
                checkedContent
            }
        }
    }

    @ViewBuilder private var checkedContent: some View {
        switch model.content {
        case .loading:
            loadingContent(model.loadingLine)
        case .failed(let message):
            if NetworkMonitor.shared.isOnline {
                ContentUnavailableView {
                    Label(message, systemImage: "exclamationmark.icloud")
                } actions: {
                    if model.canRetryRead { RetryButton(.prominent) { Task { await model.load() } } }
                }
                .frame(maxWidth: Self.readableWidth)
            } else {
                OfflineContentUnavailableView()
            }
        case .noDuplicates:
            let copy = model.emptyStateCopy
            ContentUnavailableView {
                Label(copy.title, systemImage: copy.systemImage)
            } description: {
                Text(copy.description)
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
            }
            .frame(maxWidth: Self.readableWidth)
        case .groups:
            cardList(similar: false)
        }
    }

    private func cardList(similar: Bool) -> some View {
        DuplicateCards(
            model: model, similar: similar, accent: accent, tile: tile, item: item, libraryRevision: libraryRevision,
            onOpen: onOpen, thumbnails: thumbnails
        ).id(similar)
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

/// The size and the corner radius of the photos of a host.
public struct ExactDuplicateTileLayout: Equatable, Sendable {
    let side: CGFloat
    let cornerRadius: CGFloat

    public init(side: CGFloat, cornerRadius: CGFloat) {
        self.side = side
        self.cornerRadius = cornerRadius
    }
}

/// Switches between the lists of the Duplicates screen. Nothing shows while there is only one. The Mac places it in the
/// window toolbar, iPhone and iPad above the list.
public struct ExactDuplicatesListPicker: View {
    private let model: ExactDuplicatesModel
    @Binding private var route: ExactDuplicatesRoute

    public init(model: ExactDuplicatesModel, route: Binding<ExactDuplicatesRoute>) {
        self.model = model
        _route = route
    }

    public var body: some View {
        if route.hasSimilar(in: model) {
            Picker(L10n.string("duplicates.title"), selection: $route.similar) {
                Text(L10n.string("duplicates.tab_identical")).tag(false)
                Text(L10n.string("duplicates.tab_similar")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("duplicates.lists")
        }
    }
}

public struct ExactDuplicatesMergeAllButton: View {
    private let model: ExactDuplicatesModel
    private let item: (PhotoUID) -> PhotoItem?
    private let libraryRevision: UInt64
    @Binding private var confirms: Bool

    public init(
        model: ExactDuplicatesModel,
        item: @escaping (PhotoUID) -> PhotoItem?, libraryRevision: UInt64, confirms: Binding<Bool>
    ) {
        self.model = model
        self.item = item
        self.libraryRevision = libraryRevision
        _confirms = confirms
    }

    public var body: some View {
        Button(L10n.string("duplicates.merge_all")) { confirms = true }
            .disabled(
                !model.canConfirmKeepSuggestions
                    || !model.hasMergeCandidates(
                        libraryRevision: libraryRevision, item: item)
            )
            .accessibilityIdentifier("duplicates.mergeAll")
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
                    .accessibilityIdentifier("duplicates.stopMerge")
            }
        } else {
            row
        }
    }
}

/// Observe progress here so the cards need not redraw on each step.
private struct ExactDuplicatesMergeBar: View {
    let model: ExactDuplicatesModel
    let item: (PhotoUID) -> PhotoItem?

    var body: some View {
        if let line = model.mergeProgressLine {
            bar {
                ExactDuplicatesProgressRow(
                    line: line, identifier: "duplicates.mergeProgress",
                    stop: model.canStopMergeAll ? { [model] in model.stopMergeAll() } : nil)
            }
        } else if let result = model.mergeResult {
            bar { self.result(result) }
                .onChange(of: result, initial: true) {
                    AccessibilityNotification.Announcement("\(result.title). \(result.message)").post()
                }
        }
    }

    /// The message keeps the full width, so long words do not break beside the buttons.
    private func result(_ result: ExactDuplicateMergeResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(result.title)
                    .font(.headline)
                    .monospacedDigit()
                    .accessibilityIdentifier("duplicates.result")
                Spacer(minLength: 0)
                Button(role: .close) { model.dismissMergeResult() }
                    .accessibilityIdentifier("duplicates.result.close")
            }
            if !result.message.isEmpty {
                Text(result.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("duplicates.result.message")
            }
            if model.canRetryFailedMerges(item: item) {
                if NetworkMonitor.shared.isOnline {
                    Button(L10n.string("duplicates.retry_merge")) { Task { await model.retryFailedMerges(item: item) } }
                        .buttonStyle(.bordered)
                        .padding(.top, 4)
                        .accessibilityIdentifier("duplicates.retryMerge")
                } else {
                    Text(L10n.string("offline.content_title")).foregroundStyle(.secondary)
                }
            }
        }
        .controlSize(.regular)
    }

    private func bar(@ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frame(maxWidth: duplicateBarWidth)
            .frame(maxWidth: .infinity)
            .background(.bar)
    }
}

private struct DuplicateCards: View {
    let model: ExactDuplicatesModel
    let similar: Bool
    let accent: Color
    let tile: ExactDuplicateTileLayout
    let item: (PhotoUID) -> PhotoItem?
    let libraryRevision: UInt64
    let onOpen: (PhotoUID, String, ExactDuplicateReviewList?) -> Void
    let thumbnails: ExactDuplicateThumbnails
    @State private var grid = AlbumCoverGrid(width: 0)
    @State private var confirming: KeepSuggestion?
    @State private var confirmingWhole = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if similar {
                    DuplicateReadFailure(model: model)
                    section(.possible)
                    section(.moments)
                } else {
                    if let count = model.copyCountText {
                        CollectionsHeader(
                            count, identifier: "duplicates.count",
                            info: InfoButton(title: L10n.string("duplicates.tab_identical"), message: model.infoMessage)
                        ) { EmptyView() }
                    }
                    ExactDuplicatesStatusRows(model: model)
                    let cards = model.sections(libraryRevision: libraryRevision, item: item)
                    rows(cards.ready) { cards[$0] }
                    let separate = cards.review
                    if !separate.isEmpty {
                        CollectionsHeader(L10n.string("duplicates.review_separately")) {
                            Text(separate.count, format: .number).foregroundStyle(.secondary)
                        }
                        .padding(.top, 12)
                        rows(separate) { cards[$0] }
                    }
                }
            }
            .padding()
            #if os(macOS)
                .frame(maxWidth: 880)
                .frame(maxWidth: .infinity)
            #endif
        }
        #if os(iOS)
            .measuresAlbumCovers($grid)
            .background(ProtonColor.groupedBackground.ignoresSafeArea())
            .refreshable { await model.load() }
        #endif
        .keepConfirmation($confirming, model: model, identifier: "duplicates") { choice in
            let whole = confirmingWhole
            Task {
                if whole {
                    _ = await model.confirm([choice], in: .differing, item: item)
                } else {
                    await model.merge(confirming: choice)
                }
            }
        }
    }

    @ViewBuilder private func section(_ list: ExactDuplicateReviewList) -> some View {
        let cards = model.cards(in: list)
        if !cards.isEmpty {
            CollectionsHeader(
                list.title, identifier: "\(list.identifier).count",
                info: InfoButton(title: list.title, message: list.message)
            ) {
                Text(cards.count, format: .number).foregroundStyle(.secondary)
            }
            .padding(.top, list == .moments && model.reviewGroupCount(.possible) > 0 ? 12 : 0)
            rows(cards.indices) { cards[$0] }
        }
    }

    @ViewBuilder private func rows<Positions: RandomAccessCollection>(
        _ positions: Positions, cardAt: @escaping (Int) -> ExactDuplicatesModel.Card?
    ) -> some View where Positions.Element == Int {
        if !positions.isEmpty {
            let enabled = model.canConfirmKeepSuggestions
            CollectionsGrid(grid: grid, columns: grid.columns >= 4 ? 2 : 1, spacing: 12, rowSpacing: 12) {
                ForEach(positions, id: \.self) { position in
                    if let card = cardAt(position) {
                        DuplicateCard(
                            model: model, card: card, enabled: enabled, accent: accent, tile: tile, item: item,
                            libraryRevision: libraryRevision, onOpen: onOpen, thumbnails: thumbnails
                        ) {
                            confirmingWhole = card.list == .differing
                            confirming = $0
                        }
                        .equatable()
                    }
                }
            }
        }
    }
}

private struct DuplicateCard: View, Equatable {
    let model: ExactDuplicatesModel
    let card: ExactDuplicatesModel.Card
    let enabled: Bool
    let accent: Color
    let tile: ExactDuplicateTileLayout
    let item: (PhotoUID) -> PhotoItem?
    let libraryRevision: UInt64
    let onOpen: (PhotoUID, String, ExactDuplicateReviewList?) -> Void
    let thumbnails: ExactDuplicateThumbnails
    let confirm: (KeepSuggestion) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.card == rhs.card && lhs.enabled == rhs.enabled && lhs.accent == rhs.accent
            && lhs.tile == rhs.tile && lhs.libraryRevision == rhs.libraryRevision
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            #if os(macOS)
                Divider()
            #endif
            ExactDuplicateTileRow {
                ForEach(Array(card.members.enumerated()), id: \.element) { index, uid in
                    photo(uid, index: index, ready: item(uid) != nil)
                }
            }
            .accessibilityIdentifier("\(card.identifier).group.\(card.index)")
            if let reason = card.reason {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(card.identifier).noSuggestion.\(card.index)")
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { actions }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .padding(.vertical, 8)
        }
        #if os(iOS)
            .collectionsCard()
        #endif
    }

    @ViewBuilder private var actions: some View {
        if card.canMerge {
            Button {
                Task { await model.merge(groupID: card.id, item: item) }
            } label: {
                actionTitle(model.mergeTitle)
            }
            .disabled(!enabled)
            .accessibilityIdentifier("duplicates.merge.\(card.index)")
        }
        if let suggestion = card.suggestion {
            let title = card.needsReview ? L10n.string("duplicates.review_details") : model.mergeTitle
            Button {
                model.reviewed(card)
                confirm(suggestion)
            } label: {
                actionTitle(title)
            }
            .accessibilityLabel(ExactDuplicatesModel.keepButtonAccessibilityLabel(for: suggestion, title: title))
            .disabled(!enabled)
            .accessibilityIdentifier("\(card.identifier).keepSuggested.\(card.index)")
        }
        if card.offersComparison, let first = card.members.first(where: { item($0) != nil }) ?? card.members.first {
            Button {
                open(first)
            } label: {
                actionTitle(L10n.string("duplicates.compare"))
            }
            .disabled(item(first) == nil)
            .accessibilityIdentifier("\(card.identifier).compare.\(card.index)")
        }
    }

    private func open(_ uid: PhotoUID) {
        model.reviewed(card)
        onOpen(uid, card.id, card.list)
    }

    private func actionTitle(_ title: String) -> some View {
        Text(title).fixedSize(horizontal: false, vertical: true)
            #if os(iOS)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            #endif
    }

    private func photo(_ uid: PhotoUID, index: Int, ready: Bool) -> some View {
        let marked = card.marked == uid
        let rotated = card.rotated.contains(uid)
        return Button {
            open(uid)
        } label: {
            ExactDuplicateThumbnail(uid: uid, tile: tile, thumbnails: thumbnails)
                .overlay { if !ready { ProgressView().controlSize(.small) } }
                .overlay(alignment: .bottomLeading) {
                    if card.exact != nil || card.list == .differing {
                        let badges = card.exact?.badges(of: uid) ?? model.badges(of: uid)
                        HStack(spacing: 3) {
                            ForEach(badges, id: \.self) { badge in
                                Image(systemName: Self.systemImage(of: badge))
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .modifier(ThumbnailText())
                    } else if let list = card.list, list != .differing {
                        let type = model.fileType(of: uid, in: list).map { Text($0) }
                        let size = model.byteSize(of: uid, in: list).map { Text(ExactDuplicatesModel.byteText($0)) }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 3) {
                                type
                                Spacer(minLength: 0)
                                size
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                type
                                size
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .modifier(ThumbnailText())
                    }
                }
                .modifier(KeptCopyBorder(isMarked: marked, accent: accent, cornerRadius: tile.cornerRadius))
                .overlay(alignment: .topTrailing) { if marked { CopyMark(accent: accent) } }
                .overlay(alignment: .topLeading) {
                    if rotated { Image(systemName: "rotate.right").modifier(ThumbnailText()) }
                }
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .accessibilityLabel(label(uid, marked: marked, rotated: rotated))
        .accessibilityAddTraits(marked ? .isSelected : [])
        .accessibilityIdentifier("\(card.identifier).member.\(card.index).\(index)")
    }

    private func label(_ uid: PhotoUID, marked: Bool, rotated: Bool) -> String {
        let label: String
        if let list = card.list, let group = card.review {
            label = model.accessibilityLabel(of: uid, in: group, of: list, suggested: marked)
        } else {
            label = card.exact?.accessibilityLabel(of: uid, marked: marked) ?? ""
        }
        return rotated ? "\(label), \(L10n.string("duplicates.orientation"))" : label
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

/// The state of the check and of the ranking above the groups: progress rows while they run, one line after a check
/// that could not read every photo, and a retry when the check stopped.
private struct ExactDuplicatesStatusRows: View {
    let model: ExactDuplicatesModel

    /// The bar at the bottom shows the ranking of Merge All.
    private var rankingLine: ExactDuplicatesModel.ProgressLine? { model.isMergingAll ? nil : model.rankingLine }

    @ViewBuilder var body: some View {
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
            Text(note)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("duplicates.unchecked")
        }
        DuplicateReadFailure(model: model)
    }
}

private struct DuplicateReadFailure: View {
    let model: ExactDuplicatesModel
    var body: some View {
        if let note = model.checkFailedNote {
            if NetworkMonitor.shared.isOnline {
                Label(note, systemImage: "exclamationmark.icloud")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if model.canRetryRead { RetryButton(.compact) { Task { await model.load() } } }
            } else {
                Text(L10n.string("offline.content_title")).foregroundStyle(.secondary)
            }
        }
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

/// The circle at the top right of a copy, with a checkmark on the copy that stays, in both lists.
private struct CopyMark: View {
    let accent: Color

    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .font(.title3)
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, accent)
            .shadow(color: .black.opacity(0.3), radius: 1.5)
            .padding(5)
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
            LazyHStack(alignment: .top, spacing: 10) {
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
