import Foundation

/// Strict UTF-8 JSON for the wire. Foundation's decoder accepts trailing commas and can
/// round fractional numbers during integer decoding. Keep integer tokens exact for RPC IDs.
struct MCPRequestJSON {
    private let bytes: [UInt8]
    private var index = 0
    private let strings = JSONDecoder()

    init(_ data: Data) throws {
        guard String(validating: data, as: UTF8.self) != nil else { throw Invalid.syntax }
        bytes = Array(data)
    }

    private enum Invalid: Error { case syntax }
    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func decode() throws -> Any {
        let value = try value(depth: 0)
        whitespace()
        guard next == nil else { throw Invalid.syntax }
        return value
    }

    private mutating func value(depth: Int) throws -> Any {
        guard depth < 128 else { throw Invalid.syntax }
        whitespace()
        guard let byte = next else { throw Invalid.syntax }
        switch byte {
        case 0x7B: return try object(depth: depth + 1)
        case 0x5B: return try array(depth: depth + 1)
        case 0x22: return try string()
        case 0x74:
            try literal("true")
            return true
        case 0x66:
            try literal("false")
            return false
        case 0x6E:
            try literal("null")
            return NSNull()
        case 0x2D, 0x30...0x39: return try number()
        default: throw Invalid.syntax
        }
    }

    private mutating func object(depth: Int) throws -> [String: Any] {
        index += 1
        whitespace()
        var members: [String: Any] = [:]
        if take(0x7D) { return members }
        repeat {
            whitespace()
            let key = try string()
            whitespace()
            guard take(0x3A) else { throw Invalid.syntax }
            members[key] = try value(depth: depth)
            whitespace()
        } while take(0x2C)
        guard take(0x7D) else { throw Invalid.syntax }
        return members
    }

    private mutating func array(depth: Int) throws -> [Any] {
        index += 1
        whitespace()
        var items: [Any] = []
        if take(0x5D) { return items }
        repeat {
            items.append(try value(depth: depth))
            whitespace()
        } while take(0x2C)
        guard take(0x5D) else { throw Invalid.syntax }
        return items
    }

    private mutating func string() throws -> String {
        let start = index
        guard take(0x22) else { throw Invalid.syntax }
        while let byte = next {
            index += 1
            switch byte {
            case 0x22:
                return try strings.decode(String.self, from: Data(bytes[start..<index]))
            case 0x5C:
                guard next != nil else { throw Invalid.syntax }
                index += 1
            case 0..<0x20:
                throw Invalid.syntax
            default:
                break
            }
        }
        throw Invalid.syntax
    }

    private mutating func number() throws -> Any {
        let start = index
        _ = take(0x2D)
        if !take(0x30) { try digits() }
        let fraction = take(0x2E)
        if fraction { try digits() }
        let exponent = take(0x65) || take(0x45)
        if exponent {
            if !take(0x2B) { _ = take(0x2D) }
            try digits()
        }
        let token = String(decoding: bytes[start..<index], as: UTF8.self)
        if !fraction, !exponent, let integer = Int64(token) { return integer }
        // Such numbers remain distinct from integers, including when Double rounds.
        return Double(token) ?? .nan
    }

    private mutating func digits() throws {
        let start = index
        while let byte = next, (0x30...0x39).contains(byte) { index += 1 }
        guard index > start else { throw Invalid.syntax }
    }

    private mutating func literal(_ text: String) throws {
        for byte in text.utf8 where !take(byte) { throw Invalid.syntax }
    }

    private mutating func whitespace() {
        while let byte = next, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        index += 1
        return true
    }
}
