import DesignSystemCore
import MediaFeedCore
import PhotosCore
import SwiftUI
import TimelineCore

/// An unknown read must not look like there are zero hidden memories.
public struct OnThisDayHiddenMemoriesLabel: View {
    let memories: OnThisDayHiddenMemories

    public init(memories: OnThisDayHiddenMemories) {
        self.memories = memories
    }

    public var body: some View {
        LabeledContent(OnThisDayText.hiddenMemories) {
            if memories.isUnknown {
                ProgressSpinner()
            } else {
                Text(memories.hiddenPhotos.count, format: .number)
            }
        }
        .onAppear { memories.retryIfUnknown() }
    }
}

/// The account's hidden memories and their individual and bulk restore actions.
public struct OnThisDayHiddenMemoriesView: View {
    private let memories: OnThisDayHiddenMemories
    private let thumbnails: ThumbnailFeedCore?

    public init(memories: OnThisDayHiddenMemories, thumbnails: ThumbnailFeedCore?) {
        self.memories = memories
        self.thumbnails = thumbnails
    }

    public var body: some View {
        List {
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
