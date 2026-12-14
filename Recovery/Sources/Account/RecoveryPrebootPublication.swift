import CryptoKit
import Darwin
import Foundation

struct RecoveryPrebootPublication {
  private struct Journal: Codable {
    let target: RecoveryAccountTarget
    let id: UUID
    let original: String
    let files: [String]
  }

  private struct Entry: Codable, Equatable {
    let path: String
    let mode: UInt16
    let uid: UInt32
    let gid: UInt32
    let flags: UInt32
    let contents: String?
    let attributes: [String: String]
  }

  let context: RecoveryAccountInstaller.Context
  private var target: RecoveryAccountTarget { context.target }
  private var group: URL { context.preboot.appendingPathComponent(target.groupUUID) }
  private var state: URL { context.state.deletingLastPathComponent() }
  private var pending: URL { state.appendingPathComponent("preboot-publication.pending.json") }
  private var marker: URL { context.system.appendingPathComponent(".IAPhysicalMedia") }
  private var files: [URL] {
    [
      marker, context.state,
      context.system.appendingPathComponent(RecoveryAccountInstaller.pointerRelativePath),
    ]
  }

  private func snapshot(_ id: UUID) -> URL {
    context.preboot.appendingPathComponent(".omarchy-preboot-" + id.uuidString)
  }

  private func fileBackup(_ id: UUID) -> URL {
    state.appendingPathComponent("preboot-publication-" + id.uuidString)
  }

  func publish(
    _ record: RecoveryAccountRecord, users: () throws -> [[String: Any]],
    update: () throws -> Void, save: (RecoveryAccountRecord) throws -> Void,
    log: (String) -> Void = { _ in },
    read: (URL, Int) throws -> Data = RecoveryAccountInstaller.protectedRead
  ) throws -> RecoveryAccountRecord {
    try resume()
    guard record.target == target, record.phase == "awaiting-ownership",
      try eligible(record, users: users())
    else { return record }
    try requireDirectDirectory(context.preboot)
    try requireDirectDirectory(group)
    try requireDirectDirectory(context.database)
    try requireDirectDirectory(state)
    let disabled = context.system.appendingPathComponent("IAPhysicalMedia-disabled.plist")
    let launcher = try read(disabled, 65536)
    try validateLauncher(launcher)
    if try info(marker) != nil { try validateLauncher(read(marker, 65536)) }
    let id = UUID()
    let backup = snapshot(id)
    let original = try tree(group)
    guard !containsToken(original) else {
      throw AccountSetupFailure("The Preboot group already contains a native disk token.")
    }
    let backupFiles = fileBackup(id)
    let transaction = try RecoveryFileTransaction(directory: backupFiles, files: files)
    let published: RecoveryAccountRecord
    do {
      let flags = copyfile_flags_t(
        COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
      guard copyfile(group.path, backup.path, nil, flags) == 0 else {
        throw AccountSetupFailure("Could not copy the Preboot group (errno \(errno)).")
      }
      guard try tree(backup) == original else {
        throw AccountSetupFailure("The whole-group Preboot backup did not verify.")
      }
      try RecoveryFileTransaction.flushTree(backup)
      try RecoveryFileTransaction.flushDirectory(context.preboot)
      let journal = Journal(
        target: target, id: id, original: try digest(original), files: files.map(\.path))
      let outside = try outsideGroup()
      try RecoveryFileTransaction.write(try JSONEncoder().encode(journal), to: pending)
      guard try eligible(record, users: users()) else {
        throw AccountSetupFailure("The target crypto user changed before Preboot publication.")
      }
      try update()
      guard try outsideGroup() == outside else {
        throw AccountSetupFailure("Native Preboot update changed files outside the target group.")
      }
      guard try !containsToken(tree(group)) else {
        throw AccountSetupFailure("Native Preboot update wrote an unexpected disk token.")
      }
      try requireDirectDirectory(context.metadata)
      try RecoveryAccountInstaller.verifyPrebootUsers(record) {
        try read(context.metadata.appendingPathComponent($0), 4 << 20)
      }
      guard try eligible(record, users: users()) else {
        throw AccountSetupFailure("The target crypto user changed during Preboot publication.")
      }
      try RecoveryFileTransaction.flushTree(group)
      try RecoveryFileTransaction.flushDirectory(context.preboot)
      try RecoveryFileTransaction.write(launcher, to: marker)
      var updated = record
      updated.prebootPublished = true
      try save(updated)
      try transaction.commit()
      published = updated
    } catch {
      if try info(pending) != nil {
        try resume()
      } else {
        try removeBackup(backup)
        try removeBackup(backupFiles)
      }
      throw error
    }
    do { try finish(id) } catch {
      log(
        "Committed Recovery Preboot publication cleanup needs retry: \(error.localizedDescription)")
    }
    return published
  }

  func resume() throws {
    guard let status = try info(pending) else { return }
    guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(),
      status.st_mode & 0o077 == 0, status.st_size > 0, status.st_size <= 65536
    else { throw AccountSetupFailure("The Preboot publication journal is not trusted.") }
    try requireDirectDirectory(state)
    let saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: pending))
    guard saved.target == target else {
      throw AccountSetupFailure("The interrupted Preboot publication targets another installation.")
    }
    try requireDirectDirectory(context.preboot)
    let backup = snapshot(saved.id)
    let rollback = fileBackup(saved.id)
    let committed = Data("committed\n".utf8)
    let transaction = try RecoveryFileTransaction.resume(
      directory: rollback, files: files, originalFiles: saved.files.map { URL(fileURLWithPath: $0) }
    )
    if (try? Data(contentsOf: rollback.appendingPathComponent("status"))) != committed {
      if (try? digest(tree(group))) != saved.original {
        guard try digest(tree(backup)) == saved.original else {
          throw AccountSetupFailure("The saved Preboot group did not verify.")
        }
        let result: Int32
        if try info(group) == nil {
          result = rename(backup.path, group.path)
        } else {
          result = renameatx_np(AT_FDCWD, backup.path, AT_FDCWD, group.path, UInt32(RENAME_SWAP))
        }
        guard result == 0 else {
          throw AccountSetupFailure("Could not restore the original Preboot group.")
        }
        try RecoveryFileTransaction.flushDirectory(context.preboot)
      }
      try transaction.restore()
    }
    try finish(saved.id)
  }

  private func finish(_ id: UUID) throws {
    try removeBackup(snapshot(id))
    try RecoveryFileTransaction.flushDirectory(context.preboot)
    try FileManager.default.removeItem(at: pending)
    try RecoveryFileTransaction.flushDirectory(state)
    try removeBackup(fileBackup(id))
  }

  private func removeBackup(_ path: URL) throws {
    guard try info(path) != nil else { return }
    for entry in try tree(path).reversed() where entry.flags != 0 && entry.mode & S_IFMT != S_IFLNK
    {
      let url = entry.path.isEmpty ? path : path.appendingPathComponent(entry.path)
      guard chflags(url.path, 0) == 0 else {
        throw AccountSetupFailure("Could not remove saved Preboot metadata.")
      }
    }
    try FileManager.default.removeItem(at: path)
  }

  private func eligible(_ record: RecoveryAccountRecord, users: [[String: Any]]) -> Bool {
    let matches = users.filter {
      ($0["APFSCryptoUserUUID"] as? String)?.uppercased() == record.generatedUID
    }
    return matches.count == 1 && matches[0]["VolumeOwner"] as? Bool != true
  }

  private func validateLauncher(_ bytes: Data) throws {
    guard
      let plist = try PropertyListSerialization.propertyList(from: bytes, format: nil)
        as? [String: Any], plist["AppName"] as? String == "Omarchy Installer.app"
    else {
      throw AccountSetupFailure("The saved Recovery launcher belongs to another application.")
    }
  }

  private func containsToken(_ entries: [Entry]) -> Bool {
    entries.contains {
      ($0.path as NSString).lastPathComponent.lowercased() == "secureaccesstoken.plist"
    }
  }

  private func outsideGroup() throws -> [String: String] {
    let entries = try FileManager.default.contentsOfDirectory(atPath: context.preboot.path)
    return try Dictionary(
      uniqueKeysWithValues: entries.filter { $0 != target.groupUUID }.map {
        ($0, try digest(tree(context.preboot.appendingPathComponent($0))))
      })
  }

  private func info(_ url: URL) throws -> stat? {
    var result = stat()
    if lstat(url.path, &result) == 0 { return result }
    if errno == ENOENT { return nil }
    throw AccountSetupFailure("Could not inspect Preboot publication metadata.")
  }

  private func requireDirectDirectory(_ url: URL) throws {
    guard url.resolvingSymlinksInPath().path == url.standardizedFileURL.path,
      let status = try info(url), status.st_mode & S_IFMT == S_IFDIR
    else { throw AccountSetupFailure("A Preboot publication directory is indirect or missing.") }
  }

  private func digest(_ entries: [Entry]) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return RecoveryDigest.sha256(try encoder.encode(entries))
  }

  private func tree(_ root: URL) throws -> [Entry] {
    guard let rootInfo = try info(root) else {
      throw AccountSetupFailure("A Preboot metadata entry disappeared.")
    }
    var result = [Entry]()
    func visit(_ url: URL, relative: String) throws {
      guard let status = try info(url), status.st_dev == rootInfo.st_dev else {
        throw AccountSetupFailure("A Preboot metadata entry moved to another volume.")
      }
      let type = status.st_mode & S_IFMT
      let contents: String?
      switch type {
      case S_IFLNK:
        contents = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
      case S_IFREG:
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AccountSetupFailure("Could not read Preboot metadata.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: 1 << 20), !bytes.isEmpty {
          hash.update(data: bytes)
        }
        contents = hash.finalize().map { String(format: "%02x", $0) }.joined()
      case S_IFDIR:
        contents = nil
      default:
        throw AccountSetupFailure("Preboot contains an unsupported metadata entry.")
      }
      result.append(
        Entry(
          path: relative, mode: status.st_mode, uid: status.st_uid, gid: status.st_gid,
          flags: status.st_flags, contents: contents, attributes: try attributes(url)))
      if type == S_IFDIR {
        for name in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
          try visit(
            url.appendingPathComponent(name),
            relative: relative.isEmpty ? name : relative + "/" + name)
        }
      }
    }
    try visit(root, relative: "")
    return result
  }

  private func attributes(_ url: URL) throws -> [String: String] {
    func read(_ get: (UnsafeMutableRawPointer?, Int) -> Int) throws -> Data {
      let size = get(nil, 0)
      guard size >= 0 else {
        throw AccountSetupFailure("Could not read Preboot extended attributes.")
      }
      var data = Data(count: size)
      guard data.withUnsafeMutableBytes({ get($0.baseAddress, size) }) == size else {
        throw AccountSetupFailure("Preboot extended attributes changed during inspection.")
      }
      return data
    }
    let names = try read {
      listxattr(url.path, $0?.assumingMemoryBound(to: CChar.self), $1, XATTR_NOFOLLOW)
    }
    return try Dictionary(
      uniqueKeysWithValues: names.split(separator: 0).map {
        let name = String(decoding: $0, as: UTF8.self)
        let data = try read { getxattr(url.path, name, $0, $1, 0, XATTR_NOFOLLOW) }
        return (name, RecoveryDigest.sha256(data))
      })
  }
}
