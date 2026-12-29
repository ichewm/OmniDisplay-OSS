// ODP.swift — OmniDisplay Protocol v0.1 (self-hosted edition)
//
// Control channel (TCP+TLS, JSON Lines, '\n' delimited):
//   C→S {"t":"hello","proto":1,"dev":"...","caps":{"h264":true}}
//   S→C {"t":"welcome","proto":1,"videoPort":N,"videoTicket":"...","w":W,"h":H,"fps":F,"codec":"h264"}
//   C→S {"t":"start"} / {"t":"stop"} / {"t":"keyframe"} / {"t":"releaseInputs"}
//   C→S {"t":"input","kind":"move|down|up|rdown|rup|scroll|p_down|p_move|p_up","x":..,"y":..,"dx":..,"dy":..,"press":bool}
//   S→C {"t":"stats","fps":F,"mbps":M,"frames":N}
//
// Optional resumeID: welcome issues a volatile ID for remembered devices.
// Echo it in hello alongside the full token during automatic reconnection.
// Wi-Fi: the receiver sends videoTicket as its first QUIC datagram before video.
// USB: usbChallenge/usbProof authenticate the Mac against the stored TLS pin.
// Video channel (QUIC datagram, binary fragments, ≤1180B/packet):
//   [0x4F][type][flags][fragIdx u16][fragCnt u16][frameSeq u32][payload...]  (11B header)
//   type: 1=video frame fragment (payload is AVCC bytes)  2=config (SPS/PPS)
//   flags: bit0 = keyframe
//   config: two sets (SPS then PPS), each [u8 count] + count × [u16 length LE][NAL]

import Foundation

enum ODP {

    static let magic: UInt8 = 0x4F
    static let chunkHeaderLen = 11
    static let maxDatagram = 1180 // QUIC datagram safe payload (with the 11B header, payload ≤1169B)
    static let maxPayload = maxDatagram - chunkHeaderLen
    static let maxFragments = 16_384
    static let maxFrameBytes = maxPayload * maxFragments
    static let protoVersion: Int = 1
    // Another channel owns the approval dialog. This response grants no access.
    static let approvalPending = "approvalPending"

    // Optional terminal control message, sent only to authorized connections.
    enum StreamFailure: String {
        case capture, encoder, display
        var message: [String: String] { ["t": "streamError", "reason": rawValue] }
    }

    // ---------- Control messages ----------
    static func jsonLine<T: Encodable>(_ obj: T) -> Data {
        let d = (try? JSONEncoder().encode(obj)) ?? Data("{}".utf8)
        return d + Data("\n".utf8)
    }

    // ---------- Video fragments ----------
    struct ChunkHeader {
        let type: UInt8       // 1 video, 2 config
        let flags: UInt8      // bit0 keyframe
        let fragIdx: UInt16
        let fragCnt: UInt16
        let frameSeq: UInt32
        var isKeyframe: Bool { flags & 1 != 0 }
    }

    static func makeChunks(type: UInt8, keyframe: Bool, frameSeq: UInt32, payload: Data) -> [Data] {
        guard !payload.isEmpty, payload.count <= maxFrameBytes,
              type == 1 || (type == 2 && payload.count <= maxPayload) else { return [] }
        let fragCnt = UInt16((payload.count + maxPayload - 1) / maxPayload)
        var chunks: [Data] = []
        chunks.reserveCapacity(Int(fragCnt))
        var offset = payload.startIndex
        var idx: UInt16 = 0
        while offset < payload.endIndex {
            let end = payload.index(offset, offsetBy: maxPayload, limitedBy: payload.endIndex) ?? payload.endIndex
            var out = Data(capacity: maxDatagram)
            out.append(magic)
            out.append(type)
            out.append(keyframe ? 0x01 : 0x00)
            out.append(withUnsafeBytes(of: idx.littleEndian) { Data($0) })
            out.append(withUnsafeBytes(of: fragCnt.littleEndian) { Data($0) })
            out.append(withUnsafeBytes(of: frameSeq.littleEndian) { Data($0) })
            out.append(payload[offset..<end])
            chunks.append(out)
            offset = end
            idx += 1
        }
        return chunks
    }

    static func parseChunk(_ data: Data) -> (header: ChunkHeader, payload: Data)? {
        guard data.count > chunkHeaderLen, data.count <= maxDatagram, data[data.startIndex] == magic else { return nil }
        let a = [UInt8](data.prefix(chunkHeaderLen))
        let fragIdx = UInt16(a[3]) | (UInt16(a[4]) << 8)
        let fragCnt = UInt16(a[5]) | (UInt16(a[6]) << 8)
        guard fragIdx < fragCnt, fragCnt <= maxFragments, a[2] <= 1,
              a[1] == 1 || (a[1] == 2 && fragCnt == 1) else { return nil }
        let frameSeq = UInt32(a[7]) | (UInt32(a[8]) << 8) | (UInt32(a[9]) << 16) | (UInt32(a[10]) << 24)
        return (ChunkHeader(type: a[1], flags: a[2], fragIdx: fragIdx, fragCnt: fragCnt, frameSeq: frameSeq),
                data.suffix(from: data.startIndex + chunkHeaderLen))
    }

    // ---------- config(SPS/PPS) ----------
    static func makeConfigPayload(sps: [Data], pps: [Data]) -> Data? {
        guard (1...255).contains(sps.count), (1...255).contains(pps.count),
              (sps + pps).allSatisfy({ (1...maxPayload).contains($0.count) }) else { return nil }
        var out = Data()
        func appendSet(_ sets: [Data]) {
            out.append(withUnsafeBytes(of: UInt8(sets.count).littleEndian) { Data($0) })
            for s in sets {
                out.append(withUnsafeBytes(of: UInt16(s.count).littleEndian) { Data($0) })
                out.append(s)
            }
        }
        appendSet(sps)
        appendSet(pps)
        return out.count <= maxPayload ? out : nil
    }

    static func parseConfigPayload(_ payload: Data) -> (sps: [Data], pps: [Data])? {
        var idx = payload.startIndex
        func readByte() -> UInt8? {
            guard idx < payload.endIndex else { return nil }
            let b = payload[idx]; idx = payload.index(after: idx); return b
        }
        func readData() -> Data? {
            guard let l0 = readByte(), let l1 = readByte() else { return nil }
            let len = Int(l0) | (Int(l1) << 8)
            guard len > 0, payload.distance(from: idx, to: payload.endIndex) >= len else { return nil }
            let d = payload[idx..<payload.index(idx, offsetBy: len)]
            idx = payload.index(idx, offsetBy: len)
            return Data(d)
        }
        func readSets() -> [Data]? {
            guard let n = readByte(), n > 0 else { return nil }
            var sets = [Data]()
            for _ in 0..<n { guard let s = readData() else { return nil }; sets.append(s) }
            return sets
        }
        guard let sps = readSets(), let pps = readSets(), idx == payload.endIndex else { return nil }
        return (sps, pps)
    }
}
