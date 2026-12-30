import DesignSystemCore
import SwiftUI
import UploadCore

/// The small "i" beside the backup count on macOS, iOS and iPadOS. It lists the photos that the backup leaves out, in
/// one calm line per group, and shows only when one of them has a photo. A popover on macOS and iPad; on iPhone the
/// popover becomes a sheet, and at accessibility text sizes it is a sheet everywhere.
public struct BackupStatusInfoButton: View {
    private let lines: [BackupStatusPresentation.InfoLine]
    private let openList: () -> Void
    @State private var isPresented = false
    /// A tapped list line opens the list once the info has closed, so the two never present at the same time.
    @State private var opensListAfterClose = false
    /// The height of the panel content. The sheet on iOS takes its height from it, so a short list gives a short sheet.
    /// The first value only holds until the panel has measured itself; the recorded open animation shows no resize.
    @State private var contentHeight: CGFloat = 160
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    public init(lines: [BackupStatusPresentation.InfoLine], openList: @escaping () -> Void) {
        self.lines = lines
        self.openList = openList
    }

    public var body: some View {
        if !lines.isEmpty {
            Button {
                isPresented = true
            } label: {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    // A larger hit area without a taller row.
                    .padding(10)
                    .contentShape(Rectangle())
                    .padding(-10)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(BackupStatusPresentation.localizedInfoTitle)
            .accessibilityIdentifier("backup.info")
            .modifier(
                Presentation(isPresented: $isPresented, asSheet: presentsAsSheet, contentHeight: contentHeight) {
                    content
                })
        }
    }

    private var presentsAsSheet: Bool {
        #if os(iOS)
            dynamicTypeSize.isAccessibilitySize
        #else
            false
        #endif
    }

    /// Whether the info shows as a sheet that takes its height from the content: on iPhone, where the popover becomes a
    /// sheet in a compact width, and at accessibility text sizes. A real popover, on macOS and on iPad, sizes itself.
    private var fitsSheetToContent: Bool {
        #if os(iOS)
            presentsAsSheet || horizontalSizeClass == .compact
        #else
            false
        #endif
    }

    private var content: some View {
        let measures = fitsSheetToContent
        return VStack(alignment: .leading, spacing: 12) {
            Text(BackupStatusPresentation.localizedInfoTitle)
                .font(.headline)
            ForEach(lines) { line in
                Button {
                    opensListAfterClose = true
                    isPresented = false
                } label: {
                    HStack(spacing: 4) {
                        Text(line.text)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("backup.info.\(line.group.rawValue)")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(minWidth: 220, maxWidth: .infinity, alignment: .leading)
        .padding()
        // Without a sheet the height stays 0: the state never changes, so the view takes no second layout pass.
        .onGeometryChange(for: CGFloat.self) {
            measures ? $0.size.height : 0
        } action: {
            if $0 > 0 { contentHeight = $0 }
        }
        .onDisappear {
            guard opensListAfterClose else { return }
            opensListAfterClose = false
            openList()
        }
    }

    private struct Presentation<Panel: View>: ViewModifier {
        @Binding var isPresented: Bool
        let asSheet: Bool
        let contentHeight: CGFloat
        @ViewBuilder let panel: () -> Panel

        func body(content: Content) -> some View {
            if asSheet {
                content.sheet(isPresented: $isPresented) {
                    #if os(iOS)
                        // The sheet opens as tall as its content. A long list can still grow to the large detent and scroll.
                        ScrollView { panel() }
                            .presentationDetents([.height(contentHeight), .large])
                            .presentationDragIndicator(.visible)
                    #else
                        panel()
                    #endif
                }
            } else {
                content.popover(isPresented: $isPresented) {
                    #if os(iOS)
                        // On iPhone the popover becomes a sheet that is as tall as its content.
                        panel().presentationDetents([.height(contentHeight)])
                    #else
                        panel()
                    #endif
                }
            }
        }
    }
}

/// The hosts place the progress bar differently and share its labels and reserved count lines.
public struct BackupStatusDetails: View {
    private let display: BackupStatusPresentation
    private let openList: () -> Void

    public init(_ display: BackupStatusPresentation, openList: @escaping () -> Void) {
        self.display = display
        self.openList = openList
    }

    public var body: some View {
        if display.detailLayout == .progress {
            let line = display.reservedSubtitle
            Text(verbatim: line.displayText)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(ProtonColor.textWeak)
                .contentTransition(.numericText())
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(line.isEmpty ? 0 : 1)
                .accessibilityHidden(line.isEmpty)
        } else if display.localizedSubtitle != nil || !display.infoLines.isEmpty {
            // The info stays reachable also when no photo is backed up and the count line is empty.
            HStack(spacing: 4) {
                if let subtitle = display.localizedSubtitle {
                    Text(subtitle)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(ProtonColor.textWeak)
                        .contentTransition(.numericText())
                        .fixedSize(horizontal: false, vertical: true)
                }
                BackupStatusInfoButton(lines: display.infoLines, openList: openList)
                    .font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if display.detailLayout == .progress {
            let line = display.reservedLeftLine
            Text(verbatim: line.displayText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(ProtonColor.textWeak)
                .contentTransition(.numericText())
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(display.localizedLeftAccessibilityLabel ?? "")
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityHidden(line.isEmpty)
                .accessibilityIdentifier("backup.left")
        }
    }

    @ViewBuilder public var progress: some View {
        if let fraction = display.progressBarFraction {
            ActivityProgressBar(
                fraction: fraction, accessibilityLabel: display.localizedHeadline,
                accessibilityValue: display.localizedSubtitle ?? ""
            )
            .accessibilityIdentifier("backup.progress")
            .frame(height: 4)
        } else {
            Color.clear.frame(height: 4)
        }
    }

    @ViewBuilder public var warning: some View {
        if let issue = display.localizedSystemIssue {
            Text(issue).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ViewBuilder public var links: some View {
        if let review = display.localizedReviewAction {
            link(review, color: .orange, id: "backup.failedItems")
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
        if let wait = display.localizedWaitingDetail {
            link(wait, color: ProtonColor.textWeak, id: "backup.waitingItems")
        }
    }

    private func link(_ title: String, color: Color, id: String) -> some View {
        Button(action: openList) {
            HStack(spacing: 4) {
                Text(title).font(.caption).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.right").font(.caption2)
            }
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
