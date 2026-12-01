import XCTest
@testable import BentoFilePreviewKit

final class SFTPWireCodecTests: XCTestCase {
    func testEncodeAndFrameRoundTripsRequestPayloads() throws {
        var decoder = SFTPFrameDecoder()

        let frames = try decoder.feed(
            SFTPWireCodec.encodeInit(version: 3) +
            SFTPWireCodec.encodeRealPath(id: 7, path: ".") +
            SFTPWireCodec.encodeStat(id: 8, path: "/tmp/file.txt") +
            SFTPWireCodec.encodeOpenDir(id: 9, path: "/tmp") +
            SFTPWireCodec.encodeReadDir(id: 10, handle: Data([1, 2, 3])) +
            SFTPWireCodec.encodeOpen(id: 11, path: "/tmp/file.txt") +
            SFTPWireCodec.encodeRead(id: 12, handle: Data([1, 2, 3]), offset: 4096, length: 32768) +
            SFTPWireCodec.encodeClose(id: 13, handle: Data([1, 2, 3]))
        )
        XCTAssertEqual(frames.count, 8)
        XCTAssertEqual(frames[0], Data([1, 0, 0, 0, 3]))
        XCTAssertEqual(frames[1][0], SFTPWireCodec.PacketType.realPath)
        XCTAssertEqual(frames[2][0], SFTPWireCodec.PacketType.stat)
        XCTAssertEqual(frames[3][0], SFTPWireCodec.PacketType.openDir)
        XCTAssertEqual(frames[4][0], SFTPWireCodec.PacketType.readDir)
        XCTAssertEqual(frames[5][0], SFTPWireCodec.PacketType.open)
        XCTAssertEqual(frames[6][0], SFTPWireCodec.PacketType.read)
        XCTAssertEqual(frames[7][0], SFTPWireCodec.PacketType.close)
    }

    func testFrameDecoderHandlesSplitAndCoalescedChunks() throws {
        var decoder = SFTPFrameDecoder()
        let packetA = framedPayload(Data([2, 0, 0, 0, 3])) // VERSION 3
        let packetB = framedPayload(Data([102, 0, 0, 0, 9, 0, 0, 0, 2, 0xAA, 0xBB])) // HANDLE
        let stream = packetA + packetB

        var collected: [Data] = []
        for idx in stride(from: 0, to: stream.count, by: 3) {
            let end = min(stream.count, idx + 3)
            collected.append(contentsOf: try decoder.feed(stream.subdata(in: idx..<end)))
        }
        XCTAssertEqual(collected.count, 2)
        XCTAssertEqual(try SFTPWireCodec.decodeResponse(collected[0]), .version(3))
        XCTAssertEqual(try SFTPWireCodec.decodeResponse(collected[1]), .handle(id: 9, handle: Data([0xAA, 0xBB])))
    }

    func testFrameDecoderRejectsOversizedFrame() {
        var decoder = SFTPFrameDecoder()
        var header = Data()
        var oversized = (SFTPFrameDecoder.maxFrameLength + 1).bigEndian
        withUnsafeBytes(of: &oversized) { header.append(contentsOf: $0) }
        XCTAssertThrowsError(try decoder.feed(header)) { error in
            XCTAssertEqual(error as? SFTPCodecError, .frameTooLarge(SFTPFrameDecoder.maxFrameLength + 1))
        }
    }

    func testDecodeStatusDataNameAndAttrsWithExtendedFields() throws {
        // STATUS
        var status = Data([101])
        appendUInt32(42, to: &status)
        appendUInt32(2, to: &status) // NO_SUCH_FILE
        appendString("No such file", to: &status)
        appendString("en", to: &status)
        XCTAssertEqual(
            try SFTPWireCodec.decodeResponse(status),
            .status(id: 42, code: .noSuchFile, message: "No such file")
        )

        // DATA
        var dataPkt = Data([103])
        appendUInt32(43, to: &dataPkt)
        appendBytes(Data("hello".utf8), to: &dataPkt)
        XCTAssertEqual(try SFTPWireCodec.decodeResponse(dataPkt), .data(id: 43, data: Data("hello".utf8)))

        // ATTRS with SIZE | UIDGID | PERMISSIONS | ACMODTIME | EXTENDED
        var attrsPkt = Data([105])
        appendUInt32(44, to: &attrsPkt)
        appendUInt32(0x8000_000F, to: &attrsPkt)
        appendUInt64(123456, to: &attrsPkt)
        appendUInt32(501, to: &attrsPkt)
        appendUInt32(20, to: &attrsPkt)
        appendUInt32(0o100644, to: &attrsPkt)
        appendUInt32(1_700_000_000, to: &attrsPkt)
        appendUInt32(1_700_000_123, to: &attrsPkt)
        appendUInt32(1, to: &attrsPkt) // 1 extended pair
        appendString("ext@example", to: &attrsPkt)
        appendString("val", to: &attrsPkt)

        let decodedAttrs = try SFTPWireCodec.decodeResponse(attrsPkt)
        XCTAssertEqual(
            decodedAttrs,
            .attrs(id: 44, attrs: SFTPAttrs(size: 123456, permissions: 0o100644, mtime: 1_700_000_123))
        )

        // NAME
        var namePkt = Data([104])
        appendUInt32(45, to: &namePkt)
        appendUInt32(1, to: &namePkt)
        appendString("docs", to: &namePkt)
        appendString("drwxr-xr-x 2 nova staff 64 docs", to: &namePkt)
        appendUInt32(0x0000_0004, to: &namePkt)
        appendUInt32(0o040755, to: &namePkt)
        XCTAssertEqual(
            try SFTPWireCodec.decodeResponse(namePkt),
            .name(id: 45, entries: [
                SFTPNameEntry(
                    filename: "docs",
                    longname: "drwxr-xr-x 2 nova staff 64 docs",
                    attrs: SFTPAttrs(size: nil, permissions: 0o040755, mtime: nil)
                )
            ])
        )
    }

    func testRoundTripAgainstMacOSSFTPServer() throws {
        let sftpServerPath = "/usr/libexec/sftp-server"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: sftpServerPath), "sftp-server unavailable")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SFTPWireCodecTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let largePayload = Data((0..<(100 * 1024)).map { UInt8($0 & 0xFF) })
        let fileURL = tempDir.appendingPathComponent("payload.bin")
        try largePayload.write(to: fileURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: sftpServerPath)
        let toServer = Pipe()
        let fromServer = Pipe()
        proc.standardInput = toServer
        proc.standardOutput = fromServer
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            try? toServer.fileHandleForWriting.close()
            proc.terminate()
            proc.waitUntilExit()
        }

        var decoder = SFTPFrameDecoder()
        func sendAndRead(_ packet: Data) throws -> SFTPResponse {
            try toServer.fileHandleForWriting.write(contentsOf: packet)
            while true {
                let chunk = fromServer.fileHandleForReading.availableData
                XCTAssertFalse(chunk.isEmpty, "Unexpected EOF from sftp-server")
                let frames = try decoder.feed(chunk)
                if let first = frames.first {
                    return try SFTPWireCodec.decodeResponse(first)
                }
            }
        }

        // 1. INIT / VERSION
        let versionResp = try sendAndRead(SFTPWireCodec.encodeInit(version: 3))
        XCTAssertEqual(versionResp, .version(3))

        // 2. REALPATH(".")
        let homeResp = try sendAndRead(SFTPWireCodec.encodeRealPath(id: 1, path: "."))
        guard case .name(1, let homeEntries) = homeResp, let resolvedHome = homeEntries.first?.filename else {
            return XCTFail("Expected .name for REALPATH, got \(homeResp)")
        }
        XCTAssertTrue(resolvedHome.hasPrefix("/"))

        // 3. STAT file & missing file
        let statResp = try sendAndRead(SFTPWireCodec.encodeStat(id: 2, path: fileURL.path))
        guard case .attrs(2, let attrs) = statResp else {
            return XCTFail("Expected .attrs, got \(statResp)")
        }
        XCTAssertEqual(attrs.size, UInt64(largePayload.count))
        XCTAssertTrue(attrs.isRegular)

        let missingResp = try sendAndRead(SFTPWireCodec.encodeStat(id: 3, path: tempDir.appendingPathComponent("missing").path))
        guard case .status(3, let code, _) = missingResp else {
            return XCTFail("Expected .status, got \(missingResp)")
        }
        XCTAssertEqual(code, .noSuchFile)

        // 4. OPENDIR / READDIR / CLOSE
        guard case .handle(4, let dirHandle) = try sendAndRead(SFTPWireCodec.encodeOpenDir(id: 4, path: tempDir.path)) else {
            return XCTFail("Expected dir handle")
        }
        var foundNames: [String] = []
        var reqID: UInt32 = 10
        while true {
            reqID += 1
            let resp = try sendAndRead(SFTPWireCodec.encodeReadDir(id: reqID, handle: dirHandle))
            switch resp {
            case .name(_, let entries):
                foundNames.append(contentsOf: entries.map(\.filename))
            case .status(_, .eof, _):
                break
            default:
                XCTFail("Unexpected READDIR response \(resp)")
            }
            if case .status(_, .eof, _) = resp { break }
        }
        XCTAssertTrue(foundNames.contains("payload.bin"))
        _ = try sendAndRead(SFTPWireCodec.encodeClose(id: 99, handle: dirHandle))

        // 5. Multi-chunk OPEN / READ across 64 KiB boundary / CLOSE
        guard case .handle(100, let fileHandle) = try sendAndRead(SFTPWireCodec.encodeOpen(id: 100, path: fileURL.path)) else {
            return XCTFail("Expected file handle")
        }
        var received = Data()
        var offset: UInt64 = 0
        reqID = 100
        while received.count < largePayload.count {
            reqID += 1
            let resp = try sendAndRead(SFTPWireCodec.encodeRead(id: reqID, handle: fileHandle, offset: offset, length: 32768))
            switch resp {
            case .data(_, let bytes):
                received.append(bytes)
                offset += UInt64(bytes.count)
            case .status(_, .eof, _):
                break
            default:
                XCTFail("Unexpected READ response \(resp)")
            }
            if case .status(_, .eof, _) = resp { break }
        }
        XCTAssertEqual(received, largePayload)
        let closeResp = try sendAndRead(SFTPWireCodec.encodeClose(id: 200, handle: fileHandle))
        guard case .status(200, .ok, _) = closeResp else {
            return XCTFail("Expected CLOSE .ok, got \(closeResp)")
        }
    }

    // MARK: - Helpers

    private func framedPayload(_ payload: Data) -> Data {
        var out = Data()
        appendUInt32(UInt32(payload.count), to: &out)
        out.append(payload)
        return out
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func appendUInt64(_ value: UInt64, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private func appendBytes(_ bytes: Data, to data: inout Data) {
        appendUInt32(UInt32(bytes.count), to: &data)
        data.append(bytes)
    }

    private func appendString(_ string: String, to data: inout Data) {
        appendBytes(Data(string.utf8), to: &data)
    }
}
