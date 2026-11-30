#if canImport(AppKit) && !targetEnvironment(macCatalyst)
import Foundation
import BentoSessionKit
import BentoFoundationKit

/// Lists the concrete host aliases and entries in the user's `~/.ssh/config`.
/// Delegated to `SSHConfigFile` in `BentoFoundationKit` so menu/sidebar reads
/// share one parser and lossless editor backend.
public enum SSHConfigHosts {
    public static func hosts() -> [String] {
        SSHConfigFile.loadAliases()
    }

    public static func entries() -> [SSHConfigEntry] {
        SSHConfigFile.loadEntries()
    }
}
#endif
