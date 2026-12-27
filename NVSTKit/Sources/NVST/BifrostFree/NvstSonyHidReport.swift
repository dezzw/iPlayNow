import Foundation

// iPlayNow: DualShock 4 and DualSense input reports for NVST HID passthrough.
// DualSense reports use DualSense's own USB layout. They are not rewritten as DualShock 4.

/// One controller sample, in the same Y-up axes as `NVSTGamepad`.
public struct NvstSonyPadSample: Equatable, Sendable {
    public var buttons: UInt16
    public var leftTrigger: UInt8
    public var rightTrigger: UInt8
    public var leftX: Int16
    public var leftY: Int16
    public var rightX: Int16
    public var rightY: Int16
    public var touchpadPressed: Bool

    public init(buttons: UInt16 = 0, leftTrigger: UInt8 = 0, rightTrigger: UInt8 = 0,
                leftX: Int16 = 0, leftY: Int16 = 0, rightX: Int16 = 0, rightY: Int16 = 0,
                touchpadPressed: Bool = false) {
        self.buttons = buttons
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
        self.leftX = leftX
        self.leftY = leftY
        self.rightX = rightX
        self.rightY = rightY
        self.touchpadPressed = touchpadPressed
    }
}

public enum NvstSonyHidReport {
    public static let sonyVendor: UInt16 = 0x054C
    public static let dualShock4Product: UInt16 = 0x05C4
    public static let dualSenseProduct: UInt16 = 0x0CE6
    /// Geronimo's synthesized Sony devices use ids `slot + 6`.
    public static let deviceIdBase: UInt8 = 6
    public static let reportLength = 64
    public static let inputReportId: UInt8 = 0x01
    /// Geronimo's synthesized DualShock 4 reports use interface 4.
    public static let dualShock4Interface: UInt8 = 4

    public static func deviceId(slot: UInt8 = 0) -> UInt8 { deviceIdBase &+ slot }

    /// HID sticks are 0 at the top and 255 at the bottom. NVST and GameController are Y-up.
    static func hidAxis(_ value: Int16, invert: Bool) -> UInt8 {
        let signed = invert ? -Int(value) : Int(value)
        let clamped = max(-32767, min(32767, signed))
        return UInt8((clamped + 32768) >> 8)
    }

    static func hat(_ buttons: UInt16) -> UInt8 {
        let up = buttons & 0x0001 != 0
        let down = buttons & 0x0002 != 0
        let left = buttons & 0x0004 != 0
        let right = buttons & 0x0008 != 0
        switch (up, right, down, left) {
        case (true, false, false, false): return 0
        case (true, true, false, false): return 1
        case (false, true, false, false): return 2
        case (false, true, true, false): return 3
        case (false, false, true, false): return 4
        case (false, false, true, true): return 5
        case (false, false, false, true): return 6
        case (true, false, false, true): return 7
        default: return 8
        }
    }

    /// DualShock 4 USB input report, matching Geronimo `buildSynthesizedDS4State`:
    /// 64 bytes, report id `0x01`, status `0x1b`, one touch sample.
    public static func dualShock4(_ sample: NvstSonyPadSample, counter: UInt8) -> Data {
        var report = [UInt8](repeating: 0, count: reportLength)
        report[0] = inputReportId
        report[1] = hidAxis(sample.leftX, invert: false)
        report[2] = hidAxis(sample.leftY, invert: true)
        report[3] = hidAxis(sample.rightX, invert: false)
        report[4] = hidAxis(sample.rightY, invert: true)
        var face = hat(sample.buttons)
        if sample.buttons & 0x4000 != 0 { face |= 0x10 } // Square
        if sample.buttons & 0x1000 != 0 { face |= 0x20 } // Cross
        if sample.buttons & 0x2000 != 0 { face |= 0x40 } // Circle
        if sample.buttons & 0x8000 != 0 { face |= 0x80 } // Triangle
        report[5] = face
        var shoulders: UInt8 = 0
        if sample.buttons & 0x0100 != 0 { shoulders |= 0x01 }
        if sample.buttons & 0x0200 != 0 { shoulders |= 0x02 }
        if sample.leftTrigger != 0 { shoulders |= 0x04 }
        if sample.rightTrigger != 0 { shoulders |= 0x08 }
        if sample.buttons & 0x0020 != 0 { shoulders |= 0x10 } // Share
        if sample.buttons & 0x0010 != 0 { shoulders |= 0x20 } // Options
        if sample.buttons & 0x0040 != 0 { shoulders |= 0x40 }
        if sample.buttons & 0x0080 != 0 { shoulders |= 0x80 }
        report[6] = shoulders
        var extra: UInt8 = (counter & 0x3F) << 2
        if sample.buttons & 0x0400 != 0 { extra |= 0x01 } // PS
        if sample.touchpadPressed { extra |= 0x02 }
        report[7] = extra
        report[8] = sample.leftTrigger
        report[9] = sample.rightTrigger
        report[30] = 0x1B
        report[33] = 1
        report[35] = 0x80
        report[39] = 0x80
        return Data(report)
    }

    /// DualSense USB input report `0x01`, 64 bytes. Official `TransformPacketDS5` accepts this
    /// report id and the Bluetooth id `0x31`, and it does not convert either into DualShock 4.
    /// Field offsets follow the DualSense USB report: triggers before buttons, sensor timestamp
    /// at byte 28, which is the byte `TransformPacketDS5` rewrites.
    public static func dualSense(_ sample: NvstSonyPadSample, counter: UInt8) -> Data {
        var report = [UInt8](repeating: 0, count: reportLength)
        report[0] = inputReportId
        report[1] = hidAxis(sample.leftX, invert: false)
        report[2] = hidAxis(sample.leftY, invert: true)
        report[3] = hidAxis(sample.rightX, invert: false)
        report[4] = hidAxis(sample.rightY, invert: true)
        report[5] = sample.leftTrigger
        report[6] = sample.rightTrigger
        report[7] = counter
        var face = hat(sample.buttons)
        if sample.buttons & 0x4000 != 0 { face |= 0x10 }
        if sample.buttons & 0x1000 != 0 { face |= 0x20 }
        if sample.buttons & 0x2000 != 0 { face |= 0x40 }
        if sample.buttons & 0x8000 != 0 { face |= 0x80 }
        report[8] = face
        var shoulders: UInt8 = 0
        if sample.buttons & 0x0100 != 0 { shoulders |= 0x01 }
        if sample.buttons & 0x0200 != 0 { shoulders |= 0x02 }
        if sample.leftTrigger != 0 { shoulders |= 0x04 }
        if sample.rightTrigger != 0 { shoulders |= 0x08 }
        if sample.buttons & 0x0020 != 0 { shoulders |= 0x10 } // Create
        if sample.buttons & 0x0010 != 0 { shoulders |= 0x20 } // Options
        if sample.buttons & 0x0040 != 0 { shoulders |= 0x40 }
        if sample.buttons & 0x0080 != 0 { shoulders |= 0x80 }
        report[9] = shoulders
        var extra: UInt8 = 0
        if sample.buttons & 0x0400 != 0 { extra |= 0x01 }
        if sample.touchpadPressed { extra |= 0x02 }
        report[10] = extra
        report[33] = 0x80
        report[37] = 0x80
        return Data(report)
    }
}
