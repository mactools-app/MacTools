import Darwin
import Foundation

enum RightClickVolumePolicy {
    // Fixed USB SSDs can report neither removable nor ejectable.
    private static let physicalProtocols: Set<String> = [
        "usb", "thunderbolt", "pci-express", "secure digital", "firewire", "sata", "sas",
        "scsi parallel interface", "atapi"
    ]

    static func isCandidate(flags: UInt32, path: String, source: String) -> Bool {
        guard flags & UInt32(MNT_LOCAL) != 0, flags & UInt32(MNT_DONTBROWSE) == 0,
              path.hasPrefix("/Volumes/"), source.hasPrefix("/dev/disk") else { return false }
        let name = path.dropFirst("/Volumes/".count)
        return !name.isEmpty && !name.contains("/")
    }

    enum Decision {
        case include, exclude, retry
    }

    static func decision(deviceProtocol: String?, internalDevice: Bool?, removable: Bool?) -> Decision {
        // Virtual devices may never report a bus location. Check the transport first.
        guard let transport = deviceProtocol?.lowercased(), physicalProtocols.contains(transport) else {
            return .exclude
        }
        guard let internalDevice else { return .retry }
        if !internalDevice { return .include }
        // The reader can be built in even when the SD card is removable.
        return transport == "secure digital" && removable == true ? .include : .exclude
    }
}
