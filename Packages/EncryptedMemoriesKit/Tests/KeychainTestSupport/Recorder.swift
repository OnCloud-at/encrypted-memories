import Foundation

/// The values that a test double records, safe to append from any thread.
public final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Value] = []

    public init() {}

    public var values: [Value] { lock.withLock { stored } }
    public var count: Int { lock.withLock { stored.count } }
    public func append(_ value: Value) { lock.withLock { stored.append(value) } }
}
