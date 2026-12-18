import Darwin
import Foundation
import SystemConfiguration
import ZTERouterCore

/// Lists wired (Ethernet-type) interfaces whose link is up, such as a router tethered over USB.
/// Used by both the running app and the `--wifi-trigger` launchd job, so it never touches AppKit.
enum WiredInterfaceScanner {
    struct Scan {
        /// Link-up interfaces (an address is not required, so a DHCP renewal does not read as an unplug).
        var active: [WiredInterfaceIdentity]
        /// BSD names among `active` holding an IPv4 address: the ones worth offering for binding.
        var ipv4Names: Set<String>
    }

    /// Nil when the system could not be queried, which must not read as "every link is gone".
    static func scan() -> Scan? {
        guard let flags = interfaceFlags(),
              let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else {
            return nil
        }
        let store = SCDynamicStoreCreate(nil, "ZTERouterBar.wired-scan" as CFString, nil, nil)
        var active: [WiredInterfaceIdentity] = []
        for interface in interfaces {
            guard let identity = ethernetIdentity(interface),
                  flags.running.contains(identity.bsdName),
                  isLinkActive(bsdName: identity.bsdName, store: store) else {
                continue
            }
            active.append(identity)
        }
        return Scan(active: active, ipv4Names: flags.ipv4.intersection(active.map(\.bsdName)))
    }

    private static func ethernetIdentity(_ interface: SCNetworkInterface) -> WiredInterfaceIdentity? {
        guard let type = SCNetworkInterfaceGetInterfaceType(interface) as String?,
              type == (kSCNetworkInterfaceTypeEthernet as String),
              let bsdName = SCNetworkInterfaceGetBSDName(interface) as String?,
              let address = SCNetworkInterfaceGetHardwareAddressString(interface) as String? else {
            return nil
        }
        let identity = WiredInterfaceIdentity(
            hardwareAddress: address.lowercased(),
            bsdName: bsdName,
            displayName: (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?) ?? bsdName
        )
        return identity.key == nil ? nil : identity
    }

    /// `IFF_RUNNING` only means the driver allocated resources: an unplugged cable or an idle
    /// Thunderbolt port still shows it. The system's `Link` state carries the real carrier.
    private static func isLinkActive(bsdName: String, store: SCDynamicStore?) -> Bool {
        guard let store,
              let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(bsdName)/Link" as CFString)
                as? [String: Any],
              let active = link["Active"] as? Bool else {
            return true
        }
        return active
    }

    private static func interfaceFlags() -> (running: Set<String>, ipv4: Set<String>)? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }

        let required = Int32(IFF_UP | IFF_RUNNING)
        var running: Set<String> = []
        var ipv4: Set<String> = []
        var cursor = head
        while let entry = cursor {
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            if flags & required == required, flags & Int32(IFF_LOOPBACK) == 0 {
                let name = String(cString: entry.pointee.ifa_name)
                running.insert(name)
                if entry.pointee.ifa_addr?.pointee.sa_family == sa_family_t(AF_INET) {
                    ipv4.insert(name)
                }
            }
            cursor = entry.pointee.ifa_next
        }
        return (running, ipv4)
    }
}
