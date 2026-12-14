import Darwin
import Foundation

enum RecoveryBlessProbe {
  struct Outcome {
    let record: RecoveryAccountRecord
    var restartDirectly = false
  }

  typealias Command = (String, [String], Data, UInt32) throws -> AccountCommandResult

  static func perform(
    _ record: RecoveryAccountRecord, system: URL, password: Data,
    users: () throws -> [[String: Any]], verifySystem: () throws -> Void,
    run: Command, finalize: () throws -> RecoveryAccountRecord, log: (String) -> Void
  ) throws -> Outcome {
    let pending = Outcome(record: record)
    guard record.phase == "prepared" || record.phase == "awaiting-ownership" else {
      return pending
    }

    let secret = String(decoding: password, as: UTF8.self)
    func report(_ message: String) {
      log(
        "Recovery bless probe: "
          + (secret.isEmpty
            ? message : message.replacingOccurrences(of: secret, with: "[redacted]")))
    }
    func readUsers(_ stage: String) -> [[String: Any]]? {
      do {
        let values = try users()
        let summary = values.map { user in
          let uuid = (user["APFSCryptoUserUUID"] as? String).flatMap(UUID.init(uuidString:))
          let type = (user["Type"] ?? user["APFSCryptoUserType"]).map { String(describing: $0) }
          let owner = (user["VolumeOwner"] as? Bool).map { String($0) }
          return
            "UUID=\(uuid?.uuidString ?? "<unknown>") Type=\(type ?? "<unknown>") VolumeOwner=\(owner ?? "<unknown>")"
        }
        report(
          "crypto users \(stage): \(summary.isEmpty ? "<none>" : summary.joined(separator: "; "))")
        return values
      } catch {
        report("could not inspect crypto users \(stage): \(error.localizedDescription)")
        return nil
      }
    }
    func match(_ users: [[String: Any]]) -> [String: Any]? {
      let matches = users.filter {
        ($0["APFSCryptoUserUUID"] as? String)?.uppercased() == record.generatedUID
      }
      return matches.count == 1 ? matches[0] : nil
    }

    guard let before = readUsers("before"), let user = match(before),
      user["VolumeOwner"] as? Bool != true
    else { return pending }

    do {
      try verifySystem()
      try RecoveryAccountInstaller.validatePassword(password)
    } catch {
      report("not run: \(error.localizedDescription)")
      return pending
    }

    let bless = "/usr/sbin/bless"
    var input = password
    input.append(10)
    defer { input.resetBytes(in: 0..<input.count) }
    report("starting startup selection.")
    do {
      let result = try run(
        bless, ["--setBoot", "--mount", system.path, "--user", record.username, "--stdinpass"],
        input, 60)
      report(
        "bless exit \(result.status); stdout/stderr:\n\(String(decoding: result.output, as: UTF8.self))"
      )
    } catch {
      report("bless command did not complete: \(error.localizedDescription)")
    }
    do {
      let result = try run(bless, ["--getBoot"], Data(), 10)
      report(
        "bless --getBoot exit \(result.status); stdout/stderr:\n\(String(decoding: result.output, as: UTF8.self))"
      )
    } catch {
      report("bless --getBoot did not complete: \(error.localizedDescription)")
    }
    guard let after = readUsers("after"), let user = match(after),
      user["VolumeOwner"] as? Bool == true
    else {
      report("ownership not verified; continuing with Startup Disk.")
      return pending
    }

    do {
      let finished = try finalize()
      guard finished.phase == "finalized", finished.target == record.target,
        finished.generatedUID == record.generatedUID
      else { throw AccountSetupFailure("The existing account finalizer did not complete.") }
      report("ownership and account finalization verified.")
      return Outcome(record: finished, restartDirectly: true)
    } catch {
      report("account finalization failed: \(error.localizedDescription)")
      throw AccountSetupFailure(
        "Ownership was granted, but the recovery account could not finish. Enter its password and try again."
      )
    }
  }
}

enum RecoveryBlessProbeLog {
  static func append(_ message: String, system: URL) throws {
    let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    var directory = open(system.path, directoryFlags)
    guard directory >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    defer { close(directory) }
    var info = stat()
    for component in ["Aurora", "Recovery", "State"] {
      let next = openat(directory, component, directoryFlags)
      guard next >= 0 else { throw CocoaError(.fileWriteNoPermission) }
      close(directory)
      directory = next
      guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
      else { throw CocoaError(.fileWriteNoPermission) }
    }
    let fd = openat(
      directory, "bless-probe.log",
      O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      info.st_uid == geteuid(), info.st_mode & 0o777 == 0o600
    else { throw CocoaError(.fileWriteNoPermission) }
    try handle.write(contentsOf: Data((message + "\n").utf8))
    try handle.synchronize()
    guard fsync(directory) == 0 else { throw CocoaError(.fileWriteUnknown) }
  }
}
