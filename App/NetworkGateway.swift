import Foundation

/// 本机 IPv4 同网段的 .1 网关地址（用于从手机当前 Wi-Fi 推导 CarLink 车机热点网关）。
enum NetworkGateway {
    static func gateway(for localIP: String) -> String? {
        var parts = localIP.split(separator: ".").map(String.init)
        guard parts.count == 4, let last = Int(parts[3]), (0...255).contains(last) else { return nil }
        parts[3] = "1"
        return parts.joined(separator: ".")
    }
}
