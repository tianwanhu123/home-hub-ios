import Foundation
import Darwin

// MARK: - 局域网自动发现中枢
//
// 协议：向 UDP 255.255.255.255:38765 发文本 "HOMEHUB_DISCOVER_V1"，
// 中枢单播回 JSON {"app":"home-hub","name":"家庭中枢","port":8765,
// "version":"1.4.3"}，回包源 IP 即中枢当前 IP（电脑 IP 是路由器
// 自动分配的，会变，手机不用记）。
//
// 为什么不用 Network.framework 的 NWConnection：
// Apple TN3151 明说 Network framework 不支持 UDP 广播；而且
// NWConnection 是「已连接」的 UDP，收不到回包的源 IP，本协议恰恰
// 靠源 IP 认中枢。所以这里用 BSD socket（未连接、recvfrom 拿源地址）。
//
// iOS 限制（如实处理，不假装能绕）：
// 发送/接收广播需要 com.apple.developer.networking.multicast
// entitlement（受限 entitlement，要向 Apple 申请批准并写进
// provisioning profile）。自签/共享证书的包拿不到这个 entitlement，
// 硬加进 entitlements 文件只会让签名/安装失败，所以不加。
// 没有 entitlement 时广播 sendto 会被系统拒绝（EPERM/EACCES）或
// 静默没回应——这时降级为单播逐个询问本网段地址：单播 UDP 不需要
// multicast entitlement，只需要本地网络权限（Info.plist 的
// NSLocalNetworkUsageDescription 已有），中枢的应答器对单播探针
// 一样回包。两种都找不到，最后降级为手动填 IP 并提示用户。

struct DiscoveredHub: Sendable {
    var host: String
    var port: Int
    var name: String
    var version: String?
    var address: String { "\(host):\(port)" }
}

enum HubDiscoveryResult: Sendable {
    case found(DiscoveredHub)
    /// broadcastDenied：广播被 iOS 拒绝（多半是缺 multicast entitlement）
    case notFound(broadcastDenied: Bool)
}

enum HubDiscovery {
    static let discoveryPort: UInt16 = 38765
    private static let probeText = "HOMEHUB_DISCOVER_V1"

    /// 阻塞式查找（最长 timeout 秒），调用方放到后台任务里跑。
    static func discover(timeout: TimeInterval = 4) -> HubDiscoveryResult {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return .notFound(broadcastDenied: false) }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes,
                   socklen_t(MemoryLayout<Int32>.size))

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0 // 系统分配临时端口，中枢回包到这个端口
        bindAddr.sin_addr = in_addr(s_addr: 0)
        let bindResult = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return .notFound(broadcastDenied: false) }

        let iface = localInterface()
        var broadcastDenied = false
        let deadline = Date().addingTimeInterval(timeout)

        // ip 为主机字节序的 UInt32（a<<24 | b<<16 | c<<8 | d）
        func sendProbe(to ip: UInt32) {
            var dest = sockaddr_in()
            dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dest.sin_family = sa_family_t(AF_INET)
            dest.sin_port = discoveryPort.bigEndian
            dest.sin_addr = in_addr(s_addr: ip.bigEndian)
            let bytes = [UInt8](probeText.utf8)
            let sent = bytes.withUnsafeBufferPointer { buf in
                withUnsafePointer(to: &dest) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        sendto(fd, buf.baseAddress, bytes.count, 0, $0,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0, ip == 0xFFFF_FFFF {
                let e = errno
                if e == EPERM || e == EACCES { broadcastDenied = true }
            }
        }

        func broadcast() {
            sendProbe(to: 0xFFFF_FFFF) // 255.255.255.255
            if let iface {
                let directed = iface.ip | ~iface.netmask
                if directed != iface.ip, directed != 0xFFFF_FFFF {
                    sendProbe(to: directed) // 本网段定向广播，如 192.168.1.255
                }
            }
        }

        /// 等回包到指定时刻；收到合法中枢回包立刻返回，无关包忽略
        func waitReply(until limit: Date) -> DiscoveredHub? {
            while true {
                let remaining = limit.timeIntervalSinceNow
                if remaining <= 0 { return nil }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, Int32(remaining * 1000))
                if ready < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if ready == 0 { return nil }
                var buf = [UInt8](repeating: 0, count: 2048)
                var src = sockaddr_in()
                var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buf.withUnsafeMutableBufferPointer { b in
                    withUnsafeMutablePointer(to: &src) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            recvfrom(fd, b.baseAddress, buf.count, 0, $0, &srcLen)
                        }
                    }
                }
                guard n > 0 else { continue }
                let sourceIP = UInt32(bigEndian: src.sin_addr.s_addr)
                if let hub = parseReply(Data(buf[0..<Int(n)]), sourceIP: sourceIP) {
                    return hub
                }
            }
        }

        /// 单播逐个询问本网段（广播被 iOS 拦时的降级路线）。
        /// 网段比 /24 大时只扫自己所在的 /24，避免几万个包。
        func sweep() -> DiscoveredHub? {
            guard let iface else { return nil }
            var mask = iface.netmask
            if mask.nonzeroBitCount < 24 { mask = 0xFFFF_FF00 }
            let network = iface.ip & mask
            let broadcastAddr = network | ~mask
            guard broadcastAddr > network + 1 else { return nil }
            var sent = 0
            var host = network + 1
            while host < broadcastAddr {
                if host != iface.ip { sendProbe(to: host) }
                host += 1
                sent += 1
                if sent % 64 == 0,
                   let hub = waitReply(until: Date().addingTimeInterval(0.05)) {
                    return hub
                }
            }
            return nil
        }

        // 第一轮：广播（发两次，防首次触发本地网络权限弹窗时包被丢）
        broadcast()
        if let hub = waitReply(until: min(deadline, Date().addingTimeInterval(0.4))) {
            return .found(hub)
        }
        broadcast()
        if let hub = waitReply(until: min(deadline, Date().addingTimeInterval(0.5))) {
            return .found(hub)
        }

        // 第二轮：单播扫本网段，再等一会儿
        if let hub = sweep() { return .found(hub) }
        if let hub = waitReply(until: min(deadline, Date().addingTimeInterval(1.0))) {
            return .found(hub)
        }

        // 第三轮：还没到时限就整体重来一次（防丢包/权限刚点允许）
        if deadline.timeIntervalSinceNow > 0.6 {
            broadcast()
            if let hub = sweep() { return .found(hub) }
            if let hub = waitReply(until: deadline) { return .found(hub) }
        }

        return .notFound(broadcastDenied: broadcastDenied)
    }

    private static func parseReply(_ data: Data, sourceIP: UInt32) -> DiscoveredHub? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["app"] as? String == "home-hub" else { return nil }
        var port = (obj["port"] as? NSNumber)?.intValue ?? 8765
        if port < 1 || port > 65535 { port = 8765 }
        let host = "\((sourceIP >> 24) & 0xFF).\((sourceIP >> 16) & 0xFF)."
            + "\((sourceIP >> 8) & 0xFF).\(sourceIP & 0xFF)"
        return DiscoveredHub(host: host, port: port,
                             name: obj["name"] as? String ?? "家庭中枢",
                             version: obj["version"] as? String)
    }

    // MARK: 本机局域网接口（优先 Wi-Fi en0 的私有 IPv4）

    private struct LocalInterface {
        var ip: UInt32      // 主机字节序
        var netmask: UInt32 // 主机字节序
    }

    private static func localInterface() -> LocalInterface? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var candidates: [(name: String, iface: LocalInterface)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            ptr = cur.pointee.ifa_next
            guard let addrPtr = cur.pointee.ifa_addr,
                  addrPtr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let flags = Int32(cur.pointee.ifa_flags)
            // IFF_UP=0x1, IFF_LOOPBACK=0x8, IFF_RUNNING=0x40
            guard flags & 0x1 != 0, flags & 0x40 != 0, flags & 0x8 == 0 else { continue }
            let sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee
            }
            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
            guard ip != 0 else { continue }
            var mask: UInt32 = 0xFFFF_FF00
            if let maskPtr = cur.pointee.ifa_netmask,
               maskPtr.pointee.sa_family == sa_family_t(AF_INET) {
                let m = maskPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee
                }
                let v = UInt32(bigEndian: m.sin_addr.s_addr)
                if v != 0 { mask = v }
            }
            candidates.append((String(cString: cur.pointee.ifa_name),
                               LocalInterface(ip: ip, netmask: mask)))
        }

        func isPrivate(_ ip: UInt32) -> Bool {
            let a = ip >> 24, b = (ip >> 16) & 0xFF
            return a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168)
        }
        if let wifi = candidates.first(where: { $0.name == "en0" && isPrivate($0.iface.ip) }) {
            return wifi.iface
        }
        if let priv = candidates.first(where: { isPrivate($0.iface.ip) }) {
            return priv.iface
        }
        return candidates.first(where: { $0.name == "en0" })?.iface
            ?? candidates.first?.iface
    }
}
