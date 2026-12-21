import Darwin
import Foundation
import Security

/// The trust anchor comes from the running binary, never the downloaded manifest.
struct UpdatePackage: Sendable {
  private static let identifier = "com.feiwenchao.star-raft"
  private let current: String
  private let version: String
  private let team: String

  init(current: String, version: String, team: String) throws {
    guard team.wholeMatch(of: #/[A-Z0-9]{10}/#) != nil else { throw AppUpdateError.unsignedHost }
    guard try ReleaseUpdate.components(current).lexicographicallyPrecedes(ReleaseUpdate.components(version)) else {
      throw AppUpdateError.incompatible
    }
    self.current = current
    self.version = version
    self.team = team
  }

  static func runningTeam() throws -> String {
    var running: SecCode?
    var code: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
      SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
      SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
      let signing = info as? [String: Any], signing[kSecCodeInfoIdentifier as String] as? String == identifier,
      let team = signing[kSecCodeInfoTeamIdentifier as String] as? String else { throw AppUpdateError.unsignedHost }
    return team
  }

  // Read fresh metadata from disk. Bundle.main caches the version of the running process.
  private func metadata(at app: URL, expected: String) -> [String: Any]? {
    let plist = app.appendingPathComponent("Contents/Info.plist")
    var file = stat()
    guard lstat(plist.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_size <= 1024 * 1024,
      let data = try? Data(contentsOf: plist),
      let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
      info["CFBundleIdentifier"] as? String == Self.identifier, info["CFBundleExecutable"] as? String == "StarRaft",
      info["CFBundleShortVersionString"] as? String == expected, info["CFBundleVersion"] as? String == expected else {
      return nil
    }
    return info
  }

  func checkInstalledVersion(at app: URL) throws {
    guard metadata(at: app, expected: current) != nil else { throw AppUpdateError.changed }
  }

  func verify(_ app: URL) throws {
    let executable = app.appendingPathComponent("Contents/MacOS/StarRaft")
    let architecture = ReleaseUpdate.platform == "macos-arm64" ? CPU_TYPE_ARM64 : CPU_TYPE_X86_64
    var file = stat()
    guard let info = metadata(at: app, expected: version),
      let minimum = info["LSMinimumSystemVersion"] as? String, Self.supports(minimum),
      lstat(executable.path, &file) == 0, file.st_mode & S_IFMT == S_IFREG,
      FileManager.default.isExecutableFile(atPath: executable.path),
      let architectures = CFBundleCopyExecutableArchitecturesForURL(executable as CFURL) as? [NSNumber],
      architectures.contains(NSNumber(value: architecture)) else { throw AppUpdateError.incompatible }

    // Match the Developer ID Application chain required by scripts/macos-signing.sh.
    let rule = """
      identifier "\(Self.identifier)" and anchor apple generic and
      certificate 1[field.1.2.840.113635.100.6.2.6] exists and
      certificate leaf[field.1.2.840.113635.100.6.1.13] exists and
      certificate leaf[subject.OU] = "\(team)" and notarized
      """
    var requirement: SecRequirement?
    var code: SecStaticCode?
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
      SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
      SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { throw AppUpdateError.signature }
  }

  private static func supports(_ minimum: String) -> Bool {
    let components = minimum.split(separator: ".", omittingEmptySubsequences: false)
    let numbers = components.compactMap { Int($0) }
    guard (1...3).contains(components.count), numbers.count == components.count,
      numbers.allSatisfy({ $0 >= 0 }) else { return false }
    return ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(
      majorVersion: numbers[0], minorVersion: numbers.count > 1 ? numbers[1] : 0,
      patchVersion: numbers.count > 2 ? numbers[2] : 0))
  }
}

enum UpdateDiskImage {
  static func extract(_ image: URL, to destination: URL) throws {
    // Keep the mount outside recursive staging cleanup, even if macOS refuses to detach it.
    let mount = FileManager.default.temporaryDirectory.appendingPathComponent("StarRaft-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    defer { rmdir(mount.path) }
    try hdiutil(["attach", image.path, "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path])
    do {
      try Task.checkCancellation()
      try copyApplication(from: mount, to: destination)
    } catch {
      try? hdiutil(["detach", mount.path])
      throw error
    }
    try hdiutil(["detach", mount.path])
  }

  static func copyApplication(from volume: URL, to destination: URL) throws {
    let source = volume.appendingPathComponent("星舟.app", isDirectory: true)
    var info = stat()
    guard lstat(source.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw AppUpdateError.incompatible
    }
    try FileManager.default.copyItem(at: source, to: destination)
  }

  private static func hdiutil(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
    process.arguments = arguments + ["-quiet"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    guard finished.wait(timeout: .now() + 120) == .success else {
      if process.isRunning { process.terminate() }
      throw AppUpdateError.diskImage
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw AppUpdateError.diskImage }
  }
}
