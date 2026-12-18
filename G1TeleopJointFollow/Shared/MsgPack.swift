//
//  MsgPack.swift
//  G1Teleop
//
//  最小可用的 MessagePack 编解码器，零依赖。
//
//  为什么需要它：
//  vuer（机器人上跑的那个 WebSocket 服务，vuer==0.0.60）不是 socket.io，
//  而是「裸 WebSocket + msgpack 二进制帧」。服务端用
//      packb(obj, use_single_float=True, use_bin_type=True)
//  发消息，用 unpackb(msg, raw=False) 收消息。
//  所以原生 App 必须自己说 msgpack。
//
//  只实现本项目用得到的类型：nil / bool / int / float32 / float64 /
//  str / bin / array / map。够用且好审计。
//

import Foundation

public enum MPValue {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    /// 编码时用 float32（5 字节），用于点位这类不需要双精度的数据。
    case float32(Float)
    case string(String)
    case bin(Data)
    case array([MPValue])
    case map([(String, MPValue)])

    // MARK: 取值辅助

    public var boolValue: Bool? {
        if case let .bool(v) = self { return v }
        if case let .int(v) = self { return v != 0 }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case let .int(v): return v
        case let .double(v): return Int64(v)
        case let .float32(v): return Int64(v)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case let .double(v): return v
        case let .float32(v): return Double(v)
        case let .int(v): return Double(v)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case let .string(v) = self { return v }
        return nil
    }

    public var dataValue: Data? {
        if case let .bin(v) = self { return v }
        return nil
    }

    public var arrayValue: [MPValue]? {
        if case let .array(v) = self { return v }
        return nil
    }

    /// map 上的 key 查找
    public subscript(key: String) -> MPValue? {
        guard case let .map(pairs) = self else { return nil }
        for (k, v) in pairs where k == key { return v }
        return nil
    }

    public subscript(index: Int) -> MPValue? {
        guard case let .array(items) = self, index >= 0, index < items.count else { return nil }
        return items[index]
    }
}

public enum MPError: Error, CustomStringConvertible {
    case truncated
    case unsupportedTag(UInt8)
    case badUTF8
    case notAMap

    public var description: String {
        switch self {
        case .truncated: return "msgpack: 数据被截断"
        case let .unsupportedTag(t): return String(format: "msgpack: 不支持的标识 0x%02x", t)
        case .badUTF8: return "msgpack: 字符串不是合法 UTF-8"
        case .notAMap: return "msgpack: 顶层不是 map"
        }
    }
}

// MARK: - 编码

public struct MPWriter {
    public private(set) var data = Data()

    public init() {}

    public mutating func write(_ value: MPValue) {
        switch value {
        case .null:
            data.append(0xc0)
        case let .bool(v):
            data.append(v ? 0xc3 : 0xc2)
        case let .int(v):
            writeInt(v)
        case let .double(v):
            data.append(0xcb)
            appendBigEndian(v.bitPattern)
        case let .float32(v):
            data.append(0xca)
            // 注意：float32 只占 4 字节，别走 8 字节的 UInt64 通道
            withUnsafeBytes(of: v.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        case let .string(s):
            let bytes = Array(s.utf8)
            let n = bytes.count
            if n < 32 {
                data.append(UInt8(0xa0 | n))
            } else if n < 256 {
                data.append(0xd9)
                data.append(UInt8(n))
            } else if n < 65536 {
                data.append(0xda)
                appendBigEndian(UInt16(n))
            } else {
                data.append(0xdb)
                appendBigEndian(UInt32(n))
            }
            data.append(contentsOf: bytes)
        case let .bin(d):
            let n = d.count
            if n < 256 {
                data.append(0xc4)
                data.append(UInt8(n))
            } else if n < 65536 {
                data.append(0xc5)
                appendBigEndian(UInt16(n))
            } else {
                data.append(0xc6)
                appendBigEndian(UInt32(n))
            }
            data.append(d)
        case let .array(items):
            let n = items.count
            if n < 16 {
                data.append(UInt8(0x90 | n))
            } else if n < 65536 {
                data.append(0xdc)
                appendBigEndian(UInt16(n))
            } else {
                data.append(0xdd)
                appendBigEndian(UInt32(n))
            }
            for item in items { write(item) }
        case let .map(pairs):
            let n = pairs.count
            if n < 16 {
                data.append(UInt8(0x80 | n))
            } else if n < 65536 {
                data.append(0xde)
                appendBigEndian(UInt16(n))
            } else {
                data.append(0xdf)
                appendBigEndian(UInt32(n))
            }
            for (k, v) in pairs {
                write(.string(k))
                write(v)
            }
        }
    }

    private mutating func writeInt(_ v: Int64) {
        switch v {
        case 0...127:
            data.append(UInt8(v))
        case -32 ... -1:
            data.append(UInt8(bitPattern: Int8(v)))
        case 128...Int64(UInt8.max):
            data.append(0xcc)
            data.append(UInt8(v))
        case Int64(Int8.min) ... (-33):
            data.append(0xd0)
            data.append(UInt8(bitPattern: Int8(v)))
        case Int64(UInt16.min)...Int64(UInt16.max):
            data.append(0xcd)
            appendBigEndian(UInt16(v))
        case Int64(Int16.min)...Int64(Int16.max):
            data.append(0xd1)
            appendBigEndian(UInt16(bitPattern: Int16(v)))
        case Int64(UInt32.min)...Int64(UInt32.max):
            data.append(0xce)
            appendBigEndian(UInt32(v))
        case Int64(Int32.min)...Int64(Int32.max):
            data.append(0xd2)
            appendBigEndian(UInt32(bitPattern: Int32(v)))
        default:
            data.append(0xd3)
            appendBigEndian(UInt64(bitPattern: v))
        }
    }

    private mutating func appendBigEndian(_ v: UInt16) {
        withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) }
    }

    private mutating func appendBigEndian(_ v: UInt32) {
        withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) }
    }

    private mutating func appendBigEndian(_ v: UInt64) {
        withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) }
    }

    public static func encode(_ value: MPValue) -> Data {
        var w = MPWriter()
        w.write(value)
        return w.data
    }
}

// MARK: - 解码

public struct MPReader {
    private let bytes: [UInt8]
    private var index: Int = 0

    public init(_ data: Data) {
        bytes = [UInt8](data)
    }

    public var isAtEnd: Bool { index >= bytes.count }

    private mutating func readByte() throws -> UInt8 {
        guard index < bytes.count else { throw MPError.truncated }
        defer { index += 1 }
        return bytes[index]
    }

    private mutating func readBytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, index + n <= bytes.count else { throw MPError.truncated }
        defer { index += n }
        return Array(bytes[index ..< index + n])
    }

    private mutating func readUInt(_ n: Int) throws -> UInt64 {
        let raw = try readBytes(n)
        var v: UInt64 = 0
        for b in raw { v = (v << 8) | UInt64(b) }
        return v
    }

    public mutating func readValue() throws -> MPValue {
        let tag = try readByte()
        switch tag {
        case 0x00...0x7f:
            return .int(Int64(tag))
        case 0xe0...0xff:
            return .int(Int64(Int8(bitPattern: tag)))
        case 0x80...0x8f:
            return try readMap(Int(tag & 0x0f))
        case 0x90...0x9f:
            return try readArray(Int(tag & 0x0f))
        case 0xa0...0xbf:
            return try readString(Int(tag & 0x1f))
        case 0xc0:
            return .null
        case 0xc2:
            return .bool(false)
        case 0xc3:
            return .bool(true)
        case 0xc4:
            return .bin(Data(try readBytes(Int(try readUInt(1)))))
        case 0xc5:
            return .bin(Data(try readBytes(Int(try readUInt(2)))))
        case 0xc6:
            return .bin(Data(try readBytes(Int(try readUInt(4)))))
        case 0xca:
            let bits = UInt32(truncatingIfNeeded: try readUInt(4))
            return .double(Double(Float(bitPattern: bits)))
        case 0xcb:
            return .double(Double(bitPattern: try readUInt(8)))
        case 0xcc:
            return .int(Int64(try readUInt(1)))
        case 0xcd:
            return .int(Int64(try readUInt(2)))
        case 0xce:
            return .int(Int64(try readUInt(4)))
        case 0xcf:
            let v = try readUInt(8)
            return .int(v > UInt64(Int64.max) ? Int64.max : Int64(v))
        case 0xd0:
            return .int(Int64(Int8(bitPattern: try readByte())))
        case 0xd1:
            return .int(Int64(Int16(bitPattern: UInt16(truncatingIfNeeded: try readUInt(2)))))
        case 0xd2:
            return .int(Int64(Int32(bitPattern: UInt32(truncatingIfNeeded: try readUInt(4)))))
        case 0xd3:
            return .int(Int64(bitPattern: try readUInt(8)))
        case 0xd9:
            return try readString(Int(try readUInt(1)))
        case 0xda:
            return try readString(Int(try readUInt(2)))
        case 0xdb:
            return try readString(Int(try readUInt(4)))
        case 0xdc:
            return try readArray(Int(try readUInt(2)))
        case 0xdd:
            return try readArray(Int(try readUInt(4)))
        case 0xde:
            return try readMap(Int(try readUInt(2)))
        case 0xdf:
            return try readMap(Int(try readUInt(4)))
        default:
            throw MPError.unsupportedTag(tag)
        }
    }

    private mutating func readString(_ n: Int) throws -> MPValue {
        let raw = try readBytes(n)
        guard let s = String(bytes: raw, encoding: .utf8) else { throw MPError.badUTF8 }
        return .string(s)
    }

    private mutating func readArray(_ n: Int) throws -> MPValue {
        var items = [MPValue]()
        items.reserveCapacity(n)
        for _ in 0 ..< n { items.append(try readValue()) }
        return .array(items)
    }

    private mutating func readMap(_ n: Int) throws -> MPValue {
        var pairs = [(String, MPValue)]()
        pairs.reserveCapacity(n)
        for _ in 0 ..< n {
            let key = try readValue()
            let value = try readValue()
            pairs.append((key.stringValue ?? "", value))
        }
        return .map(pairs)
    }

    public static func decode(_ data: Data) throws -> MPValue {
        var reader = MPReader(data)
        return try reader.readValue()
    }
}
