import Foundation

enum ScrcpyProtocol {
    static let typeKeycode: UInt8 = 0
    static let typeText: UInt8 = 1
    static let typeTouch: UInt8 = 2
    static let typeSetClipboard: UInt8 = 9
    static let typeSetScreenPowerMode: UInt8 = 10
    static let typeRotateDevice: UInt8 = 11
    static let typeResetVideo: UInt8 = 17
    static let typeSetVideo: UInt8 = 22

    // PixelCloud extensions
    static let typeAudioToggle: UInt8 = 0xF0
    static let typeRestoreNormal: UInt8 = 0xF1
    static let typeWakeStandby: UInt8 = 0xF2
    static let typeQualitySwitch: UInt8 = 0xF3

    static let actionDown: UInt8 = 0
    static let actionUp: UInt8 = 1
    static let actionMove: UInt8 = 2

    enum Keycode: Int32 {
        case home = 3
        case back = 4
        case volumeUp = 24
        case volumeDown = 25
        case power = 26
        case enter = 66
        case delete = 67
        case recent = 187
    }

    private static func writeBE<T: FixedWidthInteger>(_ value: T, into buf: inout Data, at offset: Int) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { bytes in
            buf.replaceSubrange(offset..<(offset + MemoryLayout<T>.size), with: bytes)
        }
    }

    static func encodeTouch(action: UInt8, normX: Double, normY: Double, pointerId: Int64, screenW: Int, screenH: Int) -> Data {
        let w = max(1, screenW)
        let h = max(1, screenH)
        let cx = min(1.0, max(0.0, normX))
        let cy = min(1.0, max(0.0, normY))
        let x = Int32(min(w - 1, max(0, Int(Double(w) * cx))))
        let y = Int32(min(h - 1, max(0, Int(Double(h) * cy))))

        let isUp = (action == actionUp)
        let pressure: UInt16 = isUp ? 0 : 0xFFFF
        let actionButton: UInt32 = (action == actionMove) ? 0 : 1
        let buttons: UInt32 = isUp ? 0 : 1

        var buf = Data(count: 32)
        buf[0] = typeTouch
        buf[1] = action
        writeBE(pointerId, into: &buf, at: 2)
        writeBE(x, into: &buf, at: 10)
        writeBE(y, into: &buf, at: 14)
        writeBE(UInt16(clamping: w), into: &buf, at: 18)
        writeBE(UInt16(clamping: h), into: &buf, at: 20)
        writeBE(pressure, into: &buf, at: 22)
        writeBE(actionButton, into: &buf, at: 24)
        writeBE(buttons, into: &buf, at: 28)
        return buf
    }

    static func encodeKey(action: UInt8, keycode: Int32, repeatCount: Int32 = 0, metaState: Int32 = 0) -> Data {
        var buf = Data(count: 14)
        buf[0] = typeKeycode
        buf[1] = action
        writeBE(keycode, into: &buf, at: 2)
        writeBE(repeatCount, into: &buf, at: 6)
        writeBE(metaState, into: &buf, at: 10)
        return buf
    }

    static func encodeTextOrClipboard(_ text: String) -> [Data] {
        guard !text.isEmpty else { return [] }
        let isAscii = text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        if isAscii {
            let utf8 = Array(text.utf8)
            var out: [Data] = []
            var offset = 0
            while offset < utf8.count {
                let end = min(utf8.count, offset + 300)
                let slice = utf8[offset..<end]
                var buf = Data(count: 5 + slice.count)
                buf[0] = typeText
                let lenBE = UInt32(slice.count).bigEndian
                withUnsafeBytes(of: lenBE) { buf.replaceSubrange(1..<5, with: $0) }
                buf.replaceSubrange(5..<(5 + slice.count), with: slice)
                out.append(buf)
                offset = end
            }
            return out
        }

        let utf8 = Array(text.utf8.prefix(65536))
        var buf = Data(count: 14 + utf8.count)
        buf[0] = typeSetClipboard
        // sequence = 0 (bytes 1..8 already 0)
        buf[9] = 1 // paste = true
        let lenBE = UInt32(utf8.count).bigEndian
        withUnsafeBytes(of: lenBE) { buf.replaceSubrange(10..<14, with: $0) }
        buf.replaceSubrange(14..<(14 + utf8.count), with: utf8)
        return [buf]
    }

    static func encodeVideoSettings(maxSize: Int32 = 1088, fps: Int32 = 60, bitRate: Int32 = 1_800_000) -> Data {
        var buf = Data(count: 13)
        buf[0] = typeSetVideo
        writeBE(maxSize, into: &buf, at: 1)
        writeBE(fps, into: &buf, at: 5)
        writeBE(bitRate, into: &buf, at: 9)
        return buf
    }

    static func encodeEmpty(_ type: UInt8) -> Data {
        Data([type])
    }

    static func encodeScreenPowerMode(on: Bool) -> Data {
        Data([typeSetScreenPowerMode, on ? 2 : 0])
    }

    static func encodeAudioToggle(enabled: Bool) -> Data {
        Data([typeAudioToggle, enabled ? 1 : 0])
    }

    static func encodeQualitySwitch(profile: UInt8) -> Data {
        Data([typeQualitySwitch, profile])
    }
}
