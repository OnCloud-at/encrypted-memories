import AVKit
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineCore

/// The expandable On This Day area above the library, shared by iPhone, iPad, iPhone Duo and Mac.
///
/// Years scroll horizontally, and the next year stays partly visible so neighbouring years compare at a glance. The
/// cards of one year change only through their own controls: the pager below the stack, a vertical flick on the shown
/// card, the up and down arrow keys, or the VoiceOver adjustable action. No gesture is shared with the year row or
/// with the library below.
public struct OnThisDayArea: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let model: OnThisDayModel
    private let thumbnails: ThumbnailFeedCore
    private let player: OnThisDayInlinePlayer
    private let onOpen: (PhotoItem, [PhotoItem]) -> Void
    private let onReveal: (PhotoUID) -> Void
    @State private var showsTargetUnavailable = false

    /// - Parameters:
    ///   - onOpen: opens the existing full-size viewer on an item, paging through its stack.
    ///   - onReveal: shows the item in the library. The area has already closed.
    public init(
        model: OnThisDayModel,
        thumbnails: ThumbnailFeedCore,
        player: OnThisDayInlinePlayer,
        onOpen: @escaping (PhotoItem, [PhotoItem]) -> Void,
        onReveal: @escaping (PhotoUID) -> Void
    ) {
        self.model = model
        self.thumbnails = thumbnails
        self.player = player
        self.onOpen = onOpen
        self.onReveal = onReveal
    }

    public var body: some View {
        content
            .frame(maxWidth: .infinity)
            .padding(.bottom, OnThisDayMotion.areaBottomPadding)
            .overlay(alignment: .bottom) {
                if showsTargetUnavailable {
                    Text(OnThisDayText.targetUnavailable)
                        .font(.footnote)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(in: .capsule)
                        .transition(.opacity)
                        .accessibilityAddTraits(.updatesFrequently)
                }
            }
            .onChange(of: model.playingUID) { _, uid in player.follow(uid) }
            .onChange(of: player.hasFailed) { _, failed in if failed { model.stopPlayback() } }
            .onDisappear {
                model.stopPlayback()
                player.stop()
            }
    }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .unavailable:
            EmptyView()
        case .loading(let stacks) where stacks.isEmpty:
            ProgressView(OnThisDayText.loading)
                .frame(maxWidth: .infinity, minHeight: 80)
        case .ready(let stacks) where stacks.isEmpty:
            Text(OnThisDayText.noMemories)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 80)
        case .loading(let stacks), .ready(let stacks):
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: OnThisDayMotion.stackSpacing) {
                    ForEach(stacks) { stack in
                        OnThisDayStackView(
                            stack: stack, model: model, thumbnails: thumbnails, player: player,
                            onOpen: onOpen, onReveal: reveal)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .contentMargins(.horizontal, OnThisDayMotion.rowMargin, for: .scrollContent)
            .scrollIndicators(.hidden)
        }
    }

    private func reveal(_ uid: PhotoUID) {
        switch model.reveal(uid) {
        case .reveal(let uid):
            onReveal(uid)
        case .targetUnavailable:
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsTargetUnavailable = true }
            Task {
                try? await Task.sleep(for: .seconds(3))
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { showsTargetUnavailable = false }
            }
        }
    }
}

/// One year: its offset card stack, its label, its pager and its Show in Library action.
struct OnThisDayStackView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stack: OnThisDayStack
    let model: OnThisDayModel
    let thumbnails: ThumbnailFeedCore
    let player: OnThisDayInlinePlayer
    let onOpen: (PhotoItem, [PhotoItem]) -> Void
    let onReveal: (PhotoUID) -> Void
    @ScaledMetric(relativeTo: .body) private var side = OnThisDayMotion.cardSide

    private var position: OnThisDayPosition {
        model.position(in: stack.id) ?? OnThisDayPosition(index: 0, count: stack.items.count)
    }

    private var current: PhotoItem { stack.items[position.index] }

    var body: some View {
        VStack(spacing: 8) {
            cards
            Text(OnThisDayText.yearsAgo(stack.yearsAgo))
                .font(.headline)
                .accessibilityHidden(true)
            pager
            Button(OnThisDayText.showInLibrary) { onReveal(current.uid) }
                .buttonStyle(.glass)
                .controlSize(.small)
        }
        .frame(width: side + 2 * abs(OnThisDayMotion.cardBehindOffset.width) * CGFloat(OnThisDayMotion.visibleCardsBehind))
        .focusable()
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
                OnThisDayCardImage(uid: card.item.uid, thumbnails: thumbnails, side: side)
                    .scaleEffect(1 - OnThisDayMotion.cardBehindScaleStep * CGFloat(card.depth))
                    .rotationEffect(.degrees(rotation(depth: card.depth)))
                    .offset(
                        x: OnThisDayMotion.cardBehindOffset.width * CGFloat(card.depth),
                        y: OnThisDayMotion.cardBehindOffset.height * CGFloat(card.depth))
                    .opacity(1 - OnThisDayMotion.cardBehindOpacityStep * Double(card.depth))
                    .accessibilityHidden(true)
            }
            shownCard
                .id(current.uid)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .scale(scale: 0.94).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)))
        }
        .padding(.top, abs(OnThisDayMotion.cardBehindOffset.height) * CGFloat(OnThisDayMotion.visibleCardsBehind))
    }

    @ViewBuilder private var shownCard: some View {
        let isPlaying = model.playingUID == current.uid
        ZStack(alignment: .bottomLeading) {
            if isPlaying, let avPlayer = player.playback.player {
                VideoPlayer(player: avPlayer)
                    .frame(width: side, height: side)
                    .clipShape(.rect(cornerRadius: OnThisDayMotion.cardCornerRadius))
            } else {
                OnThisDayCardImage(uid: current.uid, thumbnails: thumbnails, side: side)
            }
            if current.isVideo {
                playbackButton(isPlaying: isPlaying)
                    .padding(8)
            }
        }
        .contentShape(.rect(cornerRadius: OnThisDayMotion.cardCornerRadius))
        .onTapGesture { onOpen(current, stack.items) }
        .simultaneousGesture(
            DragGesture(minimumDistance: 16).onEnded { value in
                let vertical = value.translation.height
                guard abs(vertical) > OnThisDayMotion.flickDistance,
                    abs(vertical) > abs(value.translation.width)
                else { return }
                change(by: vertical < 0 ? 1 : -1)
            }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(OnThisDayText.position(position))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen(current, stack.items) }
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: change(by: 1)
            case .decrement: change(by: -1)
            @unknown default: break
            }
        }
        .accessibilityAction(named: OnThisDayText.showInLibrary) { onReveal(current.uid) }
        .accessibilityActions {
            if current.isVideo {
                Button(isPlaying ? OnThisDayText.pause : OnThisDayText.play) { togglePlayback() }
            }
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
        .accessibilityHidden(true)
    }

    // MARK: Pager

    private var pager: some View {
        HStack(spacing: 4) {
            Button {
                change(by: -1)
            } label: {
                Label(OnThisDayText.previous, systemImage: "chevron.backward")
                    .labelStyle(.iconOnly)
            }
            .disabled(position.index == 0)
            Text(OnThisDayText.position(position))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
            Button {
                change(by: 1)
            } label: {
                Label(OnThisDayText.next, systemImage: "chevron.forward")
                    .labelStyle(.iconOnly)
            }
            .disabled(position.index + 1 >= position.count)
        }
        .buttonStyle(.borderless)
        .opacity(stack.items.count > 1 ? 1 : 0)
        .accessibilityHidden(true)
    }

    // MARK: Actions

    private func change(by step: Int) {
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
        let day = stack.dayInterval.start.formatted(.dateTime.day().month(.wide).year())
        return "\(OnThisDayText.yearsAgo(stack.yearsAgo)), \(day)"
    }
}
