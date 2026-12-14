#if os(macOS)
  import Darwin
  import Foundation
  @testable import RecoveryAccountCore
  import XCTest

  final class RecoveryBlessProbeTests: XCTestCase {
    private final class Fixture {
      let record = RecoveryAccountRecord(
        target: RecoveryAccountTarget(
          volumeName: "Omarchy", systemUUID: "11111111-1111-4111-8111-111111111111",
          dataUUID: "22222222-2222-4222-8222-222222222222",
          groupUUID: "33333333-3333-4333-8333-333333333333",
          prebootUUID: "44444444-4444-4444-8444-444444444444"),
        username: "owner", generatedUID: "55555555-5555-4555-8555-555555555555",
        phase: "awaiting-ownership")
      let system = URL(fileURLWithPath: "/Volumes/Omarchy 2")
      let secret = "fixture-only-password"
      var blessStatus: Int32 = 0
      var blessThrows = false
      var wasOwner = false
      var grantsOwnership = false
      var finalizationFails = false
      var events: [String] = []
      var messages: [String] = []

      func perform() throws -> RecoveryBlessProbe.Outcome {
        try RecoveryBlessProbe.perform(
          record, system: system, password: Data(secret.utf8),
          users: {
            let after = !self.events.isEmpty
            self.events.append(after ? "users after" : "users before")
            return [
              [
                "APFSCryptoUserUUID": self.record.generatedUID,
                "APFSCryptoUserType": "Unknown",
                "VolumeOwner": after ? self.grantsOwnership : self.wasOwner,
              ]
            ]
          },
          verifySystem: { self.events.append("verify System") },
          run: { executable, arguments, input, timeout in
            XCTAssertEqual(executable, "/usr/sbin/bless")
            XCTAssertFalse(arguments.contains { $0.contains(self.secret) })
            if arguments == ["--getBoot"] {
              self.events.append("getBoot")
              XCTAssertTrue(input.isEmpty)
              XCTAssertEqual(timeout, 10)
              return AccountCommandResult(status: 0, output: Data("/dev/disk7s1".utf8))
            }
            self.events.append("bless")
            XCTAssertEqual(
              arguments,
              [
                "--setBoot", "--mount", self.system.path, "--user", self.record.username,
                "--stdinpass",
              ])
            XCTAssertEqual(input, Data((self.secret + "\n").utf8))
            XCTAssertEqual(timeout, 60)
            if self.blessThrows { throw AccountSetupFailure("timeout; echoed \(self.secret)") }
            return AccountCommandResult(
              status: self.blessStatus, output: Data("bless diagnostic \(self.secret)\n".utf8))
          },
          finalize: {
            self.events.append("finalize")
            if self.finalizationFails { throw AccountSetupFailure("native metadata unavailable") }
            var result = self.record
            result.phase = "finalized"
            return result
          },
          log: { self.messages.append($0) })
      }
    }

    func testOwnershipGrantFinalizesAndRequestsDirectRestart() throws {
      let fixture = Fixture()
      fixture.grantsOwnership = true
      let result = try fixture.perform()
      XCTAssertEqual(result.record.phase, "finalized")
      XCTAssertTrue(result.restartDirectly)
      XCTAssertEqual(
        fixture.events,
        ["users before", "verify System", "bless", "getBoot", "users after", "finalize"])
      let log = fixture.messages.joined(separator: "\n")
      XCTAssertTrue(log.contains("Type=Unknown VolumeOwner=false"))
      XCTAssertTrue(log.contains("Type=Unknown VolumeOwner=true"))
      XCTAssertTrue(log.contains("bless exit 0; stdout/stderr:\nbless diagnostic [redacted]"))
      XCTAssertTrue(log.contains("bless --getBoot exit 0; stdout/stderr:\n/dev/disk7s1"))
      XCTAssertFalse(log.contains(fixture.secret))
    }

    func testRefusedOrTimedOutBlessLeavesStartupDiskHandoff() throws {
      for timedOut in [false, true] {
        let fixture = Fixture()
        fixture.blessStatus = 1
        fixture.blessThrows = timedOut
        let result = try fixture.perform()
        XCTAssertEqual(result.record, fixture.record)
        XCTAssertFalse(result.restartDirectly)
        XCTAssertFalse(fixture.events.contains("finalize"))
        XCTAssertEqual(fixture.events.last, "users after")
        let log = fixture.messages.joined(separator: "\n")
        XCTAssertTrue(log.contains(timedOut ? "command did not complete: timeout" : "bless exit 1"))
        XCTAssertFalse(log.contains(fixture.secret))
      }
    }

    func testSuccessfulBlessWithoutOwnershipLeavesStartupDiskHandoff() throws {
      let fixture = Fixture()
      let result = try fixture.perform()
      XCTAssertEqual(result.record, fixture.record)
      XCTAssertFalse(result.restartDirectly)
      XCTAssertFalse(fixture.events.contains("finalize"))
    }

    func testAlreadyOwnedAccountDoesNotInvokeBless() throws {
      let fixture = Fixture()
      fixture.wasOwner = true
      XCTAssertFalse(try fixture.perform().restartDirectly)
      XCTAssertEqual(fixture.events, ["users before"])
    }

    func testFinalizationFailureRequiresRetryAndDoesNotReturnRestartDisposition() throws {
      let fixture = Fixture()
      fixture.grantsOwnership = true
      fixture.finalizationFails = true
      XCTAssertThrowsError(try fixture.perform()) { error in
        XCTAssertEqual(
          error.localizedDescription,
          "Ownership was granted, but the recovery account could not finish. Enter its password and try again."
        )
      }
      XCTAssertEqual(fixture.events.last, "finalize")
      XCTAssertTrue(fixture.messages.last?.contains("native metadata unavailable") == true)
    }

    func testPersistentLogAppendsPrivatelyAndRefusesLinkedPaths() throws {
      let fm = FileManager.default
      let system = try fm.url(
        for: .itemReplacementDirectory, in: .userDomainMask,
        appropriateFor: fm.temporaryDirectory, create: true)
      defer { try? fm.removeItem(at: system) }
      let state = system.appendingPathComponent("Aurora/Recovery/State")
      try fm.createDirectory(at: state, withIntermediateDirectories: true)
      let log = state.appendingPathComponent("bless-probe.log")
      try RecoveryBlessProbeLog.append("before", system: system)
      try RecoveryBlessProbeLog.append("after", system: system)
      XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "before\nafter\n")
      var info = stat()
      XCTAssertEqual(lstat(log.path, &info), 0)
      XCTAssertEqual(info.st_mode & 0o777, 0o600)

      let saved = system.appendingPathComponent("saved.log")
      try fm.moveItem(at: log, to: saved)
      try fm.createSymbolicLink(at: log, withDestinationURL: saved)
      XCTAssertThrowsError(try RecoveryBlessProbeLog.append("symlink", system: system))
      try fm.removeItem(at: log)
      try fm.linkItem(at: saved, to: log)
      XCTAssertThrowsError(try RecoveryBlessProbeLog.append("hard link", system: system))
      try fm.removeItem(at: state)
      try fm.createSymbolicLink(at: state, withDestinationURL: system)
      XCTAssertThrowsError(try RecoveryBlessProbeLog.append("directory link", system: system))
      XCTAssertEqual(try String(contentsOf: saved, encoding: .utf8), "before\nafter\n")
    }
  }
#endif
