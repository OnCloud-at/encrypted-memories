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
                if line.opensList {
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
                } else {
                    Text(line.text)
                        .accessibilityIdentifier("backup.info.\(line.group.rawValue)")
                }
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
