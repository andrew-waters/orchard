import Foundation

/// Pure input validators used by the Add/Run forms. Kept out of the views so they can be
/// unit-tested and reused. (Container-name validation lives on `ContainerConfigForm` since
/// it also needs the existing container list.)
enum InputValidation {
    /// A DNS domain: dot-separated labels, each 1–63 chars, alphanumeric with internal dashes.
    static func isValidDomainName(_ domain: String) -> Bool {
        let regex = "^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$"
        return NSPredicate(format: "SELF MATCHES %@", regex).evaluate(with: domain)
    }

    /// A network name: a single label, 1–63 chars, alphanumeric with internal dashes.
    static func isValidNetworkName(_ name: String) -> Bool {
        let regex = "^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$"
        return NSPredicate(format: "SELF MATCHES %@", regex).evaluate(with: name)
    }

    /// A volume name as the runtime accepts it: a letter or digit, then letters, digits, `_`,
    /// `.` or `-`, at most 255 characters in all.
    static func isValidVolumeName(_ name: String) -> Bool {
        name.count <= 255 && name.range(of: "^[A-Za-z0-9][A-Za-z0-9_.-]*$", options: .regularExpression) != nil
    }

    /// The bytes in a volume size written as `container volume create -s` takes it: a number
    /// and an optional binary unit (`512M`, `10G`, `1.5gib`; no unit is bytes). Nil when it
    /// isn't one, or is under the runtime's 1 MiB minimum.
    static func volumeSizeBytes(_ size: String) -> UInt64? {
        parseBinaryByteCount(size, minimum: 1_048_576)
    }

    /// The bytes in an ext4 journal size (`--opt journal=<mode>:<size>`): at least 4 MiB
    /// (ext4 requires `JBD2_MIN_JOURNAL_BLOCKS` = 1024 blocks at the 4 KiB block size volumes
    /// use), with an optional binary unit (`64M`, `128M`), within `UInt64` range.
    static func journalSizeBytes(_ size: String) -> UInt64? {
        parseBinaryByteCount(size, minimum: 4 * 1_048_576)
    }

    private static func parseBinaryByteCount(_ size: String, minimum: Double) -> UInt64? {
        let trimmed = size.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let unitStart = trimmed.firstIndex { !"0123456789.".contains($0) } ?? trimmed.endIndex
        guard let value = Double(trimmed[..<unitStart].trimmingCharacters(in: .whitespaces)), value.isFinite else {
            return nil
        }
        let unit = trimmed[unitStart...].trimmingCharacters(in: .whitespaces)
        let exponents: [Character: Double] = ["b": 0, "k": 1, "m": 2, "g": 3, "t": 4, "p": 5]
        guard let exponent = exponents[unit.first ?? "b"], ["", "b", "ib"].contains(unit.dropFirst()) else {
            return nil
        }
        let bytes = value * pow(1024, exponent)
        guard bytes >= minimum, bytes < Double(UInt64.max) else { return nil }
        return UInt64(bytes)
    }

    static let invalidVolumeNameMessage =
        "Use letters, digits, underscores, dots and hyphens, starting with a letter or digit."

    static let invalidVolumeSizeMessage =
        "Enter a size such as 512M or 10G, at least 1M."

    static let invalidJournalSizeMessage =
        "Enter a journal size such as 64M or 128M, at least 4M."

    /// A dotted-quad IPv4 address, each octet 0-255.
    static func isValidIPv4(_ address: String) -> Bool {
        let octet = "(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)"
        let regex = "^(\(octet)\\.){3}\(octet)$"
        return NSPredicate(format: "SELF MATCHES %@", regex).evaluate(with: address)
    }

    /// A CIDR subnet: dotted-quad IPv4 (each octet 0–255) followed by a /0–/32 prefix length.
    static func isValidSubnet(_ subnet: String) -> Bool {
        let octet = "(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)"
        let regex = "^(\(octet)\\.){3}\(octet)/([0-9]|[1-2][0-9]|3[0-2])$"
        return NSPredicate(format: "SELF MATCHES %@", regex).evaluate(with: subnet)
    }

    /// Validates an IPv4 CIDR subnet against the two rules vmnet enforces (apple/container#2596):
    /// the subnet must be `/30` or larger, and its first usable address must be in `10.0.0.0/8`,
    /// `172.16.0.0/12` or `192.168.0.0/16`. Returns a user-facing reason if invalid, or nil.
    static func networkSubnetError(_ subnet: String) -> String? {
        guard isValidSubnet(subnet) else {
            return "Invalid subnet format. Use CIDR notation (e.g., 192.168.1.0/24)."
        }
        let parts = subnet.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let prefix = Int(parts[1]) else {
            return "Invalid subnet format. Use CIDR notation (e.g., 192.168.1.0/24)."
        }
        let octets = parts[0].split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4 else {
            return "Invalid subnet format. Use CIDR notation (e.g., 192.168.1.0/24)."
        }
        guard prefix <= 30 else {
            return "Subnet \(subnet) is too small: it must be /30 or larger."
        }
        let address = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
        let mask: UInt32 = prefix == 0 ? 0 : ~UInt32(0) << (32 - prefix)
        let host = (address & mask) &+ 1
        let isPrivate =
            (host & 0xFF00_0000) == 0x0A00_0000 // 10.0.0.0/8
            || (host & 0xFFF0_0000) == 0xAC10_0000 // 172.16.0.0/12
            || (host & 0xFFFF_0000) == 0xC0A8_0000 // 192.168.0.0/16
        guard isPrivate else {
            let hostString = "\((host >> 24) & 0xFF).\((host >> 16) & 0xFF).\((host >> 8) & 0xFF).\(host & 0xFF)"
            return "Subnet \(subnet) is not in a private range: its first address (\(hostString)) must be in 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16."
        }
        return nil
    }

    /// An image name to build or commit to. An optional registry host (which may carry a
    /// :port), then the lowercase repository path, then an optional mixed-case :tag - so a
    /// local registry form like localhost:5000/myapp:v1 validates.
    static func isValidImageReference(_ reference: String) -> Bool {
        let pattern = "^([a-z0-9][a-z0-9.-]*(:[0-9]+)?/)?[a-z0-9][a-z0-9._/-]*(:[A-Za-z0-9._-]+)?$"
        return reference.range(of: pattern, options: .regularExpression) != nil
    }

    static let invalidImageReferenceMessage =
        "Invalid image name. Use lowercase letters, digits, separators, and an optional :tag."
}
