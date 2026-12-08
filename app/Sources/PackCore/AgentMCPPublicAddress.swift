/// Classifies the exact address before the transport opens a socket.
enum AgentMCPPublicAddress {
    static func isPublic(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            let (a, b, c) = (bytes[0], bytes[1], bytes[2])
            switch a {
            case 0, 10, 127, 224...255: return false
            case 100: return !(64...127).contains(b)
            case 169: return b != 254
            case 172: return !(16...31).contains(b)
            case 192: return b != 168 && !(b == 0 && (c == 0 || c == 2)) && !(b == 88 && c == 99)
            case 198: return b != 18 && b != 19 && !(b == 51 && c == 100)
            case 203: return !(b == 0 && c == 113)
            default: return true
            }
        }
        guard bytes.count == 16 else { return false }
        let ipv4Mapped: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]
        let nat64: [UInt8] = [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]
        if bytes.starts(with: ipv4Mapped) || bytes.starts(with: nat64) {
            return isPublic(Array(bytes.suffix(4)))
        }
        guard (bytes[0] & 0xe0) == 0x20 else { return false }
        if bytes.starts(with: [0x20, 0x02]) || bytes.starts(with: [0x20, 0x01, 0x0d, 0xb8]) { return false }
        if bytes.starts(with: [0x20, 0x01]) && bytes[2] < 2 { return false }
        return !(bytes[0] == 0x3f && bytes[1] == 0xff && bytes[2] < 16)
    }
}
