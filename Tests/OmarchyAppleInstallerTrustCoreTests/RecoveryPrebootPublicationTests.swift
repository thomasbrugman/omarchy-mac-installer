#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import OmarchyAppleInstallerTrustCore
  @testable import RecoveryAccountCore

  final class RecoveryPrebootPublicationTests: XCTestCase {
    private struct Fixture {
      let context: RecoveryAccountInstaller.Context
      let record: RecoveryAccountRecord
      var publication: RecoveryPrebootPublication { .init(context: context) }
      var group: URL { context.preboot.appendingPathComponent(record.target.groupUUID) }
      var cache: URL { group.appendingPathComponent("System/cache") }
      var marker: URL { context.system.appendingPathComponent(".IAPhysicalMedia") }
      var pointer: URL {
        context.system.appendingPathComponent(RecoveryAccountInstaller.pointerRelativePath)
      }
      var other: URL { context.preboot.appendingPathComponent("OtherGroup") }
      var original: Data { Data("original cache".utf8) }
      var matching: [[String: Any]] { [["APFSCryptoUserUUID": record.generatedUID]] }

      func save(_ record: RecoveryAccountRecord) throws {
        let bytes = try JSONEncoder().encode(record)
        try bytes.write(to: context.state, options: .atomic)
        try bytes.write(to: pointer, options: .atomic)
      }

      func output(except excluded: String? = nil) throws {
        try Data("native cache".utf8).write(to: cache)
        for name in ["AdminUserRecoveryInfo.plist", "AllUsersInfo.plist", "CryptoUserInfo.plist"] {
          let uid = name == excluded ? "wrong UUID" : record.generatedUID
          let value: Any =
            name == "AdminUserRecoveryInfo.plist"
            ? [record.username: ["GeneratedUID": uid]] : [uid]
          try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            .write(to: context.metadata.appendingPathComponent(name))
        }
      }

      func publish(
        users: [[String: Any]]? = nil, update: () throws -> Void
      ) throws -> RecoveryAccountRecord {
        try publication.publish(
          record, users: { users ?? matching }, update: update,
          save: save, read: { path, _ in try Data(contentsOf: path) })
      }

      func assertRestored(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: cache), original, file: file, line: line)
        XCTAssertTrue(
          try FileManager.default.contentsOfDirectory(atPath: context.metadata.path).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), file: file, line: line)
        XCTAssertEqual(
          try JSONDecoder().decode(RecoveryAccountRecord.self, from: Data(contentsOf: pointer)),
          record, file: file, line: line)
      }
    }

    private func fixture(_ body: (Fixture) throws -> Void) throws {
      let fm = FileManager.default
      let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
        UUID().uuidString)
      defer { try? fm.removeItem(at: root) }
      let target = RecoveryAccountTarget(
        volumeName: "Omarchy", systemUUID: UUID().uuidString, dataUUID: UUID().uuidString,
        groupUUID: UUID().uuidString, prebootUUID: UUID().uuidString)
      let context = RecoveryAccountInstaller.Context(
        target: target, system: root.appendingPathComponent("System"),
        data: root.appendingPathComponent("Data"), preboot: root.appendingPathComponent("Preboot"))
      let fixture = Fixture(
        context: context,
        record: RecoveryAccountRecord(
          target: target, username: "fixture_owner", generatedUID: UUID().uuidString,
          phase: "awaiting-ownership"))
      for url in [
        context.database, context.metadata, context.state.deletingLastPathComponent(),
        fixture.pointer.deletingLastPathComponent(), fixture.cache.deletingLastPathComponent(),
      ] {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
      }
      try fixture.save(fixture.record)
      try fixture.original.write(to: fixture.cache)
      try fixture.original.write(to: fixture.other)
      try PropertyListSerialization.data(
        fromPropertyList: ["AppName": InstallerProductIdentity.recoveryAppBundleName],
        format: .xml, options: 0
      ).write(to: context.system.appendingPathComponent("IAPhysicalMedia-disabled.plist"))
      try body(fixture)
    }

    func testMatchingNonOwnerPublishesNativeMetadataAndRearmsLauncherWithoutFinalizing() throws {
      try fixture { f in
        let record = try f.publish { try f.output() }
        XCTAssertEqual(record.phase, "awaiting-ownership")
        XCTAssertEqual(record.prebootPublished, true)
        XCTAssertEqual(
          try Data(contentsOf: f.marker),
          try Data(
            contentsOf: f.context.system.appendingPathComponent("IAPhysicalMedia-disabled.plist")))
        try RecoveryAccountInstaller.verifyPrebootUsers(record) {
          try Data(contentsOf: f.context.metadata.appendingPathComponent($0))
        }
        XCTAssertFalse(
          FileManager.default.fileExists(
            atPath: f.context.metadata.appendingPathComponent("secureaccesstoken.plist").path))
        try f.publication.resume()
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.marker.path))
      }
    }

    func testMissingMismatchedAndOwnerUsersNeverRunNativeUpdate() throws {
      try fixture { f in
        for users: [[String: Any]] in [
          [], [["APFSCryptoUserUUID": UUID().uuidString]],
          [["APFSCryptoUserUUID": f.record.generatedUID, "VolumeOwner": true]],
        ] {
          XCTAssertEqual(
            try f.publish(users: users) { XCTFail("Unexpected native update") }, f.record)
          try f.assertRestored()
        }
      }
    }

    func testNativeCommandErrorRestoresWholeGroupIncludingFlagsAndExtendedAttributes() throws {
      try fixture { f in
        let attrs = Data("fixture extended attribute".utf8)
        XCTAssertEqual(
          attrs.withUnsafeBytes {
            setxattr(f.cache.path, "org.omarchy.fixture", $0.baseAddress, $0.count, 0, 0)
          }, 0)
        XCTAssertEqual(chflags(f.cache.path, UInt32(UF_NODUMP)), 0)
        XCTAssertThrowsError(
          try f.publish {
            try f.output()
            try FileManager.default.removeItem(at: f.cache)
            throw AccountSetupFailure("fixture updatePreboot failure")
          }
        ) { XCTAssertEqual($0.localizedDescription, "fixture updatePreboot failure") }
        try f.assertRestored()
        var restored = Data(count: attrs.count)
        XCTAssertEqual(
          restored.withUnsafeMutableBytes {
            getxattr(f.cache.path, "org.omarchy.fixture", $0.baseAddress, $0.count, 0, 0)
          }, attrs.count)
        XCTAssertEqual(restored, attrs)
        var status = stat()
        XCTAssertEqual(lstat(f.cache.path, &status), 0)
        XCTAssertEqual(status.st_flags, UInt32(UF_NODUMP))
      }
    }

    func testOutsideChangeOrNativeTokenRollsBackTheTargetGroup() throws {
      try fixture { f in
        for path in [f.other, f.context.metadata.appendingPathComponent("secureaccesstoken.plist")]
        {
          XCTAssertThrowsError(
            try f.publish {
              try f.output()
              try Data("native output".utf8).write(to: path)
            })
          try f.assertRestored()
        }
        XCTAssertEqual(try Data(contentsOf: f.other), Data("native output".utf8))
      }
    }

    func testAnyMissingOrWrongUIDRollsBack() throws {
      try fixture { f in
        for name in ["AdminUserRecoveryInfo.plist", "AllUsersInfo.plist", "CryptoUserInfo.plist"] {
          XCTAssertThrowsError(try f.publish { try f.output(except: name) })
          try f.assertRestored()
          XCTAssertThrowsError(
            try f.publish {
              try f.output()
              try FileManager.default.removeItem(
                at: f.context.metadata.appendingPathComponent(name))
            })
          try f.assertRestored()
        }
      }
    }

    func testInterruptedJournalRestoresWholeGroupAndLauncherOnResume() throws {
      try fixture { f in
        // Preserve the durable journal by making rollback temporarily impossible.
        var snapshot: URL?
        var displaced: URL?
        XCTAssertThrowsError(
          try f.publication.publish(
            f.record, users: { f.matching },
            update: {
              try f.output()
              try f.original.write(to: f.marker)
              let fm = FileManager.default
              snapshot = try XCTUnwrap(
                fm.contentsOfDirectory(
                  at: f.context.preboot, includingPropertiesForKeys: nil
                ).first { $0.lastPathComponent.hasPrefix(".omarchy-preboot-") })
              displaced = f.context.preboot.appendingPathComponent("displaced")
              try fm.moveItem(at: XCTUnwrap(snapshot), to: XCTUnwrap(displaced))
              throw AccountSetupFailure("fixture interruption")
            }, save: f.save, read: { path, _ in try Data(contentsOf: path) }))
        try FileManager.default.moveItem(at: XCTUnwrap(displaced), to: XCTUnwrap(snapshot))
        try f.publication.resume()
        try f.assertRestored()
        try f.publication.resume()
      }
    }
  }
#endif
