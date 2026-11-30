import XCTest
@testable import BentoFoundationKit

final class SSHConfigFileTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SSHConfigFileTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testParsePreservesWildcardsAndReadsIncludes() throws {
        let sshDir = tempDir.appendingPathComponent(".ssh", isDirectory: true)
        let confD = sshDir.appendingPathComponent("conf.d", isDirectory: true)
        try FileManager.default.createDirectory(at: confD, withIntermediateDirectories: true)

        let mainConfig = sshDir.appendingPathComponent("config")
        let subConfig = confD.appendingPathComponent("work.conf")

        try """
        Include conf.d/*.conf

        Host *
          ServerAliveInterval 60

        Host homebox
          HostName 192.168.1.50
          Port 2222
          User nova
          IdentityFile ~/.ssh/id_home
          ForwardAgent yes
        """.write(to: mainConfig, atomically: true, encoding: .utf8)

        try """
        Host work-dev
          HostName dev.example.com
          User ops
        """.write(to: subConfig, atomically: true, encoding: .utf8)

        let file = SSHConfigFile(url: mainConfig)
        let aliases = SSHConfigFile.loadAliases(from: mainConfig)
        XCTAssertEqual(aliases, ["work-dev", "homebox"])

        let entries = file.loadEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0], SSHConfigEntry(
            alias: "work-dev",
            hostName: "dev.example.com",
            port: 22,
            user: "ops",
            identityFile: ""
        ))
        XCTAssertEqual(entries[1], SSHConfigEntry(
            alias: "homebox",
            hostName: "192.168.1.50",
            port: 2222,
            user: "nova",
            identityFile: "~/.ssh/id_home"
        ))
    }

    func testLosslessUpsertPreservesCommentsAndAdvancedDirectives() throws {
        let sshDir = tempDir.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let mainConfig = sshDir.appendingPathComponent("config")

        let initial = """
        # Global comment
        Host bastion
          HostName bastion.internal
          User jump

        Host prod # production box
          HostName 10.0.0.1
          Port 2222
          User deploy
          ProxyJump bastion
          ForwardAgent yes

        Host *
          AddKeysToAgent yes
        """
        try initial.write(to: mainConfig, atomically: true, encoding: .utf8)

        let file = SSHConfigFile(url: mainConfig)
        try file.upsert(
            SSHConfigEntry(
                alias: "prod-web",
                hostName: "10.0.0.2",
                port: 22,
                user: "ubuntu",
                identityFile: "~/.ssh/id_prod"
            ),
            replacingAlias: "prod"
        )

        let updated = try String(contentsOf: mainConfig, encoding: .utf8)
        XCTAssertTrue(updated.contains("# Global comment"))
        XCTAssertTrue(updated.contains("Host bastion"))
        XCTAssertTrue(updated.contains("Host prod-web # production box"))
        XCTAssertTrue(updated.contains("  HostName 10.0.0.2"))
        XCTAssertFalse(updated.contains("Port 2222"))
        XCTAssertTrue(updated.contains("  User ubuntu"))
        XCTAssertTrue(updated.contains("  IdentityFile ~/.ssh/id_prod"))
        XCTAssertTrue(updated.contains("  ProxyJump bastion"))
        XCTAssertTrue(updated.contains("  ForwardAgent yes"))
        XCTAssertTrue(updated.contains("Host *\n  AddKeysToAgent yes"))
    }

    func testAppendCreatesDirAndSetsStrictPermissions() throws {
        let mainConfig = tempDir
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config")
        let file = SSHConfigFile(url: mainConfig)

        try file.upsert(SSHConfigEntry(
            alias: "mini",
            hostName: "100.64.0.9",
            port: 22,
            user: "nova",
            identityFile: ""
        ))

        let contents = try String(contentsOf: mainConfig, encoding: .utf8)
        XCTAssertEqual(contents, "Host mini\n  HostName 100.64.0.9\n  User nova\n")

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: mainConfig.deletingLastPathComponent().path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: mainConfig.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testDeleteSingleHostAndDetachFromMultiAliasHost() throws {
        let sshDir = tempDir.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let mainConfig = sshDir.appendingPathComponent("config")

        try """
        Host alpha beta
          HostName shared.example.com
          User dev

        Host gamma
          HostName gamma.example.com
        """.write(to: mainConfig, atomically: true, encoding: .utf8)

        let file = SSHConfigFile(url: mainConfig)
        try file.delete(alias: "alpha")
        var text = try String(contentsOf: mainConfig, encoding: .utf8)
        XCTAssertTrue(text.contains("Host beta\n"))
        XCTAssertFalse(text.contains("alpha"))

        try file.delete(alias: "gamma")
        text = try String(contentsOf: mainConfig, encoding: .utf8)
        XCTAssertFalse(text.contains("gamma"))
        XCTAssertTrue(text.contains("Host beta"))
    }

    func testRejectsDuplicateAliasAndWildcardAlias() throws {
        let sshDir = tempDir.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        let mainConfig = sshDir.appendingPathComponent("config")
        let file = SSHConfigFile(url: mainConfig)

        try file.upsert(SSHConfigEntry(alias: "box1", hostName: "1.1.1.1"))
        XCTAssertThrowsError(
            try file.upsert(SSHConfigEntry(alias: "box1", hostName: "2.2.2.2"))
        ) { error in
            XCTAssertEqual(error as? SSHConfigError, .duplicateAlias("box1"))
        }

        XCTAssertThrowsError(
            try file.upsert(SSHConfigEntry(alias: "box*", hostName: "2.2.2.2"))
        ) { error in
            XCTAssertEqual(error as? SSHConfigError, .invalidAlias("box*"))
        }
    }
}
