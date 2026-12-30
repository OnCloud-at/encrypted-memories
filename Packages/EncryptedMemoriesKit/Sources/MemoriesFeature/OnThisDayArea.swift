import DesignSystemCore
import GridCore
import MediaFeedCore
import OnThisDayWidgetCore
import PhotosCore
import SwiftUI
import TimelineCore

/// The expandable On This Day area above the library, shared by iPhone, iPad, iPhone Duo and Mac.
///
/// Years scroll horizontally, and the next year stays partly visible so neighbouring years compare at a glance. A drag
/// that starts on a card changes its photos, a drag that starts on a year's text scrolls the years (OnThisDaySwipe);
/// the pager, the arrow keys and the VoiceOver adjustable action change the photos, too. No gesture is shared with the
/// library below.
public struct OnThisDayArea: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let model: OnThisDayModel
    private let thumbnails: ThumbnailFeedCore
    private let streamer: (any VideoStreamProvider)?
    /// Created once when the area appears; a new view value of the area keeps it.
    @State private var player: OnThisDayInlinePlayer?
    private let gridHoldsItem: (PhotoUID) -> Bool
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void
    private let onReveal: (PhotoUID) -> Void
    private let onShare: OnThisDayCardShare?
    private let onHaptic: (OnThisDayHaptic) -> Void
    private let cardMenuCover: OnThisDayCardMenuCover
    private let onHidden: (UndoNoticeContent) -> Void
    @State private var noticeTimer: Task<Void, Never>?
    /// The stack that the year row shows at its leading edge.
    @State private var rowPosition = ScrollPosition(idType: String.self)
    /// The stack at the leading edge when a person started to scroll the year row.
    @State private var scrollStartStack: String?
    /// The active reserved regions of the year row, in the row's own coordinates.
    @State private var regions = ReservedRegionLayout.none
    @Environment(\.onThisDayRowInsets) private var rowInsets

    /// - Parameters:
    ///   - streamer: streams a video that plays inside its card, through the viewer's playback controller.
    ///   - gridHoldsItem: whether the library grid can place the item for "Show in Library".
    ///   - onOpen: opens the existing full-size viewer on an item, paging through its stack. Inline playback has
    ///     already stopped.
    ///   - onReveal: shows the item in the library. The area has already closed.
    ///   - onHaptic: plays the feedback for a change that a person made; a host without haptics ignores it.
    ///   - cardMenuCover: tracks when a card menu covers the library and stops inline playback.
    ///   - onHidden: shows the undo notice of a memory that a person just hid.
    init(
        model: OnThisDayModel,
        thumbnails: ThumbnailFeedCore,
        streamer: (any VideoStreamProvider)?,
        gridHoldsItem: @escaping (PhotoUID) -> Bool,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void,
        onReveal: @escaping (PhotoUID) -> Void,
        onShare: OnThisDayCardShare? = nil,
        onHaptic: @escaping (OnThisDayHaptic) -> Void = { _ in },
        cardMenuCover: OnThisDayCardMenuCover,
        onHidden: @escaping (UndoNoticeContent) -> Void = { _ in }
    ) {
        self.model = model
        self.thumbnails = thumbnails
        self.streamer = streamer
        self.gridHoldsItem = gridHoldsItem
        self.onOpen = onOpen
        self.onReveal = onReveal
        self.onShare = onShare
        self.onHaptic = onHaptic
        self.cardMenuCover = cardMenuCover
        self.onHidden = onHidden
    }

    public var body: some View {
        content
            .frame(maxWidth: .infinity)
            // The fold is read on the row itself, so every branch keeps its content on one side of it.
            .onGeometryChange(for: ReservedRegionLayout.self) {
                $0.activeDivisions
            } action: {
                regions = $0
            }
            .padding(.bottom, OnThisDayMotion.areaBottomPadding)
            .overlay(alignment: .bottom) {
                if model.showsTargetUnavailable {
                    OnThisDayNotice(text: OnThisDayText.targetUnavailable)
                        .padding(.leading, rowInsets.leading)
                        .padding(.trailing, rowInsets.trailing)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.showsTargetUnavailable)
            .onChange(of: model.targetUnavailableNotice) { _, notice in showNotice(notice) }
            .onChange(of: model.playingUID) { _, uid in player?.follow(uid, streamer: streamer) }
            // A video that ended or gave up returns its card to Play.
            .onChange(of: player?.finishedUID) { _, uid in if let uid { model.playbackFinished(uid) } }
            .onAppear {
                if player == nil { player = OnThisDayInlinePlayer() }
                model.presentationChanged(isPresented: true)
            }
            .onDisappear {
                cardMenuCover.areaDidDisappear()
                model.presentationChanged(isPresented: false)
                model.stopPlayback()
                player?.stop()
                noticeTimer?.cancel()
            }
    }

    @ViewBuilder private var content: some View {
        // Across an active fold of iPhone Duo no stack and no text sits across the fold (see OnThisDayRowLayout).
        let row = OnThisDayRowLayout(regions: regions, insets: rowInsets)
        switch model.content {
        case .unavailable:
            EmptyView()
        case .loading(let stacks) where stacks.isEmpty:
            // The memories come from the library as it arrives; nothing is computed elsewhere.
            ProgressView(OnThisDayText.loadingMemories)
                .frame(maxWidth: row.messageWidth ?? .infinity, minHeight: 80)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, row.insets.leading)
                .padding(.trailing, row.insets.trailing)
        case .ready(let stacks) where stacks.isEmpty:
            emptyDay
                .frame(maxWidth: row.messageWidth ?? .infinity, minHeight: 80)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, row.insets.leading)
                .padding(.trailing, row.insets.trailing)
        case .loading(let stacks), .ready(let stacks):
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: row.spacing) {
                    ForEach(stacks) { stack in
                        OnThisDayStackView(
                            stack: stack, model: model, thumbnails: thumbnails, player: player,
                            onOpen: openViewer, onReveal: reveal, onShare: onShare, onHide: hide, onHaptic: onHaptic,
                            cardMenuCover: cardMenuCover
                        )
                        .environment(\.onThisDayStackWidthLimit, row.stackWidthLimit)
                        .frame(width: row.stackFrameWidth, alignment: row.stackAlignment)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition($rowPosition)
            // A person's own scroll that comes to rest on another year gives its feedback.
            .onScrollPhaseChange { old, new in
                // The row starts at its first stack until a scroll moves it.
                let resting = rowPosition.viewID(type: String.self) ?? stacks.first?.id
                if new == .interacting, scrollStartStack == nil { scrollStartStack = resting }
                guard new == .idle, old != .idle else { return }
                defer { scrollStartStack = nil }
                if let haptic = OnThisDayHaptic.forYearsScroll(from: scrollStartStack, to: resting) { onHaptic(haptic) }
            }
            .contentMargins(.leading, row.margin, for: .scrollContent)
            .contentMargins(.trailing, row.trailingMargin, for: .scrollContent)
            .scrollIndicators(.hidden)
            // A horizontal scroll view takes every height it is offered; the area keeps the height of its stacks.
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A complete library without memories today: when the next ones come, or that they need photos from an earlier
    /// year.
    private var emptyDay: some View {
        VStack(spacing: 4) {
            if model.nextMemory == .noEarlierPhotos {
                Text(OnThisDayText.noEarlierPhotos)
            } else {
                Text(OnThisDayText.noMemories)
                if case .day(let day) = model.nextMemory {
                    Text(
                        OnThisDayText.nextMemories(
                            on: day, today: model.shownDayInterval?.start, calendar: model.displayCalendar))
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }

    /// Every way into the viewer goes through the model, which stops inline playback first.
    private func openViewer(_ uid: PhotoUID, in stackID: String) {
        guard let request = model.viewerRequest(for: uid, in: stackID) else { return }
        onOpen(request.item, request.items)
    }

    /// Hides the photo from On This Day and offers its undo, which shows it again on its card.
    private func hide(_ uid: PhotoUID, in stackID: String) {
        guard let hidden = model.hide(uid, in: stackID) else { return }
        onHidden(
            UndoNoticeContent(message: OnThisDayText.memoryHidden, systemImage: "eye.slash") { [model] in
                model.undoHide(hidden)
            })
    }

    private func reveal(_ uid: PhotoUID) {
        OnThisDayShowInLibrary.perform(uid, model: model, gridHoldsItem: gridHoldsItem, onReveal: onReveal)
    }

    /// Announces the notice to VoiceOver and ends it after a while. A newer notice replaces the timer.
    private func showNotice(_ notice: Int) {
        AccessibilityNotification.Announcement(OnThisDayText.targetUnavailable).post()
        noticeTimer?.cancel()
        noticeTimer = Task {
            try? await Task.sleep(for: OnThisDayMotion.noticeDuration)
            guard !Task.isCancelled else { return }
            model.hideTargetUnavailable(notice: notice)
        }
    }
}

/// One year: its offset card stack, its title that shows the photo in the library, and its pager.
struct OnThisDayStackView: View {
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: OnThisDayStack
    let model: OnThisDayModel
    let thumbnails: ThumbnailFeedCore
    let player: OnThisDayInlinePlayer?
    let onOpen: (PhotoUID, String) -> Void
    let onReveal: (PhotoUID) -> Void
    let onShare: OnThisDayCardShare?
    let onHide: (PhotoUID, String) -> Void
    let onHaptic: (OnThisDayHaptic) -> Void
    let cardMenuCover: OnThisDayCardMenuCover
    #if os(macOS)
        @State private var macMenu = OnThisDayMacCardMenuAnchor()
    #endif
    @Environment(\.onThisDayRowInsets) private var rowInsets
    @Environment(\.onThisDayCardLimit) private var cardLimit
    @Environment(\.onThisDayCardSize) private var baseSide
    /// How far the shown card follows the finger while a horizontal drag on it lasts.
    @State private var dragOffset: CGFloat = 0
    /// The card's zone from the share of it that the year row shows (OnThisDayCardVisibility).
    @State private var cardZone = OnThisDaySwipe.Zone.thumbnail
    @Environment(\.onThisDayAreaScrolls) private var areaScrolls
    @Environment(\.onThisDayStackWidthLimit) private var stackWidthLimit
    @ScaledMetric(relativeTo: .body) private var scaledSide = OnThisDayMotion.cardSide
    /// The width the title and the pager need at the current text size.
    @ScaledMetric(relativeTo: .headline) private var textWidth = OnThisDayMotion.stackTextWidth
    private var side: CGFloat {
        min(
            scaledSide * (baseSide / OnThisDayMotion.cardSide), cardLimit,
            OnThisDayRowLayout.cardSideLimit(in: stackWidthLimit))
    }
    private var stackWidth: CGFloat {
        OnThisDayRowLayout.stackWidth(side: side, textWidth: textWidth, limit: stackWidthLimit)
    }

    private var position: OnThisDayPosition {
        model.position(in: stack.id) ?? OnThisDayPosition(index: 0, count: stack.items.count)
    }

    /// The shown card. A stack that a removal animation still draws can hold fewer cards than the model's position.
    private var current: PhotoItem { stack.items[min(position.index, stack.items.count - 1)] }

    var body: some View {
        VStack(spacing: 8) {
            cards
            title
            pager
        }
        .frame(width: stackWidth)
        // A drag that a new card ends, for example when the library changes, leaves no offset behind.
        .onChange(of: current.uid) { dragOffset = 0 }
        .focusable()
        // The arrow keys change the photo of the focused stack, and no focus ring frames the stack: the card itself
        // shows the change. Its title and pager buttons keep their own ring for keyboard navigation. VoiceOver keeps
        // its own cursor.
        .focusEffectDisabled()
        .onKeyPress(.downArrow) {
            change(by: 1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            change(by: -1)
            return .handled
        }
    }

    // MARK: Cards

    private var cards: some View {
        ZStack {
            ForEach(behindCards.reversed(), id: \.item.uid) { card in
                SquareThumbnail(uid: card.item.uid, feed: thumbnails, side: side)
                    .clipShape(OnThisDayMotion.cardShape)
                    .scaleEffect(1 - OnThisDayMotion.cardBehindScaleStep * CGFloat(card.depth))
                    .rotationEffect(.degrees(rotation(depth: card.depth)))
                    .offset(
                        x: OnThisDayMotion.cardBehindOffset.width * CGFloat(card.depth),
                        y: OnThisDayMotion.cardBehindOffset.height * CGFloat(card.depth)
                    )
                    .opacity(1 - OnThisDayMotion.cardBehindOpacityStep * Double(card.depth))
                    .accessibilityHidden(true)
            }
            shownCard
                .offset(x: dragOffset)
                .id(current.uid)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .scale(scale: 0.94).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)))
        }
        // Measured in the year row and in the area, scroll offsets included, while they scroll. The stack of cards has
        // the shown card's rectangle and stays while a card changes, so a card on its way out never reports for the
        // new one. A card that leaves the view, or slides under a sidebar, becomes a strip of the text zone and stops
        // its video.
        .onGeometryChange(for: OnThisDayCardVisibility.self) { proxy in
            OnThisDayCardVisibility(
                card: CGRect(origin: .zero, size: proxy.size), row: proxy.bounds(of: .scrollView(axis: .horizontal)),
                area: proxy.bounds(of: .scrollView(axis: .vertical)), insets: rowInsets)
        } action: { visibility in
            cardZone = visibility.zone
            model.cardVisibilityChanged(in: stack.id, isVisible: visibility.keepsVideo)
        }
        .padding(.top, abs(OnThisDayMotion.cardBehindOffset.height) * CGFloat(OnThisDayMotion.visibleCardsBehind))
    }

    @ViewBuilder private var shownCard: some View {
        let isPlaying = model.playingUID == current.uid
        ZStack(alignment: .bottomLeading) {
            card(isPlaying: isPlaying)
            // Play and Pause are their own control, also for VoiceOver and Switch Control.
            if current.isVideo {
                playbackButton(isPlaying: isPlaying)
                    .padding(8)
            }
        }
    }

    @ViewBuilder private func card(isPlaying: Bool) -> some View {
        let target = cardMenuHitArea(isPlaying: isPlaying)
            // The thumbnail zone, a little larger than the card, belongs to one recognizer of its own (OnThisDaySwipe).
            .contentShape(OnThisDayMotion.cardShape)
            .padding(-OnThisDayMotion.cardTouchSlop)
            .onTapGesture { onOpen(current.uid, stack.id) }
            .modifier(
                OnThisDayCardSwipe(
                    isThumbnailZone: cardZone == .thumbnail, cardSide: side, allowsVertical: !areaScrolls,
                    onChanged: follow, onEnded: finishSwipe)
            )
        let share = shareSelection
        target
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityLabel)
            .accessibilityValue(OnThisDayText.position(position))
            // A test-only handle on the playback state; VoiceOver reads the label, value and actions.
            .accessibilityIdentifier(isPlaying ? "onThisDay.card.playing" : "onThisDay.card")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onOpen(current.uid, stack.id) }
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: change(by: 1)
                case .decrement: change(by: -1)
                @unknown default: break
                }
            }
            .accessibilityAction(named: OnThisDayText.showInLibrary) { onReveal(current.uid) }
            .accessibilityAction(named: OnThisDayText.hideMemory) { onHide(current.uid, stack.id) }
            .accessibilityActions {
                if let onShare {
                    Button(PhotoContextMenuAction.share.title) {
                        #if os(macOS)
                            macMenu.showShare()
                        #else
                            if let admitted = share.admitted() { onShare(admitted)?() }
                        #endif
                    }
                }
            }
    }

    private var shareSelection: OnThisDayShareSelection {
        OnThisDayShareSelection(item: current, stackID: stack.id, model: model)
    }

    @ViewBuilder private func cardMenuHitArea(isPlaying: Bool) -> some View {
        let hitSide = side + 2 * OnThisDayMotion.cardTouchSlop
        let share = shareSelection
        let stackID = stack.id
        #if os(iOS)
            OnThisDayMobileCardMenu(
                media: cardMedia(isPlaying: isPlaying), cover: cardMenuCover,
                onReveal: { onReveal(share.item.uid) },
                onShare: {
                    guard let onShare, let admitted = share.admitted() else { return nil }
                    return onShare(admitted)
                },
                onHide: { onHide(share.item.uid, stackID) }
            )
            .frame(width: hitSide, height: hitSide)
        #else
            OnThisDayMacCardMenu(
                media: cardMedia(isPlaying: isPlaying), anchor: macMenu, cover: cardMenuCover,
                onReveal: { onReveal(share.item.uid) },
                onShare: onShare.map { action in { view in share.admitted().flatMap { action($0, view) } } },
                onHide: { onHide(share.item.uid, stackID) }
            )
            .frame(width: hitSide, height: hitSide)
        #endif
    }

    @ViewBuilder private func cardMedia(isPlaying: Bool) -> some View {
        if isPlaying, let avPlayer = player?.playback.player {
            OnThisDayCardVideo(player: avPlayer, side: side)
        } else {
            SquareThumbnail(uid: current.uid, feed: thumbnails, side: side)
                .clipShape(OnThisDayMotion.cardShape)
        }
    }

    private func playbackButton(isPlaying: Bool) -> some View {
        Button(action: togglePlayback) {
            if isPlaying {
                Label(OnThisDayText.pause, systemImage: "pause.fill")
                    .labelStyle(.iconOnly)
            } else {
                Label(OnThisDayText.play, systemImage: "play.fill")
            }
        }
        .buttonStyle(.glass)
        .controlSize(.small)
        .focusEffectDisabled(false)
        // A card that shows less than half of itself, or a library that something covers, cannot start a video; Pause
        // stays available.
        .disabled(!isPlaying && (!model.canPlay(in: stack.id) || model.isLibraryCovered))
        .accessibilityLabel(OnThisDayText.control(isPlaying ? OnThisDayText.pause : OnThisDayText.play, of: stack))
        .accessibilityIdentifier("onThisDay.\(isPlaying ? "pause" : "play").\(stack.yearsAgo)")
    }

    private func follow(_ translation: CGSize) {
        dragOffset =
            OnThisDaySwipe.movesSideways(translation)
            ? translation.width * OnThisDayMotion.cardDragFollowShare : 0
    }

    private func finishSwipe(_ translation: CGSize) {
        withAnimation(reduceMotion ? nil : OnThisDayMotion.cardChangeAnimation) { dragOffset = 0 }
        let areaTakesDrag = OnThisDayCardSwipe.areaTakesVerticalDrags(areaScrolls: areaScrolls)
        if case .photo(let step) = OnThisDaySwipe.action(translation: translation, areaScrolls: areaTakesDrag) {
            change(by: step)
        }
    }

    // MARK: Title and pager

    /// The year is the control that shows the shown photo in the library; a small chevron marks it.
    private var title: some View {
        Button {
            onReveal(current.uid)
        } label: {
            HStack(spacing: 4) {
                Text(OnThisDayText.yearsAgo(stack.yearsAgo))
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .font(.headline)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled(false)
        .accessibilityLabel(OnThisDayText.control(OnThisDayText.showInLibrary, of: stack))
        .accessibilityIdentifier("onThisDay.reveal.\(stack.yearsAgo)")
        #if os(macOS)
            .pointerStyle(.link)
        #endif
    }

    private var pager: some View {
        let showsPosition = position.count > 1
        let year = OnThisDayWidgetCaptureDay.yearLabel(
            for: current.captureTime, calendar: model.displayCalendar, locale: locale)
        return HStack(spacing: 4) {
            if showsPosition { pageButton(step: -1) }
            // The card reads the capture date and the position in its own VoiceOver description.
            Text(showsPosition ? "\(year) · \(OnThisDayText.position(position))" : year)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
                .multilineTextAlignment(.center)
                .accessibilityHidden(true)
            if showsPosition { pageButton(step: 1) }
        }
        .buttonStyle(.borderless)
        .focusEffectDisabled(false)
    }

    private func pageButton(step: Int) -> some View {
        let previous = step < 0
        let title = previous ? OnThisDayText.previous : OnThisDayText.next
        return Button {
            change(by: step)
        } label: {
            Label(title, systemImage: previous ? "chevron.backward" : "chevron.forward")
                .labelStyle(.iconOnly)
        }
        .accessibilityLabel(OnThisDayText.control(title, of: stack))
        .disabled(previous ? position.index == 0 : position.index + 1 >= position.count)
        .accessibilityIdentifier("onThisDay.\(previous ? "previous" : "next").\(stack.yearsAgo)")
    }

    // MARK: Actions

    /// A person changes the shown photo: with the pager, a swipe or flick, the arrow keys or VoiceOver.
    private func change(by step: Int) {
        if let haptic = OnThisDayHaptic.forPhotoRequest(
            shown: position.index, requested: position.index + step, count: position.count)
        {
            onHaptic(haptic)
        }
        withAnimation(reduceMotion ? nil : OnThisDayMotion.cardChangeAnimation) {
            step > 0 ? model.showNext(in: stack.id) : model.showPrevious(in: stack.id)
        }
    }

    private func togglePlayback() {
        if model.playingUID == current.uid {
            model.stopPlayback()
        } else {
            model.play(current.uid)
        }
    }

    private var behindCards: [(item: PhotoItem, depth: Int)] {
        let start = position.index + 1
        let end = min(stack.items.count, start + OnThisDayMotion.visibleCardsBehind)
        guard start < end else { return [] }
        return (start..<end).map { (stack.items[$0], $0 - position.index) }
    }

    private func rotation(depth: Int) -> Double {
        OnThisDayMotion.cardBehindRotationDegrees * Double(depth) * (depth.isMultiple(of: 2) ? -1 : 1)
    }

    private var accessibilityLabel: String {
        OnThisDayText.card(current, yearsAgo: stack.yearsAgo, calendar: model.displayCalendar)
    }
}

/// A short notice at the bottom of the area. It does not scroll with the stacks, so on the inner display of iPhone
/// Duo it moves into the half beside an active fold instead of sitting across it.
struct OnThisDayNotice: View {
    let text: String

    var body: some View {
        GeometryReader { geometry in
            let half = geometry.activeDivisions.verticalFold.map {
                CGRect(x: 0, y: 0, width: $0.minX, height: geometry.size.height)
            }
            Text(text)
                .font(.footnote)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(in: .capsule)
                .frame(maxWidth: half?.width ?? .infinity, maxHeight: .infinity, alignment: .bottom)
                .offset(x: half?.minX ?? 0)
                .accessibilityAddTraits(.updatesFrequently)
        }
        .frame(height: 44)
    }
}

extension EnvironmentValues {
    /// The largest card side that fits the area where a host shows it.
    @Entry var onThisDayCardLimit: CGFloat = OnThisDayMotion.cardSideLimit
    @Entry var onThisDayCardSize: CGFloat = OnThisDayMotion.cardSide
    /// The area is taller than its cap and scrolls vertically.
    @Entry var onThisDayAreaScrolls = false
    /// The widest a year stack may be, for example one half of the inner display of iPhone Duo.
    @Entry var onThisDayStackWidthLimit: CGFloat? = nil
    /// What covers the year row at its edges, such as the floating sidebar of the Mac.
    @Entry var onThisDayRowInsets = OnThisDayRowInsets()
}

/// What covers the year row at its leading and trailing edges. The row starts and ends inside it and scrolls under it.
struct OnThisDayRowInsets: Equatable, Sendable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    /// The part of the row's visible rectangle `visible` that nothing covers. A card counts as visible only there
    /// (`OnThisDaySwipe.zone(cardVisibleShare:)`): a card under the sidebar is a strip, not a thumbnail zone.
    func uncovered(_ visible: CGRect) -> CGRect {
        CGRect(
            x: visible.minX + leading, y: visible.minY,
            width: max(0, visible.width - leading - trailing), height: visible.height)
    }
}

/// How the year row lays out its stacks. Across an active vertical fold each stack takes the width of the part before
/// the fold and the gap between two stacks lies on the fold, so no card, label or control sits across it (Apple's
/// `ReservedRegion`: "keep each view entirely on one side of the division"). The two parts can differ in width: a stack
/// never grows wider than the narrower part, so it also fits the part after the fold. The row ends with the room of
/// the part after the fold, so its last stack, too, comes to rest at the leading edge. The loading indicator and the
/// "no memories" text take the part before the fold. Without a fold the row keeps its margins and spacing.
struct OnThisDayRowLayout: Equatable {
    /// The width of each stack's frame, or nil for the stack's own width.
    let stackFrameWidth: CGFloat?
    /// The widest a stack may be.
    let stackWidthLimit: CGFloat?
    /// Where a narrower stack sits in its frame: at the leading edge when the part after the fold is narrower, so the
    /// stack there ends inside the view.
    let stackAlignment: Alignment
    let spacing: CGFloat
    /// The margin before the first stack.
    let margin: CGFloat
    /// The margin after the last stack.
    let trailingMargin: CGFloat
    /// The width of the loading indicator and of the "no memories" text, or nil for the whole row.
    let messageWidth: CGFloat?
    /// What covers the row at its edges; the margins start beside it, and the messages stay out of it.
    let insets: OnThisDayRowInsets

    /// - Parameters:
    ///   - regions: the active reserved regions of the row, in its own coordinates.
    ///   - insets: what covers the row at its edges, such as a sidebar. The row's parts are measured beside it.
    init(regions: ReservedRegionLayout, insets: OnThisDayRowInsets = OnThisDayRowInsets()) {
        self.insets = insets
        if let fold = regions.verticalFold {
            let leading = max(0, fold.minX - regions.bounds.minX - insets.leading)
            let trailing = max(0, regions.bounds.maxX - insets.trailing - fold.maxX)
            stackFrameWidth = leading
            stackWidthLimit = min(leading, trailing)
            stackAlignment = trailing < leading ? .leading : .center
            spacing = fold.width
            margin = insets.leading
            // The row can scroll until its last stack rests at the leading edge, like every other stack.
            trailingMargin = regions.bounds.width - insets.leading - leading
            messageWidth = leading
        } else {
            stackFrameWidth = nil
            stackWidthLimit = nil
            stackAlignment = .center
            spacing = OnThisDayMotion.stackSpacing
            margin = OnThisDayMotion.rowMargin + insets.leading
            trailingMargin = OnThisDayMotion.rowMargin + insets.trailing
            messageWidth = nil
        }
    }

    private static let cardOverhang =
        2 * abs(OnThisDayMotion.cardBehindOffset.width) * CGFloat(OnThisDayMotion.visibleCardsBehind)

    static func cardSideLimit(in stackWidth: CGFloat?) -> CGFloat {
        guard let stackWidth else { return .infinity }
        return max(0, stackWidth - cardOverhang - 2 * OnThisDayMotion.cardTouchSlop)
    }

    /// The stack's width: the card with the cards behind it, or the room its texts need at the current text size,
    /// never wider than `limit`. Texts wrap inside.
    static func stackWidth(side: CGFloat, textWidth: CGFloat, limit: CGFloat?) -> CGFloat {
        min(max(side + cardOverhang, textWidth), limit ?? .infinity)
    }
}
