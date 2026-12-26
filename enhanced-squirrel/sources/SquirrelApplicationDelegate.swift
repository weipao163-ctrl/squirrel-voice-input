//
//  SquirrelApplicationDelegate.swift
//  Squirrel
//
//  Created by Leo Liu on 5/6/24.
//

import UserNotifications
import Sparkle
import AppKit
import InputMethodKit
import EnhancementCore

final class SquirrelApplicationDelegate: NSObject, NSApplicationDelegate, SPUStandardUserDriverDelegate, UNUserNotificationCenterDelegate {
  static let rimeWikiURL = URL(string: "https://github.com/rime/home/wiki")!
  static let updateNotificationIdentifier = "SquirrelUpdateNotification"
  static let notificationIdentifier = "SquirrelNotification"

  let rimeAPI: RimeApi_stdbool = rime_get_api_stdbool().pointee
  var config: SquirrelConfig?
  var panel: SquirrelPanel?
  var enableNotifications = false
  var showStatusIcon: Bool = true
  private var loadedStyleSchema: String?
  private var loadedStyleAppearance: CandidateAppearance?
  private var dictionarySession: RimeSessionId = 0
  private var dictionaryWarmup: DispatchWorkItem?
  var statusItem: NSStatusItem?
  let updateController = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
  var supportsGentleScheduledUpdateReminders: Bool {
    true
  }

  func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
    NSApp.setActivationPolicy(.regular)
    if !state.userInitiated {
      NSApp.dockTile.badgeLabel = "1"
      let content = UNMutableNotificationContent()
      content.title = NSLocalizedString("A new update is available", comment: "Update")
      content.body = NSLocalizedString("Version [version] is now available", comment: "Update").replacingOccurrences(of: "[version]", with: update.displayVersionString)
      let request = UNNotificationRequest(identifier: Self.updateNotificationIdentifier, content: content, trigger: nil)
      UNUserNotificationCenter.current().add(request)
    }
  }

  func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
    NSApp.dockTile.badgeLabel = ""
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.updateNotificationIdentifier])
  }

  func standardUserDriverWillFinishUpdateSession() {
    NSApp.setActivationPolicy(.accessory)
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    if response.notification.request.identifier == Self.updateNotificationIdentifier && response.actionIdentifier == UNNotificationDefaultActionIdentifier {
      checkForUpdates()
    }

    completionHandler()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    panel = SquirrelPanel(position: .zero)
    refreshStatusItem()
    addObservers()
    EnhancementBridge.shared.configureMouseVoice()
  }

  func applicationWillTerminate(_ notification: Notification) {
    EnhancementDeployment.shared.cancelLetterTest()
    // swiftlint:disable:next notification_center_detachment
    NotificationCenter.default.removeObserver(self)
    DistributedNotificationCenter.default().removeObserver(self)
    panel?.hide()
    if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  func updateStatusIcon(asciiMode: Bool, schemaLabel: String?) {
    DispatchQueue.main.async { [weak self] in
      self?.applyStatusIcon(asciiMode: asciiMode, schemaLabel: schemaLabel)
    }
  }

  func deploy() {
    print("Start maintenance...")
    self.shutdownRime()
    self.startRime(fullCheck: true)
    self.loadSettings()
  }

  func syncUserData() {
    print("Sync user data")
    _ = rimeAPI.sync_user_data()
  }

  func openLogFolder() {
    NSWorkspace.shared.open(SquirrelApp.logDir)
  }

  func openRimeFolder() {
    NSWorkspace.shared.open(SquirrelApp.userDir)
  }

  func checkForUpdates() {
    let warning = NSAlert()
    warning.messageText = "当前是增强输入开发版"
    warning.informativeText = "官方鼠须管更新不包含本地增强代码。不要让官方更新器替换此开发包；需要更新时请在新的工作副本重新合并、构建并测试。"
    warning.addButton(withTitle:"确定")
    warning.runModal()
  }

  func openWiki() {
    NSWorkspace.shared.open(Self.rimeWikiURL)
  }

  static func showMessage(msgText: String?) {
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert, .provisional]) { _, error in
      if let error = error {
        print("User notification authorization error: \(error.localizedDescription)")
      }
    }
    center.getNotificationSettings { settings in
      if (settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional) && settings.alertSetting == .enabled {
        let content = UNMutableNotificationContent()
        content.title = NSLocalizedString("Squirrel", comment: "")
        if let msgText = msgText {
          content.subtitle = msgText
        }
        content.interruptionLevel = .active
        let request = UNNotificationRequest(identifier: Self.notificationIdentifier, content: content, trigger: nil)
        center.add(request) { error in
          if let error = error {
            print("User notification request error: \(error.localizedDescription)")
          }
        }
      }
    }
  }

  func setupRime() {
    do { try SquirrelApp.prepareUserDirectory() } catch {
      print("Cannot prepare isolated Rime directory: \(error.localizedDescription)")
      exit(EXIT_FAILURE)
    }
    createDirIfNotExist(path: SquirrelApp.userDir)
    do { try EnhancementPatch.upgradeBundledLua(directory:SquirrelApp.userDir) }
    catch { print("Owned letter-script upgrade deferred: \(error.localizedDescription)") }
    createDirIfNotExist(path: SquirrelApp.logDir)
    // Expose the log directory to librime plugins.
    setenv("RIME_LOG_DIR", SquirrelApp.logDir.path, 1)
    // swiftlint:disable identifier_name
    let notification_handler: @convention(c) (UnsafeMutableRawPointer?, RimeSessionId, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void = notificationHandler
    let context_object = Unmanaged.passUnretained(self).toOpaque()
    // swiftlint:enable identifier_name
    rimeAPI.set_notification_handler(notification_handler, context_object)

    var squirrelTraits = RimeTraits.rimeStructInit()
    squirrelTraits.setCString(Bundle.main.sharedSupportPath!, to: \.shared_data_dir)
    squirrelTraits.setCString(SquirrelApp.userDir.path, to: \.user_data_dir)
    squirrelTraits.setCString(SquirrelApp.logDir.path, to: \.log_dir)
    squirrelTraits.setCString("Squirrel", to: \.distribution_code_name)
    squirrelTraits.setCString("鼠鬚管", to: \.distribution_name)
    squirrelTraits.setCString(Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as! String, to: \.distribution_version)
    squirrelTraits.setCString("rime.squirrel", to: \.app_name)
    rimeAPI.setup(&squirrelTraits)
  }

  func startRime(fullCheck: Bool) {
    print("Initializing la rime...")
    rimeAPI.initialize(nil)
    if rimeAPI.start_maintenance(fullCheck || needsPublicRankUpgrade(shared: Bundle.main.sharedSupportURL, user: SquirrelApp.userDir)) {
      _ = rimeAPI.deploy_config_file("squirrel.yaml", "config_version")
    }
    scheduleDictionaryWarmup()
  }

  // A normal maintenance check can skip an updated bundled schema when the
  // installed cache is newer than the package. Match Rime's source timestamp
  // (integer seconds), not the build date or the presence of a user patch.
  func needsPublicRankUpgrade(shared: URL?, user: URL) -> Bool {
    let files = FileManager.default
    let name = "luna_pinyin.schema.yaml"
    guard let shared,
          files.fileExists(atPath: shared.appendingPathComponent("lua/selection_rank.lua").path),
          files.fileExists(atPath: shared.appendingPathComponent("squirrel_public_pinyin.dict.yaml").path),
          !files.fileExists(atPath: user.appendingPathComponent(name).path),
          files.fileExists(atPath: user.appendingPathComponent("build/" + name).path),
          let modified = try? shared.appendingPathComponent(name).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
    let cached = SquirrelConfig()
    guard cached.open(schemaID: "luna_pinyin", baseConfig: nil),
          cached.getString("translator/dictionary") == "squirrel_public_pinyin",
          cached.getString("schema/version")?.contains(".enhanced-public-") == true,
          cached.getString("selection_rank/user_dict") == nil,
          let stamp = cached.getString("__build_info/timestamps/luna_pinyin.schema").flatMap(Int64.init),
          stamp != Int64(modified.timeIntervalSince1970) else { return false }
    // A disabled schema may have an old cache indefinitely. Never force a
    // redeploy of the user's other schemes on every launch in that case.
    var list = RimeSchemaList()
    guard rimeAPI.get_schema_list(&list) else { return false }
    defer { rimeAPI.free_schema_list(&list) }
    guard let items = list.list, list.size <= 512 else { return false }
    return (0..<Int(list.size)).contains { index in
      guard let id = items[index].schema_id else { return false }
      return String(cString: id) == "luna_pinyin"
    }
  }

  // Keep the shared dictionary handles alive between windows. The empty
  // session never receives keys, has no client and is never lent to an editor.
  func scheduleDictionaryWarmup(attempt: Int = 0) {
    dictionaryWarmup?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.dictionaryWarmup = nil
      if self.rimeAPI.is_maintenance_mode() {
        if attempt < 20 { self.scheduleDictionaryWarmup(attempt: attempt + 1) }
        return
      }
      if self.dictionarySession == 0 || !self.rimeAPI.find_session(self.dictionarySession) {
        self.dictionarySession = self.rimeAPI.create_session()
      }
    }
    dictionaryWarmup = work
    DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0 : 0.25), execute: work)
  }

  private func releaseDictionarySession() {
    dictionaryWarmup?.cancel()
    dictionaryWarmup = nil
    if dictionarySession != 0 {
      _ = rimeAPI.destroy_session(dictionarySession)
      dictionarySession = 0
    }
  }

  func loadSettings() {
    loadedStyleSchema = nil; loadedStyleAppearance = nil
    config = SquirrelConfig()
    if !config!.openBaseConfig() {
      return
    }

    enableNotifications = config!.getString("show_notifications_when") != "never"
    showStatusIcon = config!.getBool("status_icon/show") ?? true
    refreshStatusItem()
    if let panel = panel, let config = self.config {
      panel.load(config: config, forDarkMode: false)
      panel.load(config: config, forDarkMode: true)
    }
  }

  func loadSettings(for schemaID: String) {
    if schemaID.count == 0 || schemaID.first == "." {
      return
    }
    let schema = SquirrelConfig()
    let profile = EnhancementBridge.shared.settings.letters[schemaID]
    let appearance = profile?.enabled == true && profile?.useDefaultAppearance != true ? profile?.appearance : nil
    // The panel is shared by controllers. Reuse its current schema/theme on a
    // new window; changed schema, GUI appearance or deployment reloads it.
    if loadedStyleSchema == schemaID && loadedStyleAppearance == appearance { return }
    if let panel = panel, let config = self.config {
      if schema.open(schemaID: schemaID, baseConfig: config) && schema.has(section: "style") {
        panel.load(config: schema, forDarkMode: false, appearance:appearance)
        panel.load(config: schema, forDarkMode: true, appearance:appearance)
      } else {
        panel.load(config: config, forDarkMode: false, appearance:appearance)
        panel.load(config: config, forDarkMode: true, appearance:appearance)
      }
      loadedStyleSchema = schemaID; loadedStyleAppearance = appearance
    }
    schema.close()
  }

  func addObservers() {
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: nil, using: workspaceWillPowerOff)

    let notifCenter = DistributedNotificationCenter.default()
    notifCenter.addObserver(forName:.init("SquirrelEnhancedDevCheckVoiceTargetNotification"),object:nil,queue:.main) { notice in
      (EnhancementBridge.shared.input as? SquirrelInputController)?.enhancementCheckVoiceTarget(requestID:notice.object as? String)
    }
    notifCenter.addObserver(forName:.init("SquirrelEnhancedDevCandidatePositionNotification"),object:nil,queue:.main) { notice in
      guard let request = notice.object as? String, UUID(uuidString: request) != nil else { return }
      func reply(_ value: [String: Any]) {
        var report = value
        report["app_version"] = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        report["microphone_used"] = false; report["cloud_calls"] = 0
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), data.count <= 4096,
              let text = String(data: data, encoding: .utf8) else { return }
        notifCenter.postNotificationName(.init("SquirrelEnhancedDevCandidatePositionResponse"), object: request,
                                        userInfo: ["report": text], deliverImmediately: true)
      }
      let controller = EnhancementBridge.shared.input as? SquirrelInputController
      if notice.userInfo?["inspect"] as? Bool == true, let controller { controller.inspectCandidatePosition(completion: reply) }
      else { reply(controller?.candidatePositionReport() ?? ["active_controller": false]) }
    }
    notifCenter.addObserver(forName: .init("SquirrelEnhancedDevOpenSettingsNotification"), object: nil, queue: .main) { _ in
      EnhancementBridge.shared.openSettings()
    }
    notifCenter.addObserver(forName: .init("SquirrelEnhancedDevReloadNotification"), object: nil, queue: nil, using: rimeNeedsReload)
    notifCenter.addObserver(forName: .init("SquirrelEnhancedDevSyncNotification"), object: nil, queue: nil, using: rimeNeedsSync)
    notifCenter.addObserver(forName: .init("SquirrelEnhancedDevToggleASCIIModeNotification"), object: nil, queue: nil, using: rimeToggleASCIIMode)
    notifCenter.addObserver(forName: .init("SquirrelEnhancedDevGetASCIIModeNotification"), object: nil, queue: nil, using: rimeGetASCIIMode)
    // Suspension behavior matters: the default coalescing holds notifications
    // back while the process is inactive, which is exactly the state Squirrel
    // enters when the user switches away — the icon would fail to hide until
    // the next activation. Deliver immediately instead.
    notifCenter.addObserver(self, selector: #selector(inputSourceChanged(_:)),
                            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String),
                            object: nil, suspensionBehavior: .deliverImmediately)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    print("Squirrel is quitting.")
    releaseDictionarySession()
    rimeAPI.cleanup_all_sessions()
    return .terminateNow
  }

}

extension RimeStringSlice {
  /// Bridge the slice's pointer + length to a Swift String, honoring `.length`.
  /// librime clips `.length` to the first Unicode character for abbreviated labels
  /// when no explicit `abbrev:` field is defined, so reading past `.length` (e.g. with
  /// `String(cString:)`) would incorrectly return the full `states:` value.
  var asString: String? {
    guard let ptr = str else { return nil }
    let data = Data(bytes: UnsafeRawPointer(ptr), count: Int(length))
    return String(data: data, encoding: .utf8)
  }
}

// swiftlint:disable:next cyclomatic_complexity
private func notificationHandler(contextObject: UnsafeMutableRawPointer?, sessionId: RimeSessionId, messageTypeC: UnsafePointer<CChar>?, messageValueC: UnsafePointer<CChar>?) {
  let delegate: SquirrelApplicationDelegate = Unmanaged<SquirrelApplicationDelegate>.fromOpaque(contextObject!).takeUnretainedValue()

  let messageType = messageTypeC.map { String(cString: $0) }
  let messageValue = messageValueC.map { String(cString: $0) }

  if messageType == "deploy" {
    switch messageValue {
    case "start":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_start", comment: ""))
    case "success":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_success", comment: ""))
    case "failure":
      SquirrelApplicationDelegate.showMessage(msgText: NSLocalizedString("deploy_failure", comment: ""))
    default:
      break
    }
    return
  } else if messageType == "option" {
    guard let value=messageValue, !value.isEmpty else { return }
    let state=value.first != "!"
    let optionName=state ? value : String(value.dropFirst())
    guard !optionName.isEmpty else { return }
    if optionName.first == "_" || optionName == "letter_selection_disabled" { return }
    // Copy notification strings now, then let the current librime operation
    // finish. find_session alone does not prove a schema/engine is ready, and
    // the linked label getter dereferences schema() without a null check.
    DispatchQueue.main.async { [weak delegate] in
      guard let delegate,
            let labels=readyRimeOptionLabels(api:delegate.rimeAPI,session:sessionId,
              name:optionName,state:state) else { return }
      if optionName == "ascii_mode" {
        delegate.updateStatusIcon(asciiMode:state,schemaLabel:labels.short)
      }
      if delegate.enableNotifications {
        delegate.showStatusMessage(msgTextLong:labels.long,msgTextShort:labels.short)
      }
    }
    return
  } else if messageType == "property", let messageValue = messageValue,
            let eqIndex = messageValue.firstIndex(of: "="), messageValue.first == "_" {
    let key = String(messageValue[..<eqIndex])
    let value = String(messageValue[messageValue.index(after: eqIndex)...])
    if key.hasPrefix("_letter_selection_") { return }
    DispatchQueue.main.async {
      do {
        try delegate.panel?.inputController?.handleReservedProperty(key: key, value: value, for: sessionId)
      } catch {
        print("Error processing handleReservedProperty: \(error)")
      }
    }
    return
  }

  if delegate.enableNotifications {
    if messageType == "schema", let messageValue = messageValue, let schemaName = try? /^[^\/]*\/(.*)$/.firstMatch(in: messageValue)?.output.1 {
      delegate.showStatusMessage(msgTextLong: String(schemaName), msgTextShort: String(schemaName))
      return
    }
  }
}

private extension SquirrelApplicationDelegate {
  func showStatusMessage(msgTextLong: String?, msgTextShort: String?) {
    if !(msgTextLong ?? "").isEmpty || !(msgTextShort ?? "").isEmpty {
      panel?.updateStatus(long: msgTextLong ?? "", short: msgTextShort ?? "")
    }
  }

  func refreshStatusItem() {
    if showStatusIcon {
      if statusItem == nil {
        setupStatusItem()
      }
    } else if let item = statusItem {
      NSStatusBar.system.removeStatusItem(item)
      statusItem = nil
    }
  }

  func setupStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = item.button {
      button.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
      button.toolTip = NSLocalizedString("Squirrel", comment: "")
    }
    statusItem = item
    applyStatusIcon(asciiMode: false, schemaLabel: nil)
    updateStatusItemVisibility()
  }

  @objc func inputSourceChanged(_: Notification) {
    DispatchQueue.main.async { [weak self] in
      self?.updateStatusItemVisibility()
      self?.finalizeStrandedComposition()
    }
  }

  func updateStatusItemVisibility() {
    guard let statusItem = statusItem else { return }
    let currentInputSourceID = SquirrelInstaller.currentInputSourceID() ?? ""
    statusItem.isVisible = currentInputSourceID.hasPrefix("org.rime.inputmethod.SquirrelEnhanced.Development")
  }

  // macOS 26 does not call deactivateServer when the input source is switched
  // away by another process via TISSelectInputSource() (e.g. macism, Input
  // Source Pro): the pending composition is stranded and the candidate panel
  // is left orphaned on screen (#1140). The input-source-changed notification
  // is still delivered, so finalize the composition here as a fallback.
  // Switching via the menu bar calls deactivateServer first, making this a
  // no-op.
  func finalizeStrandedComposition() {
    // An unresolved source during focus transfer does not confirm a switch.
    guard let currentInputSourceID = SquirrelInstaller.currentInputSourceID(),
          !currentInputSourceID.isEmpty,
          !currentInputSourceID.hasPrefix("org.rime.inputmethod.SquirrelEnhanced.Development") else { return }
    if let inputController = panel?.inputController {
      inputController.deactivateServer(inputController.client())
    }
  }

  func applyStatusIcon(asciiMode: Bool, schemaLabel: String?) {
    guard let button = statusItem?.button else { return }
    if let schemaLabel = schemaLabel, !schemaLabel.isEmpty {
      button.title = schemaLabel
    } else {
      button.title = asciiMode ? "Ａ" : "中"
    }
  }

  func shutdownRime() {
    releaseDictionarySession()
    config?.close()
    rimeAPI.finalize()
  }

  func workspaceWillPowerOff(_: Notification) {
    print("Finalizing before logging out.")
    self.shutdownRime()
  }

  func rimeNeedsReload(_: Notification) {
    print("Reloading rime on demand.")
    self.deploy()
  }

  func rimeNeedsSync(_: Notification) {
    print("Sync rime on demand.")
    self.syncUserData()
  }

  func rimeToggleASCIIMode(_ notification: Notification) {
    guard let mode = notification.object as? String else { return }
    let enableASCII = mode == "ascii"

    if enableASCII {
      NotificationCenter.default.post(name: .init("SquirrelEnhancedDevSetASCIIModeNotification"), object: true)
    } else {
      NotificationCenter.default.post(name: .init("SquirrelEnhancedDevSetASCIIModeNotification"), object: false)
    }
  }

  func rimeGetASCIIMode(_: Notification) {
    NotificationCenter.default.post(name: .init("SquirrelEnhancedDevReportASCIIModeNotification"), object: nil)
  }

  func createDirIfNotExist(path: URL) {
    let fileManager = FileManager.default
    if !fileManager.fileExists(atPath: path.path) {
      do {
        try fileManager.createDirectory(at: path, withIntermediateDirectories: true)
      } catch {
        print("Error creating user data directory: \(path.path)")
      }
    }
  }
}

extension NSApplication {
  var squirrelAppDelegate: SquirrelApplicationDelegate {
    self.delegate as! SquirrelApplicationDelegate
  }
}
