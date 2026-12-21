import Foundation
import CryptoKit

public struct ReleaseUpdate: Sendable {
  private static let releases = "https://github.com/hifeiwenchao/star-raft/releases"
  public static let defaultSource = releases + "/latest/download/latest.json"
  public let version: String
  public let releaseDate: String
  public let releaseNotes: [String]
  public let size: Int64
  public let file: String
  public let url: URL
  let sha256: String

  public static func validSource(_ source: String) -> Bool {
    guard let url = URL(string: source, encodingInvalidCharacters: false) else { return false }
    return url.scheme?.lowercased() == "https" && url.host?.isEmpty == false && url.user == nil && url.password == nil
      && url.fragment == nil && !url.hasDirectoryPath && !url.lastPathComponent.isEmpty
  }

  public static func check(source: String, currentVersion: String) async throws -> ReleaseUpdate? {
    try await checkManifest(source: source, currentVersion: currentVersion)
  }

  public func prepareInstallation(progress: @escaping @Sendable (Double) -> Void) async throws -> PreparedAppUpdate {
    guard let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
      throw AppUpdateError.unsignedHost
    }
    let package = try UpdatePackage(current: current, version: version, team: UpdatePackage.runningTeam())
    let installed = Bundle.main.bundleURL
    let workspace = try UpdateWorkspace(installed: installed)
    let image = try await download(to: workspace.directory, progress: progress)
    try Task.checkCancellation()
    try UpdateDiskImage.extract(image, to: workspace.staged)
    try Task.checkCancellation()
    return try PreparedAppUpdate(workspace: workspace) { candidate in
      try package.verify(candidate)
      try package.checkInstalledVersion(at: installed)
    }
  }
}

private enum UpdateError: LocalizedError {
  case invalidSource, invalidManifest, unavailable, status(Int), verification
  var errorDescription: String? {
    switch self {
    case .invalidSource: return "更新服务地址无效。"
    case .invalidManifest: return "更新清单无效，或缺少对应此 Mac 的安装包。"
    case .unavailable: return "尚未发布更新清单或安装包，请稍后重试。"
    case .status(let code): return "更新服务返回 HTTP \(code)，请稍后重试。"
    case .verification: return "安装包大小或 SHA-256 校验失败，已停止更新。请重新下载。"
    }
  }
}

extension ReleaseUpdate {
  private struct Manifest: Decodable {
    struct Asset: Decodable {
      let file: String
      let size: Int64
      let sha256: String
    }
    let version: String
    let releaseDate: String
    let releaseNotes: [String]
    let platforms: [String: Asset]
  }

  // Only stable X.Y.Z tags are published by the release workflow.
  static func components(_ version: String) throws -> [Int] {
    let parts = version.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { throw UpdateError.invalidManifest }
    return try parts.map { part in
      guard let value = Int(part), value >= 0, String(value) == part else { throw UpdateError.invalidManifest }
      return value
    }
  }

  static var platform: String {
    #if arch(arm64)
    return "macos-arm64"
    #else
    var translated: Int32 = 0
    var size = MemoryLayout<Int32>.size
    let result = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0)
    return result == 0 && translated == 1 ? "macos-arm64" : "macos-x64"
    #endif
  }

  static func parse(_ data: Data, source: String, currentVersion: String, platform: String) throws -> ReleaseUpdate? {
    guard validSource(source), let base = URL(string: source) else { throw UpdateError.invalidSource }
    guard let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { throw UpdateError.invalidManifest }
    let current = try components(currentVersion)
    guard current.lexicographicallyPrecedes(try components(manifest.version)) else { return nil }
    // A new release may become "latest" while the update window is open.
    let downloadBase = source == defaultSource ? URL(string: "\(releases)/download/v\(manifest.version)/") : base
    guard let downloadBase, let asset = manifest.platforms[platform], asset.size > 0, asset.size <= 1_073_741_824,
      asset.file == "StarRaft-\(manifest.version)-\(platform).dmg",
      asset.sha256.utf8.count == 64, asset.sha256.allSatisfy(\.isHexDigit),
      let url = URL(string: asset.file, relativeTo: downloadBase)?.absoluteURL else { throw UpdateError.invalidManifest }
    return ReleaseUpdate(version: manifest.version, releaseDate: manifest.releaseDate,
      releaseNotes: manifest.releaseNotes, size: asset.size, file: asset.file, url: url, sha256: asset.sha256.lowercased())
  }

  static func sessionConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = ["HTTPEnable": false, "HTTPSEnable": false, "SOCKSEnable": false,
      "ProxyAutoConfigEnable": false, "ProxyAutoDiscoveryEnable": false]
    config.timeoutIntervalForRequest = 20
    config.timeoutIntervalForResource = 900
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    return config
  }

  private static func validate(_ response: URLResponse) throws {
    guard let http = response as? HTTPURLResponse, http.url?.scheme?.lowercased() == "https" else {
      throw UpdateError.invalidSource
    }
    if http.statusCode == 404 { throw UpdateError.unavailable }
    guard http.statusCode == 200 else { throw UpdateError.status(http.statusCode) }
  }

  static func checkManifest(source: String, currentVersion: String,
    configuration: URLSessionConfiguration = sessionConfiguration()) async throws -> ReleaseUpdate? {
    guard validSource(source), let url = URL(string: source) else { throw UpdateError.invalidSource }
    configuration.timeoutIntervalForResource = 30
    let session = URLSession(configuration: configuration, delegate: TransferDelegate(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(from: url)
    try validate(response)
    var data = Data()
    for try await byte in bytes {
      guard data.count < 256 * 1024 else { throw UpdateError.invalidManifest }
      data.append(byte)
    }
    return try parse(data, source: source, currentVersion: currentVersion, platform: platform)
  }

  func download(to folder: URL, configuration: URLSessionConfiguration = sessionConfiguration(),
    progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let delegate = TransferDelegate(limit: size, progress: progress)
    let (temporary, response) = try await session.download(from: url, delegate: delegate)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try Self.validate(response)
    // The transfer is complete. Hashing, extraction and code signing checks still follow.
    progress(1)
    return try verifyAndSave(temporary, to: folder)
  }

  func verifyAndSave(_ temporary: URL, to folder: URL) throws -> URL {
    let input = try FileHandle(forReadingFrom: temporary)
    defer { try? input.close() }
    var hash = SHA256()
    var total: Int64 = 0
    while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      try Task.checkCancellation()
      total += Int64(chunk.count)
      guard total <= size else { throw UpdateError.verification }
      hash.update(data: chunk)
    }
    guard total == size, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
      throw UpdateError.verification
    }
    try Task.checkCancellation()
    let destination = folder.appendingPathComponent(file)
    let target = FileManager.default.fileExists(atPath: destination.path)
      ? folder.appendingPathComponent("\(destination.deletingPathExtension().lastPathComponent)-\(UUID().uuidString.prefix(8)).dmg")
      : destination
    try FileManager.default.moveItem(at: temporary, to: target)
    return target
  }
}

// URLSession dispatches delegate callbacks serially. Only report changes of at least 1%.
private final class TransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let limit: Int64
  private let progress: @Sendable (Double) -> Void
  private var lastPercent = 0

  init(limit: Int64 = 0, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
    self.limit = limit
    self.progress = progress
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
    completionHandler(ReleaseUpdate.validSource(request.url?.absoluteString ?? "") ? request : nil)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
    guard limit > 0, totalBytesWritten <= limit, totalBytesExpectedToWrite <= limit else { downloadTask.cancel(); return }
    let percent = min(99, Int(totalBytesWritten * 100 / limit))
    if percent > lastPercent {
      lastPercent = percent
      progress(Double(percent) / 100)
    }
  }
}
