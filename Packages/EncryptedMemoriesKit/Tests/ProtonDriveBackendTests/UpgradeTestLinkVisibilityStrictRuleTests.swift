#if ENCRYPTED_MEMORIES_UPGRADE_TEST
    import Testing
    import UploadCore

    @testable import ProtonDriveBackend

    @Suite("Upgrade test link visibility strict role rule")
    struct UpgradeTestLinkVisibilityStrictRuleTests {
        @Test("the synthetic answers prove an uploaded main photo")
        func answersProveARootBackup() {
            let visibility = UpgradeTestBackend.linkVisibility(
                of: ["uploaded", "unlisted"], activeLinkIDs: ["uploaded"])
            #expect(visibility["uploaded"]?.rootCopyAnswer == .activeMain)
            #expect(visibility["unlisted"]?.rootCopyAnswer == .notFinal)
            #expect(visibility["unrequested"] == nil)
        }
    }
#endif
