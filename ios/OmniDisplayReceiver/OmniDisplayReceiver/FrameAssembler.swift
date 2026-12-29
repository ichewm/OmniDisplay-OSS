import Foundation

/// Owned by the session queue. Keep only incomplete frames that could still
/// advance playback. Each fragment is stored once, even when received twice.
final class FrameAssembler {
    enum Result {
        case pending, duplicate, invalid, overflow
        case complete(Data)
    }

    private final class Frame {
        let keyframe: Bool
        let began: ContinuousClock.Instant
        var parts: [Data?]
        var missing: Int
        var bytes = 0

        init(_ header: ODP.ChunkHeader, now: ContinuousClock.Instant) {
            keyframe = header.isKeyframe
            began = now
            missing = Int(header.fragCnt)
            parts = Array(repeating: nil, count: missing)
        }
    }

    private var frames: [UInt32: Frame] = [:]
    private(set) var bufferedBytes = 0
    var isEmpty: Bool { frames.isEmpty }

    func reset() {
        frames.removeAll(keepingCapacity: true)
        bufferedBytes = 0
    }

    // Serial numbers wrap through zero. Half the UInt32 range is ambiguous.
    static func follows(_ seq: UInt32, _ previous: UInt32) -> Bool {
        (1...UInt32.max / 2).contains(seq &- previous)
    }

    func stalled(at now: ContinuousClock.Instant) -> Bool {
        frames.values.contains { now - $0.began >= .seconds(1) }
    }

    func append(_ header: ODP.ChunkHeader, payload: Data, now: ContinuousClock.Instant = .now) -> Result {
        let seq = header.frameSeq
        guard header.type == 1, header.fragIdx < header.fragCnt,
              header.fragCnt <= ODP.maxFragments, !payload.isEmpty,
              payload.count <= ODP.maxPayload else { return .invalid }
        let frame: Frame
        if let partial = frames[seq] {
            guard partial.parts.count == Int(header.fragCnt),
                  partial.keyframe == header.isKeyframe else { return .invalid }
            frame = partial
        } else if header.fragCnt == 1 {
            discardThrough(seq)
            return .complete(payload)
        } else {
            guard frames.count < 8 else { return .overflow }
            frame = Frame(header, now: now)
            frames[seq] = frame
        }

        let index = Int(header.fragIdx)
        guard frame.parts[index] == nil else { return .duplicate }
        guard bufferedBytes + payload.count <= 2 * ODP.maxFrameBytes else { return .overflow }
        frame.parts[index] = payload
        frame.bytes += payload.count
        bufferedBytes += payload.count
        frame.missing -= 1
        guard frame.missing == 0 else { return .pending }

        discardThrough(seq)
        var data = Data(capacity: frame.bytes)
        for part in frame.parts {
            guard let part else { return .invalid }
            data.append(part)
        }
        return .complete(data)
    }

    private func discardThrough(_ seq: UInt32) {
        for id in frames.keys where !Self.follows(id, seq) {
            bufferedBytes -= frames.removeValue(forKey: id)?.bytes ?? 0
        }
    }
}
