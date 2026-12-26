import Foundation
import IOKit

/// Minimal AppleSMC client for component temperature sensors.
///
/// Only the read paths needed by the sensor section are implemented. Keys are
/// discovered at runtime because the populated sensor set differs between
/// Intel and Apple silicon generations.
final class PowerStatusSMCReader {
    private enum Selector: UInt8 {
        case kernelIndex = 2
        case readBytes = 5
        case readKeyInfo = 9
        case readKeyByIndex = 8
    }

    private struct KeyData {
        typealias Bytes = (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        )

        struct Version {
            var major: UInt8 = 0
            var minor: UInt8 = 0
            var build: UInt8 = 0
            var reserved: UInt8 = 0
            var release: UInt16 = 0
        }

        struct LimitData {
            var version: UInt16 = 0
            var length: UInt16 = 0
            var cpuLimit: UInt32 = 0
            var gpuLimit: UInt32 = 0
            var memoryLimit: UInt32 = 0
        }

        struct KeyInfo {
            var dataSize: IOByteCount32 = 0
            var dataType: UInt32 = 0
            var dataAttributes: UInt8 = 0
        }

        var key: UInt32 = 0
        var version = Version()
        var limitData = LimitData()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: Bytes = (
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0
        )
    }

    private enum DataType {
        static let ui8 = PowerStatusSMCReader.fourCharCode("ui8 ")
        static let ui16 = PowerStatusSMCReader.fourCharCode("ui16")
        static let ui32 = PowerStatusSMCReader.fourCharCode("ui32")
        static let sp78 = PowerStatusSMCReader.fourCharCode("sp78")
        static let flt = PowerStatusSMCReader.fourCharCode("flt ")
        static let fpe2 = PowerStatusSMCReader.fourCharCode("fpe2")
    }

    private var connection: io_connect_t = 0
    // AppleSMC key metadata (dataSize, dataType) is static per key.
    private var keyInfoCache: [UInt32: KeyData.KeyInfo] = [:]

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else {
            return nil
        }
        defer { IOObjectRelease(service) }

        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == kIOReturnSuccess,
              connection != 0 else {
            return nil
        }
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
        }
    }

    func temperatureKeyCodes() -> [UInt32] {
        guard let count = value(forFourCharCode: Self.fourCharCode("#KEY")),
              count > 0, count <= 10_000 else {
            return []
        }

        var codes: [UInt32] = []
        codes.reserveCapacity(min(Int(count), 256))
        for index in 0..<UInt32(count) {
            guard let code = keyCode(at: index),
                  (code & 0x8080_8080) == 0,
                  ((code >> 24) & 0xFF) == UInt32(UInt8(ascii: "T")) else {
                continue
            }
            codes.append(code)
        }
        return codes
    }

    func value(forFourCharCode keyCode: UInt32) -> Double? {
        guard let keyInfo = readKeyInfo(for: keyCode), keyInfo.dataSize > 0 else {
            return nil
        }

        var input = KeyData()
        var output = KeyData()
        input.key = keyCode
        input.keyInfo.dataSize = keyInfo.dataSize
        input.data8 = Selector.readBytes.rawValue

        guard call(Selector.kernelIndex.rawValue, input: &input, output: &output) == kIOReturnSuccess else {
            return nil
        }

        return withUnsafeBytes(of: output.bytes) { rawBuffer in
            let count = min(Int(keyInfo.dataSize), rawBuffer.count)
            var hasNonZero = false
            for index in 0..<count where rawBuffer[index] != 0 {
                hasNonZero = true
                break
            }
            guard hasNonZero else { return nil }

            let b0: UInt8 = count > 0 ? rawBuffer[0] : 0
            let b1: UInt8 = count > 1 ? rawBuffer[1] : 0
            let b2: UInt8 = count > 2 ? rawBuffer[2] : 0
            let b3: UInt8 = count > 3 ? rawBuffer[3] : 0

            switch keyInfo.dataType {
            case DataType.ui8:
                return Double(b0)
            case DataType.ui16:
                return Double(UInt16(b0) << 8 | UInt16(b1))
            case DataType.ui32:
                return Double(
                    UInt32(b0) << 24 |
                    UInt32(b1) << 16 |
                    UInt32(b2) << 8 |
                    UInt32(b3)
                )
            case DataType.sp78:
                let rawValue = Double(Int(Int8(bitPattern: b0)) * 256 + Int(b1))
                return rawValue / 256
            case DataType.flt:
                let bits = UInt32(b0) | (UInt32(b1) << 8) | (UInt32(b2) << 16) | (UInt32(b3) << 24)
                return Double(Float(bitPattern: bits))
            case DataType.fpe2:
                return Double((Int(b0) << 6) + (Int(b1) >> 2))
            default:
                return nil
            }
        }
    }

    // MARK: - SMC calls

    private func keyCode(at index: UInt32) -> UInt32? {
        var input = KeyData()
        input.data8 = Selector.readKeyByIndex.rawValue
        input.data32 = index
        var output = KeyData()
        guard call(Selector.kernelIndex.rawValue, input: &input, output: &output) == kIOReturnSuccess,
              output.key != 0 else {
            return nil
        }
        return output.key
    }

    private func readKeyInfo(for keyCode: UInt32) -> KeyData.KeyInfo? {
        if let cached = keyInfoCache[keyCode] {
            return cached
        }

        var input = KeyData()
        var output = KeyData()
        input.key = keyCode
        input.data8 = Selector.readKeyInfo.rawValue

        guard call(Selector.kernelIndex.rawValue, input: &input, output: &output) == kIOReturnSuccess else {
            return nil
        }
        keyInfoCache[keyCode] = output.keyInfo
        return output.keyInfo
    }

    private func call(_ selector: UInt8, input: inout KeyData, output: inout KeyData) -> kern_return_t {
        let inputSize = MemoryLayout<KeyData>.stride
        var outputSize = MemoryLayout<KeyData>.stride
        return IOConnectCallStructMethod(connection, UInt32(selector), &input, inputSize, &output, &outputSize)
    }

    static func fourCharCode(_ value: String) -> UInt32 {
        value.utf8.reduce(UInt32(0)) { result, character in
            result << 8 | UInt32(character)
        }
    }
}
