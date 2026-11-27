import CaptureCore
import Darwin
import Foundation
import Security
import SystemConfiguration

/// Owns only the changes recorded in its journal. Never replaces a user's later edits.
actor SystemProxyManager {
  private let backupURL: URL
  private var authorization: AuthorizationHandle?
  private var installedInSession = false

  init(backupURL: URL) { self.backupURL = backupURL }

  /// Read-only check; never requests authorization or changes network preferences.
  func status(port: Int) throws -> String? {
    guard let prefs = SCPreferencesCreate(nil, "StarRaft proxy status" as CFString, nil) else {
      throw failure("无法读取系统网络配置")
    }
    SCPreferencesSynchronize(prefs)
    let services = (SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] ?? [])
      .filter(SCNetworkServiceGetEnabled)
    guard !services.isEmpty else { return "未找到已启用的网络服务。" }
    var mismatches: [String] = []
    for service in services {
      let name = (SCNetworkServiceGetName(service) as String?) ?? "网络服务"
      guard let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
        SCNetworkProtocolGetEnabled(proxy),
        let config = SCNetworkProtocolGetConfiguration(proxy) as? [String: Any],
        Self.routesToLocalProxy(config, port: port) else {
        mismatches.append(name)
        continue
      }
    }
    guard !mismatches.isEmpty else { return nil }
    return "以下网络服务未接入星舟：" + mismatches.joined(separator: "、") + "。系统代理可能已变更；请检查后重新开启本机抓包。"
  }

  nonisolated static func routesToLocalProxy(_ config: [String: Any], port: Int) -> Bool {
    func enabled(_ key: String) -> Bool { (config[key] as? NSNumber)?.boolValue == true }
    return enabled("HTTPEnable") && enabled("HTTPSEnable")
      && config["HTTPProxy"] as? String == "127.0.0.1"
      && config["HTTPSProxy"] as? String == "127.0.0.1"
      && (config["HTTPPort"] as? NSNumber)?.intValue == port
      && (config["HTTPSPort"] as? NSNumber)?.intValue == port
      && !enabled("ProxyAutoConfigEnable") && !enabled("ProxyAutoDiscoveryEnable")
      && !enabled("SOCKSEnable")
  }

  private struct Journal: Codable {
    var version = 1
    var services: [ServiceSnapshot]
  }
  private struct ServiceSnapshot: Codable {
    let id: String
    let name: String
    let hadProtocol: Bool
    let originalEnabled: Bool
    let originalData: Data?
    let installedData: Data
  }
  private struct ProxyError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
  }

  func enable(port: Int) throws -> Int {
    guard (1024...65535).contains(port) else { throw ProxyError(message: "本机代理端口必须为 1024–65535。") }
    // An unresolved journal must be recovered before a new installation can overwrite it.
    if FileManager.default.fileExists(atPath: backupURL.path) { try disable() }
    let prefs = try preferences()
    try checked(SCPreferencesLock(prefs, false), "系统网络配置正忙，请稍后重试")
    defer { SCPreferencesUnlock(prefs) }
    SCPreferencesSynchronize(prefs)
    let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] ?? []
    var snapshots: [ServiceSnapshot] = []
    for service in services where SCNetworkServiceGetEnabled(service) {
      guard let serviceID = SCNetworkServiceGetServiceID(service) else { continue }
      let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
      let original = try proxy.flatMap { try configurationData($0) }
      snapshots.append(ServiceSnapshot(
        id: serviceID as String,
        name: (SCNetworkServiceGetName(service) as String?) ?? "网络服务",
        hadProtocol: proxy != nil, originalEnabled: proxy.map(SCNetworkProtocolGetEnabled) ?? false,
        originalData: original,
        installedData: try SystemProxyConfiguration.installing(over: original, port: port)))
    }
    guard !snapshots.isEmpty else { throw ProxyError(message: "未找到已启用的网络服务。") }
    let journal = Journal(services: snapshots)
    // Write the full journal before any configuration is staged or committed.
    try writeJournal(journal)
    do {
      for snapshot in snapshots {
        guard let service = SCNetworkServiceCopy(prefs, snapshot.id as CFString) else {
          throw ProxyError(message: "网络服务已消失：\(snapshot.name)")
        }
        if !snapshot.hadProtocol {
          try checked(SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeProxies), "无法添加代理协议")
        }
        guard let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
          throw ProxyError(message: "无法读取代理协议：\(snapshot.name)")
        }
        try setConfiguration(proxy, data: snapshot.installedData)
        try checked(SCNetworkProtocolSetEnabled(proxy, true), "无法启用代理协议")
      }
      try commit(prefs)
    } catch {
      let originalError = error
      // Staged changes and a failed apply both belong to this transaction while locked.
      do {
        for snapshot in snapshots { try restore(snapshot, in: prefs) }
        try commit(prefs)
        try FileManager.default.removeItem(at: backupURL)
      } catch {
        throw ProxyError(message: "开启本机代理失败，自动回滚尚未完成；已保留恢复备份。\(originalError.localizedDescription)；\(error.localizedDescription)")
      }
      throw originalError
    }
    installedInSession = true
    return snapshots.count
  }

  func disable() throws {
    guard FileManager.default.fileExists(atPath: backupURL.path) else {
      try requireNoMissingBackup()
      return
    }
    let journal = try readJournal()
    let prefs = try preferences()
    try checked(SCPreferencesLock(prefs, false), "系统网络配置正忙，请稍后重试")
    defer { SCPreferencesUnlock(prefs) }
    SCPreferencesSynchronize(prefs)
    var conflicts: [ServiceSnapshot] = []
    for snapshot in journal.services {
      guard let service = SCNetworkServiceCopy(prefs, snapshot.id as CFString) else {
        // Removed network services no longer have settings to restore.
        continue
      }
      let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies)
      let current = try proxy.flatMap { try configurationData($0) }
      let enabled = proxy.map(SCNetworkProtocolGetEnabled) ?? false
      let alreadyOriginal = snapshot.hadProtocol
        ? (proxy != nil && enabled == snapshot.originalEnabled && equivalent(current, snapshot.originalData))
        : proxy == nil
      if alreadyOriginal { continue }
      guard proxy != nil, enabled,
        SystemProxyConfiguration.matches(current: current, installed: snapshot.installedData) else {
        conflicts.append(snapshot)
        continue
      }
      try restore(snapshot, in: prefs)
    }
    // Keep the complete old journal if commit/apply fails; retry detects restored entries.
    try commit(prefs)
    if conflicts.isEmpty {
      try FileManager.default.removeItem(at: backupURL)
      installedInSession = false
    } else {
      try writeJournal(Journal(services: conflicts))
      throw ProxyError(message: "部分系统代理已被其他应用或用户修改，星舟未覆盖这些设置：\(conflicts.map(\.name).joined(separator: "、"))。原配置备份仍保留。")
    }
  }

  func recover() throws -> Bool {
    guard FileManager.default.fileExists(atPath: backupURL.path) else {
      try requireNoMissingBackup()
      return false
    }
    try disable()
    return true
  }

  /// Explicitly relinquish ownership only after every surviving service has stopped using us.
  /// Uses an unauthenticated, read-only preferences session and never stages network changes.
  func abandonRecovery() throws -> URL? {
    guard FileManager.default.fileExists(atPath: backupURL.path) else {
      try requireNoMissingBackup()
      return nil
    }
    let journal = try readJournal()
    guard let prefs = SCPreferencesCreate(nil, "StarRaft recovery inspection" as CFString, nil) else {
      throw failure("无法检查当前系统代理设置")
    }
    SCPreferencesSynchronize(prefs)
    for snapshot in journal.services {
      guard let service = SCNetworkServiceCopy(prefs, snapshot.id as CFString),
        let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
        SCNetworkProtocolGetEnabled(proxy),
        let current = SCNetworkProtocolGetConfiguration(proxy) as? [String: Any],
        let installed = try PropertyListSerialization.propertyList(from: snapshot.installedData, format: nil) as? [String: Any]
      else { continue }
      for prefix in ["HTTP", "HTTPS"] {
        let enabled = (current[prefix + "Enable"] as? NSNumber)?.boolValue ?? false
        let host = current[prefix + "Proxy"] as? String
        let port = current[prefix + "Port"] as? NSNumber
        let installedPort = installed[prefix + "Port"] as? NSNumber
        if enabled, host == "127.0.0.1", let port, let installedPort, port == installedPort {
          throw ProxyError(message: "仍存在星舟代理，请先恢复或在系统中更改：\(snapshot.name)。")
        }
      }
    }
    let archive = backupURL.deletingLastPathComponent()
      .appendingPathComponent("system-proxy-unrestored-\(UUID().uuidString).plist")
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backupURL.path)
    try FileManager.default.moveItem(at: backupURL, to: archive)
    installedInSession = false
    return archive
  }

  private func requireNoMissingBackup() throws {
    if installedInSession {
      throw ProxyError(message: "恢复备份已丢失，请在系统网络设置中手动恢复代理。")
    }
  }

  private func preferences() throws -> SCPreferences {
    if authorization == nil { authorization = try AuthorizationHandle() }
    guard let prefs = SCPreferencesCreateWithAuthorization(nil, "StarRaft" as CFString, nil, authorization?.reference) else {
      throw failure("无法打开系统网络配置")
    }
    return prefs
  }

  private func configurationData(_ proxy: SCNetworkProtocol) throws -> Data? {
    guard let dictionary = SCNetworkProtocolGetConfiguration(proxy) else { return nil }
    return try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
  }

  private func setConfiguration(_ proxy: SCNetworkProtocol, data: Data?) throws {
    let dictionary: CFDictionary?
    if let data {
      guard let decoded = try PropertyListSerialization.propertyList(from: data, format: nil) as? NSDictionary else {
        throw ProxyError(message: "系统代理备份格式无效。")
      }
      dictionary = decoded as CFDictionary
    } else { dictionary = nil }
    try checked(SCNetworkProtocolSetConfiguration(proxy, dictionary), "无法写入系统代理配置")
  }

  private func restore(_ snapshot: ServiceSnapshot, in prefs: SCPreferences) throws {
    guard let service = SCNetworkServiceCopy(prefs, snapshot.id as CFString) else { return }
    if !snapshot.hadProtocol {
      if SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) != nil {
        try checked(SCNetworkServiceRemoveProtocolType(service, kSCNetworkProtocolTypeProxies), "无法恢复原代理协议状态")
      }
    } else {
      if SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) == nil {
        try checked(SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeProxies), "无法恢复代理协议")
      }
      guard let proxy = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
        throw failure("无法读取需要恢复的代理协议")
      }
      try setConfiguration(proxy, data: snapshot.originalData)
      try checked(SCNetworkProtocolSetEnabled(proxy, snapshot.originalEnabled), "无法恢复代理协议启用状态")
    }
  }

  private func equivalent(_ lhs: Data?, _ rhs: Data?) -> Bool {
    if lhs == nil || rhs == nil { return lhs == rhs }
    return SystemProxyConfiguration.matches(current: lhs, installed: rhs!)
  }

  private func commit(_ prefs: SCPreferences) throws {
    try checked(SCPreferencesCommitChanges(prefs), "无法提交系统代理设置")
    try checked(SCPreferencesApplyChanges(prefs), "无法应用系统代理设置")
  }

  private func writeJournal(_ journal: Journal) throws {
    try FileManager.default.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(journal)
    // mkstemp creates the same-directory temporary journal with mode 0600 before writing.
    var template = Array(backupURL.deletingLastPathComponent().appendingPathComponent(".proxy-backup-XXXXXX").path.utf8CString)
    let descriptor = mkstemp(&template)
    guard descriptor >= 0 else { throw POSIXError(.EIO) }
    let temporaryPath = String(cString: template)
    defer { unlink(temporaryPath) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.synchronize()
    try handle.close()
    guard rename(temporaryPath, backupURL.path) == 0 else { throw POSIXError(.EIO) }
    let directoryDescriptor = open(backupURL.deletingLastPathComponent().path, O_RDONLY)
    if directoryDescriptor >= 0 {
      defer { close(directoryDescriptor) }
      guard fsync(directoryDescriptor) == 0 else { throw POSIXError(.EIO) }
    } else { throw POSIXError(.EIO) }
  }

  private func readJournal() throws -> Journal {
    let attributes = try FileManager.default.attributesOfItem(atPath: backupURL.path)
    guard (attributes[.size] as? NSNumber)?.intValue ?? 0 <= 4 * 1024 * 1024 else {
      throw ProxyError(message: "系统代理恢复备份过大。")
    }
    let journal = try PropertyListDecoder().decode(Journal.self, from: Data(contentsOf: backupURL))
    guard journal.version == 1, journal.services.count <= 1000,
      journal.services.allSatisfy({ !$0.id.isEmpty }),
      Set(journal.services.map(\.id)).count == journal.services.count else {
      throw ProxyError(message: "系统代理恢复备份版本或服务标识无效。")
    }
    for service in journal.services {
      guard (try PropertyListSerialization.propertyList(from: service.installedData, format: nil)) is NSDictionary else {
        throw ProxyError(message: "系统代理恢复备份的已安装配置无效。")
      }
      if let original = service.originalData,
        !((try PropertyListSerialization.propertyList(from: original, format: nil)) is NSDictionary) {
        throw ProxyError(message: "系统代理恢复备份的原始配置无效。")
      }
    }
    return journal
  }

  private func failure(_ message: String) -> ProxyError {
    ProxyError(message: "\(message)：\(String(cString: SCErrorString(SCError())))")
  }
  private func checked(_ success: Bool, _ message: String) throws {
    if !success { throw failure(message) }
  }
}

private final class AuthorizationHandle: @unchecked Sendable {
  let reference: AuthorizationRef
  init() throws {
    var created: AuthorizationRef?
    let status = AuthorizationCreate(nil, nil, [], &created)
    guard status == errAuthorizationSuccess, let created else {
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    reference = created
    let result = "system.preferences.network".withCString { name -> OSStatus in
      var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
      return withUnsafeMutablePointer(to: &item) { pointer in
        var rights = AuthorizationRights(count: 1, items: pointer)
        return AuthorizationCopyRights(created, &rights, nil, [.interactionAllowed, .extendRights, .preAuthorize], nil)
      }
    }
    guard result == errAuthorizationSuccess else {
      AuthorizationFree(created, [])
      throw NSError(domain: NSOSStatusErrorDomain, code: Int(result), userInfo: [NSLocalizedDescriptionKey: "未获准修改系统网络代理。"])
    }
  }
  deinit { AuthorizationFree(reference, []) }
}
