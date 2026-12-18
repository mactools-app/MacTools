import XCTest
@testable import MacTools

final class RightClickVolumePolicyTests: XCTestCase {
    func testAcceptsExternalMountButExcludesInternalNetworkAndHiddenVolumes() {
        let mount = URL(fileURLWithPath: "/Volumes/工作 SSD", isDirectory: true)
        XCTAssertTrue(RightClickVolumePolicy.isCandidate(mount, local: true, internalVolume: false, browsable: true))
        XCTAssertFalse(RightClickVolumePolicy.isCandidate(mount, local: false, internalVolume: false, browsable: true))
        XCTAssertFalse(RightClickVolumePolicy.isCandidate(mount, local: true, internalVolume: true, browsable: true))
        XCTAssertFalse(RightClickVolumePolicy.isCandidate(mount, local: true, internalVolume: false, browsable: false))
    }

    func testRequiresExternalPhysicalDevice() {
        XCTAssertTrue(RightClickVolumePolicy.isExternalDevice(internalDevice: false, deviceProtocol: "USB"))
        XCTAssertFalse(RightClickVolumePolicy.isExternalDevice(internalDevice: true, deviceProtocol: "PCI-Express"))
        XCTAssertFalse(RightClickVolumePolicy.isExternalDevice(internalDevice: false, deviceProtocol: "Disk Image"))
        XCTAssertFalse(RightClickVolumePolicy.isExternalDevice(internalDevice: nil, deviceProtocol: "USB"))
    }
}
