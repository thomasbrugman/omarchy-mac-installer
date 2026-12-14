import Darwin
import Foundation

struct RecoveryPrebootPublication {
  private struct Journal: Codable {
    let target: RecoveryAccountTarget
    let id: UUID
    let original: String?
    let files: [String]
    let scopes: [Scope]?
    let missingParents: [String]?
    let phase: String?
  }

  private struct Scope: Codable {
    let path: String
    let digest: String?
    let inode: UInt64?
  }

  private final class Scan {
    var remaining: Int
    let deadline: TimeInterval

    init(entries: Int, seconds: TimeInterval) {
      remaining = entries
      deadline = ProcessInfo.processInfo.systemUptime + seconds
    }

    func visit() throws {
      guard remaining > 0, ProcessInfo.processInfo.systemUptime < deadline else {
        throw AccountSetupFailure("Preboot inspection exceeded its time or entry limit.")
      }
      remaining -= 1
    }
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
  var maxEntries = 100_000
  var scanSeconds: TimeInterval = 20
  private static let scopes = ["var/db", "System/Library/Caches/com.apple.corestorage"]
  private static let parents = ["var", "System", "System/Library", "System/Library/Caches"]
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
    try resume(log: log)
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
    let backup = fileBackup(id).appendingPathComponent("write-set")
    log("Recovery Preboot publication started.")
    let scan = Scan(entries: maxEntries, seconds: scanSeconds)
    let missingParents = try Self.parents.filter {
      let path = group.appendingPathComponent($0)
      guard try info(path) != nil else { return true }
      try requireDirectDirectory(path)
      return false
    }
    let outside = try outsideGroup(missingParents: missingParents, scan: scan)
    guard !outside.keys.contains(where: { $0.hasPrefix(target.groupUUID + "/") && isToken($0) })
    else {
      throw AccountSetupFailure("The Preboot group already contains a native disk token.")
    }
    let backupFiles = fileBackup(id)
    let published: RecoveryAccountRecord
    do {
      let staging = Journal(
        target: target, id: id, original: nil, files: files.map(\.path), scopes: nil,
        missingParents: nil, phase: "backing-up")
      try RecoveryFileTransaction.write(try JSONEncoder().encode(staging), to: pending)
      let transaction = try RecoveryFileTransaction(directory: backupFiles, files: files)
      try FileManager.default.createDirectory(
        at: backup, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let scopes = try Self.scopes.enumerated().map { index, relative in
        let live = group.appendingPathComponent(relative)
        guard try info(live) != nil else { return Scope(path: relative, digest: nil, inode: nil) }
        try requireDirectDirectory(live)
        let original = try tree(live, scan: scan)
        let saved = backup.appendingPathComponent(String(index))
        let flags = copyfile_flags_t(
          COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
        guard copyfile(live.path, saved.path, nil, flags) == 0,
          try tree(saved, scan: scan) == original, let metadata = try info(saved)
        else { throw AccountSetupFailure("The scoped Preboot backup did not verify.") }
        return Scope(path: relative, digest: try digest(original), inode: metadata.st_ino)
      }
      try RecoveryFileTransaction.flushTree(backup)
      try RecoveryFileTransaction.flushDirectory(backupFiles)
      let journal = Journal(
        target: target, id: id, original: nil, files: files.map(\.path),
        scopes: scopes, missingParents: missingParents, phase: "ready")
      try RecoveryFileTransaction.write(try JSONEncoder().encode(journal), to: pending)
      log("Recovery Preboot publication backup done.")
      guard try eligible(record, users: users()) else {
        throw AccountSetupFailure("The target crypto user changed before Preboot publication.")
      }
      log("Native updatePreboot started.")
      let start = ProcessInfo.processInfo.systemUptime
      do {
        defer {
          let seconds = ProcessInfo.processInfo.systemUptime - start
          log("Native updatePreboot ended after \(String(format: "%.2f", seconds)) s.")
        }
        try update()
      }
      let post = Scan(entries: maxEntries, seconds: scanSeconds)
      guard
        try outsideGroup(missingParents: missingParents, scan: post) == outside
      else {
        throw AccountSetupFailure(
          "Native Preboot update changed files outside its measured write set.")
      }
      for scope in scopes {
        let url = group.appendingPathComponent(scope.path)
        guard try info(url) != nil else { continue }
        try requireDirectDirectory(url)
        try rejectTokens(url, scan: post)
        try RecoveryFileTransaction.flushTree(url)
        try RecoveryFileTransaction.flushDirectory(url.deletingLastPathComponent())
      }
      for parent in missingParents.reversed() {
        let url = group.appendingPathComponent(parent)
        if try info(url) != nil {
          try RecoveryFileTransaction.flushDirectory(url)
          try RecoveryFileTransaction.flushDirectory(url.deletingLastPathComponent())
        }
      }
      try requireDirectDirectory(context.metadata)
      try RecoveryAccountInstaller.verifyPrebootUsers(record) {
        try read(context.metadata.appendingPathComponent($0), 4 << 20)
      }
      guard try eligible(record, users: users()) else {
        throw AccountSetupFailure("The target crypto user changed during Preboot publication.")
      }
      log("Recovery Preboot publication verification done.")
      try RecoveryFileTransaction.write(launcher, to: marker)
      var updated = record
      updated.prebootPublished = true
      try save(updated)
      try transaction.commit()
      log("Recovery Preboot publication committed.")
      published = updated
    } catch {
      if try info(pending) != nil {
        try resume(log: log)
      } else {
        try removeBackup(backup)
        try removeBackup(backupFiles)
      }
      throw error
    }
    do { try finish(id, legacy: false) } catch {
      log(
        "Committed Recovery Preboot publication cleanup needs retry: \(error.localizedDescription)")
    }
    return published
  }

  func resume(log: (String) -> Void = { _ in }) throws {
    guard let status = try info(pending) else {
      try cleanupOrphans()
      return
    }
    guard status.st_mode & S_IFMT == S_IFREG, status.st_uid == geteuid(),
      status.st_mode & 0o077 == 0, status.st_size > 0, status.st_size <= 65536
    else { throw AccountSetupFailure("The Preboot publication journal is not trusted.") }
    try requireDirectDirectory(state)
    let saved = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: pending))
    guard saved.target == target else {
      throw AccountSetupFailure("The interrupted Preboot publication targets another installation.")
    }
    try requireDirectDirectory(context.preboot)
    let rollback = fileBackup(saved.id)
    let legacy = saved.phase == nil
    let backup = legacy ? snapshot(saved.id) : rollback.appendingPathComponent("write-set")
    if saved.phase == "backing-up" {
      log("Cleaning up an interrupted Recovery Preboot backup; native update had not started.")
      try finish(saved.id, legacy: false)
      try cleanupOrphans()
      return
    }
    guard legacy || saved.phase == "ready" else {
      throw AccountSetupFailure("The Preboot publication journal phase is not recognized.")
    }
    let transaction = try RecoveryFileTransaction.resume(
      directory: rollback, files: files, originalFiles: saved.files.map { URL(fileURLWithPath: $0) }
    )
    let outcome = try? Data(contentsOf: rollback.appendingPathComponent("status"))
    if outcome != Data("committed\n".utf8), outcome != Data("restored\n".utf8) {
      log("Rolling back interrupted or failed Recovery Preboot publication.")
      if let scopes = saved.scopes, let missingParents = saved.missingParents,
        !legacy, scopes.map(\.path) == Self.scopes,
        missingParents.allSatisfy(Self.parents.contains)
      {
        try requireDirectDirectory(group)
        try requireDirectDirectory(backup)
        for (index, scope) in scopes.enumerated() {
          let live = group.appendingPathComponent(scope.path)
          let parent = live.deletingLastPathComponent()
          if try info(parent) != nil { try requireDirectDirectory(parent) }
          guard let original = scope.digest, let inode = scope.inode else {
            if try info(parent) != nil, try info(live) != nil {
              try removeBackup(live)
              try RecoveryFileTransaction.flushDirectory(parent)
            }
            continue
          }
          let copy = backup.appendingPathComponent(String(index))
          try restoreScope(live, copy: copy, original: original, inode: inode, id: saved.id)
        }
        for relative in missingParents.reversed() {
          let path = group.appendingPathComponent(relative)
          guard try info(path) != nil else { continue }
          try requireDirectDirectory(path)
          if rmdir(path.path) != 0 {
            guard errno == ENOTEMPTY else {
              throw AccountSetupFailure("Could not remove a created Preboot parent directory.")
            }
          } else {
            try RecoveryFileTransaction.flushDirectory(path.deletingLastPathComponent())
          }
        }
      } else if saved.scopes == nil, let original = saved.original {
        // TEST-5 did not record the backup inode. An interruption during its
        // directory swap can leave the original at either path.
        if try info(backup) != nil, try digest(tree(backup)) == original {
          try replace(group, with: backup)
        } else if try digest(tree(group)) != original {
          throw AccountSetupFailure("The saved TEST-5 Preboot group did not verify.")
        }
        try RecoveryFileTransaction.flushDirectory(context.preboot)
      } else {
        throw AccountSetupFailure("The Preboot write-set journal is not recognized.")
      }
      try transaction.restore()
      log("Recovery Preboot publication rolled back.")
    }
    try finish(saved.id, legacy: legacy)
    try cleanupOrphans()
  }

  private func replace(_ live: URL, with backup: URL) throws {
    let result =
      try info(live) == nil
      ? rename(backup.path, live.path)
      : renameatx_np(AT_FDCWD, backup.path, AT_FDCWD, live.path, UInt32(RENAME_SWAP))
    guard result == 0 else {
      throw AccountSetupFailure("Could not restore the saved Preboot metadata.")
    }
  }

  private func restoreScope(_ live: URL, copy: URL, original: String, inode: UInt64, id: UUID)
    throws
  {
    func verified(_ path: URL) throws -> Bool {
      try digest(tree(path, scan: Scan(entries: maxEntries, seconds: scanSeconds))) == original
    }
    let parent = live.deletingLastPathComponent()
    let staged = parent.appendingPathComponent(".omarchy-restore-" + id.uuidString)
    if try info(staged) != nil { try removeBackup(staged) }
    if try info(live).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true,
      (try? verified(live)) == true
    {
      return
    }
    guard try info(copy)?.st_ino == inode, try verified(copy) else {
      throw AccountSetupFailure("The saved Preboot write set did not verify.")
    }
    let flags = copyfile_flags_t(
      COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW | COPYFILE_EXCL)
    guard copyfile(copy.path, staged.path, nil, flags) == 0, try verified(staged) else {
      throw AccountSetupFailure("Could not stage the saved Preboot write set for rollback.")
    }
    try RecoveryFileTransaction.flushTree(staged)
    try replace(live, with: staged)
    try RecoveryFileTransaction.flushDirectory(parent)
    try removeBackup(staged)
  }

  private func finish(_ id: UUID, legacy: Bool) throws {
    if legacy {
      try removeBackup(snapshot(id))
      try RecoveryFileTransaction.flushDirectory(context.preboot)
    }
    try FileManager.default.removeItem(at: pending)
    try RecoveryFileTransaction.flushDirectory(state)
    try removeBackup(fileBackup(id))
  }

  private func cleanupOrphans() throws {
    let scan = Scan(entries: maxEntries, seconds: scanSeconds)
    for (root, prefix) in [
      (context.preboot, ".omarchy-preboot-"), (state, "preboot-publication-"),
    ] {
      guard try info(root) != nil else { continue }
      try requireDirectDirectory(root)
      var stale = [URL]()
      try forChild(of: root) { child, name in
        try scan.visit()
        guard name.hasPrefix(prefix) else { return }
        let suffix = String(name.dropFirst(prefix.count))
        guard let id = UUID(uuidString: suffix), id.uuidString == suffix,
          let status = try info(child), status.st_mode & S_IFMT == S_IFDIR,
          status.st_uid == geteuid()
        else { return }
        stale.append(child)
      }
      for child in stale {
        guard let status = try info(child), status.st_mode & S_IFMT == S_IFDIR,
          status.st_uid == geteuid()
        else { continue }
        try removeBackup(child)
      }
      if !stale.isEmpty { try RecoveryFileTransaction.flushDirectory(root) }
    }
  }

  private func removeBackup(_ path: URL) throws {
    guard let root = try info(path) else { return }
    func unlock(_ url: URL, _ status: stat) throws {
      guard status.st_dev == root.st_dev else {
        throw AccountSetupFailure("A Preboot rollback entry is on another volume.")
      }
      let type = status.st_mode & S_IFMT
      if type != S_IFLNK,
        status.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) != 0,
        chflags(url.path, 0) != 0
      {
        throw AccountSetupFailure("Could not remove saved Preboot metadata.")
      }
      if type == S_IFDIR {
        try forChild(of: url) { child, _ in
          if let metadata = try info(child) { try unlock(child, metadata) }
        }
      }
    }
    try unlock(path, root)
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

  private func isToken(_ path: String) -> Bool {
    (path as NSString).lastPathComponent.lowercased() == "secureaccesstoken.plist"
  }

  private struct Metadata: Equatable {
    let mode: UInt16
    let inode: UInt64
    let size: Int64
    let uid: UInt32
    let gid: UInt32
    let flags: UInt32
    let mtime: Int
    let mtimeNS: Int
    let ctime: Int
    let ctimeNS: Int

    init(_ value: stat, ignoreDirectoryChurn: Bool) {
      mode = value.st_mode
      inode = value.st_ino
      size = ignoreDirectoryChurn ? 0 : value.st_size
      uid = value.st_uid
      gid = value.st_gid
      flags = value.st_flags
      mtime = ignoreDirectoryChurn ? 0 : value.st_mtimespec.tv_sec
      mtimeNS = ignoreDirectoryChurn ? 0 : value.st_mtimespec.tv_nsec
      ctime = ignoreDirectoryChurn ? 0 : value.st_ctimespec.tv_sec
      ctimeNS = ignoreDirectoryChurn ? 0 : value.st_ctimespec.tv_nsec
    }
  }

  private func outsideGroup(missingParents: [String], scan: Scan) throws
    -> [String: Metadata]
  {
    let prefix = target.groupUUID + "/"
    let scopes = Set(Self.scopes.map { prefix + $0 })
    let parents = Set(Self.parents.map { prefix + $0 } + [target.groupUUID])
    let missing = Set(missingParents.map { prefix + $0 })
    guard let root = try info(context.preboot) else {
      throw AccountSetupFailure("The Preboot mount disappeared.")
    }
    var result = [String: Metadata]()
    func visit(_ url: URL, relative: String) throws {
      try scan.visit()
      guard !scopes.contains(relative) else { return }
      guard let status = try info(url), status.st_dev == root.st_dev else {
        throw AccountSetupFailure("A Preboot metadata entry moved or disappeared.")
      }
      let directory = status.st_mode & S_IFMT == S_IFDIR
      if !(directory && missing.contains(relative)) {
        let canGainChild = missing.contains {
          ($0 as NSString).deletingLastPathComponent == relative
        }
        let directScope = scopes.contains { ($0 as NSString).deletingLastPathComponent == relative }
        result[relative] = Metadata(
          status,
          ignoreDirectoryChurn: directory && parents.contains(relative)
            && (canGainChild || directScope))
      }
      if directory {
        try forChild(of: url) { child, name in
          try visit(child, relative: relative.isEmpty ? name : relative + "/" + name)
        }
      }
    }
    try forChild(of: context.preboot) { try visit($0, relative: $1) }
    return result
  }

  private func rejectTokens(_ url: URL, scan: Scan) throws {
    try scan.visit()
    guard !isToken(url.lastPathComponent) else {
      throw AccountSetupFailure("Native Preboot update wrote an unexpected disk token.")
    }
    if try info(url).map({ $0.st_mode & S_IFMT == S_IFDIR }) == true {
      try forChild(of: url) { child, _ in try rejectTokens(child, scan: scan) }
    }
  }

  private func forChild(of url: URL, _ body: (URL, String) throws -> Void) throws {
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw AccountSetupFailure("Could not open a Preboot metadata directory.")
    }
    guard let dir = fdopendir(fd) else {
      close(fd)
      throw AccountSetupFailure("Could not list a Preboot metadata directory.")
    }
    defer { closedir(dir) }
    while true {
      errno = 0
      guard let entry = readdir(dir) else {
        guard errno == 0 else { throw AccountSetupFailure("Could not read a Preboot directory.") }
        break
      }
      let count = Int(entry.pointee.d_namlen)
      let name = withUnsafeBytes(of: &entry.pointee.d_name) {
        String(bytes: $0.prefix(count), encoding: .utf8)
      }
      guard let name else { throw AccountSetupFailure("Invalid Preboot directory entry name.") }
      if name != ".", name != ".." { try body(url.appendingPathComponent(name), name) }
    }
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

  private func tree(_ root: URL, scan: Scan? = nil) throws -> [Entry] {
    guard let rootInfo = try info(root) else {
      throw AccountSetupFailure("A Preboot metadata entry disappeared.")
    }
    var result = [Entry]()
    func visit(_ url: URL, relative: String) throws {
      try scan?.visit()
      if scan != nil, isToken(url.lastPathComponent) {
        throw AccountSetupFailure("The Preboot write set already contains a native disk token.")
      }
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
        contents = try RecoveryDigest.sha256 {
          if let scan, ProcessInfo.processInfo.systemUptime >= scan.deadline {
            throw AccountSetupFailure("Preboot content verification exceeded its time limit.")
          }
          return try handle.read(upToCount: 1 << 20)
        }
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
        var children = [(URL, String)]()
        try forChild(of: url) { child, name in
          try scan?.visit()
          children.append((child, name))
        }
        for (child, name) in children.sorted(by: { $0.1 < $1.1 }) {
          try visit(
            child,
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
