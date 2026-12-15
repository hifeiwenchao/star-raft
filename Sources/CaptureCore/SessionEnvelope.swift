import CommonCrypto
import CryptoKit
import Foundation

public enum SessionEnvelope {
  private static let magic = Data("StarRaft-AES1\n".utf8)
  public static let limit = CaptureSessionCodec.maximumFileBytes + magic.count + 16 + 12 + 16
  public static func encrypted(_ data: Data) -> Bool { data.starts(with: magic) }
  private struct Invalid: LocalizedError {
    var errorDescription: String? { "密码错误或加密会话已损坏。" }
  }
  private static func key(_ password: String, salt: Data) throws -> SymmetricKey {
    guard !password.isEmpty, salt.count == 16 else { throw Invalid() }
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = password.withCString { ptr in
      salt.withUnsafeBytes { raw in
        CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), ptr, password.utf8.count,
          raw.bindMemory(to: UInt8.self).baseAddress, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000, &bytes, 32)
      }
    }
    guard status == kCCSuccess else { throw Invalid() }
    return SymmetricKey(data: bytes)
  }
  public static func seal(_ data: Data, password: String) throws -> Data {
    let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    let header = magic + salt
    guard data.count <= CaptureSessionCodec.maximumFileBytes,
      let sealed = try AES.GCM.seal(data, using: key(password, salt: salt), authenticating: header).combined else { throw Invalid() }
    return header + sealed
  }
  public static func open(_ data: Data, password: String) throws -> Data {
    guard encrypted(data), data.count <= limit, data.count >= magic.count + 44 else { throw Invalid() }
    let header = data.prefix(magic.count + 16)
    do {
      let box = try AES.GCM.SealedBox(combined: data.dropFirst(header.count))
      return try AES.GCM.open(box, using: key(password, salt: header.suffix(16)), authenticating: header)
    } catch { throw Invalid() }
  }
}
