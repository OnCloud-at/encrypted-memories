import DesignSystemCore
import MLSearchCore
import PhotoLibraryBackupAdapter
import PhotosCore
import SwiftUI

struct WelcomePage<SignIn: View, Notices: View>: View {
    @ViewBuilder let notices: Notices
    @ViewBuilder let signIn: SignIn
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.appearsActive) private var windowActive
    @State private var act = WelcomePhotoWall.Act.library
    @State private var autoplayStep = 0
    @State private var tapped: WelcomePhotoWall.Act?
    @State private var replay = 0
    @State private var lastReplay = 0
    @State private var showsLibrary = true
    @State private var scrollArtworkVisible = false

    private enum ScrollTarget { case artwork }

    private struct Playback: Equatable {
        let act: WelcomePhotoWall.Act?
        let replay: Int
        let reduced: Bool
    }

    var body: some View {
        GeometryReader { proxy in
            let fold = proxy.activeDivisions
            if let hinge = fold.horizontalFold {
                VStack(spacing: hinge.height) {
                    art(fadeTo: .bottom).frame(height: max(0, hinge.minY))
                    panel()
                }
            } else if fold.verticalFold != nil || proxy.size.width >= 720 {
                HStack(spacing: fold.verticalFold?.width ?? 0) {
                    art(fadeTo: .trailing).frame(width: fold.verticalFold?.minX ?? proxy.size.width / 2)
                    panel()
                }
            } else {
                let artHeight =
                    type.isAccessibilitySize
                    ? min(140, proxy.size.height * 0.4)
                    : min(310, max(110, proxy.size.height - 480))
                panel(artHeight: artHeight)
            }
        }
        .multilineTextAlignment(.center)
    }

    private func panel(artHeight: CGFloat? = nil) -> some View {
        VStack(spacing: 12) {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 16) {
                        if let artHeight {
                            art(fadeTo: .bottom, visible: scrollArtworkVisible).frame(height: artHeight)
                                .onScrollVisibilityChange(threshold: 0.35) { scrollArtworkVisible = $0 }
                                .id(ScrollTarget.artwork).padding(.bottom, -20)
                        }
                        VStack(spacing: 8) {
                            Text(ProductBrand.displayName).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                            Text(L10n.string("intro.subtitle")).foregroundStyle(.secondary)
                            point(.library, "photo.stack", "library.title", "intro.library") { reveal(in: scroll) }
                            point(.backup, "arrow.up.circle", "intro.backup", "intro.backup_description") {
                                reveal(in: scroll)
                            }
                            point(.search, "magnifyingglass", "intro.search", "intro.search_description") {
                                reveal(in: scroll)
                            }
                            if type.isAccessibilitySize { notices }
                        }
                        .padding(.horizontal, 20).frame(maxWidth: 450)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(artHeight == nil ? .center : .top, for: .alignment)
            }
            VStack(spacing: 12) {
                signIn
                if !type.isAccessibilitySize { notices }
            }
            .padding(.horizontal, 20).frame(maxWidth: 410)
        }
        .padding(.bottom, 12).frame(maxWidth: .infinity)
    }

    private func reveal(in scroll: ScrollViewProxy) {
        guard !scrollArtworkVisible else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) {
            scroll.scrollTo(ScrollTarget.artwork, anchor: .top)
        }
    }

    private func point(
        _ selection: WelcomePhotoWall.Act, _ icon: String, _ title: String.LocalizationValue,
        _ copy: String.LocalizationValue, revealArtwork: @escaping () -> Void
    ) -> some View {
        Button {
            tapped = selection
            replay += 1
            revealArtwork()
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.string(title)).font(.headline)
                    Text(L10n.string(copy)).font(.subheadline).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: icon).foregroundStyle(ProtonColor.primary).frame(width: 24)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .multilineTextAlignment(.leading).padding(.horizontal, 10).padding(.vertical, 4)
            .background(
                (tapped ?? act) == selection ? ProtonColor.primary.opacity(0.13) : .clear, in: .rect(cornerRadius: 13)
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits((tapped ?? act) == selection ? .isSelected : [])
    }

    private func art(fadeTo end: UnitPoint, visible: Bool = true) -> some View {
        let playback =
            visible && phase == .active && windowActive
            ? Playback(act: tapped, replay: replay, reduced: reduceMotion) : nil
        return WelcomePhotoWall(act: act, showsLibrary: showsLibrary, active: playback != nil)
            .task(id: playback) {
                showsLibrary = true
                if let playback { await play(playback) }
            }
            .mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0.64), .init(color: .clear, location: 1)],
                    startPoint: end == .bottom ? .top : .leading, endPoint: end)
            }
    }

    private func play(_ playback: Playback) async {
        let sequence: [WelcomePhotoWall.Act] = [.backup, .search, .library]
        if playback.reduced {
            act = playback.act ?? .library
            lastReplay = playback.replay
            autoplayStep = sequence.count
        } else if let selection = playback.act {
            guard playback.replay != lastReplay else { return }
            if selection == .library || selection == act {
                act = .library
                showsLibrary = selection != .library
                do { try await Task.sleep(for: .milliseconds(260)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            act = selection
            showsLibrary = true
            lastReplay = playback.replay
        } else {
            for next in sequence.dropFirst(autoplayStep) {
                do { try await Task.sleep(for: .seconds(2.6)) } catch { return }
                guard !Task.isCancelled else { return }
                act = next
                autoplayStep += 1
            }
        }
    }
}

private struct WelcomePhotoWall: View {
    enum Act { case library, backup, search }

    let act: Act
    let showsLibrary: Bool
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var photos = IntroductionPhotos()
    @State private var allowsDrift = false
    @State private var drifts = false

    private static let scenery = [
        "beach", "alps", "street", "tulips", "cat2", "lake", "balloon", "dusk", "kitten",
        "peak", "coffee", "trees", "waves", "dunes", "tulip", "hike", "kitten2",
    ]
    private static let dogs = ["dog", "puppy", "dog2", "puppyb"]

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let columns = size.width > 520 ? 5 : 4
            let side = max(6, size.width * 1.16 / CGFloat(columns))
            let rows = Int((size.height * 1.45 / side).rounded(.up)) + 2
            HStack(spacing: 6) {
                ForEach(0..<columns, id: \.self) { column in
                    VStack(spacing: 6) {
                        ForEach(0..<rows, id: \.self) { row in
                            tile(row: row, column: column, columns: columns, side: side - 6)
                        }
                    }
                    .offset(y: (drifts ? 0.55 : -0.55) * side * (column.isMultiple(of: 2) ? 1 : -1))
                }
            }
            .rotationEffect(.degrees(-9))
            .position(x: size.width / 2, y: size.height / 2)
            .overlay {
                if act != .library {
                    Label(
                        L10n.string(act == .backup ? "intro.backup" : "intro.art.dog"),
                        systemImage: act == .backup ? "arrow.up.circle.fill" : "magnifyingglass"
                    )
                    .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 9)
                    .glassEffect(.regular, in: .capsule)
                    .position(x: size.width / 2, y: size.height * 0.63)
                }
            }
        }
        .clipped().accessibilityHidden(true).allowsHitTesting(false)
        .task {
            let loaded = await IntroductionPhotos.load(Self.scenery + Self.dogs, pixels: 380)
            if !Task.isCancelled { photos = loaded }
        }
        .task {
            for await runtime in LibraryRuntimeState.shared.updates() {
                allowsDrift = !runtime.isLowPowerMode && runtime.thermalLevel < .serious
            }
        }
        .onChange(
            of: active && allowsDrift && !reduceMotion && !photos.tiles.isEmpty, initial: true
        ) {
            _, shouldDrift in
            withAnimation(shouldDrift ? .linear(duration: 26).repeatForever(autoreverses: true) : nil) {
                drifts = shouldDrift
            }
        }
    }

    private func tile(row: Int, column: Int, columns: Int, side: CGFloat) -> some View {
        let found = (row * 3 + column) % 4 == 1
        let photo =
            found
            ? Self.dogs[row % Self.dogs.count]
            : Self.scenery[(row * columns + column * 3 + row) % Self.scenery.count]
        let motion: Animation? = reduceMotion ? nil : .spring(duration: 0.55, bounce: 0.18)
        return IntroductionPhotoTile(image: photos.tiles[photo])
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: 11))
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 19)).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, ProtonColor.primary).padding(7)
                    .scaleEffect(act == .backup ? 1 : 0.2).opacity(act == .backup ? 1 : 0)
                    .animation(
                        motion?.delay(act == .backup ? Double(row) * 0.14 + Double(column) * 0.05 : 0), value: act)
            }
            .scaleEffect(act == .search ? (found ? 1.06 : 0.9) : 1)
            .opacity(act == .search && !found ? 0.22 : 1)
            .animation(motion, value: act)
            .scaleEffect(showsLibrary ? 1 : 0.87)
            .animation(motion?.delay(Double(column) * 0.03), value: showsLibrary)
    }
}

@MainActor
enum ReleaseIntroduction {
    static let number = 1

    static func pictures(search: MLSmartSearchController?, isFirstTour: Bool) -> [ReleasePage.Picture] {
        #if os(macOS)
            let title = L10n.string(isFirstTour ? "intro.sidebar_title" : "intro.sidebar")
            let collections = ReleasePage.Picture(collectionsScene, title, "intro.covers")
        #else
            let title = isFirstTour ? String(localized: "tab.collections") : L10n.string("intro.collections")
            let collections = ReleasePage.Picture(collectionsScene, title, "intro.albums")
        #endif
        var searchPicture: ReleasePage.Picture?
        let enabled = search?.snapshot.isEnabled == true
        if enabled || offersSearchSetup(search) {
            let pets = SmartCollectionID.pets.title
            let documents = SmartCollectionID.documents.title
            searchPicture = .init(
                searchScene, L10n.string("intro.people_collections"),
                enabled ? "intro.smart \(pets) \(documents)" : "intro.recognition")
        }
        let duplicates = ReleasePage.Picture(duplicatesScene, L10n.string("duplicates.title"), "intro.duplicates")
        let backup = ReleasePage.Picture(
            backupScene, L10n.string("intro.backup"), "intro.backup_summary", offersBackup: true)
        return [collections, searchPicture, duplicates, backup].compactMap { $0 }
    }

    private static func items(_ groups: [[String]]) -> [IntroductionScene.Item] {
        groups.enumerated().flatMap { group, names in names.map { .init(photo: $0, group: group) } }
    }

    private static var collectionsScene: IntroductionScene {
        let titles: [IntroductionScene.Caption] = [
            .init(title: L10n.string("intro.art.seaside"), detail: L10n.string("albums.photo_count \(248)")),
            .init(title: L10n.string("intro.art.mountains"), detail: L10n.string("albums.photo_count \(131)")),
            .init(title: L10n.string("intro.art.trips"), detail: L10n.string("albums.photo_count \(96)")),
            .init(title: L10n.string("intro.art.home"), detail: L10n.string("albums.photo_count \(412)")),
        ]
        let controls: [IntroductionScene.Caption] = [
            .init(title: L10n.string("tag.videos"), symbol: "video"),
            .init(title: L10n.string("tag.live_photos"), symbol: "livephoto"),
            .init(title: L10n.string("tag.selfies"), symbol: "person.crop.square"),
            .init(title: L10n.string("duplicates.title"), symbol: "square.on.square"),
        ]
        #if os(macOS)
            let arranged = IntroductionScene.Arrangement.sidebar(titles)
        #else
            let arranged = IntroductionScene.Arrangement.covers(titles)
        #endif
        return IntroductionScene(
            items: items([
                ["beach", "waves", "dunes", "shore"],
                ["alps", "lake", "peak", "trees"],
                ["street", "balloon", "hike", "dusk"],
                ["kitten", "coffee", "cat2", "tulip"],
            ]), steps: [.scattered, arranged], ambient: "beach", controls: controls)
    }

    private static var searchScene: IntroductionScene {
        let pets = IntroductionScene.Caption(title: SmartCollectionID.pets.title, symbol: "pawprint")
        let documents = IntroductionScene.Caption(title: SmartCollectionID.documents.title, symbol: "doc.text")
        let people = IntroductionScene.Caption(title: L10n.string("people.title"), symbol: "person.2")
        let animals = ["dog", "cat", "kitten", "puppy"]
        let papers = ["receipt", "ticket", "letter", "receipt2"]
        let groups = [["hike", "hikers", "walk"], animals, papers, ["lake", "tulip"]]
        let mixed = (0..<(groups.map(\.count).max() ?? 0)).flatMap { rank in
            groups.indices.compactMap { group -> IntroductionScene.Item? in
                guard groups[group].indices.contains(rank) else { return nil }
                return .init(photo: groups[group][rank], group: group)
            }
        }
        return IntroductionScene(
            items: mixed, steps: [.grid, .piles([people, pets, documents])],
            ambient: "lake")
    }

    private static var duplicatesScene: IntroductionScene {
        let titles: [IntroductionScene.Caption] = [
            .init(title: L10n.string("duplicates.tab_identical"), symbol: "square.on.square"),
            .init(title: L10n.string("duplicates.tab_similar"), symbol: "rectangle.split.2x1"),
        ]
        return IntroductionScene(
            items: items([["balloon", "balloon"], ["puppyb", "puppy"]]),
            steps: [.pairs(titles, merged: []), .pairs(titles, merged: [0])], ambient: "dusk")
    }

    private static var backupScene: IntroductionScene {
        IntroductionScene(
            items: items([
                [
                    "waves", "lake", "dusk", "tulip", "alps", "puppy", "coffee", "trees", "cat", "hike", "beach",
                    "balloon",
                ]
            ]),
            steps: [.grid], ambient: "lake")
    }

    private static func offersSearchSetup(_ search: MLSmartSearchController?) -> Bool {
        guard let search, search.snapshot.isOff else { return false }
        let starting = search.startSwitch.isStarting(search.snapshot)
        return !starting && !search.snapshot.settingsSwitchDisabled(isStarting: starting)
    }
}

struct ReleasePage: View {
    struct Picture {
        fileprivate let scene: IntroductionScene
        let title: String
        let detail: String.LocalizationValue

        let offersBackup: Bool

        fileprivate init(
            _ scene: IntroductionScene, _ title: String, _ detail: String.LocalizationValue,
            offersBackup: Bool = false
        ) {
            self.scene = scene
            self.title = title
            self.detail = detail
            self.offersBackup = offersBackup
        }
    }

    let pictures: [Picture]
    let isFirstTour: Bool
    let backup: PhotoLibraryBackupController?
    let close: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    @State private var index = 0
    @State private var explainsBackupAccess = false
    @State private var enablingBackup = false

    var body: some View {
        #if os(macOS)
            sheetContents.frame(width: 480, height: 488).onExitCommand {
                if !explainsBackupAccess { close() }
            }
        #else
            if #available(iOS 27, *), UIDevice.current.userInterfaceIdiom == .phone {
                sheetContents
                    .presentationPlacement(.leading)
                    .presentationDragIndicator(explainsBackupAccess ? .hidden : .visible)
                    .interactiveDismissDisabled(explainsBackupAccess)
            } else {
                sheetContents.presentationSizing(.form).interactiveDismissDisabled(explainsBackupAccess)
            }
        #endif
    }

    @ViewBuilder private var sheetContents: some View {
        if explainsBackupAccess, let backup {
            VStack(spacing: 16) {
                ScrollView {
                    VStack(spacing: 16) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 44))
                            .foregroundStyle(ProtonColor.primary)
                            .accessibilityHidden(true)
                        Text(L10n.string("intro.backup_access"))
                            .font(.title2.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("introduction.backup.access")
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                }
                .defaultScrollAnchor(.center)
                Button(L10n.string("intro.backup_access_continue")) {
                    explainsBackupAccess = false
                    enableBackup(backup)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("introduction.backup.continue")
            }
            .padding(24)
            .tint(ProtonColor.primary)
        } else {
            page
        }
    }

    private var page: some View {
        VStack(alignment: leading ? .leading : .center, spacing: 12) {
            HStack {
                if !isFirstTour {
                    Text(L10n.string("intro.new")).font(.footnote.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L10n.string("infopanel.close"), systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly)
            }
            #if os(macOS)
                slide(index).id(index)
            #else
                TabView(selection: $index) {
                    ForEach(pictures.indices, id: \.self) { position in slide(position).tag(position) }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                if pictures.count > 1 {
                    ReleasePageIndicator(count: pictures.count, page: $index).frame(height: 26)
                }
            #endif
            HStack {
                #if os(macOS)
                    if pictures.count > 1 {
                        ControlGroup {
                            Button(L10n.string("map.previous_page"), systemImage: "chevron.left") { index -= 1 }
                                .keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0)
                            Button(L10n.string("map.next_page"), systemImage: "chevron.right") { index += 1 }
                                .keyboardShortcut(.rightArrow, modifiers: []).disabled(index == pictures.count - 1)
                        }
                        .labelStyle(.iconOnly)
                        Text(L10n.ofTotal(index + 1, of: pictures.count)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Spacer()
                #endif
                Button {
                    if lastPage { close() } else { index += 1 }
                } label: {
                    Text(L10n.string(lastPage ? "action.done" : "intro.next"))
                        #if os(iOS)
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                        #endif
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .accessibilityIdentifier(lastPage ? "introduction.done" : "introduction.next")
            }
        }
        .padding(18).tint(ProtonColor.primary)
    }

    private var lastPage: Bool { index == pictures.count - 1 }

    private var leading: Bool {
        #if os(macOS)
            true
        #else
            type.isAccessibilitySize
        #endif
    }

    private func slide(_ position: Int) -> some View {
        let picture = pictures[position]
        return GeometryReader { proxy in
            ScrollView {
                VStack(alignment: leading ? .leading : .center, spacing: 8) {
                    IntroductionStage(
                        scene: picture.scene, selected: position == index,
                        showsBackupMarks: picture.offersBackup && backup?.isEnabled == true
                            && backup?.accessState == .full
                    )
                    .frame(height: artworkHeight(available: proxy.size.height))
                    Text(picture.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("introduction.title.\(position)")
                    Text(L10n.string(picture.detail)).foregroundStyle(.secondary)
                    if picture.offersBackup, let backup {
                        backupToggle(backup)
                    }
                }
                .multilineTextAlignment(leading ? .leading : .center)
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("introduction.picture.\(position)")
        }
    }

    private func artworkHeight(available: CGFloat) -> CGFloat {
        #if os(macOS)
            268
        #else
            type.isAccessibilitySize ? 180 : max(180, min(470, available - 155))
        #endif
    }

    @ViewBuilder private func backupToggle(_ controller: PhotoLibraryBackupController) -> some View {
        Toggle(
            L10n.string("intro.photos_backup"),
            isOn: Binding(get: { controller.isEnabled }, set: { setBackup($0, controller: controller) })
        )
        .toggleStyle(.switch)
        .disabled(
            !controller.isAvailable || (!controller.isEnabled && (enablingBackup || controller.accessState.isDenied))
        )
        .accessibilityIdentifier("introduction.backup")
        PhotoBackupAccessNote(access: controller.accessState, backupEnabled: controller.isEnabled, offersSettings: true)
    }

    private func setBackup(_ enabled: Bool, controller: PhotoLibraryBackupController) {
        guard IntroductionLaunch.admitted else { return }
        if enabled {
            controller.refreshAccessState()
            if controller.accessState == .notDetermined {
                explainsBackupAccess = true
            } else {
                enableBackup(controller)
            }
        } else {
            controller.disableBackup()
        }
    }

    private func enableBackup(_ controller: PhotoLibraryBackupController) {
        guard !enablingBackup, IntroductionLaunch.admitted else { return }
        enablingBackup = true
        Task {
            await controller.enableBackup()
            enablingBackup = false
        }
    }
}

#if os(iOS)
    private struct ReleasePageIndicator: UIViewRepresentable {
        let count: Int
        @Binding var page: Int

        func makeUIView(context: Context) -> UIPageControl {
            let control = UIPageControl()
            control.backgroundStyle = .minimal
            control.currentPageIndicatorTintColor = .label
            control.pageIndicatorTintColor = .tertiaryLabel
            control.addAction(
                UIAction { [weak control, selection = $page] _ in
                    if let control { selection.wrappedValue = control.currentPage }
                }, for: .valueChanged)
            return control
        }

        func updateUIView(_ control: UIPageControl, context: Context) {
            control.numberOfPages = count
            control.currentPage = page
        }
    }
#endif
