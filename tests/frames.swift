// This file runs against the receiver's actual datagram parser and assembly buffer.
import Foundation

func checkFragments() {
    let buffer = FrameAssembler()
    let now = ContinuousClock.now
    let original = Data((0..<4800).map { UInt8(truncatingIfNeeded: $0) })
    let chunks = ODP.makeChunks(type: 1, keyframe: true, frameSeq: 17, payload: original)
    func receive(_ data: Data) -> FrameAssembler.Result {
        let part = ODP.parseChunk(data)!
        return buffer.append(part.header, payload: part.payload, now: now)
    }
    for chunk in chunks.dropFirst().reversed() {
        guard case .pending = receive(chunk), case .duplicate = receive(chunk) else {
            fatalError("duplicate fragment advanced the frame")
        }
    }
    precondition(!buffer.stalled(at: now) && buffer.stalled(at: now + .seconds(1)))
    var conflict = chunks[0]
    conflict[2] = 0
    guard case .invalid = receive(conflict) else { fatalError("keyframe flag mismatch") }
    conflict = chunks[0]
    conflict[5] += 1
    guard case .invalid = receive(conflict) else { fatalError("fragment count mismatch") }
    guard case .complete(let frame) = receive(chunks[0]) else { fatalError("ordered assembly") }
    precondition(frame == original && buffer.isEmpty && buffer.bufferedBytes == 0)
    for index in [0, 1, 2, 3, 6] {
        var bad = chunks[0]
        bad[index] = 255
        precondition(ODP.parseChunk(bad) == nil)
    }
    precondition(ODP.parseChunk(chunks[0].prefix(11)) == nil)
    precondition(ODP.parseChunk(chunks[0] + Data([0])) == nil)
    precondition(ODP.makeChunks(type: 1, keyframe: false, frameSeq: 0, payload: Data()).isEmpty)
    for n: UInt32 in 1...9 {
        let part = ODP.makeChunks(type: 1, keyframe: false, frameSeq: n, payload: original)[0]
        let result = receive(part)
        if n == 9 {
            guard case .overflow = result else { fatalError("unbounded partial frames") }
        } else if case .pending = result { continue } else { fatalError("unexpected rejection") }
    }
    precondition(buffer.bufferedBytes == 8 * ODP.maxPayload)
    let single = ODP.makeChunks(type: 1, keyframe: true, frameSeq: 10, payload: Data([42]))[0]
    guard case .complete = receive(single) else { fatalError("newer keyframe") }
    precondition(buffer.isEmpty && buffer.bufferedBytes == 0)
    precondition(FrameAssembler.follows(0, .max) && FrameAssembler.follows(1, 0))
    precondition(!FrameAssembler.follows(.max, 0) && !FrameAssembler.follows(0, 0))
    let config = ODP.makeConfigPayload(sps: [Data([7])], pps: [Data([8])])!
    precondition(ODP.parseConfigPayload(config)?.pps == [Data([8])])
    precondition(ODP.parseConfigPayload(config.dropLast()) == nil)
    precondition(ODP.parseConfigPayload(config + Data([0])) == nil)
    precondition(ODP.makeConfigPayload(sps: [], pps: []) == nil)
    precondition(ODP.makeConfigPayload(sps: [Data(count: 65536)], pps: [Data([8])]) == nil)
}
checkFragments()
print("  ✅ bounded frame assembly, ordering, duplicates, invalid headers, config and sequence wrap")
