import Darwin
import Foundation
import MacToolsFileSystem
import XCTest

final class FileSystemDirectoryReaderTests: XCTestCase {
    func testBatchesDeliverEachEntryOnceAndAllowCancellationBetweenReads() throws {
        var root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let physical = try XCTUnwrap(realpath(root.path, nil))
        root = URL(fileURLWithPath: String(cString: physical), isDirectory: true)
        free(physical)
        // Long names ensure this small fixture needs more than one metadata buffer.
        let names = Set((0..<400).map { "\($0)-" + String(repeating: "x", count: 180) })
        for name in names { try Data([1]).write(to: root.appendingPathComponent(name)) }

        var received: [String] = []
        var batches = 0
        try FileSystemDirectoryReader.readBatches(path: root.path, cancelled: { false }) { batch in
            batches += 1
            XCTAssertEqual(batch.skippedCount, 0)
            for entry in batch.entries {
                let bytes = try XCTUnwrap(entry.nameBytes)
                received.append(bytes.withUnsafeBytes { String(decoding: $0.dropLast(), as: UTF8.self) })
                XCTAssertEqual(entry.dataLength, 1)
            }
        }
        XCTAssertGreaterThan(batches, 1)
        XCTAssertEqual(received.count, names.count)
        XCTAssertEqual(Set(received), names)

        var cancelled = false
        var delivered = 0
        XCTAssertThrowsError(try FileSystemDirectoryReader.readBatches(path: root.path, cancelled: { cancelled }) { batch in
            delivered += batch.entries.count
            cancelled = true
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertGreaterThan(delivered, 0)
        XCTAssertLessThan(delivered, names.count)
    }

    func testBulkParserNameExtractionHandlesNonTerminatedEmbeddedNulAndInvalidUTF8() {
        func makeEntryBytes(namePayload: [UInt8]) -> [UInt8] {
            var data: [UInt8] = []
            func appendLE<T: FixedWidthInteger>(_ value: T) {
                var little = value.littleEndian
                withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
            }
            appendLE(UInt32(0))
            appendLE(attrgroup_t(ATTR_CMN_NAME))
            appendLE(attrgroup_t(0))
            appendLE(attrgroup_t(0))
            appendLE(attrgroup_t(0))
            appendLE(attrgroup_t(0))
            appendLE(Int32(8))
            appendLE(UInt32(namePayload.count))
            data.append(contentsOf: namePayload)
            let totalLength = UInt32(data.count).littleEndian
            withUnsafeBytes(of: totalLength) { bytes in
                for (index, byte) in bytes.enumerated() {
                    data[index] = byte
                }
            }
            return data
        }

        let nonTerminated = makeEntryBytes(namePayload: Array("alpha".utf8))
        let embeddedNul = makeEntryBytes(namePayload: [UInt8(ascii: "a"), 0, UInt8(ascii: "b"), 0])
        let leadingNul = makeEntryBytes(namePayload: [0, UInt8(ascii: "x")])
        let invalidUTF8 = makeEntryBytes(namePayload: [0x66, 0xFF, 0xFE, 0])
        let combined = nonTerminated + embeddedNul + leadingNul + invalidUTF8

        let parsed = combined.withUnsafeBytes { raw in
            FileSystemBulkAttributeParser.parse(buffer: raw, entryCount: 4)
        }
        XCTAssertFalse(parsed.isTruncated)
        XCTAssertEqual(parsed.entries.count, 4)
        XCTAssertEqual(parsed.entries[0].displayName, "alpha")
        XCTAssertEqual(parsed.entries[0].nameBytes, Array("alpha".utf8).map { CChar(bitPattern: $0) } + [0])
        XCTAssertEqual(parsed.entries[1].displayName, "a")
        XCTAssertEqual(parsed.entries[1].nameBytes, [CChar(UInt8(ascii: "a")), 0])
        XCTAssertNil(parsed.entries[2].nameBytes)
        XCTAssertNil(parsed.entries[2].displayName)
        XCTAssertEqual(parsed.entries[3].nameBytes, [CChar(0x66), CChar(bitPattern: 0xFF), CChar(bitPattern: 0xFE), 0])
        XCTAssertEqual(parsed.entries[3].displayName, "f\u{FFFD}\u{FFFD}")
    }
}
