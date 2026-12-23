import CoreServices
import Foundation

/// Marks a file as having come from somewhere else, as browsers do, so Gatekeeper checks
/// an app or script before it first runs. A bucket is often written to by more people
/// than read it, and without the mark macOS treats what arrives as made on this Mac.
enum Quarantine {
    /// Best effort: some volumes (network shares, FAT disks) have nowhere to keep it, and
    /// that's no reason to fail a download.
    static func mark(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
            kLSQuarantineAgentNameKey as String: "Strata",
        ]
        try? url.setResourceValues(values)
    }
}
