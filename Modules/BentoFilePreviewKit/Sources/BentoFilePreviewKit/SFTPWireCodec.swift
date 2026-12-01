import Foundation

// MARK: - SFTP v3 Wire Types

public enum SFTPStatusCode: Equatable, Hashable, Sendable {
    case ok
    case eof
    case noSuchFile
    case permissionDenied
    case failure
    case other(UInt32)

    public init(rawValue: UInt32) {
        switch rawValue {
        case 0: self = .ok
        case 1: self = .eof
        case 2: self = .noSuchFile
        case 3: self = .permissionDenied
        case 4: self = .failure
        default: self = .other(rawValue)
        }
    }

    public var rawValue: UInt32 {
        switch self {
        case .ok: return 0
        case .eof: return 1
        case .noSuchFile: return 2
        case .permissionDenied: return 3
        case .failure: return 4
        case .other(let value): return value
        }
    }
}

public struct SFTPAttrs: Equatable, Sendable {
    public let size: UInt64?
    public let permissions: UInt32?
    public let mtime: UInt32?

    public init(size: UInt64? = nil, permissions: UInt32? = nil, mtime: UInt32? = nil) {
        self.size = size
        self.permissions = permissions
        self.mtime = mtime
    }

    public var isDirectory: Bool {
        ((permissions ?? 0) & 0o170000) == 0o040000
    }

    public var isRegular: Bool {
        // When permissions are omitted by a server, assume regular unless directory is flagged.
        guard let permissions else { return true }
        return (permissions & 0o170000) == 0o100000
    }

    public var modificationDate: Date? {
        mtime.map { Date(timeIntervalSince1970: TimeInterval($0)) }
    }
}

public struct SFTPNameEntry: Equatable, Sendable {
    public let filename: String
    public let longname: String
    public let attrs: SFTPAttrs

    public init(filename: String, longname: String, attrs: SFTPAttrs) {
        self.filename = filename
        self.longname = longname
        self.attrs = attrs
    }
}

public enum SFTPResponse: Equatable, Sendable {
    case version(UInt32)
    case status(id: UInt32, code: SFTPStatusCode, message: String)
    case handle(id: UInt32, handle: Data)
    case data(id: UInt32, data: Data)
    case name(id: UInt32, entries: [SFTPNameEntry])
    case attrs(id: UInt32, attrs: SFTPAttrs)

    public var requestID: UInt32? {
        switch self {
        case .version:
            return nil
        case .status(let id, _, _),
             .handle(let id, _),
             .data(let id, _),
             .name(let id, _),
             .attrs(let id, _):
            return id
        }
    }
}

public enum SFTPCodecError: Error, Equatable, LocalizedError {
    case truncatedPacket
    case invalidUTF8
    case unexpectedPacketType(UInt8)
    case frameTooLarge(UInt32)

    public var errorDescription: String? {
        switch self {
        case .truncatedPacket: return "SFTP packet is truncated."
        case .invalidUTF8: return "SFTP packet contained invalid UTF-8."
        case .unexpectedPacketType(let type): return "Unexpected SFTP packet type \(type)."
        case .frameTooLarge(let size): return "SFTP frame too large (\(size) bytes)."
        }
    }
}

// MARK: - SFTP v3 Frame Accumulator

public struct SFTPFrameDecoder: Sendable {
    public static let maxFrameLength: UInt32 = 16 * 1024 * 1024

    private var buffer = Data()

    public init() {}

    public mutating func feed(_ chunk: Data) throws -> [Data] {
        if !chunk.isEmpty {
            buffer.append(chunk)
        }
        var frames: [Data] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length =
                (UInt32(buffer[start]) << 24) |
                (UInt32(buffer[start + 1]) << 16) |
                (UInt32(buffer[start + 2]) << 8) |
                UInt32(buffer[start + 3])
            if length > Self.maxFrameLength {
                buffer.removeAll(keepingCapacity: false)
                throw SFTPCodecError.frameTooLarge(length)
            }
            let totalNeeded = 4 + Int(length)
            guard buffer.count >= totalNeeded else { break }
            let payload = buffer.subdata(in: (start + 4) ..< (start + totalNeeded))
            buffer.removeFirst(totalNeeded)
            frames.append(payload)
        }
        return frames
    }
}

// MARK: - SFTP v3 Wire Codec

public enum SFTPWireCodec {
    public enum PacketType {
        public static let fxpInit: UInt8 = 1
        public static let version: UInt8 = 2
        public static let open: UInt8 = 3
        public static let close: UInt8 = 4
        public static let read: UInt8 = 5
        public static let openDir: UInt8 = 11
        public static let readDir: UInt8 = 12
        public static let realPath: UInt8 = 16
        public static let stat: UInt8 = 17
        public static let status: UInt8 = 101
        public static let handle: UInt8 = 102
        public static let data: UInt8 = 103
        public static let name: UInt8 = 104
        public static let attrs: UInt8 = 105
    }

    public enum OpenFlags {
        public static let read: UInt32 = 0x0000_0001
    }

    private enum AttrFlags {
        static let size: UInt32 = 0x0000_0001
        static let uidgid: UInt32 = 0x0000_0002
        static let permissions: UInt32 = 0x0000_0004
        static let acmodtime: UInt32 = 0x0000_0008
        static let extended: UInt32 = 0x8000_0000
    }

    public static func encodeInit(version: UInt32 = 3) -> Data {
        var payload = Data()
        payload.append(PacketType.fxpInit)
        appendUInt32(version, to: &payload)
        return frame(payload)
    }

    public static func encodeRealPath(id: UInt32, path: String) -> Data {
        var payload = Data()
        payload.append(PacketType.realPath)
        appendUInt32(id, to: &payload)
        appendString(path, to: &payload)
        return frame(payload)
    }

    public static func encodeStat(id: UInt32, path: String) -> Data {
        var payload = Data()
        payload.append(PacketType.stat)
        appendUInt32(id, to: &payload)
        appendString(path, to: &payload)
        return frame(payload)
    }

    public static func encodeOpenDir(id: UInt32, path: String) -> Data {
        var payload = Data()
        payload.append(PacketType.openDir)
        appendUInt32(id, to: &payload)
        appendString(path, to: &payload)
        return frame(payload)
    }

    public static func encodeReadDir(id: UInt32, handle: Data) -> Data {
        var payload = Data()
        payload.append(PacketType.readDir)
        appendUInt32(id, to: &payload)
        appendBytes(handle, to: &payload)
        return frame(payload)
    }

    public static func encodeOpen(id: UInt32, path: String, pflags: UInt32 = OpenFlags.read) -> Data {
        var payload = Data()
        payload.append(PacketType.open)
        appendUInt32(id, to: &payload)
        appendString(path, to: &payload)
        appendUInt32(pflags, to: &payload)
        appendUInt32(0, to: &payload) // empty ATTRS flags
        return frame(payload)
    }

    public static func encodeRead(id: UInt32, handle: Data, offset: UInt64, length: UInt32) -> Data {
        var payload = Data()
        payload.append(PacketType.read)
        appendUInt32(id, to: &payload)
        appendBytes(handle, to: &payload)
        appendUInt64(offset, to: &payload)
        appendUInt32(length, to: &payload)
        return frame(payload)
    }

    public static func encodeClose(id: UInt32, handle: Data) -> Data {
        var payload = Data()
        payload.append(PacketType.close)
        appendUInt32(id, to: &payload)
        appendBytes(handle, to: &payload)
        return frame(payload)
    }

    public static func decodeResponse(_ payload: Data) throws -> SFTPResponse {
        var reader = Reader(payload)
        let type = try reader.readUInt8()
        switch type {
        case PacketType.version:
            let version = try reader.readUInt32()
            return .version(version)
        case PacketType.status:
            let id = try reader.readUInt32()
            let codeRaw = try reader.readUInt32()
            let message = (try? reader.readString()) ?? ""
            return .status(id: id, code: SFTPStatusCode(rawValue: codeRaw), message: message)
        case PacketType.handle:
            let id = try reader.readUInt32()
            let handle = try reader.readBytes()
            return .handle(id: id, handle: handle)
        case PacketType.data:
            let id = try reader.readUInt32()
            let bytes = try reader.readBytes()
            return .data(id: id, data: bytes)
        case PacketType.name:
            let id = try reader.readUInt32()
            let count = try reader.readUInt32()
            var entries: [SFTPNameEntry] = []
            entries.reserveCapacity(Int(min(count, 4096)))
            for _ in 0..<count {
                let filename = try reader.readString()
                let longname = try reader.readString()
                let attrs = try readAttrs(&reader)
                entries.append(SFTPNameEntry(filename: filename, longname: longname, attrs: attrs))
            }
            return .name(id: id, entries: entries)
        case PacketType.attrs:
            let id = try reader.readUInt32()
            let attrs = try readAttrs(&reader)
            return .attrs(id: id, attrs: attrs)
        default:
            throw SFTPCodecError.unexpectedPacketType(type)
        }
    }

    // MARK: - Helpers

    private static func readAttrs(_ reader: inout Reader) throws -> SFTPAttrs {
        let flags = try reader.readUInt32()
        var size: UInt64?
        var permissions: UInt32?
        var mtime: UInt32?

        if (flags & AttrFlags.size) != 0 {
            size = try reader.readUInt64()
        }
        if (flags & AttrFlags.uidgid) != 0 {
            _ = try reader.readUInt32()
            _ = try reader.readUInt32()
        }
        if (flags & AttrFlags.permissions) != 0 {
            permissions = try reader.readUInt32()
        }
        if (flags & AttrFlags.acmodtime) != 0 {
            _ = try reader.readUInt32() // atime
            mtime = try reader.readUInt32()
        }
        if (flags & AttrFlags.extended) != 0 {
            let extCount = try reader.readUInt32()
            for _ in 0..<extCount {
                _ = try reader.readBytes()
                _ = try reader.readBytes()
            }
        }
        return SFTPAttrs(size: size, permissions: permissions, mtime: mtime)
    }

    private static func frame(_ payload: Data) -> Data {
        var packet = Data(capacity: 4 + payload.count)
        appendUInt32(UInt32(payload.count), to: &packet)
        packet.append(payload)
        return packet
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendBytes(_ bytes: Data, to data: inout Data) {
        appendUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    private static func appendString(_ value: String, to data: inout Data) {
        appendBytes(Data(value.utf8), to: &data)
    }

    private struct Reader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        mutating func readUInt8() throws -> UInt8 {
            guard offset < data.endIndex else { throw SFTPCodecError.truncatedPacket }
            let byte = data[offset]
            offset += 1
            return byte
        }

        mutating func readUInt32() throws -> UInt32 {
            guard data.endIndex - offset >= 4 else { throw SFTPCodecError.truncatedPacket }
            let v =
                (UInt32(data[offset]) << 24) |
                (UInt32(data[offset + 1]) << 16) |
                (UInt32(data[offset + 2]) << 8) |
                UInt32(data[offset + 3])
            offset += 4
            return v
        }

        mutating func readUInt64() throws -> UInt64 {
            let hi = UInt64(try readUInt32())
            let lo = UInt64(try readUInt32())
            return (hi << 32) | lo
        }

        mutating func readBytes() throws -> Data {
            let length = Int(try readUInt32())
            guard length >= 0, data.endIndex - offset >= length else {
                throw SFTPCodecError.truncatedPacket
            }
            let slice = data.subdata(in: offset ..< (offset + length))
            offset += length
            return slice
        }

        mutating func readString() throws -> String {
            let bytes = try readBytes()
            guard let string = String(data: bytes, encoding: .utf8) else {
                throw SFTPCodecError.invalidUTF8
            }
            return string
        }
    }
}
