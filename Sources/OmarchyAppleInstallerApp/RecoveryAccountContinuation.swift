import Foundation
import RecoveryAccountCore

@MainActor
struct RecoveryAccountContinuation {
  enum LoginStatus {
    case available
    case enabled
    case unavailable
  }

  enum Launch: Equatable {
    case normal
    case finish(RecoveryAccountTarget)
    case manualInstructions
  }

  struct State: Codable {
    let target: RecoveryAccountTarget
    let expiresAt: Date
    var consumed = false
  }

  var read: () throws -> State?
  var write: (State?) throws -> Void
  var status: () -> LoginStatus
  var register: () throws -> Void
  var unregister: () throws -> Void
  var now: () -> Date = Date.init

  static func isInstalledApp(_ url: URL, home: URL) -> Bool {
    let app = url.resolvingSymlinksInPath()
    guard app.pathExtension == "app" else { return false }
    let parent = app.deletingLastPathComponent().path
    return parent == "/Applications"
      || parent == home.appendingPathComponent("Applications").resolvingSymlinksInPath().path
        && parent.hasPrefix(home.resolvingSymlinksInPath().path + "/")
  }

  func arm(for target: RecoveryAccountTarget, installedApp: Bool) -> Bool {
    guard installedApp else { return false }
    do {
      guard try read() == nil, status() == .available else { return false }
      try write(State(target: target, expiresAt: now().addingTimeInterval(24 * 60 * 60)))
    } catch {
      return false
    }
    do {
      try register()
      if status() == .enabled { return true }
    } catch {}
    cancel()
    return false
  }

  func cancel() {
    _ = consume(installedApp: true, offerFinish: false)
  }

  func consume(installedApp: Bool, offerFinish: Bool = true) -> Launch {
    guard installedApp else { return .normal }
    do {
      guard var saved = try read() else { return .normal }
      let display = offerFinish && !saved.consumed && saved.expiresAt > now()
      saved.consumed = true
      try write(saved)
      if status() != .available { try unregister() }
      try write(nil)
      return display ? .finish(saved.target) : .manualInstructions
    } catch {
      return .manualInstructions
    }
  }
}
