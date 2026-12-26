import DesignSystemCore
import MLSearchCore
import PhotosCore
import SwiftUI

struct WelcomePage<SignIn: View, Notices: View>: View {
    @ViewBuilder let notices: Notices
    @ViewBuilder let signIn: SignIn
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        GeometryReader { proxy in
            let fold = proxy.activeDivisions
            if let hinge = fold.horizontalFold {
                VStack(spacing: hinge.height) {
                    art.frame(height: max(0, hinge.minY))
                    panel()
                }
            } else if fold.verticalFold != nil || proxy.size.width >= 720 {
                HStack(spacing: fold.verticalFold?.width ?? 0) {
                    art.frame(width: fold.verticalFold?.minX ?? proxy.size.width / 2)
                    panel()
                }
            } else {
                panel(artHeight: min(310, proxy.size.height / 3))
            }
        }
        .multilineTextAlignment(.center)
    }

    private func panel(artHeight: CGFloat? = nil) -> some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 16) {
                    if let artHeight, !type.isAccessibilitySize { art.frame(height: artHeight) }
                    MemoriesBrandMark(height: 48).accessibilityHidden(true)
                    Text(ProductBrand.displayName).font(.title.bold()).accessibilityAddTraits(.isHeader)
                    Text(L10n.string("intro.subtitle")).foregroundStyle(.secondary)
                    point("photo.stack", "library.title", "intro.library")
                    point("arrow.up.circle", "intro.backup", "intro.backup_description")
                    point("magnifyingglass", "intro.search", "intro.search_description")
                    if type.isAccessibilitySize { notices }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            signIn
            if !type.isAccessibilitySize { notices }
        }
        .frame(maxWidth: 410).padding(20).frame(maxWidth: .infinity)
    }

    private func point(
        _ icon: String, _ title: String.LocalizationValue, _ copy: String.LocalizationValue
    )
        -> some View
    {
        Label {
            VStack(alignment: .leading) {
                Text(L10n.string(title)).font(.headline)
                Text(L10n.string(copy)).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(ProtonColor.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
    }

    private var art: some View {
        ZStack {
            DrawnScreen(kind: .backup).scaleEffect(0.82).rotationEffect(.degrees(-8)).offset(x: -114, y: 30)
            DrawnScreen(kind: .search).scaleEffect(0.82).rotationEffect(.degrees(8)).offset(x: 114, y: 30)
            DrawnScreen(kind: .library)
        }
        .frame(width: 410, height: 340).fitDrawing(410, 340)
    }
}

private extension View {
    func fitDrawing(_ width: CGFloat, _ height: CGFloat) -> some View {
        GeometryReader { proxy in
            scaleEffect(min(proxy.size.width / width, proxy.size.height / height))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
    }
}

private struct DrawnScreen: View {
    enum Kind { case library, backup, search, collections, smart, off, duplicates }
    let kind: Kind
    var desktop = false
    private let accent = ProtonColor.primary

    var body: some View {
        HStack(spacing: 0) {
            if desktop, kind != .off {
                VStack(spacing: 6) {
                    ForEach(0..<13) { index in
                        bar(index == 7 && kind == .smart || index == 11 && kind == .duplicates)
                    }
                }
                .frame(width: 120).padding(10).background(.quaternary)
            }
            VStack(spacing: 9) {
                if kind == .search { Label("", systemImage: "magnifyingglass").labelStyle(.iconOnly) }
                bar()
                switch kind {
                case .library: tiles(3, 5)
                case .search: tiles(2, 3)
                case .backup:
                    tiles(3, 1)
                    Spacer()
                    icon("arrow.up.circle")
                    bar(true)
                case .collections:
                    tiles(desktop ? 6 : 2, desktop ? 5 : 1)
                    if !desktop { ForEach(0..<6) { _ in bar() } }
                case .smart:
                    tiles(desktop ? 6 : 3, desktop ? 5 : 2, symbol: "pawprint.fill")
                    if !desktop { tiles(3, 2, symbol: "doc.text.fill") }
                case .off:
                    HStack {
                        ForEach(["person.2.fill", "pawprint.fill", "doc.text"], id: \.self) { icon($0) }
                    }.padding(.vertical, 16)
                    HStack {
                        icon("sparkle.magnifyingglass")
                        bar()
                        Capsule().fill(.tertiary).frame(width: 30, height: 16)
                            .overlay(alignment: .leading) { Circle().fill(.white).padding(2) }
                    }
                    bar()
                case .duplicates:
                    ForEach(0..<3) { group in
                        HStack(alignment: .center) {
                            tiles(group == 0 ? 2 : 3, 1, sameScene: true)
                            if desktop { bar(true) }
                        }
                        .padding(5).background(.quaternary, in: .rect(cornerRadius: 8))
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
        }
        .font(.system(size: 12))
        .frame(width: desktop ? 400 : 152, height: desktop ? 248 : 296)
        .background(.background, in: .rect(cornerRadius: 18))
        .clipShape(.rect(cornerRadius: 18)).shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).foregroundStyle(accent).frame(width: 30, height: 30)
            .background(accent.opacity(0.15), in: .circle)
    }

    private func bar(_ selected: Bool = false) -> some View {
        Capsule().fill(selected ? accent.opacity(0.5) : Color.secondary.opacity(0.25)).frame(height: 8)
    }

    private func tiles(_ columns: Int, _ rows: Int, symbol: String? = nil, sameScene: Bool = false) -> some View {
        let colors: [Color] = [.blue, .mint, .orange, .purple, .teal]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: columns), spacing: 3) {
            ForEach(0..<(columns * rows)) { index in
                let color = colors[sameScene ? 1 : index % colors.count]
                Rectangle().fill(color.gradient).aspectRatio(1, contentMode: .fit).overlay {
                    Image(systemName: symbol ?? "mountain.2.fill").foregroundStyle(.white.opacity(0.95))
                }
                .clipShape(.rect(cornerRadius: 5))
            }
        }
    }
}

@MainActor
enum ReleaseIntroduction {
    static let number = 1

    static func pictures(search: MLSmartSearchController?) -> [ReleasePage.Picture] {
        #if os(macOS)
            let collections = ReleasePage.Picture(.collections, "intro.sidebar", "intro.covers")
        #else
            let collections = ReleasePage.Picture(.collections, "intro.collections", "intro.albums")
        #endif
        let pets = SmartCollectionID.pets.title
        let documents = SmartCollectionID.documents.title
        let searchPicture: ReleasePage.Picture? =
            search?.snapshot.smartCollections.isEmpty == false && search?.snapshot.hasUsableCatalog == true
            ? .init(.smart, "smartcollections.section", "intro.smart \(pets) \(documents)")
            : canOpenSearch(search)
                ? .init(.off, "intro.off", "intro.recognition", action: "action.open_settings") : nil
        return [collections, searchPicture, .init(.duplicates, "duplicates.title", "intro.duplicates")].compactMap {
            $0
        }
    }

    static func canOpenSearch(_ search: MLSmartSearchController?) -> Bool {
        guard let search, search.snapshot.isOff else { return false }
        let starting = search.startSwitch.isStarting(search.snapshot)
        return !starting && !search.snapshot.settingsSwitchDisabled(isStarting: starting)
    }
}

struct ReleasePage: View {
    struct Picture {
        fileprivate let kind: DrawnScreen.Kind
        let title: String.LocalizationValue
        let detail: String.LocalizationValue

        let action: String.LocalizationValue?

        fileprivate init(
            _ kind: DrawnScreen.Kind, _ title: String.LocalizationValue, _ detail: String.LocalizationValue,
            action: String.LocalizationValue? = nil
        ) {
            self.kind = kind
            self.title = title
            self.detail = detail
            self.action = action
        }
    }

    let pictures: [Picture]
    let openTarget: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @State private var index = 0

    var body: some View {
        #if os(macOS)
            page.frame(width: 480, height: 456).onExitCommand { dismiss() }
        #else
            if #available(iOS 27, *), UIDevice.current.userInterfaceIdiom == .phone {
                page.presentationPlacement(.leading).presentationDragIndicator(.visible)
            } else {
                page.presentationSizing(.form)
            }
        #endif
    }

    private var page: some View {
        VStack(alignment: leading ? .leading : .center, spacing: 12) {
            Text(L10n.string("intro.new")).font(.footnote.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1).foregroundStyle(.secondary)
            #if os(macOS)
                slide(index).id(index)
            #else
                TabView(selection: $index) {
                    ForEach(pictures.indices, id: \.self) { position in slide(position).tag(position) }
                }
                .tabViewStyle(.page(indexDisplayMode: pictures.count > 1 ? .always : .never))
                .indexViewStyle(.page(backgroundDisplayMode: .always))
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
                    dismiss()
                } label: {
                    Text(L10n.string("action.done"))
                        #if os(iOS)
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                        #endif
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("introduction.done")
            }
        }
        .padding(18).tint(ProtonColor.primary)
    }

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
                    #if os(macOS)
                        DrawnScreen(kind: picture.kind, desktop: true).fitDrawing(400, 248)
                            .padding(16).frame(height: 236)
                            .background(ProtonColor.primary.opacity(0.13).gradient, in: .rect(cornerRadius: 18))
                    #else
                        DrawnScreen(kind: picture.kind).fitDrawing(152, 296).padding(16)
                            .frame(height: type.isAccessibilitySize ? 180 : max(180, min(470, proxy.size.height - 185)))
                            .background(ProtonColor.primary.opacity(0.13).gradient, in: .rect(cornerRadius: 22))
                    #endif
                    Text(L10n.string(picture.title)).font(.title.bold()).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("introduction.title.\(position)")
                    Text(L10n.string(picture.detail)).foregroundStyle(.secondary)
                    if let action = picture.action, let openTarget {
                        Button(L10n.string(action)) {
                            openTarget()
                            dismiss()
                        }
                        .frame(minHeight: 44)
                    }
                }
                .multilineTextAlignment(leading ? .leading : .center)
                #if os(iOS)
                    .padding(.bottom, 44)
                #endif
            }
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("introduction.picture.\(position)")
        }
    }
}
