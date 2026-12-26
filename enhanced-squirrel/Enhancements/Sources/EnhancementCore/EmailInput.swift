// The host owns text already inserted. Only lengths survive a keystroke.
// Treat this as a typing gesture, not an attempt to validate email addresses.
public struct EmailInput {
  public enum Action: Equatable {
    case normal, insert, finish
  }

  private var accountLength = 0
  private var domainLength: Int?
  public init() {}
  public var tracking: Bool { accountLength != 0 }
  public var inDomain: Bool { domainLength != nil }

  public static func alphanumeric(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
  }

  // Digits often pass straight through Rime. Do not insert them a second time.
  public mutating func recordInsertedAccountByte() {
    accountLength = min(65, accountLength + 1)
  }

  public mutating func start(pending: String) -> Bool {
    let length = accountLength + pending.utf8.count
    guard !inDomain, (1...64).contains(length), !pending.hasSuffix("."),
          !pending.contains(".."), accountLength > 0 || pending.first != ".",
          pending.utf8.allSatisfy({ Self.alphanumeric($0) || [95, 45, 46, 43].contains($0) }) else {
      self = EmailInput()
      return false
    }
    accountLength = length
    domainLength = 0
    return true
  }

  public mutating func backspace() {
    guard tracking else { return }
    if let count = domainLength {
      domainLength = count > 0 ? count - 1 : nil
    } else {
      accountLength -= 1
    }
  }

  public mutating func typeDomain(_ byte: UInt8) -> Action {
    guard let count = domainLength else { return .normal }
    if count < 253 && (Self.alphanumeric(byte) || byte == 45 || byte == 46) {
      domainLength = count + 1
      return .insert
    }
    self = EmailInput()
    // Space confirms without a separator. Other delimiters go to Rime once.
    return byte == 32 || byte == 13 ? .finish : .normal
  }
}
