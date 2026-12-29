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
            if let controller = source.backupController, controller.bulkPhotoActions.showsResult,
                let snapshot = session.snapshot, source.owns(owner)
            {
                grid(snapshot, controller, .deletedInProton)
            } else if presentation != .list {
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
                if let controller = source.backupController, source.owns(owner) {
                    BackupProblemDestination(session: session, reason: reason, route: $route) { snapshot in
                        grid(snapshot, controller, reason).navigationTitle(reason.label.0)
                        .followProblems(source, session, owner)
                    }
                }
            }
        #endif
        .followProblems(source, session, owner)
        .onAppear { installSession() }
        .onChange(of: source.id) { _, _ in installSession() }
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
                let restorable = item.issue == .remoteDeletion && album.canRestorePhotos(albumID: id)
                BackupProblemRow(item: item, previews: previews) {
                    #if os(macOS)
                        if restorable { restoreButton(album, id, item, item.id) }
                    #endif
                }
                .onAppear { session.requestNextPage(near: item) }
                #if os(iOS)
                    .contentShape(Rectangle())
                    .onTapGesture { if restorable { restore = item } }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(restorable ? .isButton : [])
                    .accessibilityIdentifier("backup.failedItem.\(item.filename)")
                    .contextMenu { if restorable { restoreButton(album, id, item, "menu") } }
                    .swipeActions { if restorable { restoreButton(album, id, item, "swipe") } }
                #endif
            }
        }
        .backupProblemPreviews(previews)
        .confirmationDialog(
            L10n.string("contextmenu.restore"),
            isPresented: Binding(
                get: { restore != nil }, set: { if !$0 { restore = nil } }), titleVisibility: .visible
        ) {
            if let restore, album.canRestorePhotos(albumID: id) { restoreButton(album, id, restore, "dialog") }
            Button(L10n.string("action.cancel"), role: .cancel) { restore = nil }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BackupProblemActionArea(message: session.fixedActionMessage) {
                BulkPhotoActionControls(
                    runner: album.bulkPhotoActions, count: session.decisionCount,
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
        .disabled(!album.canRestorePhotos(albumID: id) || album.bulkPhotoActions.isRunning)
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
            let current = selected.flatMap { groups.contains($0) ? $0 : nil } ?? groups.first
            if let first = groups.first, groups.count == 1 {
                grid(snapshot, controller, first)
            } else {
                HStack(spacing: split?.middleGap ?? 0) {
                    ScrollView {
                        VStack(spacing: 10) {
                            ForEach(groups, id: \.self) { reason in
                                let active = wide && current == reason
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
                                    .background(
                                        active ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08),
                                        in: .rect(cornerRadius: 14))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(active ? .isSelected : [])
                                .accessibilityIdentifier("backup.issueSection.\(String(describing: reason))")
                            }
                        }.padding()
                    }
                    .frame(width: wide ? split?.leading ?? min(320, width * 0.4) : width)
                    if wide, let current {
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

/// Navigation can keep the destination after the list changes. Read the current snapshot in its own body.
struct BackupProblemDestination<Content: View>: View {
    let session: BackupProblemListSession
    let reason: BackupProblemSnapshot.Reason
    @Binding var route: BackupProblemSnapshot.Reason?
    let content: (BackupProblemSnapshot) -> Content

    var body: some View {
        if let snapshot = session.snapshot {
            content(snapshot)
                .onChange(of: session.counts[reason], initial: true) { _, count in
                    if count == nil, route == reason { route = nil }
                }
        }
    }
}

private extension View {
    func followProblems(
        _ source: BackupProblemSheetSource, _ session: BackupProblemListSession, _ owner: String
    ) -> some View {
        self.task(id: source.followKey(for: session)) {
            await source.follow(session, madeFor: owner)
        }
        .onChange(of: source.backupController?.bulkPhotoActions.summary) { _, summary in
            if summary != nil { session.requestRefresh() }
        }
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
    @State private var available = Set<Snapshot.Key>()
    @State private var readFailed = false
    @State private var retry = 0
    @Environment(\.dynamicTypeSize) private var textSize
    private var runner: BulkPhotoActionRunner { controller.bulkPhotoActions }
    private var causes: [Snapshot.Cause] { snapshot.causes.filter { $0.reason == reason } }
    private var count: Int { snapshot.counts[reason] ?? 0 }
    private var selectedKeys: Set<Snapshot.Key>? { selection.isEmpty ? nil : Set(selection.keys) }
    private var uploadAllowed: Bool { reason == .deletedInProton && controller.canOfferBackUpAgain(in: snapshot) }
    private struct Access: Equatable {
        let keys: [Snapshot.Cause: [Snapshot.Key]]
        let retry: Int
        let access: PhotoBackupAccessState
    }

    var body: some View {
        let keys = uploadAllowed ? snapshot.availabilityID : [:]
        GeometryReader { proxy in
            let width = proxy.size.width
            let split = AlbumCoverGrid(width: width, fold: proxy.activeDivisions.verticalFold.map { $0.minX...$0.maxX })
                .cells(columns: 2, spacing: 0, equal: false, in: 0...width)
            let span = max(split?.leading ?? width, split?.trailing ?? 0)
            let columns = max(3, min(12, Int(span / 60)))
            let side = max(1, (span - CGFloat(columns - 1) * 2) / CGFloat(columns))
            VStack(spacing: 0) {
                Text(verbatim: "\(reason.label.0) (\(count.formatted()))")
                    .font(.headline).accessibilityAddTraits(.isHeader).padding(.vertical, 6)
                ScrollViewReader { reader in
                    let size = columns * 6
                    #if DEBUG
                        let targetPage = (count == 5000 ? 249 : count - 1) / size
                    #endif
                    ScrollView {
                        LazyVStack(spacing: 2, pinnedViews: [.sectionHeaders]) {
                            ForEach(causes, id: \.self) { cause in
                                Section {
                                    ForEach(0..<((snapshot.count(cause) + size - 1) / size), id: \.self) { page in
                                        let range = page * size..<min((page + 1) * size, snapshot.count(cause))
                                        ProblemPage(
                                            snapshot: snapshot, cause: cause, range: range, columns: columns,
                                            side: side, previews: previews, available: uploadAllowed ? available : [],
                                            selection: $selection,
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
                                        if cause.reason == .deletedInProton, cause.actions == [.backUpAgain] {
                                            Text(L10n.string("backup.restore_if_recently_deleted")).font(.caption)
                                                .foregroundStyle(.secondary)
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
                        }
                    }
                    #if DEBUG
                        .accessibilityIdentifier("backup.problemList.fixture")
                        .accessibilityValue(Text(verbatim: "indexed=\(count);resident=\(session.rows.count)"))
                        .task(id: targetPage) {
                            guard ProcessInfo.processInfo.arguments.contains("-EncryptedMemoriesProblemListSmoke")
                            else {
                                return
                            }
                            await Task.yield()
                            guard !Task.isCancelled else { return }
                            reader.scrollTo(targetPage, anchor: .center)
                        }
                    #endif
                }
                bar
            }
            .frame(width: span)
            .frame(maxWidth: .infinity, alignment: span == split?.trailing ? .trailing : .leading)
        }
        .task(id: Access(keys: keys, retry: retry, access: controller.accessState)) {
            readFailed = false
            available.formIntersection(keys.values.joined())
            guard !keys.isEmpty else { return }
            do {
                let present = try await controller.availablePhotos(in: snapshot)
                if !Task.isCancelled { available = present }
            } catch {
                if !Task.isCancelled { readFailed = true }
            }
        }
        .onChange(of: snapshot.id) { _, _ in selection = snapshot.remaining(selection) }
        .onChange(of: count) { _, _ in
            AccessibilityNotification.Announcement("\(reason.label.0), \(count.formatted())").post()
        }
        .onChange(of: uploadAllowed) { _, allowed in if !allowed, pending?.action == .backUpAgain { cancel() } }
        .onChange(of: runner.confirmation?.id) { _, id in if id == nil { pending = nil } }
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
            if runner.isRunning || runner.showsResult {
                BulkPhotoActivity(runner: runner)
            } else if session.isUnavailable || readFailed {
                BackupProblemListStateView(.unavailable) {
                    if readFailed { retry += 1 }
                    session.requestRefresh()
                }
            } else {
                if reason == .other || reason == .hidden {
                    Text(L10n.string("backup.failed_sheet_footer")).font(.caption).foregroundStyle(.secondary)
                }
                let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                layout {
                    ForEach([Action.backUpAgain, .keepDeleted, .hide, .show], id: \.self) { action in
                        let total =
                            action == .backUpAgain
                            ? uploadKeys.count
                            : selection.isEmpty
                                ? causes.filter { $0.actions.contains(action) }.reduce(0) { $0 + snapshot.count($1) }
                                : selection.values.filter { $0.actions.contains(action) }.count
                        if total > 0 {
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

    private var uploadKeys: Set<Snapshot.Key> {
        guard uploadAllowed else { return [] }
        return selectedKeys.map { $0.intersection(available) } ?? available
    }

    private func perform(_ action: Action, _ key: Snapshot.Key?) {
        let keys = key.map { Set([$0]) } ?? (action == .backUpAgain ? uploadKeys : selectedKeys)
        guard action != .backUpAgain || (uploadAllowed && keys?.isSubset(of: available) == true),
            let request = session.prepare(action, selected: keys, with: runner)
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
    let available: Set<Snapshot.Key>
    @Binding var selection: [Snapshot.Key: Snapshot.Cause]
    let reload: () -> Void
    let act: (Action, Snapshot.Key?) -> Void
    @State private var rows: [Snapshot.Row]?
    @State private var failed = false
    private struct Request: Equatable {
        let id: UUID
        let range: Range<Int>
    }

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
        .task(id: Request(id: snapshot.id, range: range)) {
            let loaded = await Task.detached { [snapshot, cause, range] in snapshot.rows(cause, range: range) }.value
            guard !Task.isCancelled else { return }
            failed = loaded == nil
            rows = loaded
            if let loaded, loaded.count != range.count { reload() }
        }
        .onDisappear { rows = nil }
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
                    || available.contains(key)
                {
                    Button(action.title(nil)) { act(action, key) }
                }
            }
        } preview: {
            thumbnail(item, size: 240)
        }
    }
}

public extension AlbumSyncController.SelectedAlbum {
    func statusColor(isActive: Bool) -> Color {
        if isActive { return .secondary }
        if hasNeedsAttention { return .orange }
        switch state {
        case .missingLocally, .needsDecision: return .orange
        case .notSynced, .synced: return .secondary
        }
    }
}

public extension View {
    @MainActor func albumSyncConflict(_ controller: AlbumSyncController) -> some View {
        self
            .alert(
                L10n.string("settings.albumsync_conflict_title"),
                isPresented: Binding(
                    get: { controller.pendingConflict != nil },
                    set: { if !$0, controller.pendingConflict != nil { controller.resolveConflict(useExisting: nil) } })
            ) {
                if let conflict = controller.pendingConflict, conflict.existing.count == 1,
                    let existing = conflict.existing.first
                {
                    Button(L10n.string("settings.albumsync_use_existing")) {
                        controller.resolveConflict(useExisting: existing.id)
                    }
                }
                Button(L10n.string("action.cancel"), role: .cancel) {
                    controller.resolveConflict(useExisting: nil)
                }
            } message: {
                if let conflict = controller.pendingConflict {
                    if conflict.existing.count > 1 {
                        Text(L10n.string("settings.albumsync_conflict_multiple"))
                    } else {
                        Text(L10n.string("settings.albumsync_conflict_message \(conflict.album.title)"))
                    }
                }
            }
    }
}
