import Foundation
import EnhancementCore
import EnhancementIPC

protocol AppleSessionRecognizing: AnyObject {
  func start(onReady: @escaping () -> Void, onPartial: @escaping (String) -> Void,
             onFinal: @escaping (String) -> Void, onError: @escaping (String) -> Void)
  func append(_ pcm: Data)
  func finish()
  func cancel()
}
extension AppleSpeechRecognizer: AppleSessionRecognizing {}

final class AppleVoiceSession: VoiceSession {
  private let audio: VoiceAudioCapture
  private let recognizer: AppleSessionRecognizing
  private let queue = DispatchQueue(label: "org.rime.voice.apple-session")
  private let update: (VoiceUpdate, VoiceDiagnosticSnapshot) -> Void
  private let startedAt = ProcessInfo.processInfo.systemUptime
  private var state: VoiceState
  private var diagnostics: VoiceDiagnosticTimeline
  private var timer: DispatchSourceTimer?
  private var lastLease = ProcessInfo.processInfo.systemUptime
  private var receivedAudio = false
  private var tailDrained = false
  private var pendingPCM: PCMQueue
  private var text = ""
  private var level = 0.0

  init(identity: VoiceIdentity, settings: VoiceSettings, test: Bool,
       revision: UInt64? = nil, pressUptime: TimeInterval? = nil,
       audio: VoiceAudioCapture = AudioCapture(), recognizer: AppleSessionRecognizing = AppleSpeechRecognizer(),
       update: @escaping (VoiceUpdate, VoiceDiagnosticSnapshot) -> Void) {
    self.audio = audio
    self.recognizer = recognizer
    self.update = update
    state = VoiceState(identity: identity, settings: settings)
    pendingPCM = PCMQueue(seconds: settings.queueSeconds)
    diagnostics = VoiceDiagnosticTimeline(identity: identity, revision: revision, mode: test ? .guiTest : .production,
      origin: pressUptime == nil ? .helperStart : .physicalPress, referenceUptime: pressUptime ?? startedAt)
    diagnostics.record(.helperAccepted, at: startedAt)
  }

  func start(key: String?) {
    queue.async { [self] in
      guard self.timer == nil, self.state.physicalHeld, !self.state.terminal else { return }
      do { try self.state.settings.validate(requireReady: true) }
      catch { self.fail(error.localizedDescription, reason: .setup); return }
      let timer = DispatchSource.makeTimerSource(queue: self.queue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(100))
      timer.setEventHandler { [weak self] in self?.tick() }
      self.timer = timer
      timer.resume()
      self.publish()
      self.beginCapture()
      self.recognizer.start(onReady: { [weak self] in
        self?.queue.async {
          guard let self, !self.state.terminal else { return }
          self.state.started()
          self.diagnostics.record(.taskStarted, at: ProcessInfo.processInfo.systemUptime)
          self.forwardPendingAudio()
          self.publish()
        }
      }, onPartial: { [weak self] text in
        self?.queue.async { self?.receive(text, final: false) }
      }, onFinal: { [weak self] text in
        self?.queue.async { self?.receive(text, final: true) }
      }, onError: { [weak self] message in
        self?.queue.async { self?.fail(message, reason: .setup) }
      })
    }
  }

  private func beginCapture() {
    // Capture and recognizer startup run concurrently. Keep the first words
    // within the same bounded queue used for delayed recognition startup.
    audio.start(uid: state.settings.deviceUID, pcm: { [weak self] data, level in
      self?.queue.async {
        guard let self, !self.state.terminal, !data.isEmpty else { return }
        self.level = level
        self.receivedAudio = true
        self.diagnostics.record(.firstPCM, at: ProcessInfo.processInfo.systemUptime)
        do {
          try self.pendingPCM.append(data)
          self.forwardPendingAudio()
        } catch {
          self.fail("本地识别启动期间的音频缓冲已满。请先在增强设置中准备 Apple 本地语音。", reason: .audioQueue)
        }
      }
    }, failure: { [weak self] message in
      self?.queue.async { self?.fail(message, reason: .audio) }
    }, completion: { [weak self] result in
      self?.queue.async {
        guard let self, !self.state.terminal else { return }
        switch result {
        case .success:
          self.diagnostics.record(.captureStarted, at: ProcessInfo.processInfo.systemUptime)
        case .failure(let error):
          if self.state.physicalHeld { self.fail(error.localizedDescription, reason: .audio) }
        }
      }
    })
  }

  private func forwardPendingAudio() {
    guard state.taskStarted, !state.terminal else { return }
    while let data = pendingPCM.next(final: tailDrained) { recognizer.append(data) }
    if tailDrained && state.sendFinish(queueEmpty: pendingPCM.isEmpty) {
      diagnostics.record(.finishRequested, at: ProcessInfo.processInfo.systemUptime)
      recognizer.finish()
    }
  }

  private func receive(_ result: String, final: Bool) {
    guard !state.terminal else { return }
    guard result.utf8.count <= 128 * 1024 else {
      fail("听写文字超出单次输入长度。", reason: .setup)
      return
    }
    if !result.isEmpty {
      text = result
      diagnostics.record(.firstTranscript, at: ProcessInfo.processInfo.systemUptime)
    }
    if final {
      let complete = !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        result.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
      state.finished(complete: complete)
      diagnostics.record(.taskFinished, at: ProcessInfo.processInfo.systemUptime)
      publish(complete ? "" : "听写结果已保留供检查。", complete: complete)
    } else {
      text = result // A fresh revision may also clear an earlier hypothesis.
      publish()
    }
  }

  func release(at uptime: TimeInterval, cause: VoiceStopCause) {
    let received = ProcessInfo.processInfo.systemUptime
    queue.async {
      guard !self.state.terminal else { return }
      self.diagnostics.requestStop(cause: cause, at: uptime, receivedAt: received)
      if cause == .targetInvalidated { self.state.invalidateTarget(at: uptime) }
      else { self.state.release(at: uptime) }
    }
    // stop cuts off new hardware samples synchronously. Its drain callback is
    // enqueued after every previously accepted PCM callback, including the tail.
    let cutoff = audio.stop { [weak self] drained in
      self?.queue.async {
        guard let self, !self.state.terminal, !self.state.finishSent else { return }
        guard drained else { self.fail("录音尾部未完整转换，文字已保留为草稿。", reason: .audio); return }
        self.diagnostics.record(.tailDrained, at: ProcessInfo.processInfo.systemUptime)
        guard self.receivedAudio else {
          self.state.cancel()
          self.publish("本次按压未采到语音。")
          return
        }
        self.tailDrained = true
        self.forwardPendingAudio()
      }
    }
    queue.async { self.diagnostics.record(.captureCutoff, at: cutoff) }
  }

  func cancel() {
    let cutoff = audio.stop { _ in }
    queue.async {
      guard !self.state.terminal else { return }
      self.diagnostics.record(.captureCutoff, at: cutoff)
      self.diagnostics.record(.cancelled, at: ProcessInfo.processInfo.systemUptime)
      self.state.cancel()
      self.publish()
    }
  }

  func clearDiagnostics() { queue.async { self.diagnostics.clear() } }
  func renewLease() { queue.async { self.lastLease = ProcessInfo.processInfo.systemUptime } }

  private func tick() {
    guard !state.terminal else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if now - lastLease > 2.5 {
      fail("输入法已断开，本次听写停止。", reason: .ownerLost)
    } else if let release = state.releasedAt, now - release >= Double(state.settings.finalizeSeconds) {
      fail("等待 Apple 听写最终结果超时，文字已保留为草稿。", reason: .finalizationTimeout)
    } else if !state.taskStarted, state.physicalHeld, now - startedAt >= Double(state.settings.taskStartSeconds) {
      fail("Apple 本地识别启动超时。请在增强设置中准备 Apple 本地语音后重试。", reason: .taskStartTimeout)
    } else if now - startedAt >= Double(state.settings.maximumSeconds), state.physicalHeld {
      release(at: now, cause: .maximumDuration)
    } else {
      publish()
    }
  }

  private func fail(_ message: String, reason: VoiceDiagnosticFailure) {
    guard !state.terminal else { return }
    let now = audio.stop { _ in }
    diagnostics.record(.captureCutoff, at: now)
    diagnostics.fail(reason, at: now)
    state.fail()
    publish(message)
  }

  private func publish(_ message: String = "", complete: Bool = false) {
    let value = VoiceUpdate(identity: state.identity, phase: state.phase, text: text,
      complete: state.resultIsComplete(transcriptComplete: complete), level: level,
      duration: ProcessInfo.processInfo.systemUptime - startedAt, message: message,
      showPreview: state.settings.showPreview)
    let snapshot = diagnostics.snapshot(phase: state.phase)
    if state.terminal {
      timer?.cancel()
      timer = nil
      recognizer.cancel()
      audio.stop { _ in DispatchQueue.main.async { self.update(value, snapshot) } }
    } else {
      DispatchQueue.main.async { self.update(value, snapshot) }
    }
  }
}
