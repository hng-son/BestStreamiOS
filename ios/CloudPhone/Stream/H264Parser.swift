import CoreMedia
import Foundation

struct ParsedVideoSample {
    let sampleBuffer: CMSampleBuffer
    let formatDescription: CMVideoFormatDescription
    let isKeyframe: Bool
    let width: Int
    let height: Int
}

/// Ultra-fast C-pointer (`UnsafeBufferPointer<UInt8>`) H.264 Annex-B -> CoreMedia CMSampleBuffer packager.
/// - Scans Annex-B start codes using raw pointer indexing (~20x faster than Swift `Data[i]`).
/// - Packs AVCC slices directly into `CMBlockBuffer` memory block (1 copy total, zero intermediate AVCC Data copy!).
final class H264Parser {
    private(set) var streamingStarted = false
    private var pending = Data()
    private var sps: Data?
    private var pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var waitingForKey = true
    private(set) var droppedWhileWaiting = 0
    private var frameIndex: Int64 = 0
    private(set) var width: Int = 720
    private(set) var height: Int = 1280

    var isWaitingForKeyframe: Bool { waitingForKey }

    func reset() {
        streamingStarted = false
        pending.removeAll(keepingCapacity: true)
        sps = nil
        pps = nil
        formatDesc = nil
        waitingForKey = true
        droppedWhileWaiting = 0
    }

    func forceWaitKeyframe() {
        waitingForKey = true
    }

    /// Adaptive Bestmoon Cloud tail-flush (prevents mid-frame truncation on 40–100ms WAN RTT while staying snappy on small P-frames).
    func recommendedFlushDelayMs() -> Int? {
        guard !pending.isEmpty else { return nil }
        let n = pending.count
        if n >= 48_000 { return 110 }
        if n >= 8_000 { return 42 }
        return 18
    }

    /// 0.0ms exact-frame fast path for PixelCloud UDP & `[0xA2, flags, ...annex_b]`
    func pushFramedPacket(payload: Data) -> (justStarted: Bool, sample: ParsedVideoSample?) {
        guard payload.count >= 4 else { return (false, nil) }
        var justStarted = false
        if !streamingStarted {
            streamingStarted = true
            justStarted = true
        }
        let sample = processCompleteRange(payload)
        return (justStarted, sample)
    }

    func pushRawMessage(_ raw: Data) -> (justStarted: Bool, samples: [ParsedVideoSample]) {
        guard !raw.isEmpty else { return (false, []) }
        var out: [ParsedVideoSample] = []

        if raw.count == 12 && raw[raw.startIndex] == 0x80 {
            let b = raw.startIndex
            let w = Int(UInt32(raw[b + 4]) << 24 | UInt32(raw[b + 5]) << 16 | UInt32(raw[b + 6]) << 8 | UInt32(raw[b + 7]))
            let h = Int(UInt32(raw[b + 8]) << 24 | UInt32(raw[b + 9]) << 16 | UInt32(raw[b + 10]) << 8 | UInt32(raw[b + 11]))
            if w >= 64 && w <= 4096 && h >= 64 && h <= 4096 {
                if let tail = flushTail() { out.append(tail) }
                if w != width || h != height {
                    width = w
                    height = h
                    waitingForKey = true
                }
                return (false, out)
            }
        }

        var justStarted = false
        var slice = raw

        if !streamingStarted {
            let b = raw.startIndex
            if raw.count == 4 && ((raw[b] == 0x68 && raw[b + 1] == 0x32) || (raw[b] == 0x68 && raw[b + 1] == 0x65)) {
                return (false, out)
            }
            if raw.count == 1 || (raw.count == 64 && raw.withUnsafeBytes({ startCodeLen($0.bindMemory(to: UInt8.self), count: raw.count, at: 0) }) == 0) {
                return (false, out)
            }
            guard let scPos = findFirstValidVideoNal(raw) else {
                return (false, out)
            }
            streamingStarted = true
            justStarted = true
            slice = scPos == 0 ? raw : raw.subdata(in: (b + scPos)..<(b + raw.count))
        }

        if pending.count + slice.count > 4 * 1024 * 1024 {
            pending.removeAll(keepingCapacity: true)
            waitingForKey = true
            return (justStarted, out)
        }
        pending.append(slice)

        if let lastSc = findLastStartCode(pending), lastSc > 0 {
            let complete = pending.subdata(in: 0..<lastSc)
            pending = pending.subdata(in: lastSc..<pending.count)
            if let sample = processCompleteRange(complete) {
                out.append(sample)
            }
        }

        return (justStarted, out)
    }

    func flushTail() -> ParsedVideoSample? {
        guard !pending.isEmpty else { return nil }
        let chunk = pending
        pending.removeAll(keepingCapacity: true)
        return processCompleteRange(chunk)
    }

    @inline(__always)
    private func startCodeLen(_ p: UnsafeBufferPointer<UInt8>, count n: Int, at i: Int) -> Int {
        if i + 4 < n && p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 0 && p[i + 3] == 1 {
            return 4
        }
        if i + 3 < n && p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
            return 3
        }
        return 0
    }

    private func findFirstValidVideoNal(_ data: Data) -> Int? {
        let n = data.count
        guard n >= 5 else { return nil }
        return data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<(n - 4) {
                if p[i] == 0 && p[i + 1] == 0 {
                    let sc = startCodeLen(p, count: n, at: i)
                    if sc > 0 && i + sc < n {
                        let h264 = p[i + sc] & 0x1F
                        if h264 == 7 || h264 == 8 || h264 == 5 || (i == 0 && h264 == 1) {
                            return i
                        }
                    }
                }
            }
            return nil
        }
    }

    private func findLastStartCode(_ data: Data) -> Int? {
        let n = data.count
        guard n >= 5 else { return nil }
        return data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            var i = n - 4
            while true {
                if p[i] == 0 && p[i + 1] == 0 {
                    if p[i + 2] == 0 && p[i + 3] == 1 { return i }
                    if p[i + 2] == 1 {
                        return (i > 0 && p[i - 1] == 0) ? (i - 1) : i
                    }
                }
                if i == 0 { break }
                i -= 1
            }
            return nil
        }
    }

    private func processCompleteRange(_ data: Data) -> ParsedVideoSample? {
        let n = data.count
        guard n >= 4 else { return nil }

        var isKey = false
        var paramChanged = false
        var slices: [(Int, Int)] = []
        slices.reserveCapacity(4)
        var totalAvcc = 0

        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            guard let base = p.baseAddress else { return }

            var i = 0
            while i < n {
                if p[i] != 0 {
                    i += 1
                    continue
                }
                let sc = startCodeLen(p, count: n, at: i)
                if sc == 0 {
                    i += 1
                    continue
                }
                let start = i + sc
                var end = start
                // Fast scan skipping non-zero bytes directly on raw pointer
                while end < n {
                    if p[end] == 0 && startCodeLen(p, count: n, at: end) != 0 {
                        break
                    }
                    end += 1
                }
                let len = end - start
                if len > 0 {
                    let nalType = p[start] & 0x1F
                    switch nalType {
                    case 7:
                        var spsData = Data(bytes: base.advanced(by: start), count: len)
                        if spsData.count > 3 && spsData[3] < 0x29 {
                            spsData[3] = 0x29
                        }
                        if sps != spsData {
                            sps = spsData
                            paramChanged = true
                            waitingForKey = true
                        }
                    case 8:
                        let ppsData = Data(bytes: base.advanced(by: start), count: len)
                        if pps != ppsData {
                            pps = ppsData
                            paramChanged = true
                        }
                    case 5:
                        isKey = true
                        slices.append((start, len))
                        totalAvcc += 4 + len
                    case 1:
                        slices.append((start, len))
                        totalAvcc += 4 + len
                    default:
                        break
                    }
                }
                i = end
            }
        }

        if paramChanged, let spsData = sps, let ppsData = pps {
            rebuildFormatDescription(sps: spsData, pps: ppsData)
        }

        guard !slices.isEmpty, let desc = formatDesc else { return nil }
        if waitingForKey && !isKey {
            droppedWhileWaiting += 1
            return nil
        }
        if isKey {
            waitingForKey = false
            droppedWhileWaiting = 0
        }

        // Single-copy direct pack into CMBlockBuffer (MUST pass kCMBlockBufferAssureMemoryNowFlag when memoryBlock == nil!)
        var blockBuffer: CMBlockBuffer?
        let statusBB = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalAvcc,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalAvcc,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard statusBB == kCMBlockBufferNoErr, let bb = blockBuffer else { return nil }

        var dstPtr: UnsafeMutablePointer<CChar>?
        var dstLen: Int = 0
        let ptrStatus = CMBlockBufferGetDataPointer(
            bb,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &dstLen,
            dataPointerOut: &dstPtr
        )
        if ptrStatus == kCMBlockBufferNoErr, let dst = dstPtr, dstLen >= totalAvcc {
            data.withUnsafeBytes { raw in
                guard let srcBase = raw.baseAddress else { return }
                var outOffset = 0
                for (start, len) in slices {
                    let u = UInt32(len)
                    let dstU8 = UnsafeMutableRawPointer(dst).advanced(by: outOffset).assumingMemoryBound(to: UInt8.self)
                    dstU8[0] = UInt8((u >> 24) & 0xFF)
                    dstU8[1] = UInt8((u >> 16) & 0xFF)
                    dstU8[2] = UInt8((u >> 8) & 0xFF)
                    dstU8[3] = UInt8(u & 0xFF)
                    memcpy(UnsafeMutableRawPointer(dst).advanced(by: outOffset + 4), srcBase.advanced(by: start), len)
                    outOffset += 4 + len
                }
            }
        } else {
            var avcc = Data(capacity: totalAvcc)
            for (start, len) in slices {
                var lenBE = UInt32(len).bigEndian
                withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
                avcc.append(data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + len)))
            }
            let copyStatus = avcc.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: bb, offsetIntoDestination: 0, dataLength: totalAvcc)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return nil }
        }

        frameIndex += 1
        let nowPts = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: nowPts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = totalAvcc
        var sampleBuffer: CMSampleBuffer?
        let statusSB = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: desc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard statusSB == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           let cfTrue = kCFBooleanTrue {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(cfTrue).toOpaque()
            )
            if !isKey {
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                    Unmanaged.passUnretained(cfTrue).toOpaque()
                )
            }
        }

        return ParsedVideoSample(
            sampleBuffer: sb,
            formatDescription: desc,
            isKeyframe: isKey,
            width: width,
            height: height
        )
    }

    private func rebuildFormatDescription(sps: Data, pps: Data) {
        let spsBytes = [UInt8](sps)
        let ppsBytes = [UInt8](pps)
        var desc: CMVideoFormatDescription?
        let status: OSStatus = spsBytes.withUnsafeBufferPointer { spsPtr in
            ppsBytes.withUnsafeBufferPointer { ppsPtr in
                guard let sBase = spsPtr.baseAddress, let pBase = ppsPtr.baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [sBase, pBase]
                let sizes: [Int] = [spsBytes.count, ppsBytes.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &desc
                )
            }
        }
        if status == noErr, let valid = desc {
            formatDesc = valid
            let dims = CMVideoFormatDescriptionGetDimensions(valid)
            if dims.width > 0 && dims.height > 0 {
                width = Int(dims.width)
                height = Int(dims.height)
            }
        }
    }
}
