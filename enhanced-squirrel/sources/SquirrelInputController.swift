//
//  SquirrelInputController.swift
//  Squirrel
//
//  Created by Leo Liu on 5/7/24.
//

import InputMethodKit
import EnhancementCore
import EnhancementIPC
import ApplicationServices

final class SquirrelInputController: IMKInputController {
  private static let keyRollOver = 50
  private static var unknownAppCnt: UInt = 0

  private weak var client: IMKTextInput?
  private var proxyMark: EditorMark?
  // Different proxies can report identical IDs and marked ranges. Only
  // compare the exact mark we own, never selected or surrounding text.
  private struct EditorMark: Equatable {
    let identifier: String
    let range: NSRange
    init?(_ editor: IMKTextInput, length: Int) {
      guard length > 0, !IsSecureEventInputEnabled() else { return nil }
      let range = editor.markedRange()
      guard range.location >= 0, range.location <= Int.max - length, range.length == length,
            let identifier: String = editor.uniqueClientIdentifierString(), !identifier.isEmpty else { return nil }
      self.identifier = identifier
      self.range = range
    }
    func matches(_ expected: String, in editor: IMKTextInput) -> Bool {
      guard !IsSecureEventInputEnabled(), expected.utf16.count == range.length else { return false }
      var actual = NSRange.empty
      guard let value = editor.string(from: range, actualRange: &actual),
            actual == range, !IsSecureEventInputEnabled() else { return false }
      return value.utf16.elementsEqual(expected.utf16)
    }
  }
  // Several blur callbacks may be outstanding. Keep only weak proxy keys.
  // A late callback can finish that editor's own mark once, for a short time.
  private final class RetiredEditor {
    var pending: (raw: String, preedit: String, mark: EditorMark, deadline: TimeInterval)?
    func hold(_ raw: String, preedit: String, mark: EditorMark) {
      pending = (raw, preedit, mark, ProcessInfo.processInfo.systemUptime + 1)
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.pending = nil }
    }
  }
  private let retiredEditors = NSMapTable<AnyObject, RetiredEditor>(
    keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
  private weak var applicationClient: IMKTextInput?
  private var applicationIdentifier: String?
  private let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  private var preedit: String = ""
  private var selRange: NSRange = .empty
  private var caretPos: Int = 0
  private var email = EmailInput()
  private var emailClickCount: UInt32 = 0
  private var emailUsedShift = false
  private var lastModifiers: NSEvent.ModifierFlags = .init()
  private var session: RimeSessionId = 0
  private var schemaId: String = ""
  private var appliedScriptMode: String = ""
  private static let settingsBundleID = "org.rime.SquirrelEnhanced.Development.VoiceHelper"
  private var inlinePreedit = false
  private var inlineCandidate = false
  private var chordKeyCodes: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordModifiers: [UInt32] = .init(repeating: 0, count: SquirrelInputController.keyRollOver)
  private var chordKeyCount: Int = 0
  private var chordTimer: Timer?
  private var chordDuration: TimeInterval = 0
  private var currentApp: String = ""
  // Keep early printable input on this IMK session while Rime is unavailable.
  // Never let just the prefix escape as application-owned English text.
  private var startupEvents: [NSEvent] = []
  private var startupText = ""
  private var startupClient: IMKTextInput?
  private var startupMark: EditorMark?
  private var startupTimer: Timer?
  private var startupStarted: TimeInterval = 0
  private var startupSource: String?
  private var applyingSchema = false
  private var panelRequest: UInt64 = 0
  private var panelPositionWork: DispatchWorkItem?
  private var panelRetryWork: DispatchWorkItem?
  private var panelPresentation: ((SquirrelPanel) -> Void)?
  private weak var panelClient: IMKTextInput?
  private var panelAllowsFallback = false
  private var panelRetrying = false
  private var panelRetryAttempt = 0
  var candidatePositionRecovery = CandidatePositionRecovery()
  private static let panelPositionRetryDelays: [TimeInterval] = [0.02, 0.04, 0.08, 0.12, 0.2, 0.25, 0.3]
  // BEGIN ENHANCEMENT STATE
  private var physicalKeys = PhysicalKeys()
  private var letterSettings = LetterSettingsBoundary()
  private var letterRepeats:LetterRepeatGuard {
    get { EnhancementDeployment.shared.letterRepeats }
    set { EnhancementDeployment.shared.letterRepeats = newValue }
  }
  private var inputGeneration: UInt64 = 0
  private var voiceIdentity: VoiceIdentity?
  private var voiceTarget: EnhancementTarget?
  private var voiceStopRelay = VoiceStopRelay()
  private var voiceReleased:Bool { voiceStopRelay.released }
  private var voiceAttempted = false
  private var voiceTerminal = false
  private var voiceCapturePending = false
  private var voiceFromMouse = false
  private var mouseRecordingReported = false
  private var voiceLease: Timer?
  private var voiceDeadline: VoiceOwnerDeadline?
  private var enhancementObservers: [NSObjectProtocol] = []
  // END ENHANCEMENT STATE

  // swiftlint:disable:next cyclomatic_complexity
  override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
    guard let event = event else { return false }
    // Configuration fields and the local hotkey recorder belong to the Helper.
    // Routing them through our own IMK handler can consume their key events.
    guard inputApplicationIdentifier(sender as? IMKTextInput) != Self.settingsBundleID else { return false }
    if panelPresentation != nil && event.type == .keyDown && CandidatePositionRecovery.movesTarget(event) {
      cancelPanelPositionUpdate()
    }
    let modifiers = event.modifierFlags
    let changes = lastModifiers.symmetricDifference(modifiers)

    // Return true to consume the key event; return false to pass it to the client app.
    var handled = false

    var changedProxy = false
    if let incoming = sender as? IMKTextInput, event.type != .keyUp,
       event.type == .keyDown || retiredEditors.object(forKey: incoming) == nil {
      changedProxy = incoming !== client
      adoptEditor(incoming)
    }
    defer {
      // A callback-scoped proxy can disappear with this stack frame.
      // Keep metadata only, and never query the stable typing path.
      if changedProxy, proxyMark == nil, let client, !preedit.isEmpty {
        proxyMark = EditorMark(client, length: preedit.utf16.count)
      }
    }
    // IMK can activate an auxiliary client after the editor's controller.
    // Actual input delivery is stronger evidence than activation ordering.
    // Key-up alone must not let a late release reclaim another editor's UI.
    claimInputPresentation(for: event)
    if !ensureRimeSession() { resetEmail(); return deferStartupInput(event) }
    if !startupEvents.isEmpty { replayStartupInput() }
    if let app = inputApplicationIdentifier(client), currentApp != app {
      currentApp = app
      updateAppOptions()
    }

    if enhancementHandle(event) {
      if event.type == .flagsChanged { lastModifiers = modifiers }
      if event.type == .keyDown && !event.isARepeat { resetEmail() }
      return true
    }

    switch event.type {
    case .flagsChanged:
      if !changes.intersection([.control, .option, .command, .capsLock]).isEmpty { resetEmail() }
      if lastModifiers == modifiers {
        handled = true
        break
      }
      var rimeModifiers: UInt32 = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
      // Some remote desktop tools send flagsChanged with keyCode 0; infer the real modifier key when needed.
      var keyCode = event.keyCode
      if !SquirrelKeycode.modifierKeycodes.contains(keyCode) {
        guard let inferred = SquirrelKeycode.inferModifierKeycode(from: changes) else {
          lastModifiers = modifiers
          rimeUpdate()
          handled = true
          break
        }
        keyCode = inferred
      }
      let rimeKeycode: UInt32 = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: nil, shift: false, caps: false)

      if changes.contains(.capsLock) {
        // Rime expects XK_Caps_Lock before the lock mask changes; NSFlagsChanged has already applied it.
        rimeModifiers ^= kLockMask.rawValue
        _ = processKey(rimeKeycode, modifiers: rimeModifiers)
      }

      // Process releases first because some modifier releases arrive with the next keydown.
      var buffer = [(keycode: UInt32, modifier: UInt32)]()
      for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] where changes.contains(flag) {
        // A shifted character handled here (especially Shift+2) never reached
        // ascii_composer. Its release must not be mistaken for a Shift tap.
        if flag == .shift && emailUsedShift {
          emailUsedShift = false
          if !modifiers.contains(.shift) { continue }
        }
        if modifiers.contains(flag) {
          buffer.append((keycode: rimeKeycode, modifier: rimeModifiers))
        } else {
          buffer.insert((keycode: rimeKeycode, modifier: rimeModifiers | kReleaseMask.rawValue), at: 0)
        }
      }
      for (keycode, modifier) in buffer {
        _ = processKey(keycode, modifiers: modifier)
      }

      lastModifiers = modifiers
      rimeUpdate()

    case .keyDown:
      let byte = event.characters.flatMap { $0.utf8.count == 1 ? $0.utf8.first : nil }
      if email.tracking || byte == 64, let result = handleEmail(event, byte: byte) {
        return result
      }
      // Let client apps handle Command shortcuts.
      if modifiers.contains(.command) {
        break
      }

      let keyCode = event.keyCode
      var keyChars = event.charactersIgnoringModifiers
      // A newly attached keyboard layout may supply just the actual text.
      // Only accept a real unmodified ASCII letter. Never guess from key codes.
      if keyChars?.isEmpty != false,
         modifiers.intersection([.shift, .capsLock, .command, .control, .option, .function]).isEmpty,
         let text = event.characters, text.utf8.count == 1, text.first?.isLetter == true {
        keyChars = text
      }
      let capitalModifiers = modifiers.isSubset(of: [.shift, .capsLock])
      if let code = keyChars?.first,
         (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
        keyChars = event.characters
      }
      if let char = keyChars?.first {
        let rimeKeycode = SquirrelKeycode.osxKeycodeToRime(keycode: keyCode, keychar: char,
                                                           shift: modifiers.contains(.shift),
                                                           caps: modifiers.contains(.capsLock))
        if rimeKeycode != 0 {
          let rimeModifiers = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
          let consumedBefore = enhancementProperty("_letter_selection_consumed")
          let possibleDigit = byte.map { (48...57).contains($0) } == true && !enhancementComposing()
          handled = processKey(rimeKeycode, modifiers: rimeModifiers)
          if consumedBefore != enhancementProperty("_letter_selection_consumed") {
            letterRepeats.accepted(code: event.keyCode)
          }
          let inserted = rimeUpdate()
          // A digit may be committed by Rime or passed directly to the host.
          // Never treat a letter that selected a Chinese candidate as a prefix.
          if let byte, (possibleDigit || !handled), EmailInput.alphanumeric(byte),
             (!handled || inserted == byte), !enhancementComposing(),
             emailAllowed(event) {
            if !email.tracking { emailClickCount = Self.mouseDownCount }
            email.recordInsertedAccountByte()
          }
        }
      }

    default:
      break
    }

    return handled
  }

  // A click can relocate the caret without a new IMK client or activation.
  // Only check the mouse event counter during this gesture, never query the
  // host for the text before its caret or install a keyboard monitor.
  private static var mouseDownCount: UInt32 {
    CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown) &+
      CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown)
  }

  private func resetEmail() {
    email = EmailInput()
    emailUsedShift = false
  }

  private func emailAllowed(_ event: NSEvent) -> Bool {
    client != nil && event.modifierFlags.intersection([.command, .option, .control, .function]).isEmpty &&
      (schemaId == "rime_ice" || schemaId == BundledLetterDefaults.schema ||
       EnhancementBridge.shared.settings.letters[schemaId]?.enabled == true) &&
      !rimeAPI.get_option(session, "ascii_mode") && !IsSecureEventInputEnabled()
  }

  // Only consume our own unconverted suffix, never an already selected
  // Chinese segment. The displayed preedit can be a full-width placeholder.
  private func pendingAccount() -> String? {
    guard let input = rimeAPI.get_input(session), input.pointee != 0 else { return "" }
    let raw = String(cString: input)
    guard rimeAPI.get_caret_pos(session) == raw.utf8.count else { return nil }
    if enhancementProperty("_letter_selection_phase") == "literal" {
      return enhancementProperty("_letter_selection_literal_text")
    }
    var context = RimeContext_stdbool.rimeStructInit()
    guard rimeAPI.get_context(session, &context) else { return nil }
    defer { _ = rimeAPI.free_context(&context) }
    guard context.composition.sel_start == 0 else { return nil }
    return raw
  }

  // nil routes the key through Rime, false passes it to the host exactly once.
  private func handleEmail(_ event: NSEvent, byte: UInt8?) -> Bool? {
    guard emailAllowed(event) else { resetEmail(); return nil }
    if email.tracking && emailClickCount != Self.mouseDownCount { resetEmail() }
    if event.keyCode == 51 && !enhancementComposing() && email.tracking {
      let wasDomain = email.inDomain
      email.backspace()
      return wasDomain ? false : nil
    }
    guard let byte else { resetEmail(); return nil }
    if email.inDomain {
      switch email.typeDomain(byte) {
      case .insert:
        if event.modifierFlags.contains(.shift) { emailUsedShift = true }
        commit(string: String(UnicodeScalar(byte)))
        return true
      case .finish:
        letterRepeats.accepted(code: event.keyCode)
        return true
      case .normal: return nil
      }
    }
    if byte == 64, let pending = pendingAccount(), email.start(pending: pending) {
      emailClickCount = Self.mouseDownCount
      emailUsedShift = event.modifierFlags.contains(.shift)
      clearChord()
      if !pending.isEmpty { rimeAPI.clear_composition(session) }
      commit(string: pending + "@")
      return true
    }
    if !(48...57).contains(byte) { resetEmail() }
    return nil
  }

  func selectCandidate(_ index: Int) -> Bool {
    // A late mouse-up must not select through an already dismissed window.
    guard let panel = NSApp.squirrelAppDelegate.panel, panel.isVisible,
          panel.inputController === self, EnhancementBridge.shared.input === self else { return false }
    let success = rimeAPI.select_candidate_on_current_page(session, index)
    if success {
      rimeUpdate()
    }
    return success
  }

  // swiftlint:disable:next identifier_name
  func page(up: Bool) -> Bool {
    var handled = false
    handled = rimeAPI.change_page(session, up)
    if handled {
      rimeUpdate()
    }
    return handled
  }

  func moveCaret(forward: Bool) -> Bool {
    let currentCaretPos = rimeAPI.get_caret_pos(session)
    guard let input = rimeAPI.get_input(session) else { return false }
    if forward {
      if currentCaretPos <= 0 {
        return false
      }
      rimeAPI.set_caret_pos(session, currentCaretPos - 1)
    } else {
      let inputStr = String(cString: input)
      if currentCaretPos >= inputStr.utf8.count {
        return false
      }
      rimeAPI.set_caret_pos(session, currentCaretPos + 1)
    }
    rimeUpdate()
    return true
  }

  override func recognizedEvents(_ sender: Any!) -> Int {
    if inputApplicationIdentifier(sender as? IMKTextInput) == Self.settingsBundleID { return 0 }
    return Int(NSEvent.EventTypeMask.Element(arrayLiteral: .keyDown, .keyUp, .flagsChanged).rawValue)
  }

  private func claimInputPresentation(for event: NSEvent) {
    guard client != nil, EnhancementBridge.shared.input !== self else { return }
    guard event.type == .keyDown || (event.type == .flagsChanged &&
      SquirrelKeycode.modifierKeycodes.contains(event.keyCode) &&
      CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(event.keyCode))) else { return }
    if let previous = EnhancementBridge.shared.input as? SquirrelInputController {
      previous.dismissCandidatePanel()
      previous.enhancementInvalidated()
    }
    cancelPanelPositionUpdate()
    EnhancementBridge.shared.input = self
    CandidatePositionStatistics.shared.increment("input_owner_recovered")
  }

  private func adoptEditor(_ incoming: IMKTextInput) {
    reconcileStartupInput(with: incoming)
    guard incoming !== client else { return }
    resetEmail()
    retiredEditors.removeObject(forKey: incoming)

    // Some hosts use a new proxy on every key. Only ask about marks on
    // proxy changes during a live composition, never on ordinary typing.
    let live = session != 0 && rimeAPI.find_session(session)
    let raw = live ? rimeAPI.get_input(session).map { String(cString: $0) } ?? "" : ""
    let old = client
    let retired = RetiredEditor()
    if let old { retiredEditors.setObject(retired, forKey: old) }
    if !raw.isEmpty {
      let length = preedit.utf16.count
      let previous = old == nil ? proxyMark : old.flatMap { EditorMark($0, length: length) }
      if let previous, !currentApp.isEmpty, inputApplicationIdentifier(incoming) == currentApp,
         let mark = EditorMark(incoming, length: length), mark.identifier == previous.identifier,
         mark.range.location == previous.range.location, mark.matches(preedit, in: incoming) {
        proxyMark = mark
        client = incoming
        return
      }
      if old != nil, let previous { retired.hold(raw, preedit: preedit, mark: previous) }
      clearChord()
      rimeAPI.clear_composition(session)
      preedit = ""
      dismissCandidatePanel()
    }
    proxyMark = nil
    client = incoming
  }

  private func finishRetiredEditor(_ sender: Any?) -> Bool {
    guard let old = sender as? IMKTextInput, old !== client,
          let retired = retiredEditors.object(forKey: old) else { return false }
    guard let pending = retired.pending else { return true }
    retired.pending = nil // claim once before a potentially reentrant host call
    if ProcessInfo.processInfo.systemUptime <= pending.deadline,
       EditorMark(old, length: pending.mark.range.length) == pending.mark,
       pending.mark.matches(pending.preedit, in: old),
       ProcessInfo.processInfo.systemUptime <= pending.deadline,
       retiredEditors.object(forKey: old) === retired, old !== client, !IsSecureEventInputEnabled() {
      old.insertText(pending.raw, replacementRange: .empty)
    }
    return true
  }

  override func activateServer(_ sender: Any!) {
    // IMK can deliver the first key before activation, or send a late blur
    // from the old proxy after this controller has moved to a new editor.
    if let incoming = sender as? IMKTextInput { adoptEditor(incoming) }
    // The shared panel and any queued presentation belong to the old target.
    if let previous = EnhancementBridge.shared.input as? SquirrelInputController, previous !== self {
      previous.resetEmail()
      previous.dismissCandidatePanel()
    }
    dismissCandidatePanel()
    enhancementInvalidated()
    inputGeneration &+= 1
    self.client ?= sender as? IMKTextInput
    if inputApplicationIdentifier(client, refresh: true) == Self.settingsBundleID {
      enhancementInvalidated(); physicalKeys.lostLifecycle(); cleanReleasedPhysicalKeys()
      return
    }
    cleanReleasedPhysicalKeys()
    EnhancementBridge.shared.input = self
    EnhancementBridge.shared.launchIfNeeded()
    physicalKeys.reconcileAfterActivation(pressed:Set((0..<128).compactMap { code -> UInt16? in
      CGEventSource.keyState(.combinedSessionState,key:CGKeyCode(code)) ? UInt16(code) : nil
    }))
    enhancementConfigurationChanged(EnhancementBridge.shared.settings)
    self.client ?= sender as? IMKTextInput
    var keyboardLayout = NSApp.squirrelAppDelegate.config?.getString("keyboard_layout") ?? ""
    if keyboardLayout == "last" || keyboardLayout == "" {
      keyboardLayout = ""
    } else if keyboardLayout == "default" {
      keyboardLayout = "com.apple.keylayout.ABC"
    } else if !keyboardLayout.hasPrefix("com.apple.keylayout.") {
      keyboardLayout = "com.apple.keylayout.\(keyboardLayout)"
    }
    if keyboardLayout != "" {
      client?.overrideKeyboard(withKeyboardNamed: keyboardLayout)
    }
    // Activation delivers no flagsChanged event, and NSEvent.modifierFlags
    // only reflects this process's own event stream, so lastModifiers may
    // disagree with the actual Caps Lock state by now. Seed it from the
    // session-wide hardware state; otherwise the next Caps Lock press can
    // compare equal to the stale lastModifiers and be dropped by the
    // early-return in handle().
    if CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift) {
      lastModifiers.insert(.capsLock)
    } else {
      lastModifiers.remove(.capsLock)
    }
    let ready = ensureRimeSession()
    if startupEvents.isEmpty && (!ready || rimeAPI.get_input(session)?.pointee == 0) { preedit = "" }
    applyInputScriptMode()
    if ready && !startupEvents.isEmpty { replayStartupInput() }
    if session != 0 {
      let state = rimeAPI.get_option(session, "ascii_mode")
      let label = readyRimeOptionLabels(api:rimeAPI,session:session,name:"ascii_mode",state:state)?.short
      NSApp.squirrelAppDelegate.updateStatusIcon(asciiMode: state, schemaLabel: label)
    }
  }

  override init!(server: IMKServer!, delegate: Any!, client: Any!) {
    self.client = client as? IMKTextInput
    super.init(server: server, delegate: delegate, client: client)
    EnhancementDeployment.shared.controllers.add(self)
    createSession()

    enhancementObservers.append(NotificationCenter.default.addObserver(
      forName: .init("SquirrelEnhancedDevSetASCIIModeNotification"),
      object: nil,
      queue: nil
    ) { [weak self] notification in
      self?.handleASCIIModeToggle(notification)
    })

    enhancementObservers.append(NotificationCenter.default.addObserver(
      forName: .init("SquirrelEnhancedDevReportASCIIModeNotification"),
      object: nil,
      queue: nil
    ) { [weak self] notification in
      self?.reportASCIIMode(notification)
    })
  }

  override func deactivateServer(_ sender: Any!) {
    guard !finishRetiredEditor(sender) else { return }
    enhancementInvalidated()
    inputGeneration &+= 1
    physicalKeys.lostLifecycle()
    cleanReleasedPhysicalKeys()
    rimeAPI.set_property(session, "_letter_selection_reset", UUID().uuidString)
    hidePalettes()
    commitComposition(sender)
    if let client { retiredEditors.setObject(RetiredEditor(), forKey: client) }
    client = nil; proxyMark = nil
    applicationClient = nil; applicationIdentifier = nil
  }

  override func hidePalettes() {
    dismissCandidatePanel()
    super.hidePalettes()
  }

  private func dismissCandidatePanel() {
    cancelPanelPositionUpdate()
    if let panel = NSApp.squirrelAppDelegate.panel, panel.inputController === self {
      panel.hide()
    }
    // Scrolling outside the panel or a host palette dismissal can hide it
    // without a focus change. Revoke the Lua gate but keep the composition.
    // Merely rescheduling geometry (paging, arrows) must not revoke it.
    guard session != 0, rimeAPI.find_session(session),
          enhancementProperty("_letter_selection_phase") == "selecting" else { return }
    rimeAPI.set_property(session, "_letter_selection_reset", UUID().uuidString)
  }

  override func commitComposition(_ sender: Any!) {
    guard !finishRetiredEditor(sender) else { return }
    resetEmail()
    if !startupEvents.isEmpty { finishStartupInput(commitRaw: true); return }
    self.client ?= sender as? IMKTextInput
    if session != 0 {
      if let input = rimeAPI.get_input(session) {
        commit(string: String(cString: input))
        rimeAPI.clear_composition(session)
      }
    }
  }

  override func menu() -> NSMenu! {
    let deploy = NSMenuItem(title: NSLocalizedString("Deploy", comment: "Menu item"), action: #selector(deploy), keyEquivalent: "`")
    deploy.target = self
    deploy.keyEquivalentModifierMask = [.control, .option]
    let sync = NSMenuItem(title: NSLocalizedString("Sync user data", comment: "Menu item"), action: #selector(syncUserData), keyEquivalent: "")
    sync.target = self
    let logDir = NSMenuItem(title: NSLocalizedString("Logs...", comment: "Menu item"), action: #selector(openLogFolder), keyEquivalent: "")
    logDir.target = self
    let setting = NSMenuItem(title: NSLocalizedString("Settings...", comment: "Menu item"), action: #selector(openRimeFolder), keyEquivalent: "")
    setting.target = self
    let wiki = NSMenuItem(title: NSLocalizedString("Rime Wiki...", comment: "Menu item"), action: #selector(openWiki), keyEquivalent: "")
    wiki.target = self
    let update = NSMenuItem(title: NSLocalizedString("Check for updates...", comment: "Menu item"), action: #selector(checkForUpdates), keyEquivalent: "")
    update.target = self

    let menu = NSMenu()
    menu.addItem(deploy)
    menu.addItem(sync)
    menu.addItem(logDir)
    menu.addItem(setting)
    let enhancements = NSMenuItem(title: "增强输入设置…", action: #selector(openEnhancementSettings), keyEquivalent: "")
    enhancements.target = self
    menu.addItem(enhancements)
    if EnhancementPreview.shared.hasRecoverableDraft {
      let recovery = NSMenuItem(title: "恢复语音草稿…", action: #selector(showVoiceDraft), keyEquivalent: "")
      recovery.target = self
      menu.addItem(recovery)
    }
    menu.addItem(wiki)
    menu.addItem(update)

    return menu
  }

  @objc func deploy() {
    NSApp.squirrelAppDelegate.deploy()
  }

  @objc func syncUserData() {
    NSApp.squirrelAppDelegate.syncUserData()
  }

  @objc func openLogFolder() {
    NSApp.squirrelAppDelegate.openLogFolder()
  }

  @objc func openRimeFolder() {
    NSApp.squirrelAppDelegate.openRimeFolder()
  }

  @objc func checkForUpdates() {
    NSApp.squirrelAppDelegate.checkForUpdates()
  }

  @objc func openWiki() {
    NSApp.squirrelAppDelegate.openWiki()
  }

  private(set) var specialCommentIndices: [ReservedPropertyKey: Set<Int>] = [:]

  func handleReservedProperty(key rawKey: String, value rawValue: String, for sessionId: RimeSessionId) throws(ReservedPropertyError) {
    guard session == sessionId, session != 0, rimeAPI.find_session(session) else { return }
    if rawKey.hasPrefix("_letter_selection_") { return } // Consumed by coordinator/readback, not a panel hint.
    guard let key = ReservedPropertyKey(rawValue: rawKey) else { throw .unknownInput(rawKey) }
    let parsed = try ReservedPropertyValue.parse(rawValue)
    switch key {
    case .commentHighlight:
      specialCommentIndices[.commentHighlight] = try parsed.indices()
    case .commentWarning:
      specialCommentIndices[.commentWarning] = try parsed.indices()
    case .refreshUI:
      rimeUpdate(clearReservedComments: false)
    }
  }

  deinit {
    panelPositionWork?.cancel()
    startupTimer?.invalidate()
    for observer in enhancementObservers { NotificationCenter.default.removeObserver(observer) }
    EnhancementDeployment.shared.controllers.remove(self)
    enhancementInvalidated()
    voiceLease?.invalidate()
    destroySession()
  }
}

private extension SquirrelInputController {

  // bundleIdentifier is a synchronous IMK host call. A known app ID belongs to
  // this exact weak client, not the field contents or a process-wide cache.
  // Refresh on activation; a different proxy or failed lookup queries anew.
  func inputApplicationIdentifier(_ candidate: IMKTextInput?, refresh: Bool = false) -> String? {
    guard let candidate else { return nil }
    if !refresh, applicationClient === candidate, let applicationIdentifier {
      return applicationIdentifier
    }
    let identifier = candidate.bundleIdentifier()
    applicationClient = candidate
    applicationIdentifier = identifier?.isEmpty == false ? identifier : nil
    return identifier
  }

  func onChordTimer(_: Timer) {
    var processedKeys = false
    if chordKeyCount > 0 && session != 0 {
      // Chord typing releases are synthesized after the configured timeout.
      for i in 0..<chordKeyCount {
        let handled = rimeAPI.process_key(session, Int32(chordKeyCodes[i]), Int32(chordModifiers[i] | kReleaseMask.rawValue))
        if handled {
          processedKeys = true
        }
      }
    }
    clearChord()
    if processedKeys {
      rimeUpdate()
    }
  }

  func updateChord(keycode: UInt32, modifiers: UInt32) {
    for i in 0..<chordKeyCount where chordKeyCodes[i] == keycode {
      return
    }
    if chordKeyCount >= Self.keyRollOver {
      return
    }
    chordKeyCodes[chordKeyCount] = keycode
    chordModifiers[chordKeyCount] = modifiers
    chordKeyCount += 1
    if let timer = chordTimer, timer.isValid {
      timer.invalidate()
    }
    chordDuration = 0.1
    if let duration = NSApp.squirrelAppDelegate.config?.getDouble("chord_duration"), duration > 0 {
      chordDuration = duration
    }
    chordTimer = Timer.scheduledTimer(withTimeInterval: chordDuration, repeats: false, block: onChordTimer)
  }

  func clearChord() {
    chordKeyCount = 0
    if let timer = chordTimer {
      if timer.isValid {
        timer.invalidate()
      }
      chordTimer = nil
    }
  }

  func createSession() {
    cancelPanelPositionUpdate()
    enhancementInvalidated(); inputGeneration += 1; cleanReleasedPhysicalKeys()
    let app = inputApplicationIdentifier(client) ?? {
      SquirrelInputController.unknownAppCnt &+= 1
      return "UnknownApp\(SquirrelInputController.unknownAppCnt)"
    }()
    print("createSession: \(app)")
    currentApp = app
    session = rimeAPI.create_session()
    schemaId = ""
    appliedScriptMode = ""
    letterSettings = LetterSettingsBoundary()

    if session != 0 {
      updateAppOptions()
      primeRimeSession()
    }
  }

  private func ensureRimeSession() -> Bool {
    guard !rimeAPI.is_maintenance_mode() else { return false }
    if session == 0 || !rimeAPI.find_session(session) { createSession() }
    guard session != 0, rimeAPI.find_session(session) else { return false }
    if schemaId.isEmpty { primeRimeSession() }
    if schemaId.isEmpty { destroySession(); return false }
    return !schemaId.isEmpty && schemaId.first != "."
  }

  // Runtime switches, inline behavior and appearance must precede the FIRST key.
  private func primeRimeSession() {
    var status = RimeStatus_stdbool.rimeStructInit()
    guard rimeAPI.get_status(session, &status) else { return }
    defer { _ = rimeAPI.free_status(&status) }
    if let id = status.schema_id { applyRimeSchema(String(cString: id)) }
  }

  private func applyRimeSchema(_ id: String) {
    guard !id.isEmpty, id.first != ".", schemaId != id else { return }
    enhancementInvalidated()
    schemaId = id; appliedScriptMode = ""
    applyInputScriptMode()
    applyingSchema = true
    defer { applyingSchema = false }
    enhancementConfigurationChanged(EnhancementBridge.shared.settings)
    NSApp.squirrelAppDelegate.loadSettings(for: schemaId)
    if let panel = NSApp.squirrelAppDelegate.panel {
      inlinePreedit = (panel.inlinePreedit && !rimeAPI.get_option(session, "no_inline")) || rimeAPI.get_option(session, "inline")
      inlineCandidate = panel.inlineCandidate && !rimeAPI.get_option(session, "no_inline")
      rimeAPI.set_option(session, "soft_cursor", !inlinePreedit)
    }
  }

  private func deferStartupInput(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, let client else { return false }
    guard !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.control),
          !event.modifierFlags.contains(.option), !IsSecureEventInputEnabled() else {
      finishStartupInput(commitRaw: true); return false
    }
    if !startupEvents.isEmpty && event.keyCode == 53 {
      finishStartupInput(commitRaw: false); return true
    }
    if !startupEvents.isEmpty && event.keyCode == 51 {
      startupEvents.removeLast(); startupText = startupEvents.compactMap(\.characters).joined()
      show(preedit: startupText, selRange: NSRange(location: 0, length: startupText.utf16.count), caretPos: startupText.utf16.count)
      if startupEvents.isEmpty { finishStartupInput(commitRaw: false) }
      return true
    }
    // Shortcuts, navigation, Enter and Space keep their normal application
    // semantics. Never replay a delayed send/command into another input target.
    guard let text = event.characters, !text.isEmpty,
          text.utf8.allSatisfy({ (33...126).contains($0) }) else {
      finishStartupInput(commitRaw: true); return false
    }
    if startupEvents.count >= 128 {
      finishStartupInput(commitRaw: true)
      EnhancementPreview.shared.notice("输入方案尚未就绪，本段已按原文保留。请稍后重试或重新部署。")
    }
    if startupEvents.isEmpty {
      startupClient = client; startupStarted = ProcessInfo.processInfo.systemUptime
      startupSource = SquirrelInstaller.currentInputSourceID()
      // The app's source-switch fallback must also see startup marked text,
      // even though Rime has not produced a candidate-panel request yet.
      NSApp.squirrelAppDelegate.panel?.inputController = self
      startupTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
        guard let self else { return }
        if IsSecureEventInputEnabled() {
          // The original marked text belongs to the host; never redirect it to
          // a newly-secure field or write it through a delayed insertion.
          self.clearStartupInput(); return
        }
        if SquirrelInstaller.currentInputSourceID() != self.startupSource {
          self.finishStartupInput(commitRaw: true); return
        }
        if self.ensureRimeSession() { self.replayStartupInput() }
        else if ProcessInfo.processInfo.systemUptime - self.startupStarted >= 5 {
          self.finishStartupInput(commitRaw: true)
          EnhancementPreview.shared.notice("输入方案暂未就绪，本段已按原文保留。请稍后重试或重新部署；没有丢弃开头输入。")
        }
      }
    }
    startupEvents.append(event); startupText += text
    show(preedit: startupText, selRange: NSRange(location: 0, length: startupText.utf16.count), caretPos: startupText.utf16.count)
    if startupEvents.count == 1 { startupMark = EditorMark(client, length: startupText.utf16.count) }
    return true
  }

  private func clearStartupInput() {
    startupTimer?.invalidate(); startupTimer = nil
    startupEvents.removeAll(keepingCapacity: true); startupText = ""; startupClient = nil; startupSource = nil
    startupMark = nil
    preedit = ""
  }

  private func reconcileStartupInput(with incoming: IMKTextInput) {
    guard let target = startupClient else { return }
    guard !IsSecureEventInputEnabled() else { clearStartupInput(); return }
    let sameSource = SquirrelInstaller.currentInputSourceID() == startupSource
    if incoming !== target {
      // A queued prefix has no Rime session yet. Bind it to the original
      // field before transferring to a replacement proxy or finishing it.
      guard let first = startupMark, let mark = EditorMark(target, length: startupText.utf16.count),
            mark.identifier == first.identifier, mark.range.location == first.range.location else {
        clearStartupInput(); return
      }
      if sameSource, let app = inputApplicationIdentifier(incoming), !app.isEmpty,
         app == target.bundleIdentifier(), EditorMark(incoming, length: mark.range.length) == mark,
         mark.matches(startupText, in: incoming) {
        startupClient = incoming
        return
      }
      guard mark.matches(startupText, in: target) else { clearStartupInput(); return }
    }
    if incoming !== target || !sameSource { finishStartupInput(commitRaw: true) }
  }

  private func finishStartupInput(commitRaw: Bool) {
    guard let target = startupClient else { return }
    let text = startupText
    clearStartupInput()
    guard !IsSecureEventInputEnabled() else { return }
    if commitRaw && !text.isEmpty { target.insertText(text, replacementRange: .empty) }
    else { target.setMarkedText("", selectionRange: NSRange(location: 0, length: 0), replacementRange: .empty) }
  }

  private func replayStartupInput() {
    guard let target = startupClient, !startupEvents.isEmpty else { return }
    guard !IsSecureEventInputEnabled() else { clearStartupInput(); return }
    guard client === target, SquirrelInstaller.currentInputSourceID() == startupSource else {
      finishStartupInput(commitRaw: true); return
    }
    let events = startupEvents
    clearStartupInput()
    for event in events {
      if !handle(event, client: target), let text = event.characters, !text.isEmpty {
        // Explicit ASCII mode remains literal; only printable keys are queued.
        target.insertText(text, replacementRange: .empty)
      }
    }
  }

  func updateAppOptions() {
    if currentApp == "" {
      return
    }
    if let appOptions = NSApp.squirrelAppDelegate.config?.getAppOptions(currentApp) {
      for (key, value) in appOptions {
        print("set app option: \(key) = \(value)")
        rimeAPI.set_option(session, key, value)
      }
    }
    if let reportBundleID = NSApp.squirrelAppDelegate.config?.getBool("unsafe/report_bundleid"), reportBundleID {
      currentApp.withCString { name in
        rimeAPI.set_property(session, "client_app", name)
      }
    }
  }

  private func applyInputScriptMode() {
    guard session != 0, rimeAPI.find_session(session),
          let mode = SquirrelInstaller.currentInputSourceID(),
          mode.hasPrefix("org.rime.inputmethod.SquirrelEnhanced.Development."),
          mode != appliedScriptMode else { return }
    appliedScriptMode = mode
    let simplified = mode.hasSuffix(".Hans")
    // The bundled Luna schema uses zh_hans; older compatible schemas use
    // simplification. Script variants must be mutually exclusive.
    for (name, value) in [("zh_hant", !simplified), ("zh_hant_hk", false),
                          ("zh_hant_tw", false), ("zh_hans", simplified),
                          ("simplification", simplified), ("traditionalization", !simplified)] {
      if rimeAPI.get_option(session, name) != value { rimeAPI.set_option(session, name, value) }
    }
  }

  func destroySession() {
    resetEmail()
    cancelPanelPositionUpdate()
    if session != 0 {
      _ = rimeAPI.destroy_session(session)
      session = 0
    }
    clearChord()
  }

  func processKey(_ rimeKeycode: UInt32, modifiers rimeModifiers: UInt32) -> Bool {
    if let panel = NSApp.squirrelAppDelegate.panel {
      if panel.linear != rimeAPI.get_option(session, "_linear") {
        rimeAPI.set_option(session, "_linear", panel.linear)
      }
      if panel.vertical != rimeAPI.get_option(session, "_vertical") {
        rimeAPI.set_option(session, "_vertical", panel.vertical)
      }
    }

    let handled = rimeAPI.process_key(session, Int32(rimeKeycode), Int32(rimeModifiers))

    if !handled {
      let isVimBackInCommandMode = rimeKeycode == XK_Escape || ((rimeModifiers & kControlMask.rawValue != 0) && (rimeKeycode == XK_c || rimeKeycode == XK_C || rimeKeycode == XK_bracketleft))
      if isVimBackInCommandMode && rimeAPI.get_option(session, "vim_mode") &&
          !rimeAPI.get_option(session, "ascii_mode") {
        rimeAPI.set_option(session, "ascii_mode", true)
      }
    } else {
      let isChordingKey = switch Int32(rimeKeycode) {
      case XK_space...XK_asciitilde, XK_Control_L, XK_Control_R, XK_Alt_L, XK_Alt_R, XK_Shift_L, XK_Shift_R:
        true
      default:
        false
      }
      if isChordingKey && rimeAPI.get_option(session, "_chord_typing") {
        updateChord(keycode: rimeKeycode, modifiers: rimeModifiers)
      } else if (rimeModifiers & kReleaseMask.rawValue) == 0 {
        clearChord()
      }
    }

    return handled
  }

  private func rimeConsumeCommittedText() -> UInt8? {
    var commitText = RimeCommit.rimeStructInit()
    if rimeAPI.get_commit(session, &commitText) {
      defer { _ = rimeAPI.free_commit(&commitText) }
      if let text = commitText.text {
        let inserted = String(cString: text)
        commit(string: inserted)
        return inserted.utf8.count == 1 ? inserted.utf8.first : nil
      }
    }
    return nil
  }

  // Preserve reserved comment marks when librime requests a UI-only refresh.
  // Return only a single committed ASCII byte when available. In particular,
  // distinguishing a committed digit from a candidate needs no document read.
  @discardableResult func rimeUpdate(clearReservedComments: Bool = true) -> UInt8? {
    if clearReservedComments {
      specialCommentIndices = [:]
    }
    let inserted = rimeConsumeCommittedText()

    var status = RimeStatus_stdbool.rimeStructInit()
    if rimeAPI.get_status(session, &status) {
      // swiftlint:disable:next identifier_name
      if let schema_id = status.schema_id { applyRimeSchema(String(cString: schema_id)) }
      _ = rimeAPI.free_status(&status)
    }

    var ctx = RimeContext_stdbool.rimeStructInit()
    if rimeAPI.get_context(session, &ctx) {
      let literal = enhancementProperty("_letter_selection_phase") == "literal"
      let preedit = literal ? enhancementProperty("_letter_selection_literal_text") : (ctx.composition.preedit.map({ String(cString: $0) }) ?? "")
      if literal {
        let byteCaret = min(preedit.utf8.count, max(0, Int(enhancementProperty("_letter_selection_literal_caret")) ?? preedit.utf8.count))
        ctx.composition.sel_start = Int32(byteCaret)
        ctx.composition.sel_end = Int32(byteCaret)
        ctx.composition.cursor_pos = Int32(byteCaret)
      }

      let start = String.Index(preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(ctx.composition.sel_start)), within: preedit) ?? preedit.startIndex
      let end = String.Index(preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(ctx.composition.sel_end)), within: preedit) ?? preedit.startIndex
      let caretPos = String.Index(preedit.utf8.index(preedit.utf8.startIndex, offsetBy: Int(ctx.composition.cursor_pos)), within: preedit) ?? preedit.startIndex

      let hideInlineCandidate = literal || (enhancementProperty("_letter_selection_phase") == "editing" && enhancementProperty("_letter_selection_hide_editing") == "true")
      if inlineCandidate && !hideInlineCandidate {
        var candidatePreview = ctx.commit_text_preview.map { String(cString: $0) } ?? ""
        let endOfCandidatePreview = candidatePreview.endIndex
        if inlinePreedit {
          // 左移光標後的情形：
          // preedit:             ^已選某些字[xiang zuo yi dong]|guangbiao$
          // commit_text_preview: ^已選某些字向左移動$
          // candidate_preview:   ^已選某些字[向左移動]|guangbiao$
          // 繼續翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字[xiang zuo]yidong|guangbiao$
          // commit_text_preview: ^已選某些字向左yidong$
          // candidate_preview:   ^已選某些字[向左]yidong|guangbiao$
          // 光標移至當前段落最左端的情形：
          // preedit:             ^已選某些字|[xiang zuo yi dong guang biao]$
          // commit_text_preview: ^已選某些字向左移動光標$
          // candidate_preview:   ^已選某些字|[向左移動光標]$
          // 討論：
          // preedit 與 commit_text_preview 中“已選某些字”部分一致
          // 因此，選中範圍即正在翻譯的碼段“向左移動”中，兩者的 start 值一致
          // 光標位置的範圍是 start ..= endOfCandidatePreview
          if caretPos >= end && caretPos < preedit.endIndex {
            // 從 preedit 截取光標後未翻譯的編碼“guangbiao”
            candidatePreview += preedit[caretPos...]
          }
        } else {
          // 翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字[xiang zuo]yidong|guangbiao$
          // commit_text_preview: ^已選某些字向左yidongguangbiao$
          // candidate_preview:   ^已選某些字[向左???]|$
          // 光標移至當前段落最左端，繼續翻頁至指定更短字詞的情形：
          // preedit:             ^已選某些字|[xiang zuo]yidongguangbiao$
          // commit_text_preview: ^已選某些字向左yidongguangbiao$
          // candidate_preview:   ^已選某些字|[向左]???$
          // FIXME: add librime APIs to support preview candidate without remaining code.
        }
        // preedit can contain additional prompt text before start:
        // ^(prompt)[selection]$
        let start = min(start, candidatePreview.endIndex)
        let caretPos = caretPos <= start ? caretPos : endOfCandidatePreview
        show(preedit: candidatePreview,
             selRange: NSRange(location: start.utf16Offset(in: candidatePreview),
                               length: candidatePreview.utf16.distance(from: start, to: candidatePreview.endIndex)),
             caretPos: caretPos.utf16Offset(in: candidatePreview))
      } else {
        if inlinePreedit {
          show(preedit: preedit, selRange: NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end)), caretPos: caretPos.utf16Offset(in: preedit))
        } else {
          // Use a full-width space placeholder to prevent iTerm2 from echoing raw preedit;
          // half-width placeholders make the Chinese composition baseline unstable.
          show(preedit: preedit.isEmpty ? "" : "　", selRange: NSRange(location: 0, length: 0), caretPos: 0)
        }
      }

      let numCandidates = Int(ctx.menu.num_candidates)
      var candidates = [String]()
      var comments = [String]()
      for i in 0..<numCandidates {
        let candidate = ctx.menu.candidates[i]
        candidates.append(candidate.text.map { String(cString: $0) } ?? "")
        comments.append(candidate.comment.map { String(cString: $0) } ?? "")
      }
      var labels = [String]()
      // swiftlint:disable identifier_name
      if let select_keys = ctx.menu.select_keys {
        labels = String(cString: select_keys).map { String($0) }
      } else if let select_labels = ctx.select_labels {
        let pageSize = Int(ctx.menu.page_size)
        for i in 0..<pageSize {
          labels.append(select_labels[i].map { String(cString: $0) } ?? "")
        }
      }
      // swiftlint:enable identifier_name
      let page = Int(ctx.menu.page_no)
      let lastPage = ctx.menu.is_last_page

      let selRange = NSRange(location: start.utf16Offset(in: preedit), length: preedit.utf16.distance(from: start, to: end))
      showPanel(preedit: inlinePreedit ? "" : preedit, selRange: selRange, caretPos: caretPos.utf16Offset(in: preedit),
                candidates: candidates, comments: comments, labels: labels, highlighted: Int(ctx.menu.highlighted_candidate_index),
                page: page, lastPage: lastPage)
      _ = rimeAPI.free_context(&ctx)
    } else {
      hidePalettes()
    }
    if let update = letterSettings.flush(composing:enhancementComposing()) {
      applyLetterSettings(update)
    }
    return inserted
  }

  func commit(string: String) {
    guard let client = client else { return }

    let forceMarkedText =
      session != 0 &&
      rimeAPI.get_option(session, "force_marked_text_for_direct_commit")

    // Direct commits such as full-width punctuation do not necessarily have an
    // active marked-text phase. Some NSTextInputClient implementations require
    // one before accepting insertText.
    if forceMarkedText && preedit.isEmpty && !string.isEmpty {
      let markedText = NSMutableAttributedString(string: string)
      client.setMarkedText(
        markedText,
        selectionRange: NSRange(location: markedText.length, length: 0),
        replacementRange: .empty
      )
    }

    client.insertText(string, replacementRange: .empty)
    preedit = ""
    hidePalettes()
  }

  func show(preedit: String, selRange: NSRange, caretPos: Int) {
    guard let client = client else { return }
    if self.preedit == preedit && self.caretPos == caretPos && self.selRange == selRange {
      return
    }

    self.preedit = preedit
    self.caretPos = caretPos
    self.selRange = selRange

    let start = selRange.location
    let attrString = NSMutableAttributedString(string: preedit)
    if start > 0 {
      let attrs = mark(forStyle: kTSMHiliteConvertedText, at: NSRange(location: 0, length: start))! as! [NSAttributedString.Key: Any]
      attrString.setAttributes(attrs, range: NSRange(location: 0, length: start))
    }
    let remainingRange = NSRange(location: start, length: preedit.utf16.count - start)
    let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: remainingRange)! as! [NSAttributedString.Key: Any]
    attrString.setAttributes(attrs, range: remainingRange)
    client.setMarkedText(attrString, selectionRange: NSRange(location: caretPos, length: 0), replacementRange: .empty)
  }

  // swiftlint:disable:next function_parameter_count
  func showPanel(preedit: String, selRange: NSRange, caretPos: Int, candidates: [String], comments: [String], labels: [String], highlighted: Int, page: Int, lastPage: Bool) {
    guard let client, EnhancementBridge.shared.input === self,
          let panel = NSApp.squirrelAppDelegate.panel else { return }
    if candidates.isEmpty && preedit.isEmpty && !panel.hasPendingStatus {
      cancelPanelPositionUpdate()
      panel.inputController = self
      panel.update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
                   highlighted: highlighted, page: page, lastPage: lastPage, update: true)
      return // No visible candidate/preedit/status: no host geometry IPC is needed.
    }
    // A host may rotate its client proxy without a full activation pair. The
    // old coalesced work must not occupy the new proxy's scheduling slot.
    if panelClient !== client { cancelPanelPositionUpdate(); panelClient = client }
    // Coalesce the latest content independently of geometry retries. Rapid
    // typing/paging cannot keep restarting the recovery deadline, and content
    // never waits for an AX round trip or the next delayed position retry.
    panelAllowsFallback = !candidates.isEmpty || !preedit.isEmpty
    panelPresentation = { panel in
      panel.update(preedit: preedit, selRange: selRange, caretPos: caretPos, candidates: candidates, comments: comments, labels: labels,
                   highlighted: highlighted, page: page, lastPage: lastPage, update: true)
    }
    guard panelPositionWork == nil else { return }
    let request = panelRequest, generation = inputGeneration
    // IMK may lend a callback-scoped proxy. Keep it only through this bounded
    // display task; a weak capture can vanish between the key and the query.
    let work = DispatchWorkItem { [weak self, client] in
      guard let self, self.panelRequest == request else { return }
      // Release this scheduling slot even if its client/generation expired.
      // Otherwise every later showPanel sees a non-nil completed work item.
      self.panelPositionWork = nil
      guard self.panelPositionCurrent(request, generation, client) else {
        CandidatePositionStatistics.shared.increment("stale_display_work_released"); return
      }
      self.candidatePositionRecovery.startMonitoring { [weak self] in
        guard let self, self.panelRequest == request, self.inputGeneration == generation else { return }
        self.dismissCandidatePanel()
      }
      if self.panelRetrying {
        self.presentPanel(at: self.candidatePositionRecovery.cached(bundle: self.inputApplicationIdentifier(client) ?? ""), source: "cache")
      } else { self.updatePanelPosition(request: request, generation: generation, client: client) }
    }
    panelPositionWork = work
    DispatchQueue.main.async(execute: work)
  }

  private func cancelPanelPositionUpdate() {
    // Hidden-candidate typing has no display work or cache to revoke. Keep
    // that hot path free of repeated monitor/cache teardown on every letter.
    guard panelPresentation != nil || panelPositionWork != nil || panelRetryWork != nil || panelClient != nil else { return }
    panelRequest &+= 1
    panelPositionWork?.cancel(); panelPositionWork = nil
    panelRetryWork?.cancel(); panelRetryWork = nil
    panelPresentation = nil; panelRetrying = false; panelRetryAttempt = 0
    panelClient = nil
    candidatePositionRecovery.invalidate(stop: true)
  }

  internal func candidatePositionReport() -> [String: Any] {
    var report = CandidatePositionStatistics.shared.report()
    let panel = NSApp.squirrelAppDelegate.panel
    report["active_controller"] = EnhancementBridge.shared.input === self && client != nil
    report["client_bundle"] = inputApplicationIdentifier(client) ?? "unknown"
    report["panel_visible"] = panel?.inputController === self && panel?.isVisible == true
    report["composition_present"] = !preedit.isEmpty
    report["retry_pending"] = panelRetryWork != nil
    report["display_work_pending"] = panelPositionWork != nil
    report["presentation_pending"] = panelPresentation != nil
    report["panel_owned_by_controller"] = panel?.inputController === self
    report["panel_frame_on_screen"] = panel.map { panel in
      NSScreen.screens.contains { $0.visibleFrame.intersects(panel.frame) } &&
        panel.frame.width > 0 && panel.frame.height > 0 && panel.alphaValue > 0
    } ?? false
    return report
  }

  // An explicit support check, never scheduled by ordinary typing. It probes
  // both actual host interfaces without showing UI or reading document text.
  internal func inspectCandidatePosition(completion: @escaping ([String: Any]) -> Void) {
    var report = candidatePositionReport()
    guard let client, EnhancementBridge.shared.input === self else { completion(report); return }
    let generation = inputGeneration
    let query = KeyboardInputPosition.query(client: client)
    report["native_caret_available"] = query.rect != nil
    report["native_position_source"] = query.source.rawValue
    guard inputGeneration == generation, self.client === client,
          let context = CandidatePositionRecovery.frontContext(bundle: inputApplicationIdentifier(client) ?? "") else {
      report["ax_caret_available"] = false; completion(report); return
    }
    CandidateAccessibilityCaret.lookup(context) { [weak self, weak client] anchor in
      let current = self?.inputGeneration == generation && self?.client === client &&
        EnhancementBridge.shared.input === self && CandidatePositionRecovery.isCurrent(context)
      report["inspection_target_current"] = current
      report["ax_caret_available"] = current && anchor.flatMap { KeyboardInputPosition.normalizedCaret($0.rect) } != nil
      report["ax_cache_observable"] = current && anchor?.lease?.valid == true
      completion(report)
    }
  }

  private func panelPositionCurrent(_ request: UInt64, _ generation: UInt64, _ client: IMKTextInput) -> Bool {
    panelRequest == request && inputGeneration == generation && self.client === client &&
      EnhancementBridge.shared.input === self && panelPresentation != nil
  }

  private func presentPanel(at position: NSRect?, source: String) {
    guard let panel = NSApp.squirrelAppDelegate.panel, let present = panelPresentation else { return }
    if position == nil && !panelAllowsFallback { panel.hide(); return }
    panel.placeCandidates(at: position); panel.inputController = self
    CandidatePositionStatistics.shared.displayed(position == nil ? "screen" : source)
    present(panel)
  }

  private func updatePanelPosition(request: UInt64, generation: UInt64, client: IMKTextInput) {
    guard panelPositionCurrent(request, generation, client) else { return }
    let start = ProcessInfo.processInfo.systemUptime
    let query = KeyboardInputPosition.query(client: client)
    CandidatePositionStatistics.shared.native(query, elapsed: ProcessInfo.processInfo.systemUptime - start)
    // Host geometry calls may reenter activation, commit or deactivation.
    guard panelPositionCurrent(request, generation, client) else { return }
    if let position = query.rect {
      panelRetryWork?.cancel(); panelRetryWork = nil
      panelRetryAttempt = 0; panelRetrying = false
      // A native hit supersedes an outstanding AX answer for this position.
      candidatePositionRecovery.invalidate()
      presentPanel(at: position, source: query.source.rawValue)
      return
    }
    let bundle = inputApplicationIdentifier(client) ?? ""
    presentPanel(at: candidatePositionRecovery.cached(bundle: bundle), source: "cache")
    candidatePositionRecovery.recover(bundle: bundle) { [weak self, weak client] rect in
      guard let self, let client, self.panelPositionCurrent(request, generation, client) else { return }
      self.panelRetryWork?.cancel(); self.panelRetryWork = nil
      self.panelRetryAttempt = 0; self.panelRetrying = false
      self.presentPanel(at: rect, source: "ax")
    }
    guard panelRetryWork == nil else { return }
    guard panelRetryAttempt < Self.panelPositionRetryDelays.count else {
      panelRetrying = false; panelRetryAttempt = 0
      CandidatePositionStatistics.shared.increment("retry_exhausted")
      return // No permanent idle polling; a later content update may try again.
    }
    panelRetrying = true
    let delay = Self.panelPositionRetryDelays[panelRetryAttempt]
    panelRetryAttempt += 1
    let work = DispatchWorkItem { [weak self, client] in
      guard let self, self.panelRequest == request else { return }
      self.panelRetryWork = nil
      guard self.panelPositionCurrent(request, generation, client) else {
        self.panelRetrying = false; self.panelRetryAttempt = 0
        CandidatePositionStatistics.shared.increment("stale_display_retry_released"); return
      }
      CandidatePositionStatistics.shared.increment("retries")
      self.updatePanelPosition(request: request, generation: generation, client: client)
    }
    panelRetryWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func handleASCIIModeToggle(_ notification: Notification) {
    guard let enableASCII = notification.object as? Bool else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    resetEmail()
    rimeAPI.set_option(session, "ascii_mode", enableASCII)
    rimeUpdate()
  }

  private func reportASCIIMode(_: Notification) {
    guard client != nil else { return }
    guard session != 0 && rimeAPI.find_session(session) else { return }

    let isASCIIMode = rimeAPI.get_option(session, "ascii_mode")
    let status = isASCIIMode ? "ascii" : "nascii"

    DistributedNotificationCenter.default().postNotificationName(
      .init("SquirrelEnhancedDevASCIIModeResponse"),
      object: status
    )
  }

}

// Only the per-controller coordinator owns native consumption/commit decisions.
extension SquirrelInputController: EnhancementInput {
  @objc func showVoiceDraft() { EnhancementPreview.shared.showDraft() }
  @objc func openEnhancementSettings() {
    guard !enhancementComposing() else { EnhancementPreview.shared.notice("请先确认或取消当前拼音，再打开增强设置；没有代替您提交或清空组合。"); return }
    EnhancementBridge.shared.openSettings()
  }

  private func enhancementProperty(_ name:String) -> String {
    guard session != 0 else { return "" }
    // Rime uses strncpy without a trailing NUL when the value fills the buffer.
    // Grow for long literal preedit; never scan outside our allocated memory.
    var capacity = 256
    while true {
      var buffer = [CChar](repeating: 0, count: capacity)
      guard rimeAPI.get_property(session, name, &buffer, buffer.count) else { return "" }
      if buffer[capacity - 1] == 0 || capacity == 65_536 {
        buffer[capacity - 1] = 0
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      }
      capacity *= 4
    }
  }
  private func enhancementComposing() -> Bool {
    guard session != 0, let input = rimeAPI.get_input(session) else { return false }
    return input.pointee != 0 || !preedit.isEmpty
  }
  private func enhancementHandle(_ event:NSEvent) -> Bool {
    let code = event.keyCode
    if event.type == .keyDown && !event.isARepeat { letterRepeats.released(code:code) }
    let letterRelease = event.type == .keyUp && letterRepeats.owns(code:code)
    if event.type == .keyUp { letterRepeats.released(code:code) }
    if event.type == .keyDown && letterRepeats.consumeRepeat(code:code,isRepeat:event.isARepeat) { return true }
    let binding = EnhancementBridge.shared.settings.voice.binding
    let frozen = physicalKeys.ownsRelease
    let down:Bool
    if event.type == .flagsChanged {
      guard SquirrelKeycode.modifierKeycodes.contains(code) else { return false }
      down = CGEventSource.keyState(.combinedSessionState,key:CGKeyCode(code))
      // Side-specific hardware state; aggregate Option/Shift flags cannot prove release.
    } else if event.type == .keyDown || event.type == .keyUp { down = event.type == .keyDown }
    else { return false }
    if event.type == .keyDown && code == 53 && !voiceTerminal, let identity = voiceIdentity {
      if let data = try? Wire.encode(identity) { EnhancementBridge.shared.helper?.cancel(data) }
      voiceTarget?.invalidate(); voiceTerminal = true; voiceLease?.invalidate()
      physicalKeys.cancel(); EnhancementPreview.shared.cancel(identity); return true
    }
    let candidateBinding = binding?.codes.contains(code) == true
    let settings = EnhancementBridge.shared.settings
    let canStart = candidateBinding && down && !(event.type == .keyDown && event.isARepeat) &&
      settings.voice.enabled && EnhancementBridge.shared.connected &&
      (voiceIdentity == nil || voiceTerminal) && !enhancementComposing() && client != nil &&
      AXIsProcessTrusted() && !IsSecureEventInputEnabled()
    let action = physicalKeys.event(code:code,down:down,repeated:event.type == .keyDown && event.isARepeat,
                                    binding:binding,canStart:canStart)
    if candidateBinding && down && !(event.type == .keyDown && event.isARepeat) {
      if action == .start {
        EnhancementBridge.shared.reply("voice-target:已收到语音热键，正在检查原输入框；尚未采音。")
      } else if canStart {
        EnhancementBridge.shared.reply("voice-target:已收到语音热键，正在等待完整按键周期；请先松开所有修饰键，再按住已设置热键。")
      }
    }
    switch action {
    case .start:
      enhancementReserveVoice(settings:settings,pressUptime:event.timestamp)
      return true
    case .stop:
      enhancementReleaseVoice(at:event.timestamp)
      return true
    case .none: break
    }
    if candidateBinding, voiceIdentity != nil, !voiceTerminal, voiceReleased {
      // A second binding press while finalizing is not ordinary editing and must
      // not revoke the first task. It owns a rejected cycle until full key-up.
      if down, let binding { physicalKeys.rejectBusyCycle(binding:binding) }
      EnhancementPreview.shared.notice("正在收尾上一段；本次按压不创建任务、不排队。请完整松开后再录音。")
      return true
    }
    if frozen.contains(code) || letterRelease { return true } // only owned repeats/releases.
    if settings.voice.enabled && candidateBinding && down && !(event.type == .keyDown && event.isARepeat) && !canStart {
      let message:String
      if enhancementComposing() { message="请先确认或取消当前拼音，再按住语音热键。" }
      else if !EnhancementBridge.shared.connected {
        _ = EnhancementBridge.shared.launchIfNeeded()
        message="语音助手正在连接，请完整松开热键，稍后再次按住。"
      } else if IsSecureEventInputEnabled() { message="当前处于安全输入模式，无法启动语音。请切换到普通文本框。" }
      else if !AXIsProcessTrusted() { message="需要输入法焦点检测权限。请在语音输入设置中点击“授权输入法焦点检测”，并在系统辅助功能中允许鼠须管增强开发版。" }
      else { message="当前输入会话尚未就绪；请重新聚焦普通文本框，再按住热键。" }
      EnhancementPreview.shared.notice(message)
      EnhancementBridge.shared.reply("voice-target:"+message)
    }
    let activityKind:VoiceKeyboardEventKind = event.type == .flagsChanged ? .modifierChange :
      (event.type == .keyDown ? .keyDown : .keyUp)
    if VoiceKeyInterruptionPolicy.shouldInvalidate(code:code,kind:activityKind,
      liveVoice:voiceIdentity != nil && !voiceTerminal,ownedCycle:frozen,
      binding:binding,finalizing:voiceReleased) { enhancementInvalidated() }
    if event.type == .flagsChanged && (event.modifierFlags.contains(.shift) || code == 57) {
      rimeAPI.set_property(session,"_letter_selection_reset",UUID().uuidString)
    }
    return false
  }
  private func enhancementReserveVoice(settings:Settings,pressUptime:TimeInterval, mouseAnchor: MouseVoiceAnchorChecking? = nil) {
    resetEmail()
    let identity = VoiceIdentity(generation:inputGeneration)
    voiceIdentity = identity; voiceTarget = nil; voiceStopRelay.begin(identity)
    voiceFromMouse = mouseAnchor != nil
    mouseRecordingReported = false
    voiceDeadline = VoiceOwnerDeadline(startedAt:ProcessInfo.processInfo.systemUptime,settings:settings.voice)
    voiceAttempted = false; voiceTerminal = false; voiceCapturePending = true
    voiceLease?.invalidate()
    // Return the host's event before querying its accessibility server.
    let originalClient=client
    let originalRange=client?.selectedRange()
    let originalPID=NSWorkspace.shared.frontmostApplication?.processIdentifier
    DispatchQueue.main.asyncAfter(deadline:.now()+0.02) { [weak self] in
      self?.enhancementPrepareVoice(identity,settings:settings,pressUptime:pressUptime,
        originalClient:originalClient,originalRange:originalRange,originalPID:originalPID,mouseAnchor:mouseAnchor)
    }
  }
  func enhancementReleaseVoice(at uptime:TimeInterval) {
    guard let identity=voiceIdentity, !voiceTerminal else { return }
    if voiceCapturePending {
      _ = voiceStopRelay.release(identity,at:uptime)
      voiceCapturePending=false; voiceTerminal=true
      return // A released reservation cannot open the microphone later.
    }
    if let release=voiceStopRelay.release(identity,at:uptime),let data=try? Wire.encode(release) {
      voiceDeadline?.stop(at:release.uptime)
      EnhancementBridge.shared.helper?.release(data)
    }
  }
  func enhancementCanStartMouseVoice() -> Bool {
    let settings=EnhancementBridge.shared.settings.voice
    let front=NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    return settings.enabled && settings.mouseHoldEnabled && EnhancementBridge.shared.input === self &&
      EnhancementBridge.shared.connected && (voiceIdentity == nil || voiceTerminal) &&
      !enhancementComposing() && client != nil && physicalKeys.held.isEmpty &&
      AXIsProcessTrusted() && !IsSecureEventInputEnabled() && !MouseVoicePolicy.excludes(bundle:front) &&
      inputApplicationIdentifier(client) == front &&
      SquirrelInstaller.currentInputSourceID()?.hasPrefix("org.rime.inputmethod.SquirrelEnhanced.Development") == true
  }
  func allowsMouseVoicePress(for bundle: String?) -> Bool {
    guard voiceIdentity == nil || voiceTerminal else { return false }
    // A controller still belonging to the previous app is not the clicked
    // editor. The new handoff is checked again at the configured deadline.
    if inputApplicationIdentifier(client) != bundle { return true }
    return !enhancementComposing() && physicalKeys.held.isEmpty
  }
  func enhancementBeginMouseVoice(at uptime: TimeInterval, anchor: MouseVoiceAnchorChecking) {
    enhancementReserveVoice(settings: EnhancementBridge.shared.settings, pressUptime: uptime, mouseAnchor: anchor)
  }
  private func enhancementPrepareVoice(_ identity:VoiceIdentity,settings:Settings,pressUptime:TimeInterval,
      originalClient:IMKTextInput?,originalRange:NSRange?,originalPID:Int32?,mouseAnchor:MouseVoiceAnchorChecking?) {
    guard voiceIdentity == identity, !voiceTerminal, voiceCapturePending else { return }
    do {
      if let mouseAnchor, !mouseAnchor.matches(at: NSEvent.mouseLocation) {
        throw EnhancementTarget.CaptureFailure.unavailable
      }
      // AX can reenter the run loop, including a physical mouse-up.
      guard voiceIdentity == identity, !voiceTerminal, voiceCapturePending else { return }
      guard !voiceReleased, identity.generation == inputGeneration,
            EnhancementBridge.shared.settings.revision == settings.revision,
            EnhancementBridge.shared.settings.voice.enabled,EnhancementBridge.shared.connected,
            (!voiceFromMouse || (EnhancementBridge.shared.settings.voice.mouseHoldEnabled && NSEvent.pressedMouseButtons & 1 != 0)),
            !enhancementComposing(),let client,let originalClient,client === originalClient,
            client.selectedRange() == originalRange,
            NSWorkspace.shared.frontmostApplication?.processIdentifier == originalPID else {
        throw EnhancementTarget.CaptureFailure.unavailable
      }
      let target=try EnhancementTarget(client:client,generation:inputGeneration,ownedKeyCodes:voiceFromMouse ? [] : (settings.voice.binding?.codes ?? []))
      guard target.matches(client:client,generation:inputGeneration) else { throw EnhancementTarget.CaptureFailure.unavailable }
      guard voiceIdentity == identity, !voiceTerminal, voiceCapturePending else { target.invalidate(); return }
      voiceCapturePending=false; voiceTarget=target
      target.invalidated={ [weak self] in self?.enhancementInvalidated() }
      EnhancementPreview.shared.begin(identity,showPreview:settings.voice.showPreview,
        transparency:settings.voice.previewTransparency,atCaret:settings.voice.previewAtCaret,
        anchor:target.previewAnchor())
      if voiceFromMouse { CandidatePositionStatistics.shared.increment("mouse_voice_target_verified") }
      if let data=try? Wire.encode(VoiceRequest(identity:identity,revision:settings.revision,pressUptime:pressUptime)) {
        EnhancementBridge.shared.helper?.begin(data)
      }
      voiceLease=Timer(timeInterval:0.5,repeats:true) { [weak self] _ in
        guard let self,self.voiceIdentity == identity,!self.voiceTerminal else { return }
        if self.voiceDeadline?.expired(at:ProcessInfo.processInfo.systemUptime) == true {
          if let data=try? Wire.encode(identity) { EnhancementBridge.shared.helper?.cancel(data) }
          self.enhancementVoiceUnavailable("上一段语音已超时取消；没有自动上屏。请完整松开后重新录音。")
          return
        }
        if let data=try? Wire.encode(identity) { EnhancementBridge.shared.helper?.lease(data) }
        if self.voiceTarget?.valid != true { self.enhancementInvalidated() }
      }
      if let voiceLease { RunLoop.main.add(voiceLease,forMode:.common) }
    } catch {
      guard voiceIdentity == identity, !voiceTerminal, voiceCapturePending else { return }
      voiceCapturePending=false; voiceTerminal=true; physicalKeys.cancel()
      if voiceFromMouse { CandidatePositionStatistics.shared.increment("mouse_voice_target_rejected") }
      let message=(error as? EnhancementTarget.CaptureFailure)?.message ?? "当前输入框的位置检查失败；未启动采音。"
      EnhancementPreview.shared.notice(message)
      EnhancementBridge.shared.reply("voice-target:"+message)
    }
  }
  // Support command: the same target verifier, with no begin/capture/cloud call.
  // It reports only bounded failure metadata, never text or clipboard contents.
  func enhancementCheckVoiceTarget(requestID:String? = nil) {
    var report:[String:Any] = ["microphone_used":false,"cloud_calls":0,"app_version":Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "unknown"]
    func reply(_ message:String) {
      EnhancementBridge.shared.reply("voice-target:"+message)
      report["message"]=message
      guard let requestID,UUID(uuidString:requestID) != nil,
            let data=try? JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]),data.count <= 4096,
            let text=String(data:data,encoding:.utf8) else { return }
      DistributedNotificationCenter.default().postNotificationName(.init("SquirrelEnhancedDevVoiceTargetCheckResponse"),object:requestID,userInfo:["report":text],deliverImmediately:true)
    }
    guard !enhancementIsBusy(),let client else {
      reply("当前没有空闲输入会话；位置检查未执行，未采音。")
      return
    }
    // Capability metadata only: no value, filename, selected text, coordinates,
    // clipboard, microphone, Keychain or recognition request.
    let range=client.selectedRange()
    let marked=client.markedRange()
    report["native_marked_length_known"]=marked.length != NSNotFound
    report["native_has_marked_text"]=marked.length != NSNotFound && marked.length > 0
    let nativeIdentifier: String? = client.uniqueClientIdentifierString()
    report["native_client_identifier_available"]=nativeIdentifier?.isEmpty == false
    report["native_selection_length_known"]=range.length != NSNotFound
    report["native_has_selection"]=range.length != NSNotFound && range.length > 0
    report["native_offset_known"]=range.location != NSNotFound
    let caret=KeyboardInputPosition.caret(client:client)
    report["native_caret_available"]=caret != nil
    report["target_strategy"]="shared-native-keyboard-client"
    report["client_matches_front_app"]=client.bundleIdentifier() == NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    if let front=NSWorkspace.shared.frontmostApplication {
      report["native_window_available"]=NativeVoiceTargetSnapshot.frontWindow(processID:front.processIdentifier,
        caret:caret,windowLevel:client.windowLevel()) != nil
      let app=AXUIElementCreateApplication(front.processIdentifier);AXUIElementSetMessagingTimeout(app,0.3)
      var focus:CFTypeRef?
      let error=AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&focus)
      report["ax_focus_error"]=error.rawValue
      if error == .success,let focus,CFGetTypeID(focus) == AXUIElementGetTypeID() {
        let element=unsafeBitCast(focus,to:AXUIElement.self)
        for (key,name) in [(kAXRoleAttribute,"ax_role"),(kAXSubroleAttribute,"ax_subrole")] {
          var value:CFTypeRef?
          if AXUIElementCopyAttributeValue(element,key as CFString,&value) == .success,let value=value as? String {
            report[name]=String(value.prefix(64))
          }
        }
      }
      var focusedWindow:CFTypeRef?
      let windowError=AXUIElementCopyAttributeValue(app,kAXFocusedWindowAttribute as CFString,&focusedWindow)
      report["ax_window_error"]=windowError.rawValue
      if windowError == .success,let focusedWindow,CFGetTypeID(focusedWindow) == AXUIElementGetTypeID(),
         let frame=NativeVoiceTargetSnapshot.accessibilityWindowFrame(unsafeBitCast(focusedWindow,to:AXUIElement.self)) {
        report["native_window_with_ax_frame_available"]=NativeVoiceTargetSnapshot.frontWindow(
          processID:front.processIdentifier,caret:caret,verifiedFrame:frame) != nil
      }
    }
    do {
      let target=try EnhancementTarget(client:client,generation:inputGeneration)
      let matches=target.matches(client:client,generation:inputGeneration)
      report["target_verified"]=matches
      if let reason=target.mismatchReason { report["mismatch_reason"]=reason }
      reply(matches ? "\(target.verificationDescription)的位置检查通过；未采音、未联网。" :
        "输入框在检查期间发生变化；未采音、未联网。")
    } catch {
      report["target_verified"]=false
      reply((error as? EnhancementTarget.CaptureFailure)?.message ?? "位置检查失败；未采音。")
    }
  }
  func enhancementInvalidated() {
    resetEmail()
    EnhancementBridge.shared.cancelMouseVoice(ownedBy: self)
    guard let identity = voiceIdentity, !voiceTerminal else { return }
    if voiceCapturePending {
      voiceCapturePending=false; voiceTerminal=true; physicalKeys.cancel()
      _ = voiceStopRelay.invalidate(identity,at:ProcessInfo.processInfo.systemUptime)
      return // No begin has been sent; the deferred callback loses ownership.
    }
    voiceTarget?.invalidate()
    if let release=voiceStopRelay.invalidate(identity,at:ProcessInfo.processInfo.systemUptime),
       let data = try? Wire.encode(release) {
      voiceDeadline?.stop(at:release.uptime)
      EnhancementBridge.shared.helper?.release(data)
    }
    // Invalidation is not a synthetic physical release and never rearms a held key.
    physicalKeys.cancel()
  }
  func enhancementVoiceUnavailable(_ message:String = "语音助手已断开，上一段已取消；请完整松键后重新触发。") {
    guard let identity=voiceIdentity, !voiceTerminal else { return }
    voiceCapturePending=false; voiceDeadline=nil
    voiceTarget?.invalidate()
    voiceReceived(VoiceUpdate(identity:identity,phase:.failed,text:"",complete:false,message:message))
  }
#if VOICE_LIFECYCLE_PROBE
  // Isolated controller fixture only; never included in the shipped app.
  func probeReserveVoice(_ identity:VoiceIdentity,released:Bool) {
    voiceIdentity=identity; voiceTerminal=false; voiceCapturePending=false
    voiceStopRelay.begin(identity)
    if released { _ = voiceStopRelay.release(identity,at:ProcessInfo.processInfo.systemUptime) }
  }
#endif
  func enhancementConfigurationChanged(_ value:Settings) {
    if voiceIdentity == nil || voiceTerminal {
      EnhancementPreview.shared.configure(transparency:value.voice.previewTransparency,atCaret:value.voice.previewAtCaret)
    }
    if !value.voice.enabled, let identity = voiceIdentity, !voiceTerminal {
      if let data = try? Wire.encode(identity) { EnhancementBridge.shared.helper?.cancel(data) }
      voiceTerminal = true; physicalKeys.cancel(); voiceLease?.invalidate(); voiceTarget?.invalidate()
      voiceCapturePending=false
      voiceTarget=nil
      EnhancementPreview.shared.clear()
    }
    guard session != 0, !schemaId.isEmpty else { return }
    if let update = letterSettings.offer(schema:schemaId,profile:value.letters[schemaId],
                                        revision:value.revision,composing:enhancementComposing()) {
      applyLetterSettings(update)
    }
  }
  private func applyLetterSettings(_ update:LetterRuntimeUpdate) {
    let profile = update.profile
    rimeAPI.set_option(session,"letter_selection_disabled",profile?.enabled != true)
    if let profile {
      rimeAPI.set_property(session,"_letter_selection_runtime_keys",profile.keys)
      rimeAPI.set_property(session,"_letter_selection_runtime_hide",profile.hideCandidates ? "true" : "false")
      rimeAPI.set_property(session,"_letter_selection_runtime_revision",String(update.revision))
    }
    rimeAPI.set_property(session,"_letter_selection_reset",UUID().uuidString)
    if !applyingSchema && !enhancementComposing() { NSApp.squirrelAppDelegate.loadSettings(for:schemaId) }
  }
  func voiceReceived(_ value:VoiceUpdate) {
    guard voiceIdentity == value.identity, !voiceTerminal else { return }
    if voiceFromMouse && value.phase == .recording && !mouseRecordingReported {
      mouseRecordingReported = true
      CandidatePositionStatistics.shared.increment("mouse_voice_helper_recording")
    }
    if value.phase == .ready {
      voiceLease?.invalidate(); physicalKeys.cancel()
      guard voiceReleased, !voiceAttempted, value.complete, !enhancementComposing(), let target = voiceTarget,
            !value.text.unicodeScalars.contains(where:{CharacterSet.controlCharacters.union(.newlines).contains($0)}) else {
        finishVoiceDelivery(value,verified:false); return
      }
      // Keep observing the original target during bounded transient IPC retries.
      // A retained target is not insertion permission; only a fresh success is.
      target.verifyForDelivery(client:client,generation:inputGeneration) { [weak self, weak target] verified in
        guard let self, self.voiceIdentity == value.identity, !self.voiceTerminal else { return }
        self.finishVoiceDelivery(value,verified:verified && target === self.voiceTarget)
      }
      return
    }
    if [.review,.failed,.cancelled].contains(value.phase) {
      voiceLease?.invalidate(); physicalKeys.cancel(); voiceTerminal = true; voiceTarget = nil
    }
    EnhancementPreview.shared.update(value)
  }
  private func finishVoiceDelivery(_ value:VoiceUpdate,verified:Bool) {
    guard voiceIdentity == value.identity, !voiceTerminal else { return }
    if verified, voiceReleased, !voiceAttempted, !enhancementComposing(), voiceTarget?.valid == true, let client {
      voiceAttempted = true // Before insertion; never retry an unknown native outcome.
      voiceTarget?.invalidate()
      withExtendedLifetime(client) { commit(string:value.text) }
      voiceDiagnosticReceipt(value.identity,decision:.nativeCallReturned)
      EnhancementPreview.shared.clear(ifCurrent: value.identity); voiceTerminal = true; voiceTarget = nil; return
    }
    var display = value
    display.phase = .review; display.message = "目标/位置无法再次证实；没有自动插入，文本仅作草稿。"
    voiceDiagnosticReceipt(value.identity,decision:.reviewRequired)
    voiceTerminal = true; voiceTarget = nil
    EnhancementPreview.shared.update(display)
  }
  func enhancementDeploy(action:String,schema:String) {
    EnhancementDeployment.shared.perform(action:action,schema:schema)
  }
  private func voiceDiagnosticReceipt(_ identity:VoiceIdentity,decision:VoiceDeliveryDecision) {
    let receipt=VoiceDeliveryReceipt(identity:identity,decision:decision,uptime:ProcessInfo.processInfo.systemUptime)
    if let data=try? Wire.encode(receipt) { EnhancementBridge.shared.helper?.voiceDeliveryReceipt(data) }
  }
  private func cleanReleasedPhysicalKeys() {
    for code in letterRepeats.ownedCodes where !CGEventSource.keyState(.combinedSessionState,key:CGKeyCode(code)) {
      letterRepeats.released(code:code)
    }
  }
  func enhancementIsBusy() -> Bool { enhancementComposing() || (voiceIdentity != nil && !voiceTerminal) }
  func enhancementCurrentSchema() -> String { schemaId }
  func enhancementOwnsVoice(_ identity:VoiceIdentity) -> Bool { voiceIdentity == identity && !voiceTerminal }
  func enhancementWillDeploy() {
    cancelPanelPositionUpdate()
    enhancementInvalidated(); inputGeneration += 1; cleanReleasedPhysicalKeys()
  }
}
