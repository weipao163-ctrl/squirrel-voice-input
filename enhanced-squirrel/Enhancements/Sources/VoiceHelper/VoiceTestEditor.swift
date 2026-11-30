import AppKit
import SwiftUI
import EnhancementCore

// A native editor with its own local hotkey and mouse gestures. Test results
// are delivered back to this editor through the existing insertion checks.
struct VoiceTestEditor:NSViewRepresentable {
  @ObservedObject var model:HelperModel
  func makeNSView(context:Context) -> NSScrollView {
    let editor=TestTextView(frame:NSRect(x:0,y:0,width:500,height:130))
    editor.model=model; editor.delegate=editor
    editor.isRichText=false; editor.allowsUndo=true; editor.isAutomaticQuoteSubstitutionEnabled=false
    editor.isAutomaticDashSubstitutionEnabled=false
    editor.font=NSFont.systemFont(ofSize:15); editor.textContainerInset=NSSize(width:10,height:8)
    editor.isHorizontallyResizable=false; editor.isVerticallyResizable=true
    editor.autoresizingMask=[.width]; editor.textContainer?.widthTracksTextView=true
    editor.minSize=NSSize(width:0,height:130); editor.maxSize=NSSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude)
    editor.setAccessibilityLabel("语音输入测试框")
    editor.setAccessibilityHelp("可直接编辑文字。启用左键长按时，在框内按住左键说话。也可使用已配置的语音热键。松开后完整结果插入当前光标处。")
    editor.string=model.voiceTestText
    let scroll=NSScrollView(); scroll.documentView=editor; scroll.hasVerticalScroller=true; scroll.borderType = .bezelBorder
    model.testEditorController.attach(editor)
    return scroll
  }
  func updateNSView(_ view:NSScrollView,context:Context) {}
  static func dismantleNSView(_ view:NSScrollView,coordinator:()) {
    guard let editor=view.documentView as? TestTextView else { return }
    editor.model?.testEditorController.detach(editor)
  }
  final class TestTextView:NSTextView,NSTextViewDelegate {
    weak var model:HelperModel?
    override func becomeFirstResponder() -> Bool {
      let accepted=super.becomeFirstResponder()
      if accepted { model?.testEditorController.focus(self) }; return accepted
    }
    override func resignFirstResponder() -> Bool {
      let accepted=super.resignFirstResponder()
      if accepted { model?.testEditorController.blur() }; return accepted
    }
    override func mouseDown(with event: NSEvent) {
      let controller = model?.testEditorController
      controller?.beginMouseHold(in: self, event: event)
      super.mouseDown(with: event)
      // NSTextView can consume mouse-up in its private selection loop.
      if NSEvent.pressedMouseButtons & 1 == 0 {
        controller?.updateMouseHold(at: ProcessInfo.processInfo.systemUptime,
                                    leftPressed: false, location: NSEvent.mouseLocation)
      }
    }
    func textDidChange(_ notification:Notification) {
      model?.voiceTestText=string; model?.testEditorChanged()
    }
    func textViewDidChangeSelection(_ notification:Notification) { model?.testEditorChanged() }
  }
}

final class VoiceTestEditorController {
  weak var editor:VoiceTestEditor.TestTextView?
  private weak var model:HelperModel?
  private var keys=PhysicalKeys()
  private var pressID:UUID?
  private var monitor:Any?
  private var focused=false
  private var consumed:Set<UInt16>=[]
  private var mouseCycle = MouseHoldCycle()
  private var mouseTimer: Timer?
  private var mouseDeadline: TimeInterval = 0
  private var mousePressID: UUID?
  init(model:HelperModel) { self.model=model }
  deinit { mouseTimer?.invalidate(); removeMonitor() }
  func attach(_ editor:VoiceTestEditor.TestTextView) { self.editor=editor }
  func detach(_ editor:VoiceTestEditor.TestTextView) {
    guard self.editor === editor else { return }; blur(); self.editor=nil
  }
  var isFocused:Bool { focused && editor?.isHiddenOrHasHiddenAncestor == false && editor?.window?.isKeyWindow == true && editor?.window?.firstResponder === editor }
  func focus(_ editor:VoiceTestEditor.TestTextView) {
    self.editor=editor; focused=true
    let pressed=Set((0..<128).compactMap { CGEventSource.keyState(.combinedSessionState,key:CGKeyCode($0)) ? UInt16($0) : nil })
    if pressed.isEmpty { keys.verifiedAllReleased(); consumed=[] }
    keys.reconcileAfterActivation(pressed:pressed)
    installMonitor()
  }
  func blur() {
    focused=false; model?.invalidateTestEditorTarget()
    stopOwned(cancel:true)
    if model?.hasEditorVoiceSession == true { model?.stopAll(cancel:true) }
    settleMonitor()
  }
  func stopOwned(cancel:Bool) {
    endMouseHold(cancel: cancel)
    let id=pressID; pressID=nil; keys.cancel()
    if let id { model?.testHold(cloud:true,action:cancel ? .cancel(id) : .release(id)) }
  }
  // Called on page/window changes, sleeping, cancellation or configuration modes.
  func cancelLifecycle() {
    focused=false; pressID=nil; keys.cancel()
    resetMouseHold()
    settleMonitor()
  }
  func restoreFocusIfNeeded() {
    if let editor, !editor.isHiddenOrHasHiddenAncestor, editor.window?.isKeyWindow == true, editor.window?.firstResponder === editor { focus(editor) }
  }
  func anchor() -> NSRect? {
    guard let editor, editor.window != nil else { return nil }
    let range=editor.selectedRange()
    var actual=NSRange(location:NSNotFound,length:0)
    let caret=editor.firstRect(forCharacterRange:range,actualRange:&actual)
    if [caret.minX,caret.minY,caret.width,caret.height].allSatisfy({$0.isFinite}),caret.height > 0 {
      return caret
    }
    return nil
  }
  func beginMouseHold(in editor: VoiceTestEditor.TestTextView, event: NSEvent) {
    if mouseCycle.held {
      endMouseHold(cancel: true)
      return
    }
    guard let model, self.editor === editor, let window = editor.window, window === event.window,
          window.isKeyWindow, editor.isEditable, !editor.isHiddenOrHasHiddenAncestor,
          editor.visibleRect.contains(editor.convert(event.locationInWindow, from: nil)),
          model.draft.voice.mouseHoldEnabled, model.editorVoiceReadiness == nil else { return }
    let modified = !event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty
    guard event.clickCount == 1, !modified else { return }
    let point = window.convertPoint(toScreen: event.locationInWindow)
    mouseCycle = MouseHoldCycle(holdSeconds: model.draft.voice.mouseHoldSeconds)
    guard mouseCycle.press(at: event.timestamp, x: point.x, y: point.y, eligible: true,
                           singleClick: true, modified: false) else {
      resetMouseHold()
      return
    }
    mouseDeadline = event.timestamp + mouseCycle.holdSeconds
    let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
      self?.updateMouseHold(at: ProcessInfo.processInfo.systemUptime,
                            leftPressed: NSEvent.pressedMouseButtons & 1 != 0,
                            location: NSEvent.mouseLocation)
    }
    mouseTimer = timer
    // AppKit runs a nested event-tracking loop for native text selection.
    RunLoop.main.add(timer, forMode: .common)
    RunLoop.main.add(timer, forMode: .eventTracking)
  }

  func updateMouseHold(at now: TimeInterval, leftPressed: Bool, location: NSPoint) {
    guard mouseCycle.held else { return }
    // Check the release location as well, in case AppKit consumed a drag.
    if mouseCycle.moved(x: location.x, y: location.y) == .cancel {
      endMouseHold(cancel: true)
      return
    }
    guard let model, model.draft.voice.mouseHoldEnabled else {
      endMouseHold(cancel: true)
      return
    }
    guard leftPressed else {
      endMouseHold(cancel: false)
      return
    }
    guard mouseCycle.pending else {
      if !mouseCycle.recording { resetMouseHold() }
      return
    }
    guard now >= mouseDeadline else { return }
    guard isFocused else { resetMouseHold(); return }
    let readiness = model.editorVoiceReadiness
    if mouseCycle.deadline(at: now, leftPressed: true, eligible: readiness == nil) == .start {
      let id = UUID()
      mousePressID = id
      model.testHold(cloud: true, action: .start(id), intoTestEditor: true)
    } else {
      if let readiness { model.status = readiness }
      resetMouseHold()
    }
  }

  private func endMouseHold(cancel: Bool) {
    let id = mousePressID
    resetMouseHold()
    if let id {
      model?.testHold(cloud: true, action: cancel ? .cancel(id) : .release(id))
    }
  }

  private func resetMouseHold() {
    mouseTimer?.invalidate()
    mouseTimer = nil
    mousePressID = nil
    _ = mouseCycle.release()
  }

  private func installMonitor() {
    guard monitor == nil else { return }
    monitor=NSEvent.addLocalMonitorForEvents(matching:[.keyDown,.keyUp,.flagsChanged,.leftMouseDown,.leftMouseUp]) { [weak self] event in
      guard let self, let model=self.model else { return event }
      if (model.recordingKeys || model.testingKeys) && self.consumed.isEmpty { return event }
      if event.type == .leftMouseUp {
        if let window = event.window {
          self.updateMouseHold(at: event.timestamp, leftPressed: false, location: window.convertPoint(toScreen: event.locationInWindow))
        } else {
          self.endMouseHold(cancel: false)
        }
        return event
      }
      if event.type == .leftMouseDown {
        if self.pressID != nil { model.testEditorChanged() }
        return event
      }
      let down=event.type == .flagsChanged
        ? (LocalModifierKeyState.isDown(code:event.keyCode,flags:UInt64(event.modifierFlags.rawValue),held:self.keys.held) ?? false) : event.type == .keyDown
      let repeated=event.type == .keyDown && event.isARepeat
      let previouslyConsumed=self.consumed.contains(event.keyCode)
      if event.type == .keyDown && event.keyCode == 53 && (self.pressID != nil || model.hasEditorVoiceSession) {
        model.invalidateTestEditorTarget(); self.stopOwned(cancel:true)
        model.stopAll(cancel:true); return nil
      }
      let binding=model.draft.voice.binding
      let ready=self.isFocused && model.editorVoiceReadiness == nil
      let action=self.keys.event(code:event.keyCode,down:down,repeated:repeated,binding:binding,canStart:ready)
      if action == .start {
        let id=UUID(); self.pressID=id; self.consumed=self.keys.ownsRelease
        model.testHold(cloud:true,action:.start(id),intoTestEditor:true)
      } else if action == .stop {
        let id=self.pressID; self.pressID=nil
        if let id { model.testHold(cloud:true,action:.release(id)) }
      } else if down && !repeated && self.isFocused, let binding,
                self.keys.held == binding.codes, let reason=model.editorVoiceReadiness {
        model.status=reason
      }
      if down && self.isFocused && action != .start && !self.consumed.contains(event.keyCode), model.hasEditorVoiceSession {
        model.testEditorChanged() // Ordinary editing keeps its original input path.
      }
      if self.keys.held.isDisjoint(with:self.consumed) { self.consumed=[] }
      let consume=previouslyConsumed || self.consumed.contains(event.keyCode)
      self.settleMonitor(); return consume ? nil : event
    }
  }
  private func settleMonitor() {
    if !focused && consumed.isEmpty { removeMonitor() }
  }
  private func removeMonitor() { if let monitor { NSEvent.removeMonitor(monitor); self.monitor=nil } }
}
