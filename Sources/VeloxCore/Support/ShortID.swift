import Foundation

/// The one 8-lowercase-hex random id (4 bytes) used for VMs, disks, networks, checkpoints and
/// remote hosts. Short because remote-host ids name a forwarded socket and `sun_path` is 104
/// bytes; collisions only matter within one user's own manifest, whose stores reject or
/// re-roll a duplicate.
public enum ShortID {
    public static func make() -> String {
        String(format: "%08x", UInt32.random(in: 0 ... .max))
    }

    public static func isValid(_ id: String) -> Bool {
        id.utf8.count == 8 && id.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}
