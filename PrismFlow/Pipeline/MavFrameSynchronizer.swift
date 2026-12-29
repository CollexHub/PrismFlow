import CoreMedia
import Foundation

public struct MavFrameSyncOptions: Sendable {
    public enum Missing: Sendable {
        case drop, fail, useLatest
        /// On timeout, switch to another host recipe. All its inputs must still be available.
        case fallback(MavRenderRecipe)
    }

    public var tolerance: TimeInterval
    public var maximumAge: TimeInterval
    public var maximumWait: TimeInterval
    public var capacity: Int
    public var sameFrameInputs: Set<String>
    public var missing: Missing

    public init(tolerance: TimeInterval = 0.022, maximumAge: TimeInterval = 0.1,
                maximumWait: TimeInterval = 0.025, capacity: Int = 6,
                sameFrameInputs: Set<String> = [], missing: Missing = .drop) {
        self.tolerance = tolerance
        self.maximumAge = maximumAge
        self.maximumWait = maximumWait
        self.capacity = capacity
        self.sameFrameInputs = sameFrameInputs
        self.missing = missing
    }
}

public struct MavFrameMatch: Sendable {
    public enum Reason: Sendable { case primary, sameFrame, nearest, latest, explicit }
    public let frameID: UInt64
    public let timestamp: CMTime?
    /// Auxiliary presentation time minus the primary presentation time, in seconds.
    public let delta: TimeInterval?
    public let reason: Reason
}

/// Accessed only on the session's serial queue. One 24 fps auxiliary frame may serve multiple 30 fps primary frames.
struct MavFrameSynchronizer {
    struct Sample {
        let id: UInt64
        let frame: MavImageFrame
        var pts: CMTime? { frame.timestamp.flatMap { $0.isNumeric ? $0 : nil } }

        func match(_ reason: MavFrameMatch.Reason, to primary: Sample) -> MavFrameMatch {
            let delta = pts.flatMap { time in primary.pts.map { CMTimeSubtract(time, $0).seconds } }
            return .init(frameID: id, timestamp: frame.timestamp, delta: delta, reason: reason)
        }
    }

    let options: MavFrameSyncOptions
    private var inputs: [String: [Sample]] = [:]
    private var last: (id: UInt64, pts: CMTime?)?

    init(_ options: MavFrameSyncOptions) throws {
        guard options.capacity > 0, options.capacity <= 256,
              [options.tolerance, options.maximumAge, options.maximumWait].allSatisfy({ $0.isFinite && $0 >= 0 }),
              options.maximumWait <= 60 else { throw MavError.render("Invalid synchronization queue capacity or time range.") }
        self.options = options
    }

    mutating func retain(_ names: Set<String>) {
        inputs = inputs.filter { names.contains($0.key) }
    }

    mutating func reset() {
        inputs.removeAll()
        last = nil
    }

    mutating func remember(_ sample: Sample, as name: String) -> Bool {
        let byID = options.sameFrameInputs.contains(name)
        guard byID || sample.pts != nil else { return false }
        var list = inputs[name] ?? []
        guard !list.contains(where: { $0.id == sample.id || (!byID && $0.pts == sample.pts) }) else { return false }
        let index = list.firstIndex {
            if byID { return $0.id > sample.id }
            guard let a = $0.pts, let b = sample.pts else { return false }
            return CMTimeCompare(a, b) > 0
        } ?? list.count
        list.insert(sample, at: index)
        if list.count > options.capacity { list.removeFirst() }
        inputs[name] = list
        return list.contains { $0.id == sample.id }
    }

    mutating func advance(_ sample: Sample) -> Bool {
        if let last {
            guard last.id != sample.id else { return false }
            if let a = sample.pts, let b = last.pts, CMTimeCompare(a, b) <= 0 { return false }
        }
        last = (sample.id, sample.pts)
        return true
    }

    func find(_ name: String, for primary: Sample, allowLatest: Bool) -> (Sample, MavFrameMatch)? {
        guard let list = inputs[name] else { return nil }
        if options.sameFrameInputs.contains(name) {
            guard let sample = list.first(where: { $0.id == primary.id }) else { return nil }
            return (sample, sample.match(.sameFrame, to: primary))
        }
        var best: (Sample, MavFrameMatch)?
        for sample in list {
            let match = sample.match(.nearest, to: primary)
            guard let dt = match.delta, dt.isFinite, dt >= -options.maximumAge else { continue }
            if abs(dt) <= options.tolerance && abs(dt) < abs(best?.1.delta ?? .infinity) {
                best = (sample, match)
            }
        }
        if best == nil && allowLatest {
            for sample in list.reversed() {
                let match = sample.match(.latest, to: primary)
                if let dt = match.delta, dt <= 0 && dt >= -options.maximumAge { return (sample, match) }
            }
        }
        return best
    }
}
