extension LibraryNetworkState {
    package var permitsAutomaticModelTransfer: Bool {
        isDetermined && isReachable && !isConstrained && !isExpensive
    }
}
