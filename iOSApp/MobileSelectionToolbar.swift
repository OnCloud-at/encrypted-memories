import AlbumsFeature
import DesignSystemCore
import PhotosCore
import SwiftUI

struct MobileFavoriteLabel: View {
    let isFavorite: Bool

    var title: String {
        isFavorite ? String(localized: "viewer.remove_favorite_action") : String(localized: "viewer.favorite_action")
    }

    var body: some View { Label(title, systemImage: isFavorite ? "heart.fill" : "heart") }
}

/// The same selection action in the timeline, collections and map clusters.
struct MobileSelectionModeLabel: View {
    let isSelecting: Bool
    var usesSymbol = false

    var body: some View {
        let label = Label(
            isSelecting ? L10n.string("action.done") : L10n.string("action.select"),
            systemImage: isSelecting ? "checkmark" : "checkmark.circle"
        )
        if usesSymbol {
            label.labelStyle(.iconOnly)
        } else {
            label.textBarItem()
        }
    }
}

/// One native selection bar for every grid surface: library, filtered collections, album grids and map clusters.
///
/// Every action is a separate native toolbar item with a symbol-and-title label. Horizontal bars show the
/// symbol; vertical bars and overflow menus (iPhone Duo) can use the title. All items stay mounted so the
/// system morphs the bar in one transition; `mobileSelectionBars` hides the bar outside selection, which is
/// the verified iOS 26/27 chrome contract (a transparent item alone still paints a full-width background).
/// `ToolbarSpacer(.flexible)` is the documented system space item ("Spacers can ... be flexible and push items
/// apart"); it separates the Liquid Glass groups and adapts with the bar, unlike manual padding.
struct MobileSelectionToolbarItems<AlbumPicker: View>: ToolbarContent {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    let selection: MobileGridSelectionController
    /// Whether the surface can add the selection to an album (the shared album coordinator is available).
    let canAddToAlbum: Bool
    /// Surface-specific busy state (for example removing photos from an album) that also disables Trash.
    var isTrashBusy = false
    @Binding var showAlbumPicker: Bool
    let onShare: () -> Void
    var favoriteAction: (allFavorited: Bool, perform: () -> Void)?
    let onTrash: () -> Void
    @ViewBuilder let albumPicker: (Bool) -> AlbumPicker

    private var isSelecting: Bool { selection.isSelecting }
    private var actionsDisabled: Bool { selection.selected.isEmpty || selection.isBusy }

    var body: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            Button(action: onShare) {
                if selection.isExporting {
                    ProgressSpinner()
                } else {
                    Label(String(localized: "viewer.share_action"), systemImage: "square.and.arrow.up")
                }
            }
            .disabled(actionsDisabled)
            .accessibilityLabel(String(localized: "selection.share_a11y"))
            .mobileControlVisibility(isSelecting)
        }
        .sharedBackgroundVisibility(isSelecting ? .automatic : .hidden)
        .mobileVisibilityPriority(.high)
        if let favoriteAction {
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(action: favoriteAction.perform) {
                    MobileFavoriteLabel(isFavorite: favoriteAction.allFavorited)
                }
                .disabled(actionsDisabled)
                .accessibilityIdentifier("selection.favorite")
                .mobileSelectionItemVisibility(isSelecting)
            }
            .sharedBackgroundVisibility(isSelecting ? .automatic : .hidden)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            // The selected count is the bar title in selection mode (`barTitle(default:)`), so this slot is a
            // symbol item like its neighbours and a vertical bar can show it.
            Button {
                showAlbumPicker = true
            } label: {
                Label(L10n.string("albums.add_selection_title"), systemImage: "rectangle.stack.badge.plus")
            }
            .disabled(actionsDisabled || !canAddToAlbum)
            .accessibilityLabel(L10n.string("albums.add_selection_title"))
            .popover(
                isPresented: MobileAlbumPickerPresentation.binding(
                    $showAlbumPicker, isSheet: false, horizontalSizeClass: horizontalSizeClass),
                arrowEdge: .bottom
            ) {
                albumPicker(
                    AlbumPresentationTraits.usesRegularSizing(
                        horizontal: horizontalSizeClass, vertical: verticalSizeClass))
            }
            .mobileControlVisibility(isSelecting)
        }
        .sharedBackgroundVisibility(isSelecting ? .automatic : .hidden)
        // Album filing is the least frequent selection action; it leaves a compressed bar before Share and Trash.
        .mobileVisibilityPriority(.low)
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button(role: .destructive, action: onTrash) {
                Label(L10n.string("action.delete"), systemImage: "trash")
            }
            .disabled(actionsDisabled || isTrashBusy)
            .accessibilityLabel(L10n.deleteSelectionLabel(count: selection.selected.count))
            .accessibilityIdentifier("selection.delete")
            .mobileControlVisibility(isSelecting)
        }
        .sharedBackgroundVisibility(isSelecting ? .automatic : .hidden)
        .mobileVisibilityPriority(.high)
    }
}

/// Where the album picker of a selection bar opens. A popover that hangs on a bar item is closed again by the system
/// shortly after it opened when the bar is the vertical bar of the iPhone Duo; the same picker as a sheet of the
/// screen stays open. A compact width shows a sheet in any case (the popover adapts to one), so the screen presents
/// the picker there. A regular width keeps the popover that points at its bar item.
enum MobileAlbumPickerPresentation {
    static func usesSheet(horizontalSizeClass: UserInterfaceSizeClass?) -> Bool { horizontalSizeClass == .compact }

    /// `isPresented` as seen by the sheet (`isSheet`) or by the popover: each one is presented only on its own widths.
    static func binding(
        _ isPresented: Binding<Bool>, isSheet: Bool, horizontalSizeClass: UserInterfaceSizeClass?
    ) -> Binding<Bool> {
        let matches = usesSheet(horizontalSizeClass: horizontalSizeClass) == isSheet
        return Binding(
            get: { isPresented.wrappedValue && matches },
            set: { if matches { isPresented.wrappedValue = $0 } })
    }
}

private struct MobileAlbumPickerSheet<Picker: View>: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Binding var isPresented: Bool
    @ViewBuilder let picker: (Bool) -> Picker

    func body(content: Content) -> some View {
        content.sheet(
            isPresented: MobileAlbumPickerPresentation.binding(
                $isPresented, isSheet: true, horizontalSizeClass: horizontalSizeClass)
        ) {
            picker(
                AlbumPresentationTraits.usesRegularSizing(
                    horizontal: horizontalSizeClass, vertical: verticalSizeClass))
        }
    }
}

/// The album list that a grid screen shows for its photos, on every surface: the popover and the sheet of a selection
/// bar, and the sheet of the context menu.
struct MobileAlbumDestinationPicker: View {
    let model: MobileLibraryModel
    let photoUIDs: [PhotoUID]
    let regularPresentation: Bool
    let onCompleted: () -> Void

    var body: some View {
        if let coordinator = model.albumActions {
            AlbumDestinationPicker(
                coordinator: coordinator,
                photoUIDs: photoUIDs,
                regularPresentation: regularPresentation,
                onAlbumsChanged: { model.noteAlbumsChanged() },
                onCompleted: { _ in onCompleted() }
            )
        }
    }
}

extension View {
    /// The sheet of the album picker for a compact width; see `MobileAlbumPickerPresentation`. A screen with a
    /// selection bar adds it once, next to its `MobileSelectionToolbarItems`, and gives both the same picker.
    func mobileAlbumPicker<Picker: View>(
        isPresented: Binding<Bool>, @ViewBuilder picker: @escaping (Bool) -> Picker
    ) -> some View {
        modifier(MobileAlbumPickerSheet(isPresented: isPresented, picker: picker))
    }
}

extension MobileGridSelectionController {
    /// The selection prompt or selected count replaces the grid route title in selection mode.
    func barTitle(default title: String) -> String {
        isSelecting ? L10n.selectionCenterText(selectedCount: selected.count) : title
    }
}

/// How strongly a toolbar item resists moving into the system overflow menu when a bar compresses.
enum MobileToolbarItemPriority {
    /// The action that enters or leaves selection mode.
    case highest
    /// Keeps frequently used actions visible ahead of lower-priority items.
    case high
    /// Moves into the overflow menu first: reachable elsewhere (menu bar, keyboard command) or rarely used.
    case low
}

extension ToolbarContent {
    /// Overflow order for compressed bars. Adaptive bars and narrow windows can move items into the system
    /// overflow menu; the priority keeps mode-critical
    /// actions in the bar. The system decides the bar axis, edge and overflow; this only ranks the items.
    /// Below iOS 27 the item keeps the default order.
    @ToolbarContentBuilder func mobileVisibilityPriority(_ priority: MobileToolbarItemPriority) -> some ToolbarContent {
        if #available(iOS 27.0, *) {
            let nativePriority: ToolbarItemVisibilityPriority =
                switch priority {
                case .highest: .init(higherThan: .high)
                case .high: .high
                case .low: .low
                }
            visibilityPriority(nativePriority)
        } else {
            self
        }
    }
}

extension View {
    /// Keep a hidden control mounted for bar transitions while removing it from touch and VoiceOver.
    func mobileControlVisibility(_ isVisible: Bool) -> some View {
        opacity(isVisible ? 1 : 0)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
    }
}
