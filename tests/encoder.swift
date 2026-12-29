import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
func nalTypes(_ data: Data) -> [Int] {
    let b = [UInt8](data)
    var i = 0, types = [Int]()
    while i + 4 < b.count {
        let size = b[i..<(i+4)].reduce(0) { ($0 << 8) | Int($1) }
        guard size > 0, i + 4 + size <= b.count else { break }
        types.append(Int(b[i + 4] & 31))
        i += size + 4
    }
    return types
}
var p: CVPixelBuffer?
let status = CVPixelBufferCreate(nil, 1024, 768, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,[kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
guard status == 0, let img = p else { fatalError("pixel buffer") }
CVPixelBufferLockBaseAddress(img, [])
for n in 0..<CVPixelBufferGetPlaneCount(img) {
    memset(CVPixelBufferGetBaseAddressOfPlane(img,n), n == 0 ? 80 : 128, CVPixelBufferGetBytesPerRowOfPlane(img,n)*CVPixelBufferGetHeightOfPlane(img,n))
}
CVPixelBufferUnlockBaseAddress(img, [])
for attempt in 1...3 {
    let enc = VideoEncoder()
    let sem = DispatchSemaphore(value:0)
    var configs = 0
    var sequence: UInt32 = 0
    enc.onConfig = { _,_ in configs += 1 }
    enc.onFrame = { frame in
        sequence += 1
        precondition(frame.seq == sequence)
        if frame.seq == 1 || frame.seq >= 6 {
            print("run", attempt, "seq",frame.seq, "isKey",frame.keyframe,"NALs",nalTypes(frame.data),"total configs",configs)
        }
        if [1, 7, 8].contains(frame.seq) {
            precondition(frame.keyframe && nalTypes(frame.data).contains(5), "missing IDR")
            precondition(configs >= (frame.seq == 1 ? 1 : Int(frame.seq) - 5), "missing SPS/PPS")
        }
        sem.signal()
    }
    try enc.start(width:1024,height:768,fps:60,bitrate:12000000)
    for i in 0..<6 { enc.encode(img, pts:CMTime(value:Int64(i),timescale:60)) }
    for _ in 0..<6 { guard sem.wait(timeout:.now()+2) == .success else { fatalError("encoder timeout") } }
    enc.forceKeyframeNow()
    guard sem.wait(timeout:.now()+2) == .success else { fatalError("replay timeout") }
    enc.forceKeyframe()
    enc.forceKeyframeNow()
    guard sem.wait(timeout:.now()+2) == .success else { fatalError("control timeout") }
    enc.stop()
    precondition(sequence == 8)
}
