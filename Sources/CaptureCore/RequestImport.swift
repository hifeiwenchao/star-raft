import Foundation

extension RequestDraft {
  /// Parse a deliberately small literal subset. Never evaluate shell syntax or read @files.
  public static func curl(_ input: String) throws -> RequestDraft {
    let bad = DraftError("仅支持单条 cURL、HTTP(S) URL、-X、-H 和文本 -d，不支持文件、管道或命令替换。")
    guard input.utf8.count <= 2_097_152 else { throw bad }
    var args: [String] = [], token = "", quote: Character?, escaped = false, active = false
    for c in input {
      if escaped {
        escaped = false
        if !c.isNewline { token.append(c); active = true }
      } else if c == "\\", quote != "'" { escaped = true }
      else if c == quote { quote = nil }
      else if quote == nil && (c == "'" || c == "\"") { quote = c; active = true }
      else if quote == nil && c.isWhitespace {
        if active { args.append(token); token = ""; active = false }
      } else {
        if quote == nil && "|;&<>".contains(c) || quote != "'" && "`$".contains(c) { throw bad }
        token.append(c); active = true
      }
    }
    guard quote == nil, !escaped else { throw bad }
    if active { args.append(token) }
    guard args.first == "curl" else { throw bad }
    var i = 1, method: String?, url: String?, body: String?, headers: [Header] = []
    func next() throws -> String {
      guard i < args.count else { throw bad }
      defer { i += 1 }
      return args[i]
    }
    while i < args.count {
      let arg = try next()
      switch arg {
      case "-X", "--request": method = try next()
      case "-H", "--header":
        let line = try next()
        guard !line.contains(where: \.isNewline) else { throw bad }
        headers += try parseHeaders(line)
      case "-d", "--data", "--data-raw", "--data-binary":
        let value = try next()
        guard body == nil, arg == "--data-raw" || !value.hasPrefix("@") else { throw bad }
        body = value
      case "--compressed", "--globoff", "-s", "--silent": break
      default:
        guard url == nil, arg == "--url" || !arg.hasPrefix("-") else { throw bad }
        url = arg == "--url" ? try next() : arg
      }
    }
    guard let url else { throw bad }
    if body != nil && !headers.contains(where: { $0.name.lowercased() == "content-type" }) {
      headers.append(Header(name: "Content-Type", value: "application/x-www-form-urlencoded"))
    }
    let draft = RequestDraft(method: method ?? (body == nil ? "GET" : "POST"), url: url, headers: headers,
      bodyBase64: body.map { Data($0.utf8).base64EncodedString() })
    try draft.validate()
    return draft
  }
}
