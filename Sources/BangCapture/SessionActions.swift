import AppKit
import CaptureCore
import Foundation
import UniformTypeIdentifiers

extension AppStore {
  func prepareDirectoryMapping(_ source: String) {
    proxySettingsPage = 0
    pendingMapping = URLMappingRule(fromURL: originalDirectorySource(source), toURL: String(source.dropLast()))
    showProxySettings = true
  }
  private func originalDirectorySource(_ source: String) -> String {
    let displayedPrefix = String(source.dropLast())
    let directory = URLComponents(string: displayedPrefix)
    let matches = flows.filter { $0.effectiveURL.hasPrefix(displayedPrefix) }
    if directory?.percentEncodedPath == "/", !matches.isEmpty {
      let origins = Set(matches.compactMap { flow -> String? in
        guard var original = URLComponents(string: flow.url) else { return nil }
        original.percentEncodedPath = ""
        original.percentEncodedQuery = nil
        original.fragment = nil
        return original.string
      })
      if origins.count == 1, let origin = origins.first { return origin + "/*" }
    }
    let derivedSources = matches.compactMap { flow -> String? in
      guard let effective = URLComponents(string: flow.effectiveURL),
        var original = URLComponents(string: flow.url), let path = directory?.percentEncodedPath,
        effective.percentEncodedPath.hasPrefix(path) else { return nil }
      let suffix = String(effective.percentEncodedPath.dropFirst(path.count))
      guard original.percentEncodedPath.hasSuffix(suffix) else { return nil }
      original.percentEncodedPath = String(original.percentEncodedPath.dropLast(suffix.count))
      original.percentEncodedQuery = nil
      original.fragment = nil
      return original.string.map { $0 + "*" }
    }
    let originalSources = Set(derivedSources)
    let from = originalSources.count == 1 && derivedSources.count == matches.count && !matches.isEmpty ? originalSources.first! : source
    return from
  }
  func prepareRecording(_ source: String, include: Bool) {
    proxySettingsPage = 1
    let location = flows.first(where: { $0.id == source })?.host ?? originalDirectorySource(source)
    pendingInclusion = include ? CaptureLocationRule(location: location) : nil
    pendingExclusion = include ? nil : CaptureLocationRule(location: location)
    showProxySettings = true
  }
  func prepareMapping(_ id: String) {
    guard let flow = flows.first(where: { $0.id == id }) else { return }
    proxySettingsPage = 0
    pendingMapping = URLMappingRule(fromURL: flow.url, toURL: flow.mappedURL ?? flow.url)
    showProxySettings = true
  }
  func prepareExclusion(_ id: String) {
    guard let flow = flows.first(where: { $0.id == id }) else { return }
    pendingExclusion = CaptureLocationRule(location: flow.host)
    proxySettingsPage = 1
    showProxySettings = true
  }

  func prepareLocalMapping(_ source: String) {
    let from = flows.first(where: { $0.id == source })?.url ?? originalDirectorySource(source)
    pendingLocalMapping = LocalMappingRule(fromURL: from)
    proxySettingsPage = 2
    showProxySettings = true
  }

  func prepareThrottle() {
    proxySettingsPage = 4
    showProxySettings = true
  }
}
