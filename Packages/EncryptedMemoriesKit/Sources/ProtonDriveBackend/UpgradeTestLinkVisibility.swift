#if ENCRYPTED_MEMORIES_UPGRADE_TEST
    import PhotosCore

    // This query became part of the backend contract after v1.0.5.
    extension UpgradeTestBackend {
        func linkVisibility(of linkIDs: [String]) async throws -> [String: RemoteLinkVisibility] {
            Self.linkVisibility(of: linkIDs, activeLinkIDs: Set(try await links().map(\.id)))
        }

        /// The server lists only committed main photos. A link absent from that list has no confirmed state.
        static func linkVisibility(of linkIDs: [String], activeLinkIDs: Set<String>) -> [String: RemoteLinkVisibility] {
            Dictionary(
                uniqueKeysWithValues: linkIDs.map { linkID in
                    let isActive = activeLinkIDs.contains(linkID)
                    return (
                        linkID,
                        RemoteLinkVisibility(
                            isActive: isActive, mainPhotoLinkID: nil, hasExplicitState: isActive,
                            hasExplicitPhotoState: true)
                    )
                })
        }
    }
#endif
