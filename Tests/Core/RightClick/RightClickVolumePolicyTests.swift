import Darwin
import XCTest
@testable import MacTools

final class RightClickVolumePolicyTests: XCTestCase {
    func testOnlyBrowsableLocalDiskMountsReachDiskArbitration() {
        let local = UInt32(MNT_LOCAL)
        func candidate(_ flags: UInt32, _ path: String = "/Volumes/工作 SSD", source: String = "/dev/disk7s1") -> Bool {
            RightClickVolumePolicy.isCandidate(flags: flags, path: path, source: source)
        }

        XCTAssertTrue(candidate(local))
        XCTAssertFalse(candidate(0))
        XCTAssertFalse(candidate(local | UInt32(MNT_DONTBROWSE)))
        XCTAssertFalse(candidate(local, "/Volumes/Drive/nested"))
        XCTAssertFalse(candidate(local, "/System/Volumes/Data"))
        XCTAssertFalse(candidate(local, source: "macFUSE"))
    }

    func testMissingBusLocationOnlyRetriesKnownPhysicalTransports() {
        for transport in ["Disk Image", "Virtual Interface", nil] {
            XCTAssertEqual(RightClickVolumePolicy.decision(
                deviceProtocol: transport, internalDevice: nil, removable: nil
            ), .exclude)
        }
        XCTAssertEqual(RightClickVolumePolicy.decision(
            deviceProtocol: "USB", internalDevice: nil, removable: false
        ), .retry)
    }

    func testFixedExternalDrivesAndRemovableCardsInBuiltInReaders() {
        for transport in ["USB", "SCSI Parallel Interface"] {
            XCTAssertEqual(RightClickVolumePolicy.decision(
                deviceProtocol: transport, internalDevice: false, removable: false
            ), .include)
        }
        XCTAssertEqual(RightClickVolumePolicy.decision(
            deviceProtocol: "Secure Digital", internalDevice: true, removable: true
        ), .include)
        XCTAssertEqual(RightClickVolumePolicy.decision(
            deviceProtocol: "Secure Digital", internalDevice: true, removable: false
        ), .exclude)
        XCTAssertEqual(RightClickVolumePolicy.decision(
            deviceProtocol: "PCI-Express", internalDevice: true, removable: false
        ), .exclude)
    }
}
