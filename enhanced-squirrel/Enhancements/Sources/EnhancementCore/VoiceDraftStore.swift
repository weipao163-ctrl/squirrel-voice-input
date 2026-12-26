import Foundation

public struct VoiceDraftStore {
  // Only the current session supplies live text. Recovery is a separate, single
  // in-memory slot so a cancelled request cannot consume or deliver an old result.
  public struct Draft {
    public let identity:VoiceIdentity
    public let text:String
    public let complete:Bool
  }
  private var saved:Draft?
  public private(set) var identity:VoiceIdentity?
  public private(set) var text=""
  public private(set) var phase:VoicePhase = .cancelled
  public private(set) var complete=false
  private var sealed=true
  private var suppressed=false
  public init() {}
  public var recoverable:Draft? { sealed ? saved : nil }
  public var canCopy:Bool { recoverable != nil }
  @discardableResult public mutating func begin(_ identity:VoiceIdentity) -> Bool {
    guard self.identity != identity else { return false }
    self.identity=identity; text=""; complete=false; phase = .preparing
    sealed=false; suppressed=false; return saved != nil
  }
  @discardableResult public mutating func accept(_ identity:VoiceIdentity, phase:VoicePhase,
                                               text:String, complete:Bool) -> Bool {
    guard self.identity == identity, !sealed, text.utf8.count <= 128*1024 else { return false }
    self.phase=phase
    self.text = suppressed || phase == .cancelled ? "" : text
    self.complete = !self.text.isEmpty && complete && [.ready,.review].contains(phase)
    if [.ready,.review,.failed,.cancelled].contains(phase) {
      sealed=true
      if !self.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
        saved=Draft(identity:identity,text:self.text,complete:self.complete)
      } else {
        self.text=""; self.complete=false
      }
    }
    return true
  }
  public mutating func discard() {
    saved=nil; text=""; complete=false; suppressed=true // Current queued callbacks may not refill it.
  }
  public mutating func clear() {
    discard(); identity=nil; phase = .cancelled; sealed=true
  }
}
