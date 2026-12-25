import Foundation

/// Parser for JBL Sense Lite (and compatible) earbuds battery levels
/// using the proprietary ExcelPoint BLE GATT service.
///
/// Protocol discovered via BLE reverse engineering:
/// - Service UUID: 65786365-6C70-6F69-6E74-2E636F6D0000 ("excelpoint.com")
/// - RX (notify): 65786365-6C70-6F69-6E74-2E636F6D0001
/// - TX (write):  65786365-6C70-6F69-6E74-2E636F6D0002
///
/// Notification packet structure (confirmed via multiple samples):
/// ┌─────────────────────────────────────────────────────────────┐
/// │ Header: 00 DD 03 00 01 00 [len] 00 00 00                   │
/// ├─────────────────────────────────────────────────────────────┤
/// │ Feature 0x0D: 0D 00 01 00 [left_battery]    (0~100%)       │
/// │ Feature 0x0E: 0E 00 01 00 [right_battery]   (0~100%)       │
/// │ Feature 0x1F: 03 1F 01 00 [case_battery]    (0~100%)       │
/// │ Feature 0x34: 34 00 01 00 [status]          (unknown)      │
/// ├─────────────────────────────────────────────────────────────┤
/// │ Footer: 01 1F 03 00 19 0A 0A                               │
/// └─────────────────────────────────────────────────────────────┘
enum JBLSenseLiteBLEBatteryParser {

    // MARK: - Service UUIDs

    /// ExcelPoint service UUID ("excelpoint.com")
    static let excelPointServiceUUID = "65786365-6C70-6F69-6E74-2E636F6D0000"

    /// RX characteristic (notifications from device)
    static let rxCharacteristicUUID = "65786365-6C70-6F69-6E74-2E636F6D0001"

    /// TX characteristic (commands to device)
    static let txCharacteristicUUID = "65786365-6C70-6F69-6E74-2E636F6D0002"

    // MARK: - Feature IDs

    private static let headerLength = 10
    private static let featureRecordLength = 5
    private static let minimumPacketLength = headerLength + featureRecordLength
    private static let maxBatteryLevel: UInt8 = 100

    private static let leftBatteryFeatureID: UInt8 = 0x0D
    private static let rightBatteryFeatureID: UInt8 = 0x0E
    private static let caseBatteryFeatureID: UInt8 = 0x03
    private static let caseBatterySubFeatureID: UInt8 = 0x1F

    // MARK: - Battery Reading

    struct BatteryReading: Equatable, Sendable {
        let leftBattery: Int?
        let rightBattery: Int?
        let caseBattery: Int?
        let isValid: Bool

        static let empty = BatteryReading(
            leftBattery: nil,
            rightBattery: nil,
            caseBattery: nil,
            isValid: false
        )
    }

    // MARK: - Parsing

    /// Parse a JBL ExcelPoint notification packet to extract battery levels.
    /// - Parameter data: Raw notification data from RX characteristic
    /// - Returns: Parsed battery reading, or nil if data is invalid
    static func parseBatteryNotification(_ data: Data) -> BatteryReading? {
        guard data.count >= minimumPacketLength else { return nil }

        return data.withUnsafeBytes { rawBuffer -> BatteryReading? in
            guard hasValidHeader(rawBuffer) else { return nil }

            var leftBattery: Int?
            var rightBattery: Int?
            var caseBattery: Int?

            let lastCandidateIndex = rawBuffer.count - featureRecordLength
            var index = headerLength
            while index <= lastCandidateIndex {
                switch rawBuffer[index] {
                case leftBatteryFeatureID
                    where rawBuffer[index + 1] == 0x00
                       && rawBuffer[index + 2] == 0x01
                       && rawBuffer[index + 3] == 0x00:
                    if let level = decodeBatteryLevel(rawBuffer[index + 4]) {
                        leftBattery = level
                    }
                    index += featureRecordLength

                case rightBatteryFeatureID
                    where rawBuffer[index + 1] == 0x00
                       && rawBuffer[index + 2] == 0x01
                       && rawBuffer[index + 3] == 0x00:
                    if let level = decodeBatteryLevel(rawBuffer[index + 4]) {
                        rightBattery = level
                    }
                    index += featureRecordLength

                case caseBatteryFeatureID
                    where rawBuffer[index + 1] == caseBatterySubFeatureID
                       && rawBuffer[index + 2] == 0x01
                       && rawBuffer[index + 3] == 0x00:
                    if let level = decodeBatteryLevel(rawBuffer[index + 4]) {
                        caseBattery = level
                    }
                    index += featureRecordLength

                default:
                    index += 1
                }
            }

            guard leftBattery != nil || rightBattery != nil || caseBattery != nil else {
                return nil
            }

            return BatteryReading(
                leftBattery: leftBattery,
                rightBattery: rightBattery,
                caseBattery: caseBattery,
                isValid: true
            )
        }
    }

    private static func hasValidHeader(_ buffer: UnsafeRawBufferPointer) -> Bool {
        buffer[0] == 0x00
            && buffer[1] == 0xDD
            && buffer[2] == 0x03
            && buffer[3] == 0x00
            && buffer[4] == 0x01
            && buffer[5] == 0x00
    }

    private static func decodeBatteryLevel(_ rawLevel: UInt8) -> Int? {
        guard rawLevel <= maxBatteryLevel else { return nil }
        return Int(rawLevel)
    }

    /// Check if a device name matches JBL earbuds pattern.
    static func isJBLEarbuds(_ name: String) -> Bool {
        name.lowercased().hasPrefix("jbl")
    }
}
