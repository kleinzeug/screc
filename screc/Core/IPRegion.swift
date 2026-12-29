import Foundation

/// In which country an internet address is, from a list inside the app (DB-IP, CC BY 4.0):
/// nobody has to be asked, so nobody learns who is watching.
actor IPRegion {
    static let shared = IPRegion()

    private var known: [String: String] = [:]
    private lazy var list = Bundle.main.url(forResource: "ip-countries", withExtension: "bin")
        .flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }

    /// For people to read. Remembered, so that it is only looked up once.
    func name(of address: String) -> String {
        if let name = known[address] { return name }
        let name = find(address)
        known[address] = name
        return name
    }

    private func find(_ address: String) -> String {
        var v4 = in_addr(), v6 = in6_addr()
        var bytes: [UInt8]
        if inet_pton(AF_INET, address, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, address, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
            // An IPv4 address in the clothes of the other kind.
            if bytes.prefix(12) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255] { bytes.removeFirst(12) }
        } else {
            return "Unknown region"
        }
        if Self.isLocal(bytes) { return "Local network" }
        guard let code = country(of: bytes), code != "ZZ",
              let name = Locale.current.localizedString(forRegionCode: code) else { return "Unknown region" }
        return name
    }

    private static func isLocal(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            return bytes[0] == 10 || bytes[0] == 127 || (bytes[0] == 172 && 16...31 ~= bytes[1])
                || (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 169 && bytes[1] == 254)
                || (bytes[0] == 100 && 64...127 ~= bytes[1])
        }
        return bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
            || (bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1)
    }

    /// The format is described in tools/ip-countries.py.
    private func country(of bytes: [UInt8]) -> String? {
        guard let list, list.count > 8 else { return nil }
        return list.withUnsafeBytes { raw in
            func number(_ offset: Int, _ size: Int) -> UInt64 {
                raw[offset..<offset + size].reduce(0) { $0 << 8 | UInt64($1) }
            }
            let count4 = Int(number(0, 4)), count6 = Int(number(4, 4))
            guard raw.count == 8 + count4 * 6 + count6 * 10 else { return nil }
            let size = bytes.count == 4 ? 4 : 8
            let count = size == 4 ? count4 : count6, start = size == 4 ? 8 : 8 + count4 * 6
            let wanted = bytes.prefix(size).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            // The last range that does not begin after it.
            var low = 0, high = count
            while low < high {
                let middle = (low + high) / 2
                if number(start + middle * size, size) <= wanted { low = middle + 1 } else { high = middle }
            }
            guard low > 0 else { return nil }
            let place = start + count * size + (low - 1) * 2
            return String(decoding: raw[place..<place + 2], as: UTF8.self)
        }
    }
}
