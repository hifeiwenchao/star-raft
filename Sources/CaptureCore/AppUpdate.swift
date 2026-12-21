import Darwin
import Foundation

enum AppUpdateError: LocalizedError, Equatable {
  case location, changed, launch, recovery(String), incompatible, signature, unsignedHost, diskImage

  var errorDescription: String? {
    switch self {
    case .location: return "无法替换当前应用。请从可写位置打开已安装的星舟，并确认有权限更新该应用。"
    case .changed: return "应用或更新文件已发生变化，请重新检查更新。"
    case .launch: return "新版未能启动，已恢复原来的星舟。"
    case .recovery(let path): return "新版未能启动，无法自动恢复。原应用保留在 \(path)"
    case .incompatible: return "安装包的应用标识、版本、芯片架构或系统要求不匹配，已停止更新。"
    case .signature: return "未能验证新版的开发者签名或 Apple 公证，已停止更新。"
    case .unsignedHost: return "当前应用缺少正式开发者签名。请使用星舟正式版进行自动安装。"
    case .diskImage: return "无法读取或卸载更新磁盘映像，请重试。"
    }
  }
}

// The bundle path can be reused by another installer while the user is saving a session.
private struct DirectoryID: Equatable, Sendable {
  let device: dev_t
  let inode: ino_t

  init(_ directory: URL) throws {
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw AppUpdateError.changed
    }
    device = info.st_dev
    inode = info.st_ino
  }

  func matches(_ directory: URL) -> Bool { (try? DirectoryID(directory)) == self }
}

final class UpdateWorkspace: Sendable {
  let installed: URL
  let directory: URL
  let staged: URL
  private let directoryID: DirectoryID
  fileprivate let original: DirectoryID

  init(installed: URL) throws {
    let manager = FileManager.default
    guard installed.pathExtension == "app", !installed.pathComponents.contains("AppTranslocation"),
      manager.isWritableFile(atPath: installed.deletingLastPathComponent().path),
      try installed.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly != true else {
      throw AppUpdateError.location
    }
    self.installed = installed
    original = try DirectoryID(installed)
    // Ask Foundation for a private, unique directory on the installation volume.
    let folder = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
      appropriateFor: installed, create: true)
    do {
      try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
      directoryID = try DirectoryID(folder)
      guard directoryID.device == original.device else { throw AppUpdateError.location }
    } catch {
      try? manager.removeItem(at: folder)
      throw error
    }
    directory = folder
    staged = folder.appendingPathComponent("星舟.app", isDirectory: true)
  }

  fileprivate func cleanUp(afterRelaunch: Bool) {
    // Preserve the previous bundle unless the new instance confirmed startup.
    guard directoryID.matches(directory), original.matches(staged) == afterRelaunch else { return }
    try? FileManager.default.removeItem(at: directory)
  }

  deinit { cleanUp(afterRelaunch: false) }
}

/// Prepared off the main thread. Only the normal, approved application quit may consume this update.
public actor PreparedAppUpdate {
  let workspace: UpdateWorkspace
  private let candidate: DirectoryID
  private let verify: @Sendable (URL) throws -> Void
  private var attempted = false

  init(workspace: UpdateWorkspace, verify: @escaping @Sendable (URL) throws -> Void) throws {
    self.workspace = workspace
    self.verify = verify
    candidate = try DirectoryID(workspace.staged)
    try verify(workspace.staged)
  }

  public func install(relaunch: @MainActor @Sendable (URL) async throws -> Void) async throws {
    guard !attempted else { throw AppUpdateError.changed }
    attempted = true
    try Task.checkCancellation()
    try verify(workspace.staged)
    try Task.checkCancellation()
    try exchange(current: workspace.original, replacement: candidate)
    do {
      try await relaunch(workspace.installed)
    } catch {
      do { try exchange(current: candidate, replacement: workspace.original) }
      catch { throw AppUpdateError.recovery(workspace.staged.path) }
      throw AppUpdateError.launch
    }
    workspace.cleanUp(afterRelaunch: true)
  }

  private func exchange(current: DirectoryID, replacement: DirectoryID) throws {
    guard current.matches(workspace.installed), replacement.matches(workspace.staged) else {
      throw AppUpdateError.changed
    }
    // Atomic on the same file system. The installed path is never empty, even on failure.
    guard renameatx_np(AT_FDCWD, workspace.staged.path, AT_FDCWD, workspace.installed.path,
      UInt32(RENAME_SWAP)) == 0 else { throw AppUpdateError.location }
  }
}
