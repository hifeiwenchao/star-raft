import Foundation

public struct CaptureAnnotation: Codable, Hashable, Sendable {
  public enum ColorMark: String, Codable, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple
  }

  public static let maximumNoteBytes = 4096
  public var isFavorite = false
  public var isPinned: Bool?
  public var color: ColorMark?
  public var note = ""
  public init() {}
  public var isEmpty: Bool { isPinned != true && !isFavorite && color == nil && note.isEmpty }
}

public enum CaptureAnnotationFilter: Hashable, Sendable {
  case all, favorites, notes, marked(CaptureAnnotation.ColorMark)

  public func includes(_ annotation: CaptureAnnotation?) -> Bool {
    switch self {
    case .all: return true
    case .favorites: return annotation?.isFavorite == true
    case .notes: return annotation?.note.isEmpty == false
    case .marked(let color): return annotation?.color == color
    }
  }
}
