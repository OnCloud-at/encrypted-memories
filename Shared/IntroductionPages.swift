import DesignSystemCore
import PhotosCore
import SwiftUI

/// Keep the action on the same side of a fold as its explanation.
struct WelcomePage<SignIn: View, Notices: View>: View {
    @ViewBuilder let notices: Notices
    @ViewBuilder let signIn: SignIn
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        GeometryReader { proxy in
            let regions = proxy.activeDivisions
            if let fold = regions.horizontalFold {
                VStack(spacing: fold.height) {
                    picture.frame(height: max(0, fold.minY))
                    panel()
                }
            } else if regions.verticalFold != nil || proxy.size.width >= 720 {
                HStack(spacing: regions.verticalFold?.width ?? 0) {
                    picture.frame(width: regions.verticalFold?.minX ?? proxy.size.width * 0.5)
                    panel()
                }
            } else {
                panel(height: proxy.size.height)
            }
        }
        .multilineTextAlignment(.center)
    }

    private func panel(height: CGFloat? = nil) -> some View {
        VStack(spacing: 12) {
            ScrollView {
                VStack(spacing: 18) {
                    if let height, !type.isAccessibilitySize {
                        picture.frame(height: min(height * 0.35, 310))
                    }
                    copy
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
            signIn
            if !type.isAccessibilitySize { notices }
        }
        .frame(maxWidth: 410)
        .padding(20)
        .frame(maxWidth: .infinity)
    }
    private var picture: some View {
        ZStack {
            ForEach([-1, 1, 0], id: \.self) { position in
                let spread = Double(position)
                DrawnScreen(kind: position < 0 ? .backup : position > 0 ? .search : .library)
                    .scaleEffect(position == 0 ? 1 : 0.82)
                    .rotationEffect(.degrees(spread * 8))
                    .offset(x: spread * 118, y: abs(spread) * 40)
            }
        }
        .frame(width: 410, height: 350)
        .fitIllustration(width: 410, height: 350)
    }

    @ViewBuilder private var copy: some View {
        VStack(spacing: 6) {
            Image(systemName: "lock.fill").foregroundStyle(.white).font(.title2)
                .frame(width: 48, height: 48).background(ProtonColor.primary.gradient, in: .rect(cornerRadius: 14))
                .accessibilityHidden(true)
            Text(ProductBrand.displayName).font(.title.bold()).accessibilityAddTraits(.isHeader)
            Text(L10n.string("intro.subtitle")).foregroundStyle(.secondary)
        }
        VStack(alignment: .leading, spacing: 16) {
            point("photo.stack", "library.title", "intro.library")
            point("arrow.up.circle", "intro.backup", "intro.backup_description")
            point("magnifyingglass", "intro.search", "intro.search_description")
        }
        .multilineTextAlignment(.leading)
        if type.isAccessibilitySize { notices }
    }

    private func point(
        _ icon: String, _ title: String.LocalizationValue, _ detail: String.LocalizationValue
    ) -> some View {
        let layout =
            type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
        return layout {
            Image(systemName: icon).font(.title2).foregroundStyle(ProtonColor.primary).frame(minWidth: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.string(title)).font(.headline)
                Text(L10n.string(detail)).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    func fitIllustration(width: CGFloat, height: CGFloat) -> some View {
        GeometryReader { proxy in
            self.scaleEffect(min(proxy.size.width / width, proxy.size.height / height))
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
    }
}

/// Drawn from the same tiles at every size. No library thumbnails are read.
struct DrawnScreen: View {
    enum Kind { case library, backup, search, collections, smart, off, duplicates }
    let kind: Kind
    private let accent = ProtonColor.primary
    var window = false

    var body: some View {
        HStack(spacing: 0) {
            if window, kind != .off {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(0..<13, id: \.self) { i in
                        row.background(
                            i == (kind == .smart ? 7 : kind == .duplicates ? 12 : -1)
                                ? accent.opacity(0.3) : .clear, in: .capsule)
                    }
                }
                .padding(10).background(.quaternary)
            }
            screen
        }
        .frame(width: window ? 400 : 152, height: window ? 248 : 296)
        .background(.background)
        .clipShape(.rect(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).stroke(.primary.opacity(0.12)) }
        .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
    }

    private var screen: some View {
        VStack(spacing: window ? 4 : 10) {
            if kind == .search {
                Image(systemName: "magnifyingglass").frame(maxWidth: .infinity, alignment: .leading)
                    .padding(5).background(.quaternary, in: .capsule)
            } else {
                Capsule().frame(width: 56, height: 10).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            switch kind {
            case .library: tiles(3, rows: 5)
            case .backup:
                tiles(3, rows: 1)
                Spacer()
                Image(systemName: "arrow.up.circle").font(.system(size: 24)).foregroundStyle(accent)
                    .padding(16).background(accent.opacity(0.12), in: .circle)
                Capsule().fill(accent).frame(width: 84, height: 6)
                bar
                Spacer()
            case .search: tiles(2, rows: 3)
            case .collections, .smart:
                if window {
                    tiles(6, rows: 5, width: 252)
                } else if kind == .collections {
                    row
                    bar
                    tiles(2, rows: 1)
                    ForEach(0..<3) { _ in
                        bar
                        HStack { ForEach(0..<2) { _ in row } }
                    }
                } else {
                    ForEach(["pawprint.fill", "doc.text"], id: \.self) { symbol in
                        VStack {
                            bar.overlay(alignment: .leading) { Image(systemName: symbol).foregroundStyle(accent) }
                            tiles(3, rows: 2, width: 112, documents: symbol == "doc.text")
                        }.padding(7).background(.quaternary, in: .rect(cornerRadius: 10))
                    }
                }
            case .off:
                HStack {
                    ForEach(["person.2.fill", "pawprint.fill", "doc.text"], id: \.self) { symbol in
                        Image(systemName: symbol).frame(width: 34, height: 34).background(
                            accent.opacity(0.12), in: .circle)
                    }
                }.foregroundStyle(accent).padding(.vertical, 16)
                HStack {
                    Image(systemName: "sparkle.magnifyingglass").foregroundStyle(accent)
                    Capsule().fill(.tertiary).frame(height: 5)
                    Capsule().fill(.quaternary).frame(width: 32, height: 18)
                        .overlay(alignment: .leading) { Circle().fill(.white).padding(2) }
                }.padding(6).background(.quaternary, in: .rect(cornerRadius: 8))
                bar
                bar
            case .duplicates:
                ForEach(0..<(window ? 4 : 3), id: \.self) { group in
                    let layout = window ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
                    layout {
                        HStack(spacing: 4) {
                            ForEach(0..<(group == 0 ? 2 : 3), id: \.self) { column in
                                tile(group).frame(width: 36, height: 36)
                                    .overlay(alignment: .topTrailing) {
                                        if column == 0 { Circle().fill(accent).frame(width: 9, height: 9).padding(2) }
                                    }
                            }
                        }
                        if window { Spacer() }
                        Capsule().fill(accent.opacity(0.2)).frame(width: 48, height: 9)
                    }.padding(4).background(.quaternary, in: .rect(cornerRadius: 9))
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 14))
        .padding(10)
    }

    private var row: some View {
        HStack(spacing: 4) {
            Circle().fill(accent).frame(width: 8, height: 8)
            Capsule().fill(.tertiary).frame(height: 5)
        }.padding(3).background(.quaternary, in: .capsule)
    }

    private var bar: some View { Capsule().fill(.tertiary).frame(width: 74, height: 5) }

    private func tiles(_ columns: Int, rows: Int, width: CGFloat = 130, documents: Bool = false) -> some View {
        let size = (width + 3) / CGFloat(columns) - 3
        return LazyVGrid(columns: Array(repeating: GridItem(.fixed(size), spacing: 3), count: columns), spacing: 3) {
            ForEach(0..<(columns * rows), id: \.self) { index in
                if kind == .smart {
                    let pet = index.isMultiple(of: 2) ? "cat.fill" : "dog.fill"
                    Image(systemName: documents ? "doc.text.fill" : pet)
                        .foregroundStyle(.white).frame(width: size, height: size)
                        .background(documents ? Color.gray : .orange, in: .rect(cornerRadius: 5))
                } else {
                    tile(index).frame(width: size, height: size)
                }
            }
        }.frame(width: width)
    }

    private func tile(_ index: Int) -> some View {
        let scene = index % 5
        let skies: [Color] = [.orange, .mint, .indigo, .blue, .cyan]
        let land: [Color] = [.indigo, .green, .black, .white, .teal]
        return ZStack(alignment: .bottomTrailing) {
            Rectangle().fill(skies[scene].gradient)
            Circle().fill(.yellow).frame(width: 8, height: 8).offset(x: -7, y: -25)
            if scene == 3 {
                Image(systemName: "mountain.2.fill").font(.system(size: 30)).foregroundStyle(.white)
            } else {
                Rectangle().fill(land[scene].gradient).frame(height: 16)
                if scene == 4 { Rectangle().fill(Color.orange.mix(with: .white, by: 0.55)).frame(height: 9) }
            }
        }
        .clipShape(.rect(cornerRadius: 5))
    }
}

struct ReleasePage: View {
    static let number = 1

    struct Picture {
        let kind: DrawnScreen.Kind
        let title: String.LocalizationValue
        let detail: String.LocalizationValue
        var target: String.LocalizationValue?
    }

    static func pictures(smartSearch: Bool?) -> [Picture] {
        var result: [Picture] = []
        #if os(macOS)
            result.append(Picture(kind: .collections, title: "intro.sidebar", detail: "intro.covers"))
        #else
            result.append(Picture(kind: .collections, title: "intro.collections", detail: "intro.albums"))
        #endif
        if let smartSearch {
            result.append(
                smartSearch
                    ? Picture(kind: .smart, title: "smartcollections.section", detail: "intro.smart")
                    : Picture(kind: .off, title: "intro.off", detail: "intro.recognition", target: "intro.settings"))
        }
        result.append(Picture(kind: .duplicates, title: "duplicates.title", detail: "intro.duplicates"))
        return result
    }

    let pictures: [Picture]
    let openTarget: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var index = 0

    var body: some View {
        #if os(macOS)
            page.frame(width: 480, height: 456).onExitCommand { dismiss() }
        #else
            if #available(iOS 27, *), UIDevice.current.userInterfaceIdiom == .phone {
                page.presentationPlacement(.leading).presentationDragIndicator(.visible)
            } else {
                page.presentationSizing(.form).presentationDragIndicator(.automatic)
            }
        #endif
    }

    private var page: some View {
        VStack(alignment: leading ? .leading : .center, spacing: 12) {
            Text(L10n.string("intro.new")).font(.footnote.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1).foregroundStyle(.secondary)
                .padding(.horizontal, 20)
            #if os(macOS)
                slide(index).id(index).transition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: index)
            #else
                TabView(selection: $index) {
                    ForEach(pictures.indices, id: \.self) { position in slide(position).tag(position) }
                }
                .tabViewStyle(.page(indexDisplayMode: pictures.count > 1 ? .always : .never))
                .indexViewStyle(.page(backgroundDisplayMode: .always))
            #endif
            HStack(spacing: 10) {
                #if os(macOS)
                    if pictures.count > 1 {
                        ControlGroup {
                            Button(L10n.string("map.previous_page"), systemImage: "chevron.left") { index -= 1 }
                                .keyboardShortcut(.leftArrow, modifiers: []).disabled(index == 0)
                            Button(L10n.string("map.next_page"), systemImage: "chevron.right") { index += 1 }
                                .keyboardShortcut(.rightArrow, modifiers: []).disabled(index == pictures.count - 1)
                        }
                        .labelStyle(.iconOnly)
                        Text(L10n.ofTotal(index + 1, total: pictures.count)).monospacedDigit().foregroundStyle(
                            .secondary)
                    }
                    Spacer()
                #endif
                Button {
                    dismiss()
                } label: {
                    Text(L10n.string("action.done"))
                        #if os(iOS)
                            .font(.body.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 6)
                        #endif
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("introduction.done")
            }
            .padding(.horizontal, 24)
        }
        .padding(.vertical, 18)
        .tint(ProtonColor.primary)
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
                    Group {
                        #if os(macOS)
                            DrawnScreen(kind: picture.kind, window: true)
                                .fitIllustration(width: 400, height: 248).padding(16).frame(height: 236)
                        #else
                            DrawnScreen(kind: picture.kind)
                                .fitIllustration(width: 152, height: 296).padding(16)
                                .frame(
                                    height: type.isAccessibilitySize
                                        ? 180
                                        : max(180, min(470, proxy.size.height - (picture.target == nil ? 160 : 214))))
                        #endif
                    }
                    .background(ProtonColor.primary.opacity(0.13).gradient, in: .rect(cornerRadius: 22))
                    .padding(.bottom, 8)
                    Text(L10n.string(picture.title)).font(.title.bold()).accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("introduction.title.\(position)")
                    Text(L10n.string(picture.detail)).foregroundStyle(.secondary)
                    if let target = picture.target {
                        Button(L10n.string(target)) {
                            openTarget()
                            dismiss()
                        }
                        #if os(macOS)
                            .buttonStyle(.link)
                        #else
                            .frame(minHeight: 44)
                        #endif
                    }
                }
                .multilineTextAlignment(leading ? .leading : .center)
                .padding(.horizontal, 20)
                #if os(iOS)
                    .padding(.bottom, 44)
                #endif
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}
