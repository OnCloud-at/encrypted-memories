import AlbumsFeature
import DesignSystemCore
import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI
import UploadCore

private typealias Snapshot = BackupProblemSnapshot
private typealias Reason = Snapshot.Reason
private typealias Action = BulkPhotoActionRunner.Action

private extension Reason {
    var label: (String, String) {
        switch self {
        case .actionNeeded: (BackupIssueSection.actionNeeded.localizedTitle, "exclamationmark.circle")
        case .deletedInProton: (BackupIssueSection.deletedInProton.localizedTitle, "trash")
        case .incompleteInProton: (BackupIssueSection.incompleteInProton.localizedTitle, "circle.dashed")
        case .waiting: (L10n.string("backup.summary_waiting"), "clock")
        case .notAvailable: (L10n.string("backup.section_unavailable"), "photo.badge.exclamationmark")
        case .other: (BackupIssueSection.notPossible.localizedTitle, "nosign")
        case .hidden: (L10n.string("backup.section_hidden"), "eye.slash")
        }
    }
}

/// One session per account and report. Navigating into a reason keeps the same ordered index.
public struct BackupProblemScreen: View {
    private let source: BackupProblemSheetSource
    @Environment(\.dismiss) private var dismiss
    @State private var session: BackupProblemListSession
    @State private var owner: String
    @State private var previews: BackupProblemPreviewModel
    @State private var selected: Reason?
    @State private var route: Reason?
    @State private var restore: BackupFailedItem?
    @State private var restoreTask: Task<Void, Never>?

    public init(source: BackupProblemSheetSource, load: @escaping BackupProblemPreviewModel.Loader) {
        self.source = source
        _session = State(initialValue: source.makeSession())
        _owner = State(initialValue: source.id)
        _previews = State(initialValue: BackupProblemPreviewModel(load: load))
    }

    private var title: String {
        if source.backupController != nil { return L10n.string("backup.failed_sheet_title") }
        return AlbumSyncController.SelectedAlbum.localizedProblemSheetTitle(
            for: source.items(of: session, madeFor: owner))
    }

    public var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
                HStack {
                    Text(title).font(.headline)
                    Spacer()
                    done.keyboardShortcut(.cancelAction)
                }.padding()
                Divider()
            #endif
            let presentation = source.presentation(of: session, madeFor: owner)
            if presentation != .list {
                BackupProblemListStateView(presentation) { session.requestRefresh() }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if case .album(let album, let id) = source {
                albumList(album, id)
            } else if let controller = source.backupController, let snapshot = session.snapshot {
                reasons(snapshot, controller)
            }
        }
        #if os(iOS)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if source.backupController == nil { ToolbarItem(placement: .cancellationAction) { done } } }
            .navigationDestination(item: $route) { reason in
                if let controller = source.backupController, let snapshot = session.snapshot {
                    grid(snapshot, controller, reason).navigationTitle(reason.label.0)
                }
            }
        #endif
        .task(id: source.followKey(for: session)) {
            if source.backupController == nil || session.snapshot?.total ?? 0 == 0 {
                await source.follow(session, madeFor: owner)
            }
        }
        .onAppear { installSession() }
        .onChange(of: source.id) { _, _ in installSession() }
        .onChange(of: session.snapshot?.id) { _, _ in
            if let route, session.counts[route] == nil { self.route = nil }
        }
        .onDisappear {
            guard route == nil else { return }
            restoreTask?.cancel()
            let old = session
            Task { await old.shutdown() }
        }
    }

    private var done: some View { Button(L10n.string("backup.failed_sheet_done")) { dismiss() } }

    private func installSession() {
        guard source.needsNewSession(session, madeFor: owner) else { return }
        let old = session
        restoreTask?.cancel()
        session = source.makeSession()
        owner = source.id
        selected = nil
        route = nil
        Task { await old.shutdown() }
    }

    private func albumList(_ album: AlbumSyncController, _ id: String) -> some View {
        List {
            BackupProblemSections(rows: session.rows) { item in
                BackupProblemRow(item: item, previews: previews) {
                    #if os(macOS)
                        if item.issue == .remoteDeletion { restoreButton(album, id, item, item.id) }
                    #endif
                }
                .onAppear { session.requestNextPage(near: item) }
                #if os(iOS)
                    .contentShape(Rectangle())
                    .onTapGesture { if item.issue == .remoteDeletion { restore = item } }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(item.issue == .remoteDeletion ? .isButton : [])
                    .accessibilityIdentifier("backup.failedItem.\(item.filename)")
                    .contextMenu { if item.issue == .remoteDeletion { restoreButton(album, id, item, "menu") } }
                    .swipeActions { if item.issue == .remoteDeletion { restoreButton(album, id, item, "swipe") } }
                #endif
            }
        }
        .backupProblemPreviews(previews)
        .confirmationDialog(
            L10n.string("contextmenu.restore"),
            isPresented: Binding(
                get: { restore != nil }, set: { if !$0 { restore = nil } }), titleVisibility: .visible
        ) {
            if let restore { restoreButton(album, id, restore, "dialog") }
            Button(L10n.string("action.cancel"), role: .cancel) { restore = nil }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BackupProblemActionArea(message: session.fixedActionMessage) {
                BulkPhotoActionControls(
                    runner: album.bulkPhotoActions, action: .restore, count: session.decisionCount,
                    isAvailable: { album.isBulkRestoreAvailable(albumID: id) },
                    ownsActivity: { album.bulkRestoreAlbumID == id },
                    prepare: { await album.prepareRestore(albumID: id) },
                    start: { album.startRestore($0, albumID: id) }
                ).id(owner)
            }.accessibilityElement(children: .contain).accessibilityIdentifier("backup.problemList.actionArea")
        }
    }

    private func restoreButton(
        _ album: AlbumSyncController, _ id: String, _ item: BackupFailedItem, _ place: String
    )
        -> some View
    {
        Button(L10n.string("contextmenu.restore")) {
            restore = nil
            restoreTask?.cancel()
            restoreTask = Task { await album.restorePhotoFromProblemList(item, albumID: id) }
        }
        .buttonStyle(.borderless)
        .disabled((place != "dialog" && !album.canRestorePhotos(albumID: id)) || album.bulkPhotoActions.isRunning)
        .accessibilityIdentifier("albumsync.restore.\(place)")
    }

    private func reasons(_ snapshot: Snapshot, _ controller: PhotoLibraryBackupController) -> some View {
        let groups = Reason.allCases.filter { session.counts[$0] != nil }
        return GeometryReader { proxy in
            let width = proxy.size.width
            let split = AlbumCoverGrid(width: width, fold: proxy.activeDivisions.verticalFold.map { $0.minX...$0.maxX })
                .cells(columns: 2, spacing: 0, equal: false, in: 0...width)
            #if os(macOS)
                let wide = true
            #else
                let wide = split != nil || width >= 680
            #endif
            if controller.bulkPhotoActions.showsResult, groups.contains(.deletedInProton) {
                grid(snapshot, controller, .deletedInProton)
            } else if let first = groups.first, groups.count == 1 {
                grid(snapshot, controller, first)
            } else {
                HStack(spacing: split?.middleGap ?? 0) {
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(groups, id: \.self) { reason in
                                Button {
                                    if wide { selected = reason } else { route = reason }
                                } label: {
                                    HStack {
                                        Image(systemName: reason.label.1)
                                            .foregroundStyle(
                                                reason == .actionNeeded ? ProtonColor.warning : Color.secondary)
                                        Text(reason.label.0).multilineTextAlignment(.leading)
                                        Spacer()
                                        Text((session.counts[reason] ?? 0).formatted()).monospacedDigit()
                                        if !wide { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                                    }
                                    .padding()
                                    .background(.quaternary, in: .rect(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("backup.issueSection.\(String(describing: reason))")
                            }
                        }.padding()
                    }
                    .frame(width: wide ? split?.leading ?? min(320, width * 0.4) : width)
                    if wide, let first = groups.first {
                        let current = selected.flatMap { groups.contains($0) ? $0 : nil } ?? first
                        if split == nil { Divider() }
                        grid(snapshot, controller, current)
                    }
                }
            }
        }
    }

    private func grid(_ snapshot: Snapshot, _ controller: PhotoLibraryBackupController, _ reason: Reason) -> some View {
        ProblemGrid(snapshot: snapshot, controller: controller, session: session, reason: reason, previews: previews)
            .id(reason)
            .backupProblemPreviews(previews)
    }
}

private struct ProblemGrid: View {
    let snapshot: Snapshot
    let controller: PhotoLibraryBackupController
    let session: BackupProblemListSession
    let reason: Reason
    let previews: BackupProblemPreviewModel
    @State private var selection: [Snapshot.Key: Snapshot.Cause] = [:]
    @State private var pending: BulkPhotoActionRunner.Confirmation?
    @State private var canUpload = false
    @Environment(\.dynamicTypeSize) private var textSize
    private var runner: BulkPhotoActionRunner { controller.bulkPhotoActions }
    private var causes: [Snapshot.Cause] { snapshot.causes.filter { $0.reason == reason } }
    private var count: Int { snapshot.counts[reason] ?? 0 }
    private var selectedKeys: Set<Snapshot.Key>? { selection.isEmpty ? nil : Set(selection.keys) }
    private var uploadAllowed: Bool { reason == .deletedInProton && controller.canOfferBackUpAgain }
    private struct Access: Equatable {
        let id: UUID
        let allowed: Bool
        let keys: Set<Snapshot.Key>
    }

    var body: some View {
        GeometryReader { proxy in
            let columns = max(3, min(12, Int(proxy.size.width / 60)))
            let side = max(1, (proxy.size.width - CGFloat(columns - 1) * 2) / CGFloat(columns))
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 2, pinnedViews: [.sectionHeaders]) {
                        ForEach(causes, id: \.self) { cause in
                            Section {
                                let size = columns * 6
                                ForEach(0..<((snapshot.count(cause) + size - 1) / size), id: \.self) { page in
                                    let range = page * size..<min((page + 1) * size, snapshot.count(cause))
                                    ProblemPage(
                                        snapshot: snapshot, cause: cause, range: range, columns: columns,
                                        side: side, previews: previews, controller: controller, selection: $selection,
                                        reload: session.requestRefresh, act: perform
                                    ).id(page)
                                }
                            } header: {
                                VStack(alignment: .leading) {
                                    HStack {
                                        Text(cause.text)
                                        Spacer()
                                        Text(snapshot.count(cause).formatted()).monospacedDigit()
                                            .accessibilityIdentifier("backup.bulk.count")
                                    }
                                    if let retry = BackupRetryPresentation.localizedDescription(
                                        for: snapshot.nextAttempt(cause))
                                    {
                                        Text(retry).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .font(.subheadline)
                                .padding().background(.bar)
                                .accessibilityAddTraits(.isHeader)
                            }
                        }
                    }.id(snapshot.id)
                }
                #if DEBUG
                    .accessibilityIdentifier("backup.problemList.fixture")
                    .accessibilityValue(Text(verbatim: "indexed=\(count);resident=\(session.rows.count)"))
                    .task(id: count) {
                        guard ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesProblemListSmoke") else {
                            return
                        }
                        await Task.yield()
                        reader.scrollTo((count == 5000 ? 249 : count - 1) / (columns * 6), anchor: .center)
                    }
                #endif
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bar }
        .task(id: Access(id: snapshot.id, allowed: uploadAllowed, keys: Set(selection.keys))) {
            canUpload = false
            guard uploadAllowed, let scope = snapshot.targets(.backUpAgain, selected: selectedKeys) else {
                return
            }
            var cursor: Snapshot.Cursor?
            repeat {
                let start = cursor
                guard !Task.isCancelled, let page = await Task.detached(operation: { scope.page(after: start) }).value
                else { return }
                let available = await controller.availablePhotos(in: page.rows)
                if !Task.isCancelled, !available.isEmpty {
                    canUpload = true
                    return
                }
                cursor = page.next
            } while cursor != nil
        }
        .onChange(of: snapshot.id) { _, _ in
            selection = snapshot.remaining(selection)
            AccessibilityNotification.Announcement("\(reason.label.0), \(count.formatted())").post()
        }
        .onChange(of: uploadAllowed) { _, allowed in if !allowed, pending?.action == .backUpAgain { cancel() } }
        .onChange(of: runner.confirmation?.id) { _, id in if id == nil { pending = nil } }
        .onChange(of: runner.summary) { _, summary in
            if summary != nil { session.requestRefresh() }
        }
        .alert(
            confirmTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { cancel() } }),
            presenting: pending
        ) { request in
            Button(
                request.action == .keepDeleted
                    ? L10n.string("backup.keep_deleted") : L10n.string("backup.back_up_again")
            ) {
                start(request)
            }.accessibilityIdentifier("backup.bulk.confirm")
            Button(L10n.string("action.cancel"), role: .cancel) { cancel() }
        } message: { request in
            Text(
                request.action == .backUpAgain
                    ? L10n.string("backup.bulk_message")
                    : request.count == 1 ? L10n.string("backup.keep_message_one") : L10n.string("backup.keep_message"))
        }
        .onDisappear { cancel() }
    }

    private var bar: some View {
        BackupProblemActionArea(message: session.fixedActionMessage) {
            if session.isUnavailable {
                BackupProblemListStateView(.unavailable, retry: session.requestRefresh)
            } else if runner.isRunning || runner.showsResult {
                BulkPhotoActionControls(
                    runner: runner, action: runner.action ?? .backUpAgain, count: 0, isAvailable: { true },
                    prepare: { nil }, start: { _ in false })
            } else {
                if reason == .other || reason == .hidden {
                    Text(L10n.string("backup.failed_sheet_footer")).font(.caption).foregroundStyle(.secondary)
                }
                let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                layout {
                    ForEach([Action.backUpAgain, .keepDeleted, .hide, .show], id: \.self) { action in
                        let total =
                            selection.isEmpty
                            ? causes.filter { $0.actions.contains(action) }.reduce(0) { $0 + snapshot.count($1) }
                            : selection.values.filter { $0.actions.contains(action) }.count
                        if total > 0, action != .backUpAgain || (uploadAllowed && canUpload) {
                            Button(action.title(total.formatted())) { perform(action, nil) }
                                .accessibilityIdentifier("backup.bulk.\(String(describing: action))")
                        }
                    }
                }
                .buttonStyle(.bordered)
                .padding(.horizontal)
                .background(.bar)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("backup.problemList.actionArea")
    }

    private var confirmTitle: String {
        guard let pending else { return "" }
        let number = pending.count.formatted()
        if pending.action == .backUpAgain { return L10n.string("backup.bulk_title_other \(number)") }
        return pending.count == 1 ? L10n.string("backup.keep_one") : L10n.string("backup.keep_many \(number)")
    }

    private func perform(_ action: Action, _ key: Snapshot.Key?) {
        guard action != .backUpAgain || uploadAllowed,
            let request = session.prepare(action, selected: key.map { Set([$0]) } ?? selectedKeys, with: runner)
        else { return }
        if action == .keepDeleted || (action == .backUpAgain && request.count > 1) {
            pending = request
        } else {
            start(request)
        }
    }

    private func start(_ request: BulkPhotoActionRunner.Confirmation) {
        guard request.action != .backUpAgain || uploadAllowed, controller.startProblemAction(request)
        else {
            cancel()
            return
        }
        pending = nil
    }

    private func cancel() {
        if let pending, runner.confirmation == pending { runner.dismissConfirmation() }
        pending = nil
    }
}

private extension Action {
    func title(_ n: String?) -> String {
        switch self {
        case .backUpAgain: n.map { L10n.string("backup.bulk_action \($0)") } ?? L10n.string("backup.back_up_again")
        case .keepDeleted: n.map { L10n.string("backup.keep_count \($0)") } ?? L10n.string("backup.keep_deleted")
        case .hide: n.map { L10n.string("backup.hide_count \($0)") } ?? L10n.string("backup.hide_notice")
        case .show: n.map { L10n.string("backup.show_count \($0)") } ?? L10n.string("backup.show_notice")
        case .restore: L10n.string("contextmenu.restore")
        }
    }
}

private struct ProblemPage: View {
    let snapshot: Snapshot
    let cause: Snapshot.Cause
    let range: Range<Int>
    let columns: Int
    let side: CGFloat
    let previews: BackupProblemPreviewModel
    let controller: PhotoLibraryBackupController
    @Binding var selection: [Snapshot.Key: Snapshot.Cause]
    let reload: () -> Void
    let act: (Action, Snapshot.Key?) -> Void
    @State private var rows: [Snapshot.Row]?
    @State private var failed = false
    @State private var available = Set<String>()

    var body: some View {
        Group {
            if failed {
                BackupProblemListStateView(.unavailable, retry: reload)
            } else if let rows {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(side), spacing: 2), count: columns), spacing: 2) {
                    ForEach(rows) { row in
                        if let key = row.key { cell(row.item, key) }
                    }
                }
            } else {
                Color.clear.frame(height: CGFloat((range.count + columns - 1) / columns) * (side + 2) - 2)
            }
        }
        .task(id: range) {
            let loaded = await Task.detached { [snapshot, cause, range] in snapshot.rows(cause, range: range) }.value
            guard !Task.isCancelled else { return }
            guard let loaded, !loaded.isEmpty else {
                failed = true
                return
            }
            rows = loaded
            let present = await controller.availablePhotos(in: loaded)
            if !Task.isCancelled { available = present }
        }
        .onDisappear {
            rows = nil
            available = []
        }
    }

    private func thumbnail(_ item: BackupFailedItem, size: CGFloat) -> some View {
        LocalPhotoThumbnail(uid: BackupProblemPreviewModel.uid(for: item.source), side: size) { uid in
            await previews.thumbnail(for: uid)
        }
    }

    private func cell(_ item: BackupFailedItem, _ key: Snapshot.Key) -> some View {
        let selected = selection[key] != nil
        return Button {
            selection[key] = selected ? nil : cause
        } label: {
            thumbnail(item, size: side)
                .overlay(alignment: .bottomTrailing) {
                    if selected { Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.multicolor) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: "\(item.filename), \(item.reason)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("backup.failedItem.\(item.filename)")
        .contextMenu {
            Text(item.filename)
            ForEach(cause.actions, id: \.self) { action in
                if action != .backUpAgain
                    || (controller.canOfferBackUpAgain && available.contains(item.source?.identifier ?? ""))
                {
                    Button(action.title(nil)) { act(action, key) }
                }
            }
        } preview: {
            thumbnail(item, size: 240)
        }
    }
}
