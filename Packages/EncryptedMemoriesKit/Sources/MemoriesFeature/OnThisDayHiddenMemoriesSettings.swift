import DesignSystemCore
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineCore

/// The On This Day page of Settings on iPhone, iPad and Mac: the memories that the account hid, each with Show Again,
/// and Show All Again. The hosts only place the page; they pass the account's hidden memories and the library's
/// thumbnail feed.
public struct OnThisDayHiddenMemoriesSettings: View {
    private let memories: OnThisDayHiddenMemories
    private let thumbnails: ThumbnailFeedCore?

    public init(memories: OnThisDayHiddenMemories, thumbnails: ThumbnailFeedCore?) {
        self.memories = memories
        self.thumbnails = thumbnails
    }

    public var body: some View {
        Form {
            Section {
                if memories.isUnknown {
                    // Nothing is known about what is hidden until the record reads; it is never shown as none.
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else if memories.hiddenPhotos.isEmpty {
                    Text(OnThisDayText.noHiddenMemories)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(memories.hiddenPhotos, id: \.uid) { photo in
                        row(photo)
                    }
                    Button(OnThisDayText.showAllAgain) { memories.showAllAgain() }
                        .accessibilityIdentifier("onThisDay.hidden.showAllAgain")
                }
            } header: {
                Text(OnThisDayText.hiddenMemories)
            } footer: {
                Text(OnThisDayText.hiddenFooter)
            }
        }
        .formStyle(.grouped)
        .onAppear { memories.readAgain() }
    }

    private func row(_ photo: OnThisDayHiddenSet.HiddenPhoto) -> some View {
        HStack(spacing: 12) {
            if let thumbnails {
                SquareThumbnail(uid: photo.uid, feed: thumbnails, side: 40)
                    .clipShape(OnThisDayMotion.cardShape)
            }
            Text(OnThisDayText.hiddenDay(photo.captureTime))
            Spacer(minLength: 8)
            Button(OnThisDayText.showAgain) { memories.showAgain(photo.uid) }
                .buttonStyle(.borderless)
                // VoiceOver names the memory that the button shows again.
                .accessibilityLabel(OnThisDayText.showAgainLabel(photo))
                .accessibilityIdentifier("onThisDay.hidden.showAgain")
        }
    }
}
