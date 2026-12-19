import Foundation

enum RightClickVolumePolicy {
    // Fixed USB SSDs can report neither removable nor ejectable.
    private static let physicalProtocols: Set<String> = [
        "usb", "thunderbolt", "pci-express", "secure digital", "firewire", "sata", "sas", "scsi", "atapi"
    ]

    static func isCandidate(_ url: URL, local: Bool?, internalVolume: Bool?, browsable: Bool?) -> Bool {
        url.isFileURL && url.deletingLastPathComponent().path == "/Volumes"
            && local == true && internalVolume == false && browsable == true
    }

    static func isExternalDevice(internalDevice: Bool?, deviceProtocol: String?) -> Bool {
        guard internalDevice == false, let deviceProtocol else { return false }
        return physicalProtocols.contains(deviceProtocol.lowercased())
    }
}
