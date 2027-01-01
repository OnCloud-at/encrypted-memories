import PhotosCore
import SwiftUI
import UploadCore

/// Lets the user pick where a queued batch lands: the library, an existing album, or a new album,
/// with an optional "use first uploaded photo as cover". Album options are disabled (with an honest
/// caption) when the wired backend can't perform that write - never silently degraded.
public struct UploadDestinationSheet: View {
    @Bindable private var coordinator: UploadCoordinator
    private let albums: () -> [UploadAlbumDestination]
    @Environment(\.dismiss) private var dismiss

    private enum Mode: Hashable { case library, existing, newAlbum }

    enum DestinationChoice {
        case library
        case existingAlbum(String)
        case newAlbum(String)
    }

    @State private var mode: Mode = .library
    @State private var selectedAlbumID: String?
    @State private var newAlbumName: String = ""
    @State private var useFirstAsCover = false

    public init(coordinator: UploadCoordinator, albums: @escaping () -> [UploadAlbumDestination]) {
        self._coordinator = Bindable(coordinator)
        self.albums = albums
    }

    public var body: some View {
        let choices = mode == .existing ? albumChoices : []
        let selected = choice.flatMap { destination(for: $0, cover: cover, choices: choices) }
        NavigationStack {
            Form {
                Section(L10n.string("upload.destination_section")) {
                    Picker(L10n.string("upload.destination_section"), selection: $mode) {
                        Text(L10n.string("upload.destination_library")).tag(Mode.library)
                        Text(L10n.string("upload.destination_existing_album")).tag(Mode.existing)
                            .disabled(!coordinator.canAddToAlbum)
                        Text(L10n.string("upload.destination_new_album")).tag(Mode.newAlbum)
                            .disabled(!coordinator.canCreateAlbum)
                    }
                    #if os(macOS)
                        .pickerStyle(.radioGroup)
                    #else
                        .pickerStyle(.inline)
                    #endif

                    destinationDetails(choices: choices)
                }

                if mode != .library, coordinator.canSetAlbumCover {
                    Section {
                        Toggle(L10n.string("upload.use_first_as_cover"), isOn: $useFirstAsCover)
                            #if os(macOS)
                                .toggleStyle(.checkbox)
                            #endif
                    }
                }

                Section {
                    Text(summary(for: selected))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(L10n.string("upload.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.string("action.cancel")) {
                        coordinator.cancelDestination()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.string("upload.confirm")) {
                        if let choice { confirm(choice, cover: cover) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConfirm(selected))
                }
            }
        }
        #if os(macOS)
            .frame(width: 420, height: 360)
        #endif
    }

    @ViewBuilder private func destinationDetails(choices: [UploadAlbumDestination]) -> some View {
        switch mode {
        case .library:
            caption(L10n.string("upload.library_caption"))
        case .existing:
            if !coordinator.canAddToAlbum {
                readOnlyAlbumsMessage
            } else if choices.isEmpty {
                caption(L10n.string("upload.no_albums"))
            } else {
                LabeledContent(L10n.string("upload.album_label")) {
                    Picker(L10n.string("upload.album_label"), selection: $selectedAlbumID) {
                        Text(L10n.string("upload.choose_placeholder")).tag(String?.none)
                        ForEach(choices) { album in
                            Text(album.title).tag(String?.some(album.id))
                        }
                    }
                    .labelsHidden()
                }
            }
        case .newAlbum:
            if !coordinator.canCreateAlbum {
                readOnlyAlbumsMessage
            } else {
                LabeledContent(L10n.string("upload.album_name")) {
                    TextField(L10n.string("upload.album_name"), text: $newAlbumName)
                        .textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    var albumChoices: [UploadAlbumDestination] { albums() }

    private var readOnlyAlbumsMessage: some View {
        Label(L10n.string("upload.albums_readonly"), systemImage: "lock")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func canConfirm(_ destination: UploadDestination?) -> Bool {
        switch destination?.target {
        case .library: return true
        case .existingAlbum: return coordinator.canAddToAlbum
        case .newAlbum(let name): return coordinator.canCreateAlbum && !name.isEmpty
        case nil: return false
        }
    }

    private func summary(for destination: UploadDestination?) -> String {
        if let destination {
            L10n.string("upload.destination_summary \(destination.summary)")
        } else {
            L10n.string("upload.choose_destination")
        }
    }

    private var choice: DestinationChoice? {
        switch mode {
        case .library: return .library
        case .existing: return selectedAlbumID.map(DestinationChoice.existingAlbum)
        case .newAlbum: return .newAlbum(newAlbumName.trimmingCharacters(in: .whitespaces))
        }
    }

    private var cover: UploadDestination.Cover {
        (useFirstAsCover && coordinator.canSetAlbumCover) ? .firstUploaded : .unchanged
    }

    private func destination(
        for choice: DestinationChoice, cover: UploadDestination.Cover, choices: [UploadAlbumDestination]
    ) -> UploadDestination? {
        switch choice {
        case .library:
            return UploadDestination(target: .library)
        case .existingAlbum(let albumID):
            guard let album = choices.first(where: { $0.id == albumID }) else { return nil }
            return UploadDestination(target: .existingAlbum(id: album.id, title: album.title), cover: cover)
        case .newAlbum(let name):
            return UploadDestination(target: .newAlbum(name: name), cover: cover)
        }
    }

    func confirm(_ choice: DestinationChoice, cover: UploadDestination.Cover = .unchanged) {
        let choices: [UploadAlbumDestination] = if case .existingAlbum = choice { albumChoices } else { [] }
        guard let destination = destination(for: choice, cover: cover, choices: choices),
            canConfirm(destination)
        else { return }
        coordinator.confirm(destination: destination)
    }
}
