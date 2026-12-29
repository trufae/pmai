/// Display policy for terminal-only decorations. A meter never replaces its value.
public enum MeterMode: String, Codable, CaseIterable, Sendable {
  case off, auto, on

  public func width(available: Int, preferred: Int = 16) -> Int {
    guard self != .off, available >= (self == .auto ? 8 : 4) else { return 0 }
    return min(available, preferred)
  }
}

public enum MeterStyle: String, Codable, CaseIterable, Sendable {
  case solid, thin, segmented, compact, braille, ascii

  /// Width is in terminal cells. Round once, including the fractional cell.
  public func bar(_ fraction: Double, width: Int, track: Character? = nil) -> String {
    guard width > 0 else { return "" }
    let glyphs: [Character]
    let empty: Character
    switch self {
    case .solid, .compact:
      glyphs = Array("▏▎▍▌▋▊▉█")
      empty = self == .compact ? "·" : "░"
    case .thin: glyphs = ["━"]; empty = "─"
    case .segmented: glyphs = ["▰"]; empty = "▱"
    case .braille: glyphs = ["⡇", "⣿"]; empty = "⣀"
    case .ascii: glyphs = ["#"]; empty = "-"
    }
    let ratio = fraction.isFinite ? min(1, max(0, fraction)) : 0
    let units = Int((ratio * Double(width) * Double(glyphs.count)).rounded())
    let full = units / glyphs.count
    let partial = units % glyphs.count
    var result = String(repeating: String(glyphs[glyphs.count - 1]), count: full)
    if partial > 0 { result.append(glyphs[partial - 1]) }
    result += String(repeating: String(track ?? empty), count: width - full - (partial > 0 ? 1 : 0))
    return result
  }
}
