import CoreGraphics
import Foundation
import VideoToolbox

/// Submit one SDK access unit at a time and close on the same serial queue.
/// Outputs run on VideoToolbox threads. Never synchronously call back into the submit queue.
final class VideoDecoder {
    private let onPixel: (CVPixelBuffer) -> Void
    private let onError: (String) -> Void
    private var sps: Data?
    private var pps: Data?
    private var session: H264Session?
    private var waitingForIDR = false
    private var closed = false

    init(onPixel: @escaping (CVPixelBuffer) -> Void, onError: @escaping (String) -> Void) {
        self.onPixel = onPixel
        self.onError = onError
    }

    convenience init(onFrame: @escaping (CGImage) -> Void, onError: @escaping (String) -> Void) {
        self.init(onPixel: { pixels in
            var image: CGImage?
            let status = VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
            guard status == noErr, let image else {
                onError("转换视频画面失败 (OSStatus \(status))")
                return
            }
            onFrame(image)
        }, onError: onError)
    }

    /// Read on the submit queue with an active stream.
    var usingHardwareDecoder: Bool? { session?.usingHardwareDecoder }

    func consume(_ packet: Data) {
        guard !closed else { return }
        do {
            let unit = try AccessUnit(packet)
            if let next = unit.sps, sps != next {
                sps = next
                session = nil
            }
            if let next = unit.pps, pps != next {
                pps = next
                session = nil
            }
            guard unit.hasPicture else { return }
            if session?.failed == true {
                session = nil
                waitingForIDR = true
            }
            if session == nil {
                guard unit.hasIDR, let sps, let pps else {
                    if !waitingForIDR {
                        waitingForIDR = true
                        onError("等待 H.264 参数集和关键帧")
                    }
                    return
                }
                session = try H264Session(sps: sps, pps: pps, onPixel: onPixel, onError: onError)
                waitingForIDR = false
            }
            try session?.decode(packet, unit: unit)
        } catch {
            // Lost reference frames make subsequent P-frames unreliable.
            session = nil
            waitingForIDR = true
            onError(error.localizedDescription)
        }
    }

    // Invalidate all outstanding pictures and resume only at the next IDR.
    func resetForUnlock() {
        session = nil
        waitingForIDR = true
    }

    func close() {
        closed = true
        session = nil
        sps = nil
        pps = nil
    }
}

private struct VideoFailure: LocalizedError {
    let errorDescription: String?

    init(_ reason: String, _ status: OSStatus? = nil) {
        errorDescription = status.map { "\(reason) (OSStatus \($0))" } ?? reason
    }
}

private struct AccessUnit {
    var sps: Data?
    var pps: Data?
    var hasPicture = false
    var hasIDR = false
    private var ranges: [Range<Int>] = []
    private(set) var avccSize = 0

    init(_ packet: Data) throws {
        try packet.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var start: Int?
            var zeros = 0
            for i in bytes.indices {
                if bytes[i] == 0 {
                    zeros += 1
                    continue
                }
                if bytes[i] == 1 && zeros >= 2 {
                    // The zeros include both 3/4-byte start codes and Annex B padding.
                    if let start {
                        try append(bytes, start..<(i - zeros))
                    }
                    start = i + 1
                } else if start == nil {
                    throw VideoFailure("H.264 数据缺少 Annex B 起始码")
                }
                zeros = 0
            }
            guard let start else { throw VideoFailure("空的 H.264 数据包") }
            try append(bytes, start..<(bytes.count - zeros))
        }
    }

    private mutating func append(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) throws {
        guard !range.isEmpty, let base = bytes.baseAddress else {
            throw VideoFailure("空的 H.264 NAL 单元")
        }
        let header = bytes[range.lowerBound]
        let type = header & 0x1f
        guard header & 0x80 == 0, (1...23).contains(type) else {
            throw VideoFailure("H.264 NAL 头无效")
        }
        let pointer = base.advanced(by: range.lowerBound)
        if type == 7 || type == 8 {
            guard range.count >= (type == 7 ? 4 : 2), UInt16(exactly: range.count) != nil else {
                throw VideoFailure("H.264 参数集长度无效")
            }
            let parameter = Data(bytes: pointer, count: range.count)
            if type == 7 { sps = parameter } else { pps = parameter }
            return
        }
        guard UInt32(exactly: range.count) != nil, avccSize <= Int.max - 4 - range.count else {
            throw VideoFailure("H.264 NAL 单元过长")
        }
        if (1...5).contains(type) { hasPicture = true }
        if type == 5 { hasIDR = true }
        avccSize += 4 + range.count
        ranges.append(range)
    }

    /// Copy directly into Core Media storage so asynchronous decoding owns all of its input.
    func makeBlock(_ packet: Data) throws -> CMBlockBuffer {
        var buffer: CMBlockBuffer?
        let created = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avccSize, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: avccSize,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &buffer)
        guard created == noErr, let buffer else {
            throw VideoFailure("分配视频帧缓冲区失败", created)
        }
        var base: UnsafeMutablePointer<Int8>?
        var contiguous = 0
        let status = CMBlockBufferGetDataPointer(buffer, atOffset: 0, lengthAtOffsetOut: &contiguous,
                                                 totalLengthOut: nil, dataPointerOut: &base)
        guard status == noErr, let base, contiguous >= avccSize else {
            throw VideoFailure("获取视频帧内存失败", status)
        }
        packet.withUnsafeBytes { bytes in
            var destination = UnsafeMutableRawPointer(base)
            for range in ranges {
                withUnsafeBytes(of: UInt32(range.count).bigEndian) { length in
                    destination.copyMemory(from: length.baseAddress!, byteCount: 4)
                }
                destination += 4
                destination.copyMemory(from: bytes.baseAddress! + range.lowerBound, byteCount: range.count)
                destination += range.count
            }
        }
        return buffer
    }
}

private final class H264Session {
    private let format: CMVideoFormatDescription
    private let decoder: VTDecompressionSession
    private let output: Output

    init(sps: Data, pps: Data, onPixel: @escaping (CVPixelBuffer) -> Void, onError: @escaping (String) -> Void) throws {
        var description: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                // Both sets were validated as nonempty, and the pointers live through this call.
                let pointers = [spsBytes.bindMemory(to: UInt8.self).baseAddress!,
                                ppsBytes.bindMemory(to: UInt8.self).baseAddress!]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else {
            throw VideoFailure("解析 H.264 参数集失败", status)
        }
        var session: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(
            allocator: nil, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        guard created == noErr, let session else {
            throw VideoFailure("创建视频解码器失败", created)
        }
        format = description
        decoder = session
        output = Output(onPixel: onPixel, onError: onError)
    }

    deinit {
        let status = VTDecompressionSessionWaitForAsynchronousFrames(decoder)
        VTDecompressionSessionInvalidate(decoder)
        if status != noErr { output.onError("等待视频解码完成失败 (OSStatus \(status))") }
    }

    var usingHardwareDecoder: Bool? {
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) { result in
            VTSessionCopyProperty(decoder, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                  allocator: nil, valueOut: result)
        }
        return status == noErr ? value as? Bool : nil
    }

    var failed: Bool { output.failed }

    private final class Output {
        let onPixel: (CVPixelBuffer) -> Void
        let onError: (String) -> Void
        // Bound latency and memory under load without dropping reference frames.
        let slots = DispatchSemaphore(value: 4)
        private let lock = NSLock()
        private var broken = false

        init(onPixel: @escaping (CVPixelBuffer) -> Void, onError: @escaping (String) -> Void) {
            self.onPixel = onPixel
            self.onError = onError
        }

        var failed: Bool { lock.withLock { broken } }

        func complete(_ status: OSStatus, _ pixels: CVPixelBuffer?) {
            defer { slots.signal() }
            guard status == noErr, let pixels else {
                let notify = lock.withLock {
                    defer { broken = true }
                    return !broken
                }
                if notify { onError("解码 H.264 帧失败 (OSStatus \(status))") }
                return
            }
            if !failed { onPixel(pixels) }
        }
    }

    func decode(_ packet: Data, unit: AccessUnit) throws {
        let sample = try makeSample(packet, unit: unit)
        output.slots.wait()
        // Keep temporal processing off for the low-latency screen stream.
        let status = VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil
        ) { [output] result, _, pixels, _, _ in
            output.complete(result, pixels)
        }
        if status != noErr {
            // VideoToolbox guarantees no callback when submission fails.
            output.slots.signal()
            throw VideoFailure("提交 H.264 帧失败", status)
        }
    }

    private func makeSample(_ packet: Data, unit: AccessUnit) throws -> CMSampleBuffer {
        let buffer = try unit.makeBlock(packet)
        var size = unit.avccSize
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: buffer, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample)
        guard status == noErr, let sample else { throw VideoFailure("封装 H.264 帧失败", status) }
        return sample
    }
}
