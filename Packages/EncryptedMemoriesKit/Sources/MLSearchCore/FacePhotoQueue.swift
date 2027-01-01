import PhotosCore

/// Two fixed prefixes share the same photo budget. Additions and arrivals wait behind an admitted prefix.
struct FacePhotoQueue {
    enum Hold { case parked, missed, failed, later }
    struct Slot {
        let uid: PhotoUID
        let retry: Bool
    }

    private struct Rest {
        let until: ContinuousClock.Instant
        var photos: [PhotoUID]
    }

    private struct Round {
        var due: ArraySlice<PhotoUID> = []
        var skipped: [PhotoUID] = []
        var errors: [PhotoUID] = []

        mutating func retain(_ library: Set<PhotoUID>) {
            due.removeAll { !library.contains($0) }
            skipped.removeAll { !library.contains($0) }
            errors.removeAll { !library.contains($0) }
        }

        mutating func retire(_ uid: PhotoUID, hold: Hold?) {
            due.removeFirst()
            switch hold {
            case .failed: errors.append(uid)
            case .missed, .later: skipped.append(uid)
            case .parked, nil: break
            }
        }
    }

    private var fresh = Round()
    private var retry = Round()
    private var preferRetry = false
    private var pending: ArraySlice<PhotoUID> = []
    private var additions: [PhotoUID] = []
    private var held: [PhotoUID: Hold] = [:]
    private var rests: [Rest] = []
    private(set) var library: Set<PhotoUID> = []
    let delay: Duration
    let errorDelay: Duration

    init(delay: Duration, retryDelay: Duration) {
        self.delay = max(.seconds(1), delay)
        errorDelay = max(self.delay, retryDelay)
    }

    var remaining: Int { fresh.due.count + pending.count + additions.count + retry.due.count }
    var deferred: Int { held.count - retry.due.count }
    var nextCheck: ContinuousClock.Instant? { rests.last?.until }

    mutating func prepare(_ photos: [PhotoUID], now: ContinuousClock.Instant) {
        let current = Set(photos)
        if !library.isSubset(of: current) {
            fresh.retain(current)
            retry.retain(current)
            pending.removeAll { !current.contains($0) }
            held = held.filter { current.contains($0.key) }
            for i in rests.indices { rests[i].photos.removeAll { !current.contains($0) } }
            rests.removeAll { $0.photos.isEmpty }
        }
        library = current
        if photos.count == current.count, held.isEmpty, pending.isEmpty, fresh.due.isEmpty {
            pending = photos[...]
            additions = []
        } else {
            var unseen = current.subtracting(held.keys)
            unseen.subtract(fresh.due)
            unseen.subtract(pending)
            additions = photos.filter { unseen.remove($0) != nil }
        }
        finish(now)
    }

    mutating func fill(
        at now: ContinuousClock.Instant, previews: FacePreviewInputs,
        current: (ArraySlice<PhotoUID>) throws -> Set<PhotoUID>
    ) rethrows {
        if fresh.due.isEmpty, !pending.isEmpty {
            let page = pending.prefix(SQLiteFaceStore.photosPerRemoval)
            let done = try current(page)
            fresh.due = page.filter { !done.contains($0) }[...]
            pending.removeFirst(page.count)
        }
        guard retry.due.isEmpty else { return }
        while let rest = rests.last, rest.until <= now {
            retry.due.append(contentsOf: rest.photos)
            rests.removeLast()
        }
        for uid in previews.takeArrivals() where held[uid] == .parked && previews.changed(uid) {
            held[uid] = .later
            retry.due.append(uid)
        }
    }

    /// Borrow an unused slot and carry the other side's turn across a one-photo lease.
    func slots(_ limit: Int) -> [Slot] {
        var first = fresh.due
        var second = retry.due
        var recheck = preferRetry
        var result: [Slot] = []
        while result.count < limit, !first.isEmpty || !second.isEmpty {
            let useRetry = first.isEmpty || (recheck && !second.isEmpty)
            result.append(Slot(uid: useRetry ? second.removeFirst() : first.removeFirst(), retry: useRetry))
            recheck = !useRetry
        }
        return result
    }

    mutating func retire(_ slot: Slot, hold: Hold?) {
        let uid = slot.uid
        let next: Hold? = hold == .missed && held[uid] == .missed ? .parked : hold
        held[uid] = next
        if slot.retry {
            retry.retire(uid, hold: next)
        } else {
            fresh.retire(uid, hold: next)
        }
        preferRetry = !slot.retry
    }

    /// A slow prefix gets its full rest, even when other work became due while it was running.
    mutating func finish(_ now: ContinuousClock.Instant) {
        if fresh.due.isEmpty, pending.isEmpty {
            rest(fresh, now)
            fresh = Round()
            pending = additions[...]
            additions = []
        }
        if retry.due.isEmpty {
            rest(retry, now)
            retry = Round()
        }
    }

    private mutating func rest(_ round: Round, _ now: ContinuousClock.Instant) {
        guard !round.skipped.isEmpty || !round.errors.isEmpty else { return }
        if !round.skipped.isEmpty { rests.append(Rest(until: now + delay, photos: round.skipped)) }
        if !round.errors.isEmpty { rests.append(Rest(until: now + errorDelay, photos: round.errors)) }
        rests.sort { $0.until > $1.until }
    }
}
