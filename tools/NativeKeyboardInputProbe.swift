import AppKit
import InputMethodKit
import EnhancementCore
import EnhancementIPC
import Carbon

// These clients are local objects with no connection to a real text field.
// Exercise BOTH security states deterministically without toggling macOS secure
// input. This symbol exists only in the test executable, never in the app build.
private enum KeyboardProbeSecurity { static var secure = false }
func IsSecureEventInputEnabled() -> Bool { KeyboardProbeSecurity.secure }

// Compile the real controller, panel and Rime calls against an in-memory IMK
// client. Only transport/startup paths are stubbed: no live app, Keychain or mic.
protocol EnhancementInput: AnyObject {
  func voiceReceived(_ value: VoiceUpdate)
  func enhancementConfigurationChanged(_ value: Settings)
  func enhancementDeploy(action: String, schema: String)
  func enhancementInvalidated()
}
final class EnhancementBridge {
  static let shared = EnhancementBridge()
  var settings = Settings()
  weak var input: EnhancementInput?
  var connected: Bool { false }
  var helper: HelperCommands? { nil }
  @discardableResult func launchIfNeeded() -> Bool { false }
  func configureMouseVoice() {}
  func cancelMouseVoice(ownedBy controller: SquirrelInputController) {}
  func openSettings() {}
  func reply(_ value: String) {}
}
enum SquirrelApp {
  static var userDir = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("user")
  static var logDir = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("logs")
  static let appDir = Bundle.main.bundleURL
  static func prepareUserDirectory() throws {}
}

final class KeyboardProbeClient: NSObject, IMKTextInput {
  var committed = "", marked = "", fallback = ""
  var geometryQueries = 0, rangeQueries = 0
  var bundleQueries = 0
  var queryDelay: TimeInterval = 0
  var bundleQueryDelay: TimeInterval = 0
  var bundle = "org.rime.KeyboardProbeClient"
  var onGeometry: (() -> Void)?
  var geometryAvailable = true
  var fallbackRect: NSRect = .zero
  lazy var proxy: Any = KeyboardProbeWrapClient(self)
  private func text(_ value: Any?) -> String {
    (value as? NSAttributedString)?.string ?? (value as? String ?? "")
  }
  func insertText(_ string: Any!, replacementRange: NSRange) { committed += text(string); marked = "" }
  func setMarkedText(_ string: Any!, selectionRange: NSRange, replacementRange: NSRange) { marked = text(string) }
  func selectedRange() -> NSRange { rangeQueries += 1; return NSRange(location: 0, length: 0) }
  func markedRange() -> NSRange { NSRange(location: 0, length: marked.utf16.count) }
  func attributedSubstring(from range: NSRange) -> NSAttributedString! { nil }
  func length() -> Int { committed.utf16.count }
  func characterIndex(for point: NSPoint, tracking: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>!) -> Int { 0 }
  func attributes(forCharacterIndex index: Int, lineHeightRectangle: UnsafeMutablePointer<NSRect>!) -> [AnyHashable: Any]! {
    geometryQueries += 1
    if queryDelay > 0 { Thread.sleep(forTimeInterval: queryDelay) }
    onGeometry?()
    let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1000, height: 1000)
    lineHeightRectangle?.pointee = geometryAvailable ? NSRect(x: screen.midX, y: screen.midY, width: 1, height: 18) : .zero
    return [:]
  }
  func validAttributesForMarkedText() -> [Any]! { [] }
  func overrideKeyboard(withKeyboardNamed name: String!) {}
  func selectMode(_ modeIdentifier: String!) {}
  func supportsUnicode() -> Bool { true }
  func bundleIdentifier() -> String! {
    bundleQueries += 1
    if bundleQueryDelay > 0 { Thread.sleep(forTimeInterval: bundleQueryDelay) }
    return bundle
  }
  func windowLevel() -> CGWindowLevel { 0 }
  func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
  func uniqueClientIdentifierString() -> String! { "keyboard-probe-client" }
  func string(from range: NSRange, actualRange: NSRangePointer!) -> String! { nil }
  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer!) -> NSRect {
    actualRange?.pointee = range
    return fallbackRect
  }
}

@main enum NativeKeyboardInputProbe {
  static func main() throws {
    let secureInputAtStart = Carbon.IsSecureEventInputEnabled()
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let resource = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let files = FileManager.default, api = rime_get_api_stdbool().pointee
    guard dlopen(CommandLine.arguments[4], RTLD_NOW | RTLD_GLOBAL) != nil else { fatalError("Lua plugin load failed") }
    let shared = root.appendingPathComponent("shared"), user = SquirrelApp.userDir
    for dir in [shared, user, SquirrelApp.logDir] { try files.createDirectory(at: dir, withIntermediateDirectories: true) }
    for name in ["letter_fixture.schema.yaml", "letter_fixture.dict.yaml"] {
      try files.copyItem(at: resource.appendingPathComponent(name), to: shared.appendingPathComponent(name))
      try files.copyItem(at: resource.appendingPathComponent(name), to: user.appendingPathComponent(name))
    }
    try files.createDirectory(at: user.appendingPathComponent("lua"), withIntermediateDirectories: true)
    try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[3]), to: user.appendingPathComponent("lua/letter_selection.lua"))
    try "config_version: '1'\nschema_list:\n  - schema: letter_fixture\n".write(to: shared.appendingPathComponent("default.yaml"), atomically: true, encoding: .utf8)
    try "patch:\n  engine/processors/@before 0: lua_processor@*letter_selection\n  menu/page_size: 9\n  letter_selection/keys: asdfghjkl\n".write(to: user.appendingPathComponent("letter_fixture.custom.yaml"), atomically: true, encoding: .utf8)
    try "config_version: '1'\nstyle:\n  inline_preedit: true\n  inline_candidate: false\nshow_notifications_when: never\n".write(to: shared.appendingPathComponent("squirrel.yaml"), atomically: true, encoding: .utf8)
    var traits = RimeTraits.rimeStructInit()
    traits.setCString(shared.path, to: \.shared_data_dir); traits.setCString(user.path, to: \.user_data_dir)
    traits.setCString(SquirrelApp.logDir.path, to: \.log_dir); traits.setCString("rime.keyboard_probe", to: \.app_name)
    traits.min_log_level = 2
    let modules = UnsafeMutablePointer<UnsafePointer<CChar>?>.allocate(capacity: 4)
    for (index, name) in ["default", "lua", "deployer"].enumerated() { modules[index] = UnsafePointer(strdup(name)) }
    modules[3] = nil; traits.modules = modules
    api.setup(&traits); api.initialize(&traits); api.deployer_initialize(&traits)
    guard api.deploy_config_file("default.yaml", "config_version"), api.deploy_config_file("squirrel.yaml", "config_version"),
          api.deploy_schema(user.appendingPathComponent("letter_fixture.schema.yaml").path) else { fatalError("Fixture deployment failed") }
    defer { api.finalize() }
    let app = NSApplication.shared, delegate = SquirrelApplicationDelegate()
    app.delegate = delegate; app.setActivationPolicy(.accessory)
    delegate.panel = SquirrelPanel(position: .zero); delegate.loadSettings()
    EnhancementBridge.shared.settings.letters["letter_fixture"] = LetterProfile()
    EnhancementBridge.shared.settings.letters["letter_fixture"]?.enabled = true
    let server = IMKServer(name: "KeyboardProbe-" + UUID().uuidString,
      bundleIdentifier: Bundle.main.bundleIdentifier)
    func newController(_ client: KeyboardProbeClient) -> SquirrelInputController {
      let controller = SquirrelInputController(server: server, delegate: nil, client: client.proxy)!
#if CANDIDATE_RECOVERY_PROBE
      // The host is in-memory, so user activity in real apps cannot revoke
      // this fixture. System-event behavior is verified in the live-app layer.
      controller.candidatePositionRecovery = CandidatePositionRecovery(observeSystemEvents: false)
#endif
      return controller
    }
    var checks: [[String: Any]] = [], metrics: [String: Any] = [:]
    func check(_ name: String, _ pass: Bool) { checks.append(["name": name, "passed": pass]) }
    func visibleFallback() -> Bool {
      guard let panel = delegate.panel, let screen = NSScreen.main else { return false }
      let usable = screen.visibleFrame
      return panel.isVisible && usable.contains(panel.frame) &&
        abs(panel.frame.midX - usable.midX) < 1 &&
        panel.frame.minY >= usable.minY + 8 && panel.frame.minY <= usable.minY + 64
    }
    func pump(_ duration: TimeInterval = 0.08) {
      // CLI fixtures need the autorelease boundary provided by an app event loop.
      autoreleasepool { RunLoop.main.run(until: Date(timeIntervalSinceNow: duration)) }
    }
    func event(_ text: String, code: UInt16 = 0, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) -> NSEvent {
      NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
        characters: text, charactersIgnoringModifiers: text, isARepeat: isRepeat, keyCode: code)!
    }
    func send(_ controller: SquirrelInputController, _ client: KeyboardProbeClient, _ text: String, code: UInt16 = 0) -> Bool {
      let accepted = controller.handle(event(text, code: code), client: client.proxy)
      if !accepted { client.fallback += text }
      return accepted
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      client.queryDelay = 0.04
      let start = ProcessInfo.processInfo.systemUptime
      for c in "nihao" { _ = send(controller, client, String(c)) }
      let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
      metrics["hidden_candidates_five_keys_ms"] = elapsed
      metrics["hidden_candidates_geometry_queries"] = client.geometryQueries
      check("first_five_letters_are_pinyin", client.fallback.isEmpty && !client.marked.isEmpty && client.committed.isEmpty)
      check("hidden_candidates_never_query_host_geometry", client.geometryQueries == 0)
      let before = client.geometryQueries, opened = ProcessInfo.processInfo.systemUptime
      _ = send(controller, client, " ", code: 49)
      metrics["space_handler_ms"] = (ProcessInfo.processInfo.systemUptime - opened) * 1000
      check("visible_panel_geometry_is_outside_key_handler", client.geometryQueries == before)
      pump()
      check("visible_panel_eventually_queries_caret", client.geometryQueries > before)
      _ = send(controller, client, "a")
      check("normal_letter_selection_still_commits", !client.committed.isEmpty && client.fallback.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      for c in "ni" { _ = send(controller, client, String(c)) }
      let before = client.marked
      _ = send(controller, client, " ", code: 49)
      let handled = send(controller, client, "\u{7f}", code: 51)
      check("selection_backspace_preserves_pinyin", handled && !before.isEmpty &&
        client.marked == before && client.committed.isEmpty)
      let held = controller.handle(event("\u{7f}", code: 51, isRepeat: true), client: client.proxy)
      check("held_exit_backspace_does_not_delete", held && client.marked == before && client.committed.isEmpty)
      for c in "hao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49)
      _ = send(controller, client, "a")
      check("selection_backspace_allows_continuation", client.committed == "你好" && client.fallback.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      api.finalize()
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      for c in "nix" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, "\u{7f}", code: 51)
      check("pending_backspace_edits_visible_prefix", client.marked == "ni" && client.fallback.isEmpty)
      api.initialize(&traits); pump(0.15)
      for c in "hao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49); pump(); _ = send(controller, client, "a")
      check("pending_backspace_replays_exactly_once", client.committed == "你好" && client.fallback.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      api.finalize()
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, "\u{1b}", code: 53)
      check("pending_escape_cancels_without_committing", client.marked.isEmpty && client.committed.isEmpty && client.fallback.isEmpty)
      api.initialize(&traits); pump(0.15)
      check("cancelled_prefix_never_reappears", client.marked.isEmpty && client.committed.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      api.finalize()
      let first = KeyboardProbeClient(), second = KeyboardProbeClient()
      second.bundle = "org.rime.KeyboardProbeSecondClient"
      let controller = newController(first)
      controller.activateServer(first.proxy)
      _ = send(controller, first, "n"); _ = send(controller, first, "i")
      controller.deactivateServer(first.proxy)
      controller.activateServer(second.proxy)
      _ = send(controller, second, "h"); _ = send(controller, second, "a")
      api.initialize(&traits); pump(0.15)
      _ = send(controller, second, "o"); _ = send(controller, second, " ", code: 49)
      pump(); _ = send(controller, second, "a")
      check("blur_keeps_raw_prefix_only_in_original_client", first.committed == "ni" && first.marked.isEmpty)
      check("new_client_never_receives_old_pending_keys", second.committed == "好" && second.fallback.isEmpty)
      controller.deactivateServer(second.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      NotificationCenter.default.post(name: .init("SquirrelEnhancedDevSetASCIIModeNotification"), object: true)
      for c in "abc123" { _ = send(controller, client, String(c)) }
      check("explicit_ascii_mode_remains_literal", client.fallback == "abc123" && client.committed.isEmpty && client.marked.isEmpty)
      NotificationCenter.default.post(name: .init("SquirrelEnhancedDevSetASCIIModeNotification"), object: false)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      client.bundle = "org.rime.SquirrelEnhanced.Development.VoiceHelper"
      let controller = newController(client)
      controller.activateServer(client.proxy)
      for c in "apikey123" { _ = send(controller, client, String(c)) }
      check("helper_settings_fields_remain_application_owned", client.fallback == "apikey123" && client.marked.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      for c in "nihao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49); _ = send(controller, client, "a")
      let before = client.geometryQueries
      pump()
      check("commit_revokes_queued_panel_geometry", client.geometryQueries == before && !delegate.panel!.isVisible)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      for c in "nihao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49)
      let before = client.geometryQueries
      controller.deactivateServer(client.proxy); pump()
      check("blur_revokes_queued_panel_geometry", client.geometryQueries == before && !delegate.panel!.isVisible)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      for c in "nihao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49)
      client.onGeometry = { controller.deactivateServer(client.proxy) }
      pump()
      check("geometry_reentrant_blur_cannot_reopen_old_panel", !delegate.panel!.isVisible)
      client.onGeometry = nil
    }
    // Hosts can accept marked text before their layout has a usable caret.
    // Exercise the actual asynchronous presentation, without another key to
    // accidentally hide the absence of a retry in the production controller.
    do {
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code: 49)
      pump(0.015)
      check("missing_first_caret_shows_visible_centered_fallback", visibleFallback())
      client.geometryAvailable = true
      pump(0.25)
      check("late_host_layout_recovers_without_another_key", delegate.panel!.isVisible && delegate.panel!.position.height == 18)
      check("panel_position_retries_never_insert_or_mark_text", client.committed.isEmpty && !client.marked.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let screen = NSScreen.main!.frame
      client.fallbackRect = NSRect(x: screen.midX + 30, y: screen.midY, width: 0, height: 20)
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code: 49)
      pump()
      check("document_range_caret_fallback_still_positions_panel", delegate.panel!.isVisible && delegate.panel!.position == client.fallbackRect)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let controller = newController(client)
      controller.activateServer(client.proxy)
      delegate.panel!.updateStatus(long:"中文模式",short:"中")
      _ = send(controller, client, "\u{1b}", code:53)
      pump(0.015)
      check("initial_mode_hint_does_not_use_stale_or_zero_anchor", !delegate.panel!.isVisible)
      client.geometryAvailable = true; pump(0.25)
      check("pending_mode_hint_recovers_at_current_caret", delegate.panel!.isVisible && delegate.panel!.position.height == 18)
      controller.deactivateServer(client.proxy)
    }
    for action in ["commit", "blur", "empty", "replacement"] {
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code: 49)
      pump(0.015)
      let queries = client.geometryQueries
      client.geometryAvailable = true
      switch action {
      case "commit": _ = send(controller, client, "a")
      case "blur": controller.deactivateServer(client.proxy)
      case "empty": _ = send(controller, client, "\u{1b}", code: 53)
      default:
        let other = KeyboardProbeClient()
        controller.activateServer(other.proxy)
        pump(0.25)
      }
      pump(0.25)
      check("delayed_caret_retry_revoked_on_" + action, client.geometryQueries == queries && !delegate.panel!.isVisible)
      if action != "blur" { controller.deactivateServer(client.proxy) }
    }
    do {
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code: 49)
      pump(1.3)
      let queries = client.geometryQueries
      pump(0.3)
      check("unavailable_caret_has_bounded_retries_and_visible_fallback", queries > 1 && queries <= 8 && client.geometryQueries == queries && visibleFallback())
      _ = send(controller, client, "a")
      check("fallback_candidates_commit_through_original_client", !client.committed.isEmpty && client.fallback.isEmpty && !delegate.panel!.isVisible)
      controller.deactivateServer(client.proxy)
    }
    do {
      EnhancementBridge.shared.settings.letters["letter_fixture"]?.hideCandidates = false
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      pump(0.015)
      check("editing_candidate_preview_remains_visible_without_caret", visibleFallback() && client.marked == "ni")
      client.geometryAvailable = true
      pump(0.25)
      check("editing_candidate_preview_recovers_at_caret", delegate.panel!.isVisible && delegate.panel!.position.height == 18)
      _ = send(controller, client, "\u{1b}", code: 53)
      controller.deactivateServer(client.proxy)
      EnhancementBridge.shared.settings.letters["letter_fixture"]?.hideCandidates = true
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code: 49); pump()
      check("intermittent_geometry_starts_at_real_caret", delegate.panel!.isVisible && delegate.panel!.position.height == 18)
      client.geometryAvailable = false
      _ = send(controller, client, "=", code: 24); pump(0.015)
      check("lost_geometry_during_paging_keeps_candidates_visible", visibleFallback() && client.committed.isEmpty)
      let before = client.geometryQueries
      // Content changes must neither hide the fallback nor restart retries.
      for _ in 0..<4 {
        _ = send(controller, client, "-", code: 27); pump(0.004)
        _ = send(controller, client, "=", code: 24); pump(0.004)
      }
      check("rapid_candidate_updates_cannot_starve_visible_fallback", visibleFallback() && client.geometryQueries > before)
      client.geometryAvailable = true; pump(0.25)
      check("intermittent_geometry_recovers_to_real_caret", delegate.panel!.isVisible && delegate.panel!.position.height == 18)
      _ = send(controller, client, "a")
      check("recovered_panel_still_commits_and_hides", !client.committed.isEmpty && client.fallback.isEmpty && !delegate.panel!.isVisible)
      controller.deactivateServer(client.proxy)
    }
    do {
      let previous = KeyboardProbeClient(), current = KeyboardProbeClient()
      current.geometryAvailable = false
      let old = newController(previous)
      old.activateServer(previous.proxy)
      _ = send(old, previous, "n"); _ = send(old, previous, "i")
      _ = send(old, previous, " ", code: 49); pump()
      let controller = newController(current)
      controller.activateServer(current.proxy)
      _ = send(controller, current, "n"); _ = send(controller, current, "i")
      _ = send(controller, current, " ", code: 49); pump(0.015)
      check("new_field_without_geometry_does_not_reuse_previous_caret", visibleFallback() && delegate.panel!.inputController === controller)
      old.deactivateServer(previous.proxy)
      check("old_field_blur_cannot_hide_new_fallback", visibleFallback())
      controller.deactivateServer(current.proxy); pump(0.25)
      check("new_fallback_blur_cancels_retries_and_hides", !delegate.panel!.isVisible)
    }
    do {
      let old = KeyboardProbeClient(), current = KeyboardProbeClient()
      let previous = newController(old)
      previous.activateServer(old.proxy)
      _ = send(previous, old, "n")
      let controller = newController(current)
      controller.activateServer(current.proxy)
      _ = send(controller, current, "n"); _ = send(controller, current, "i")
      _ = send(controller, current, " ", code: 49)
      pump()
      previous.deactivateServer(old.proxy)
      check("late_old_controller_blur_cannot_hide_current_candidates", delegate.panel!.isVisible && delegate.panel!.inputController === controller)
      _ = send(controller, current, "a")
      check("new_controller_still_commits_after_old_controller_blur", !current.committed.isEmpty && current.fallback.isEmpty)
      controller.deactivateServer(current.proxy)
    }
    // IMK can deliver a printable key before the matching activation callback.
    // The callback must not commit that same editor's pending key as raw text.
    do {
      api.finalize()
      let client = KeyboardProbeClient(), controller = newController(client)
      _ = send(controller, client, "n")
      controller.activateServer(client.proxy)
      check("late_activation_keeps_first_marked_letter", client.committed.isEmpty &&
            client.marked == "n" && client.fallback.isEmpty)
      api.initialize(&traits)
      for c in "ihao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49); _ = send(controller, client, "a")
      check("late_activation_composes_whole_word_once", client.committed == "你好" && client.fallback.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient(), controller = newController(client)
      controller.activateServer(client.proxy)
      let first = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
        characters: "n", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 45)!
      let accepted = controller.handle(first, client: client.proxy)
      check("empty_unmodified_string_uses_printable_event", accepted && client.marked == "n" && client.committed.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let old = KeyboardProbeClient(), current = KeyboardProbeClient()
      let controller = newController(old)
      controller.activateServer(old.proxy)
      controller.activateServer(current.proxy)
      _ = send(controller, current, "n")
      controller.deactivateServer(old.proxy)
      for c in "ihao" { _ = send(controller, current, String(c)) }
      _ = send(controller, current, " ", code: 49); _ = send(controller, current, "a")
      check("late_blur_from_previous_client_cannot_commit_first_letter",
            old.committed.isEmpty && current.committed == "你好" && current.fallback.isEmpty)
      controller.deactivateServer(current.proxy)
    }
    do {
      api.finalize()
      let old = KeyboardProbeClient(), current = KeyboardProbeClient()
      let controller = newController(old)
      _ = send(controller, old, "n")
      api.initialize(&traits)
      _ = send(controller, current, "h")
      check("pending_prefix_cannot_cross_clients_before_activation",
            old.committed == "n" && current.marked == "h" && current.committed.isEmpty)
      controller.deactivateServer(current.proxy)
    }
    do {
      api.finalize()
      let client = KeyboardProbeClient(), controller = newController(client)
      _ = send(controller, client, "n")
      KeyboardProbeSecurity.secure = true
      controller.activateServer(client.proxy)
      KeyboardProbeSecurity.secure = false
      api.initialize(&traits)
      _ = send(controller, client, "h")
      check("new_secure_activation_discards_deferred_key", client.committed.isEmpty && client.marked == "h")
      controller.deactivateServer(client.proxy)
    }
    // A real librime service unavailable at the first two keys. The production
    // controller, not a copied routing function, must retain and replay them.
    do {
      api.finalize()
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      check("unready_first_letters_do_not_escape_as_english", client.fallback.isEmpty)
      check("unready_prefix_is_visible_and_uncommitted", client.marked == "ni" && client.committed.isEmpty)
      api.initialize(&traits)
      pump(0.15)
      for c in "hao" { _ = send(controller, client, String(c)) }
      _ = send(controller, client, " ", code: 49); pump(); _ = send(controller, client, "a")
      check("recovered_session_keeps_whole_nihao_prefix", client.committed == "你好" && client.fallback.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      let literal = "ab2" + String(repeating: "a", count: 600)
      for c in literal { _ = send(controller, client, String(c)) }
      check("long_literal_preedit_is_complete_and_memory_bounded", client.marked == literal && client.fallback.isEmpty)
      _ = send(controller, client, "\r", code: 36)
      check("long_literal_commits_exactly_once", client.committed == literal && client.marked.isEmpty)
      controller.deactivateServer(client.proxy)
    }
#if CANDIDATE_RECOVERY_PROBE
    do {
      let original = KeyboardProbeClient(), controller = newController(KeyboardProbeClient())
      controller.activateServer(original.proxy)
      weak var transientClient: KeyboardProbeClient?
      autoreleasepool {
        let transient = KeyboardProbeClient()
        transientClient = transient
        for (text, code) in [("n", UInt16(0)), ("i", 0), (" ", 49)] {
          _ = controller.handle(event(text, code:code), client:transient)
        }
      }
      check("deferred_display_retains_callback_scoped_client_until_query", transientClient != nil)
      pump()
      check("callback_scoped_client_can_present_candidates", delegate.panel!.isVisible)
      check("completed_display_does_not_retain_host_client", transientClient == nil)
      controller.deactivateServer(original.proxy)
    }
    // The IMK key-event recipient is authoritative even when activation
    // notifications for auxiliary text clients arrive in a different order.
    for activateFirst in [false, true] {
      let client = KeyboardProbeClient(), auxiliary = KeyboardProbeClient()
      let controller = newController(client), other = newController(auxiliary)
      if activateFirst { controller.activateServer(client.proxy) }
      other.activateServer(auxiliary.proxy)
      let lateRelease = NSEvent.keyEvent(with:.keyUp,location:.zero,modifierFlags:[],
        timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:0,context:nil,
        characters:"x",charactersIgnoringModifiers:"x",isARepeat:false,keyCode:7)!
      _ = controller.handle(lateRelease,client:client.proxy)
      check("late_key_release_cannot_reclaim_panel_ownership_\(activateFirst)", EnhancementBridge.shared.input === other)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code:49); pump()
      check("key_recipient_recovers_panel_ownership_\(activateFirst)",
        delegate.panel!.isVisible && delegate.panel!.inputController === controller)
      other.deactivateServer(auxiliary.proxy)
      check("late_auxiliary_blur_preserves_key_recipient_panel_\(activateFirst)",
        delegate.panel!.isVisible && delegate.panel!.inputController === controller)
      _ = send(controller, client, "a")
      check("ownership_recovery_keeps_original_commit_target_\(activateFirst)",
        client.committed == "你" && auxiliary.committed.isEmpty && client.fallback.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let oldClient = KeyboardProbeClient(), recentClient = KeyboardProbeClient()
      let oldWindow = newController(oldClient), recentWindow = newController(recentClient)
      oldWindow.activateServer(oldClient.proxy)
      _ = send(oldWindow, oldClient, "n"); _ = send(oldWindow, oldClient, "i")
      _ = send(oldWindow, oldClient, " ", code:49); pump(); _ = send(oldWindow, oldClient, "a")
      recentWindow.activateServer(recentClient.proxy)
      for _ in 0..<10 {
        _ = send(recentWindow, recentClient, "n"); _ = send(recentWindow, recentClient, "i")
        _ = send(recentWindow, recentClient, " ", code:49); pump(0.005)
        _ = send(recentWindow, recentClient, "a")
      }
      // Return to the existing IMK controller without a fresh activateServer.
      // Keep typing whole words: the pre-fix failure persists, not just a slow
      // first frame. No wall-clock sleep is needed to model the idle state.
      var visible = 0
      for _ in 0..<20 {
        _ = send(oldWindow, oldClient, "n"); _ = send(oldWindow, oldClient, "i")
        _ = send(oldWindow, oldClient, " ", code:49); pump(0.005)
        if delegate.panel!.isVisible && delegate.panel!.inputController === oldWindow { visible += 1 }
        _ = send(oldWindow, oldClient, "a")
      }
      check("return_to_existing_window_shows_all_twenty_compositions_without_switching", visible == 20)
      check("return_to_existing_window_keeps_all_commits_in_correct_clients",
        oldClient.committed == String(repeating:"你",count:21) &&
        recentClient.committed == String(repeating:"你",count:10) && oldClient.fallback.isEmpty)
      oldWindow.deactivateServer(oldClient.proxy); recentWindow.deactivateServer(recentClient.proxy)
    }
    do {
      let client = KeyboardProbeClient(), controller = newController(KeyboardProbeClient())
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      _ = send(controller, client, " ", code:49)
      // Deployment/session invalidation between scheduling and execution
      // must release the coalescing slot, not block all future presentations.
      controller.enhancementWillDeploy(); pump()
      let before = client.geometryQueries
      _ = send(controller, client, "=", code:24); pump()
      check("generation_change_cannot_wedge_future_panel_updates",
        client.geometryQueries > before && delegate.panel!.isVisible)
      controller.deactivateServer(client.proxy)
    }
    do {
      let first = KeyboardProbeClient(), rotated = KeyboardProbeClient()
      let controller = newController(first)
      controller.activateServer(first.proxy)
      _ = send(controller, first, "n"); _ = send(controller, first, "i"); _ = send(controller, first, " ", code:49)
      _ = send(controller, rotated, "=", code:24)
      pump(0.05)
      check("rotated_host_proxy_replaces_coalesced_work_without_stalling", rotated.geometryQueries > 0 && first.geometryQueries == 0 && delegate.panel!.isVisible)
      controller.deactivateServer(rotated.proxy)
    }
    // Controlled AX transport, actual recovery coordinator/controller/panel.
    // No live field, Accessibility permission request, document read or write.
    do {
      let screen = NSScreen.main!.frame
      let context = CandidatePositionRecovery.Context(pid: 42, bundle: "fixture", screens: [screen], top: screen.maxY)
      var now: TimeInterval = 10, validContext = true, calls = 0
      var pending: ((CandidatePositionRecovery.Anchor?) -> Void)?
      let recovery = CandidatePositionRecovery(context: { _ in context }, current: { _ in validContext }, lookup: { _, reply in
        calls += 1; pending = reply
      }, observeSystemEvents: false, clock: { now })
      let rect = NSRect(x: screen.midX + 70, y: screen.midY + 20, width: 0, height: 23)
      let lease = CandidatePositionRecovery.Lease()
      var positions: [NSRect] = []
      for _ in 0..<100 { recovery.recover(bundle: "fixture") { positions.append($0) } }
      check("ax_lookup_is_coalesced_to_one_inflight_request", calls == 1)
      pending?(.init(rect: rect, window: screen, lease: lease))
      check("verified_ax_anchor_is_available_to_display_only", positions == [rect] && recovery.cached(bundle: "fixture") == rect)
      check("ax_cache_is_bound_to_client_application", recovery.cached(bundle: "another-app") == nil)
      now += 0.19
      check("ax_cache_expires_without_sliding_on_reads", recovery.cached(bundle: "fixture") == nil)
      recovery.recover(bundle: "fixture") { positions.append($0) }
      for _ in 0..<100 { recovery.invalidate(); recovery.recover(bundle: "fixture") { positions.append($0) } }
      check("focus_churn_does_not_queue_more_ax_jobs", calls == 2)
      pending?(.init(rect: rect, window: screen, lease: lease))
      check("superseded_ax_result_is_discarded", positions.count == 1 && recovery.cached(bundle: "fixture") == nil)
      now += 0.19; recovery.recover(bundle: "fixture") { positions.append($0) }
      validContext = false
      pending?(.init(rect: rect, window: screen, lease: lease))
      check("changed_foreground_or_display_context_discards_ax_result", positions.count == 1)
      check("ordinary_letters_do_not_invalidate_candidate_anchor", !CandidatePositionRecovery.movesTarget(event("n",code:45)))
      check("navigation_and_command_keys_invalidate_candidate_anchor",
        CandidatePositionRecovery.movesTarget(event("",code:123)) && CandidatePositionRecovery.movesTarget(event("x",modifiers:.command)))
    }
    for action in ["recover", "blur", "native"] {
      let client = KeyboardProbeClient(); client.geometryAvailable = false
      let controller = newController(client)
      let screen = NSScreen.main!.frame
      let context = CandidatePositionRecovery.Context(pid: 42, bundle: "fixture", screens: [screen], top: screen.maxY)
      var calls = 0, pending: ((CandidatePositionRecovery.Anchor?) -> Void)?
      controller.candidatePositionRecovery = CandidatePositionRecovery(context: { _ in context }, current: { _ in true }, lookup: { _, reply in
        calls += 1; pending = reply
      }, observeSystemEvents: false)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i"); _ = send(controller, client, " ", code:49)
      check("ax_transport_never_runs_in_key_callback_" + action, calls == 0)
      pump(0.01)
      check("native_failure_starts_async_ax_recovery_" + action, calls == 1 && visibleFallback())
      if action == "recover" {
        let start = ProcessInfo.processInfo.systemUptime
        func displayedText() -> String {
          delegate.panel!.contentView!.subviews.compactMap { $0 as? SquirrelView }
            .compactMap { $0.textContentStorage.attributedString?.string }.joined()
        }
        let initialText = displayedText()
        for index in 0..<11 {
          _ = send(controller, client, index % 2 == 0 ? "=" : "-", code:index % 2 == 0 ? 24 : 27)
          pump(0.015)
        }
        let text = displayedText()
        check("continuous_updates_render_latest_content_during_slow_ax", !text.isEmpty && text != initialText)
        check("continuous_updates_do_not_restart_native_retry_budget", client.geometryQueries <= 8 && client.geometryQueries >= 3)
        check("slow_ax_does_not_queue_a_job_per_key", calls == 1 && ProcessInfo.processInfo.systemUptime - start < 2)
      } else if action == "blur" { controller.deactivateServer(client.proxy) }
      else { client.geometryAvailable = true; pump(0.12) }
      let rect = NSRect(x:screen.midX + 70,y:screen.midY + 20,width:0,height:23)
      pending?(.init(rect:rect,window:screen,lease:CandidatePositionRecovery.Lease()))
      pump(0.01)
      switch action {
      case "recover":
        check("ax_success_repositions_existing_candidates_without_another_key", delegate.panel!.isVisible && delegate.panel!.position == rect)
        check("ax_display_recovery_never_inserts_text", client.committed.isEmpty && client.marked == "ni")
      case "blur": check("late_ax_success_cannot_reopen_blurred_candidates", !delegate.panel!.isVisible)
      default: check("native_success_supersedes_older_ax_geometry", delegate.panel!.isVisible && delegate.panel!.position.height == 18)
      }
      controller.deactivateServer(client.proxy)
    }
#endif
    delegate.scheduleDictionaryWarmup()
    pump(0.04)
    var coldTimes: [Double] = [], coldPasses = 0
    for _ in 0..<100 {
      autoreleasepool {
        let client = KeyboardProbeClient()
        let start = ProcessInfo.processInfo.systemUptime
        let controller = newController(client)
        controller.activateServer(client.proxy)
        _ = send(controller, client, "n")
        coldTimes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        if client.fallback.isEmpty && client.marked == "n" && client.committed.isEmpty { coldPasses += 1 }
        _ = send(controller, client, "\u{1b}", code: 53)
        controller.deactivateServer(client.proxy)
      }
    }
    coldTimes.sort()
    check("one_hundred_fresh_controllers_keep_first_key_in_pinyin", coldPasses == 100)
    metrics["fresh_controller_and_first_key_p50_ms"] = coldTimes[50]
    metrics["fresh_controller_and_first_key_p95_ms"] = coldTimes[95]
    do {
      api.finalize(); KeyboardProbeSecurity.secure = true
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      _ = send(controller, client, "n"); _ = send(controller, client, "i")
      check("secure_input_never_buffers_unready_first_keys", client.fallback == "ni" && client.marked.isEmpty)
      KeyboardProbeSecurity.secure = false; api.initialize(&traits); pump(0.15)
      check("secure_input_keys_are_never_replayed_later", client.committed.isEmpty && client.marked.isEmpty)
      controller.deactivateServer(client.proxy)
    }
    do {
      let client = KeyboardProbeClient()
      let controller = newController(client)
      controller.activateServer(client.proxy)
      func release(_ text: String, _ code: UInt16) {
        let up = NSEvent.keyEvent(with: .keyUp, location: .zero, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil,
          characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        _ = controller.handle(up, client: client.proxy)
      }
      func word(_ times: inout [Double]) {
        for (text, code) in [("n", UInt16(45)), ("i", 34), ("h", 4), ("a", 0), ("o", 31), ("\u{1b}", 53)] {
          let start = ProcessInfo.processInfo.systemUptime
          _ = send(controller, client, text, code: code)
          times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
          release(text, code)
        }
      }
      var times: [Double] = []
      client.bundleQueries = 0; client.bundleQueryDelay = 0.002
      let slowStart = ProcessInfo.processInfo.systemUptime
      for _ in 0..<20 { autoreleasepool { word(&times) } }
      metrics["slow_metadata_240_events_wall_ms"] = (ProcessInfo.processInfo.systemUptime - slowStart) * 1000
      metrics["slow_metadata_240_events_bundle_queries"] = client.bundleQueries
      check("ordinary_down_and_up_events_reuse_client_metadata", client.bundleQueries == 0)
      client.bundleQueryDelay = 0
      for _ in 0..<100 { autoreleasepool { word(&times) } }
      pump(0.01)
      let before = KeyboardProbeProcessMetrics().mapValues { $0.doubleValue }
      var memory: [[String: Double]] = [before]
      times.removeAll(keepingCapacity: true)
      let stressStart = ProcessInfo.processInfo.systemUptime
      for index in 0..<2000 {
        autoreleasepool { word(&times) }
        if index % 100 == 99 {
          pump(0.001)
          memory.append(KeyboardProbeProcessMetrics().mapValues { $0.doubleValue })
        }
      }
      let after = KeyboardProbeProcessMetrics().mapValues { $0.doubleValue }
      let cpu = after["cpu_seconds"]! - before["cpu_seconds"]!
      times.sort()
      metrics["sustained_typing"] = [
        "key_downs": 12000, "key_ups": 12000,
        "cpu_seconds": cpu,
        "wall_seconds": ProcessInfo.processInfo.systemUptime - stressStart,
        "key_down_p50_ms": times[times.count / 2],
        "key_down_p95_ms": times[times.count * 95 / 100],
        "cpu_ms_per_key_pair": cpu * 1000 / 12000,
        "physical_footprint_before_bytes": before["physical_footprint_bytes"]!,
        "physical_footprint_after_bytes": after["physical_footprint_bytes"]!,
        "physical_footprint_max_bytes": memory.map { $0["physical_footprint_bytes"]! }.max()!,
        "memory_samples": memory
      ] as [String: Any]
      check("sustained_typing_keeps_all_text_uncommitted_until_cancel", client.committed.isEmpty && client.fallback.isEmpty && client.marked.isEmpty)
      check("sustained_typing_memory_counters_are_available", memory.allSatisfy { $0["memory_counter_status"] == 0 })
      check("sustained_typing_footprint_is_bounded_after_warmup", after["physical_footprint_bytes"]! - before["physical_footprint_bytes"]! < 32 * 1024 * 1024)
      // A different client, including the Helper, must not inherit the old ID.
      let helper = KeyboardProbeClient(); helper.bundle = "org.rime.SquirrelEnhanced.Development.VoiceHelper"
      let handled = controller.handle(event("x"), client: helper.proxy)
      check("different_client_still_queries_its_own_identity", helper.bundleQueries > 0 && !handled && helper.marked.isEmpty)
      controller.deactivateServer(client.proxy)
      let oldQueries = client.bundleQueries
      controller.activateServer(client.proxy)
      check("activation_refreshes_client_metadata_once", client.bundleQueries == oldQueries + 1)
      let activatedQueries = client.bundleQueries
      _ = send(controller, client, "n", code: 45)
      check("first_key_after_activation_uses_fresh_cached_identity", client.bundleQueries == activatedQueries && client.marked == "n")
      _ = send(controller, client, "\u{1b}", code: 53)
      let switchBefore = KeyboardProbeProcessMetrics().mapValues { $0.doubleValue }
      var activationSamples: [[String: Double]] = [switchBefore]
      for index in 0..<500 {
        autoreleasepool {
          controller.deactivateServer(client.proxy)
          controller.activateServer(client.proxy)
          _ = send(controller, client, "n", code: 45)
          _ = send(controller, client, "\u{1b}", code: 53)
        }
        if index % 50 == 49 {
          pump(0.001)
          activationSamples.append(KeyboardProbeProcessMetrics().mapValues { $0.doubleValue })
        }
      }
      pump(0.01)
      let switchAfter = KeyboardProbeProcessMetrics().mapValues { $0.doubleValue }
      metrics["five_hundred_reactivations"] = [
        "physical_footprint_before_bytes": switchBefore["physical_footprint_bytes"]!,
        "physical_footprint_after_bytes": switchAfter["physical_footprint_bytes"]!,
        "cpu_seconds": switchAfter["cpu_seconds"]! - switchBefore["cpu_seconds"]!,
        "memory_samples": activationSamples
      ] as [String: Any]
      check("repeated_activation_keeps_memory_bounded", switchAfter["physical_footprint_bytes"]! - switchBefore["physical_footprint_bytes"]! < 32 * 1024 * 1024)
      controller.deactivateServer(client.proxy)
    }
#if VOICE_LIFECYCLE_PROBE
    do {
      let first=KeyboardProbeClient(), second=KeyboardProbeClient()
      let a=newController(first), b=newController(second)
      let old=VoiceIdentity(generation:1), pending=VoiceIdentity(generation:2)
      a.probeReserveVoice(old,released:true); b.probeReserveVoice(pending,released:false)
      check("disconnection_fixture_reserves_two_voice_owners",a.enhancementOwnsVoice(old) && b.enhancementOwnsVoice(pending))
      EnhancementDeployment.shared.helperDisconnected()
      check("helper_loss_retires_finalizing_owner",!a.enhancementOwnsVoice(old) && !a.enhancementIsBusy())
      check("helper_loss_retires_inactive_controller_owner",!b.enhancementOwnsVoice(pending) && !b.enhancementIsBusy())
      a.voiceReceived(VoiceUpdate(identity:old,phase:.ready,text:"late fixture",complete:true))
      check("late_complete_result_after_disconnect_never_commits",first.committed.isEmpty)
      let next=VoiceIdentity(generation:3)
      a.probeReserveVoice(next,released:false)
      a.voiceReceived(VoiceUpdate(identity:old,phase:.failed,text:"",complete:false))
      check("old_terminal_cannot_retire_new_voice_owner",a.enhancementOwnsVoice(next))
      a.enhancementVoiceUnavailable("fixture timeout")
      check("frontend_timeout_retires_owner_without_insertion",!a.enhancementIsBusy() && first.committed.isEmpty)
      a.deactivateServer(first.proxy); b.deactivateServer(second.proxy)
    }
#endif
    let report: [String: Any] = ["status": checks.allSatisfy { $0["passed"] as? Bool == true } ? "PASS" : "FAIL",
      "checks": checks, "metrics": metrics, "real_rime_version": api.get_version().map { String(cString: $0) } ?? "unknown",
      "scope": "actual SquirrelInputController and AppKit panel with real librime, an in-memory IMK client and isolated security-state fixture; simulated slow host; not physical keyboard or live host IPC",
      "system_secure_input_at_start": secureInputAtStart, "system_secure_input_at_end": Carbon.IsSecureEventInputEnabled(),
      "security_state_fixture_only": true,
      "microphone_used": false, "cloud_calls": 0, "personal_dictionary_used": false]
    print("KEYBOARD_PROBE_REPORT=" + String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    delegate.panel?.hide()
    if report["status"] as? String != "PASS" { exit(1) }
  }
}

#if !CANDIDATE_RECOVERY_PROBE
// Allows preserved controllers predating display diagnostics to compile with
// the current app delegate for the same original 56-check baseline workload.
extension SquirrelInputController {
  func candidatePositionReport() -> [String: Any] { CandidatePositionStatistics.shared.report() }
  func inspectCandidatePosition(completion: @escaping ([String: Any]) -> Void) { completion(candidatePositionReport()) }
}
#endif
