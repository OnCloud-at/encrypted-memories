public enum PhotoDeletionPolicy {
    public static func allows(_ uids: Set<PhotoUID>, shown: (PhotoUID) -> Bool) -> Bool {
        !uids.isEmpty && uids.allSatisfy(shown)
    }
}
