import Foundation
import RecoveryAccountCore
import Testing

@testable import OmarchyAppleInstallerApp

@MainActor
struct RecoveryAccountContinuationTests {
  @Test
  func optInRegistersAndLaunchConsumesExactlyOnce() {
    let fixture = Fixture()
    #expect(fixture.continuation.consume(installedApp: true) == .normal)
    #expect(fixture.registrations == 0)

    #expect(fixture.continuation.arm(for: fixture.target, installedApp: true))
    #expect(fixture.continuation.consume(installedApp: false) == .normal)
    #expect(fixture.continuation.consume(installedApp: true) == .finish(fixture.target))
    #expect(fixture.continuation.consume(installedApp: true) == .normal)
    #expect(fixture.registrations == 1)
    #expect(fixture.unregistrations == 1)
  }

  @Test
  func unstableLocationAndExistingLoginItemAreLeftAlone() {
    let fixture = Fixture()
    let home = URL(fileURLWithPath: "/Users/tester")
    #expect(
      !RecoveryAccountContinuation.isInstalledApp(
        URL(fileURLWithPath: "/Volumes/Installer/Fixture.app"), home: home))
    #expect(
      RecoveryAccountContinuation.isInstalledApp(
        URL(fileURLWithPath: "/Applications/Fixture.app"), home: home))
    #expect(!fixture.continuation.arm(for: fixture.target, installedApp: false))

    fixture.status = .enabled
    #expect(!fixture.continuation.arm(for: fixture.target, installedApp: true))
    #expect(fixture.continuation.consume(installedApp: true) == .normal)
    #expect(fixture.registrations == 0)
    #expect(fixture.unregistrations == 0)
  }

  @Test
  func deniedOrFailedRegistrationRetainsTheManualFlow() {
    for throwsOnRegister in [false, true] {
      let fixture = Fixture()
      fixture.statusAfterRegistration = .unavailable
      fixture.throwsOnRegister = throwsOnRegister
      #expect(!fixture.continuation.arm(for: fixture.target, installedApp: true))
      #expect(fixture.registrations == 1)
      #expect(fixture.unregistrations == 1)
      #expect(fixture.state == nil)
      #expect(fixture.continuation.consume(installedApp: true) == .normal)
    }
  }

  @Test
  func expiredIntentFallsBackAndUnregisters() {
    let fixture = Fixture()
    #expect(fixture.continuation.arm(for: fixture.target, installedApp: true))
    fixture.now = fixture.now.addingTimeInterval(24 * 60 * 60)
    #expect(fixture.continuation.consume(installedApp: true) == .manualInstructions)
    #expect(fixture.continuation.consume(installedApp: true) == .normal)
    #expect(fixture.unregistrations == 1)
  }

  @Test
  func canceledShutdownDisarmsTheIntent() {
    let fixture = Fixture()
    #expect(fixture.continuation.arm(for: fixture.target, installedApp: true))
    fixture.continuation.cancel()
    #expect(fixture.unregistrations == 1)
    #expect(fixture.continuation.consume(installedApp: true) == .normal)
  }

  @Test
  func failedUnregisterRetriesWithoutOfferingFinish() {
    let fixture = Fixture()
    #expect(fixture.continuation.arm(for: fixture.target, installedApp: true))
    fixture.throwsOnUnregister = true
    #expect(fixture.continuation.consume(installedApp: true) == .manualInstructions)
    #expect(fixture.state?.consumed == true)
    fixture.throwsOnUnregister = false
    #expect(fixture.continuation.consume(installedApp: true) == .manualInstructions)
    #expect(fixture.continuation.consume(installedApp: true) == .normal)
    #expect(fixture.registrations == 1)
    #expect(fixture.unregistrations == 2)
  }

  @MainActor
  private final class Fixture {
    enum Failure: Error { case service }

    let target = RecoveryAccountTarget(
      volumeName: "Omarchy", systemUUID: "11111111-1111-4111-8111-111111111111",
      dataUUID: "22222222-2222-4222-8222-222222222222",
      groupUUID: "33333333-3333-4333-8333-333333333333",
      prebootUUID: "44444444-4444-4444-8444-444444444444")
    var now = Date(timeIntervalSince1970: 10)
    var state: RecoveryAccountContinuation.State?
    var status: RecoveryAccountContinuation.LoginStatus = .available
    var statusAfterRegistration: RecoveryAccountContinuation.LoginStatus = .enabled
    var registrations = 0
    var unregistrations = 0
    var throwsOnRegister = false
    var throwsOnUnregister = false

    var continuation: RecoveryAccountContinuation {
      RecoveryAccountContinuation(
        read: { self.state },
        write: { self.state = $0 },
        status: { self.status },
        register: {
          self.registrations += 1
          self.status = self.statusAfterRegistration
          if self.throwsOnRegister { throw Failure.service }
        },
        unregister: {
          self.unregistrations += 1
          if self.throwsOnUnregister { throw Failure.service }
          self.status = .available
        },
        now: { self.now })
    }
  }
}
