import Darwin
import Foundation
import SystemConfiguration
import ZTERouterCore

/// Lists wired (Ethernet-type) interfaces whose link is up, such as a router tethered over USB.
/// Used by both the running app and the `--wifi-trigger` launchd job, so it never touches AppKit.
enum WiredInterfaceScanner {
    /// Interfaces with a hardware address, of SC type Ethernet (which excludes Wi-Fi and bridges),
    /// whose link is up and running. An address is not required, so a DHCP renewal or a slow lease
    /// does not read as an unplug.
    static func activeInterfaces() -> [WiredInterfaceIdentity] {
        scan().active
    }

    /// Link-up interfaces, plus the BSD names among them holding an IPv4 address. Only the latter are
    /// offered for binding: Thunderbolt bridge members and virtual adapters are link-up too.
    static func scan() -> (active: [WiredInterfaceIdentity], ipv4Names: Set<String>) {
        let (running, ipv4) = linkState()
        guard !running.isEmpty else { return ([], []) }
        let active = allEthernetInterfaces().filter { running.contains($0.bsdName) }
        return (active, ipv4.intersection(active.map(\.bsdName)))
    }

    /// Every Ethernet-type interface the system knows, plugged in or not (for display only).
    static func allEthernetInterfaces() -> [WiredInterfaceIdentity] {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [] }
        var result: [WiredInterfaceIdentity] = []
        for interface in interfaces {
            guard let type = SCNetworkInterfaceGetInterfaceType(interface) as String?,
                  type == (kSCNetworkInterfaceTypeEthernet as String),
                  let bsdName = SCNetworkInterfaceGetBSDName(interface) as String?,
                  let address = SCNetworkInterfaceGetHardwareAddressString(interface) as String? else {
                continue
            }
            let identity = WiredInterfaceIdentity(
                hardwareAddress: address.lowercased(),
                bsdName: bsdName,
                displayName: (SCNetworkInterfaceGetLocalizedDisplayName(interface) as String?) ?? bsdName
            )
            if identity.key != nil {
                result.append(identity)
            }
        }
        return result
    }

    private static func linkState() -> (running: Set<String>, ipv4: Set<String>) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return ([], []) }
        defer { freeifaddrs(head) }

        let required = Int32(IFF_UP | IFF_RUNNING)
        var running: Set<String> = []
        var ipv4: Set<String> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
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
