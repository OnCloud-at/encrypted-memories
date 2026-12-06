import DesignSystemCore
import SwiftUI
import UploadCore

/// The small "i" beside the backup count on macOS, iOS and iPadOS. It lists the photos that the backup leaves out, in
/// at most three calm lines, and shows only when one of them has a photo. A popover on macOS and iPad; on iPhone the
/// popover becomes a sheet, and at accessibility text sizes it is a sheet everywhere.
public struct BackupStatusInfoButton: View {
    private let lines: [BackupStatusPresentation.InfoLine]
    private let openList: () -> Void
    @State private var isPresented = false
    /// A tapped list line opens the list once the info has closed, so the two never present at the same time.
    @State private var opensListAfterClose = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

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
            .modifier(Presentation(isPresented: $isPresented, asSheet: presentsAsSheet) { content })
        }
    }

    private var presentsAsSheet: Bool {
        #if os(iOS)
            dynamicTypeSize.isAccessibilitySize
        #else
            false
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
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
        .onDisappear {
            guard opensListAfterClose else { return }
            opensListAfterClose = false
            openList()
        }
    }

    private struct Presentation<Panel: View>: ViewModifier {
        @Binding var isPresented: Bool
        let asSheet: Bool
        @ViewBuilder let panel: () -> Panel

        func body(content: Content) -> some View {
            if asSheet {
                content.sheet(isPresented: $isPresented) {
                    #if os(iOS)
                        ScrollView { panel() }
                            .presentationDetents([.medium, .large])
                            .presentationDragIndicator(.visible)
                    #else
                        panel()
                    #endif
                }
            } else {
                content.popover(isPresented: $isPresented) {
                    #if os(iOS)
                        // On iPhone the popover becomes a sheet: a short one for at most three lines.
                        panel().presentationDetents([.medium])
                    #else
                        panel()
                    #endif
                }
            }
        }
    }
}
