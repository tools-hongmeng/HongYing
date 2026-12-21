import Foundation
import VideoToolbox
import AVFoundation

func validate(_ status: OSStatus, _ op: String) {
    if status != noErr {
        print("\(op) failed: \(status)")
        exit(1)
    }
}
func verifyVideo(_ width: Int, _ height: Int, count: Int) {
    var encoder: VTCompressionSession?
    validate(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &encoder), "encoder create")
    let enc = encoder!
    defer {VTCompressionSessionInvalidate(enc)}
    validate(VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue), "real time")
    validate(VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse), "no reordering")
    validate(VTCompressionSessionPrepareToEncodeFrames(enc), "prepare")
    var samples: [CMSampleBuffer] = []
    let period = CMTime(value: 1, timescale: 30)
    let lock = NSLock()
    for i in 0..<count {
        var pixel: CVPixelBuffer?
        validate(CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_32BGRA,nil,&pixel), "pixel buffer")
        let img = pixel!
        validate(CVPixelBufferLockBaseAddress(img,[]), "lock")
        let stride = CVPixelBufferGetBytesPerRow(img)
        let base = CVPixelBufferGetBaseAddress(img)!
        for y in 0..<height {
            let shade = ((y/48 + i) % 2 == 0) ? Int32(36) : Int32(216)
            memset(base.advanced(by: y*stride), shade, width*4)
        }
        validate(CVPixelBufferUnlockBaseAddress(img,[]), "unlock")
        validate(VTCompressionSessionEncodeFrame(enc, imageBuffer: img, presentationTimeStamp: CMTime(value:Int64(i),timescale:30), duration:period, frameProperties:nil, infoFlagsOut:nil) { status, flags, sample in
            validate(status, "encode callback")
            if let s = sample { lock.lock(); samples.append(s); lock.unlock() }
        }, "encode")
    }
    validate(VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp:.invalid), "complete encode")
    precondition(samples.count == count)
    let fmt = CMSampleBufferGetFormatDescription(samples[0])!
    var parameters: [Data] = []
    for idx in 0..<2 {
        var p: UnsafePointer<UInt8>?
        var n = 0
        var headerSize: Int32 = 0
        validate(CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: idx, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &headerSize), "H.264 header")
        precondition(headerSize == 4)
        parameters.append(Data(bytes: p!, count: n))
    }
    func annexB(_ units: [Data]) -> Data {
        var packet = Data([88,99])
        for (index, nal) in units.enumerated() {
            packet.append(contentsOf: index % 2 == 0 ? [0,0,1] : [0,0,0,1])
            packet.append(nal)
        }
        packet.append(contentsOf: [0,0])
        return packet.dropFirst(2)
    }
    func frame(_ sample: CMSampleBuffer) -> [Data] {
        let block = CMSampleBufferGetDataBuffer(sample)!
        let length = CMBlockBufferGetDataLength(block)
        var bytes = Data(count:length)
        validate(bytes.withUnsafeMutableBytes { raw in CMBlockBufferCopyDataBytes(block, atOffset:0, dataLength:length, destination:raw.baseAddress!) }, "block")
        var result:[Data] = []
        var i = 0
        while i < length {
            let n = bytes[i..<(i+4)].reduce(0){ $0 * 256 + Int($1) }
            i += 4
            result.append(bytes[i..<(i+n)])
            i += n
        }
        return result
    }
    let baseCount = decoded.count
    let expectedErrors = errors.count
    let start = DispatchTime.now().uptimeNanoseconds
    for (idx, sample) in samples.enumerated() {
        let content = frame(sample)
        if idx == 0 {
            if height > 1500 {
                decoder.consume(annexB(parameters + content))
            } else {
                for parameter in parameters { decoder.consume(annexB([parameter])) }
                decoder.consume(annexB(content))
            }
        } else if idx == 2 {
            decoder.consume(annexB(parameters + content))
        } else {
            decoder.consume(annexB(content))
        }
        precondition(ready.wait(timeout: .now() + 2) == .success)
        precondition(errors.count == expectedErrors)
        precondition(decoded.count == baseCount + idx + 1)
        precondition(decoded.last!.width == width && decoded.last!.height == height)
        let expected = idx % 2 == 0 ? 36 : 216
        precondition(abs(decoded.last!.shade - expected) < 20, "pixel mismatch")
    }
    let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    print("decode \(width)x\(height) expected=\(count) actual=\(decoded.count - baseCount) mean roundtrip \(String(format:"%.2f",ms / Double(count)))ms")
    let first = frame(samples[0])
    let second = frame(samples[1])
    decoder.consume(Data([0,0,0,1,0x89]))
    decoder.consume(annexB(second))
    precondition(errors.count == expectedErrors + 1)
    precondition(decoded.count == baseCount + count)
    decoder.consume(annexB(first))
    precondition(ready.wait(timeout: .now() + 2) == .success)
    precondition(decoded.count == baseCount + count + 1)
    print("IDR recovery without repeated parameters OK")
}
var decoded: [(width: Int, height: Int, shade: Int)] = []
var errors: [String] = []
let ready = DispatchSemaphore(value: 0)
let decoder = VideoDecoder(onFrame: { image in
    let pixel = image.cropping(to: CGRect(x: 16, y: 16, width: 1, height: 1))!
    let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    decoded.append((image.width, image.height, Int(context.data!.load(as: UInt8.self))))
    ready.signal()
}, onError: { message in
    errors.append(message)
    print("diagnostic: \(message)")
})
for invalid in [Data(), Data([0,0,1]), Data([0,0,0,1,0,0,1]), Data([0xff,0x89]), Data([0,0,1,0x67]), Data([0,0,1,0x68]), Data([0,0,1,0x67]) + Data(repeating:2,count:65535)] {
    let before = errors.count
    decoder.consume(invalid)
    precondition(errors.count == before + 1 && decoded.isEmpty)
}
verifyVideo(660,1116,count:30)
decoded.removeAll()
verifyVideo(1320,2232,count:30)
decoded.removeAll()
verifyVideo(1116,660,count:30)
let errorCount = errors.count
decoder.close()
decoder.close()
decoder.consume(Data())
precondition(errorCount == errors.count)
print("ALL PASS")
