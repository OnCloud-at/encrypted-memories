#if os(iOS)
    import PhotosCore
    import SwiftUI
    import UIKit

    /// Reports native menu display and dismissal because a SwiftUI menu item's disappearance is not reliable on iOS.
    struct OnThisDayMobileCardMenu<Media: View>: UIViewControllerRepresentable {
        let media: Media
        let cover: OnThisDayCardMenuCover
        let onReveal: () -> Void
        let onShare: (@MainActor () -> (@MainActor () -> Void)?)?
        let onHide: () -> Void

        func makeUIViewController(context: Context) -> UIHostingController<Media> {
            let host = UIHostingController(rootView: media)
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
            host.view.accessibilityElementsHidden = true
            host.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
            return host
        }

        func updateUIViewController(_ host: UIHostingController<Media>, context: Context) {
            host.rootView = media
            context.coordinator.onReveal = onReveal
            context.coordinator.onShare = onShare
            context.coordinator.onHide = onHide
        }

        static func dismantleUIViewController(_ host: UIHostingController<Media>, coordinator: Coordinator) {
            Task { @MainActor in coordinator.cover.cardDidDetach(coordinator.cardID) }
        }

        func makeCoordinator() -> Coordinator {
            Coordinator(cover: cover, onReveal: onReveal, onShare: onShare, onHide: onHide)
        }

        final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
            let cardID = UUID()
            let cover: OnThisDayCardMenuCover
            var onReveal: () -> Void
            var onShare: (@MainActor () -> (@MainActor () -> Void)?)?
            var onHide: () -> Void

            init(
                cover: OnThisDayCardMenuCover, onReveal: @escaping () -> Void,
                onShare: (@MainActor () -> (@MainActor () -> Void)?)?,
                onHide: @escaping () -> Void
            ) {
                self.cover = cover
                self.onReveal = onReveal
                self.onShare = onShare
                self.onHide = onHide
            }

            func contextMenuInteraction(
                _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
            ) -> UIContextMenuConfiguration? {
                guard let view = interaction.view, OnThisDayMotion.cardShape.path(in: view.bounds).contains(location)
                else { return nil }
                let reveal = onReveal
                let hide = onHide
                let share = onShare?()
                return UIContextMenuConfiguration(identifier: NSUUID(), previewProvider: nil) { _ in
                    var actions = [
                        UIAction(title: OnThisDayText.showInLibrary, image: UIImage(systemName: "photo.on.rectangle")) {
                            _ in reveal()
                        }
                    ]
                    if let share {
                        let action = PhotoContextMenuAction.share
                        actions.append(
                            UIAction(title: action.title, image: UIImage(systemName: action.systemImage)) {
                                _ in share()
                            })
                    }
                    actions.append(
                        UIAction(title: OnThisDayText.hideMemory, image: UIImage(systemName: "eye.slash")) {
                            _ in hide()
                        })
                    return UIMenu(children: actions)
                }
            }

            func contextMenuInteraction(
                _ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                animator: (any UIContextMenuInteractionAnimating)?
            ) {
                guard let id = configuration.identifier as? NSUUID else { return }
                cover.menuDidOpen(.init(card: cardID, configuration: id))
            }

            func contextMenuInteraction(
                _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                animator: (any UIContextMenuInteractionAnimating)?
            ) {
                guard let id = configuration.identifier as? NSUUID else { return }
                cover.menuWillEnd(
                    .init(card: cardID, configuration: id), afterDismissal: animator.map { $0.addCompletion })
            }

            func contextMenuInteraction(
                _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                highlightPreviewForItemWithIdentifier identifier: NSCopying
            ) -> UITargetedPreview? {
                preview(for: interaction)
            }

            func contextMenuInteraction(
                _ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                dismissalPreviewForItemWithIdentifier identifier: NSCopying
            ) -> UITargetedPreview? {
                preview(for: interaction)
            }

            private func preview(for interaction: UIContextMenuInteraction) -> UITargetedPreview? {
                guard let view = interaction.view, view.window != nil else { return nil }
                let slop = OnThisDayMotion.cardTouchSlop
                let parameters = UIPreviewParameters()
                parameters.backgroundColor = .clear
                parameters.visiblePath = UIBezierPath(
                    cgPath: OnThisDayMotion.cardShape.path(in: view.bounds.insetBy(dx: slop, dy: slop)).cgPath)
                return UITargetedPreview(view: view, parameters: parameters)
            }
        }
    }
#endif
