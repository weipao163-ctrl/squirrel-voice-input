import AVFoundation
import CoreMedia
import Foundation
import Speech

private struct AppleSpeechError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

// The caller supplies the same 16 kHz, mono, signed 16-bit PCM as AudioCapture.
// All callbacks are serialized. A recognizer belongs to exactly one key press.
final class AppleSpeechRecognizer: @unchecked Sendable {
  private enum State { case idle, preparing, listening, finishing, stopped }
  private enum Engine {
    case analyzer(Locale)
    case legacy(SFSpeechRecognizer)

    var description: String {
      switch self {
      case .analyzer: return "Apple 本地识别已就绪（普通话 · SpeechAnalyzer）。"
      case .legacy: return "Apple 本地听写已就绪（普通话 · SFSpeechRecognizer）。"
      }
    }
  }

  private let queue = DispatchQueue(label: "org.rime.voice.apple-recognition")
  private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                             channels: 1, interleaved: false)!
  private var state = State.idle
  private var setup: Task<Void, Never>?
  private var input: AppleSpeechInput?
  private var partial: ((String) -> Void)?
  private var final: ((String) -> Void)?
  private var failure: ((String) -> Void)?

  static func checkReadiness(prepare: Bool = false, completion: @escaping (Bool, String) -> Void) {
    Task {
      do {
        let engine = try await selectEngine(prepare: prepare)
        await MainActor.run { completion(true, engine.description) }
      } catch {
        await MainActor.run { completion(false, error.localizedDescription) }
      }
    }
  }

  private static func selectEngine(prepare: Bool) async throws -> Engine {
    let locale = Locale(identifier: "zh-CN")
    #if compiler(>=6.2)
    if #available(macOS 26, *), SpeechTranscriber.isAvailable,
       let supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
      let model = SpeechTranscriber(locale: supported, transcriptionOptions: [],
                                    reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
      // A system-shared language may already be usable even when this app
      // has never reserved it and AssetInventory reports only "supported".
      if await SpeechTranscriber.installedLocales.contains(supported) { return .analyzer(supported) }
      let status = await AssetInventory.status(forModules: [model])
      if status == .installed { return .analyzer(supported) }
      if status != .unsupported {
        guard prepare else {
          throw AppleSpeechError(status == .downloading ? "Apple 普通话离线资源正在下载。" :
                                  "请到“增强设置 → 语音输入”点击“准备 Apple 本地语音”，下载普通话离线资源。")
        }
        do {
          try Task.checkCancellation()
          if let request = try await AssetInventory.assetInstallationRequest(supporting: [model]) {
            try await request.downloadAndInstall()
          }
          let installed = await SpeechTranscriber.installedLocales.contains(supported)
          let updatedStatus = await AssetInventory.status(forModules: [model])
          guard installed || updatedStatus == .installed else {
            throw AppleSpeechError("普通话离线资源尚未就绪。")
          }
        } catch {
          throw AppleSpeechError("Apple 普通话离线资源准备失败：\(error.localizedDescription)")
        }
        return .analyzer(supported)
      }
    }
    #endif
    guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
      throw AppleSpeechError("此 Mac 尚不支持普通话离线听写。请在系统设置的“键盘 → 听写”中添加普通话，待语言资源下载后再试。")
    }
    var auth = SFSpeechRecognizer.authorizationStatus()
    if auth == .notDetermined && prepare {
      guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
        throw AppleSpeechError("当前语音助手缺少语音识别权限说明，请使用完整的 Helper 应用。")
      }
      try Task.checkCancellation()
      auth = await withCheckedContinuation { continuation in
        DispatchQueue.main.async {
          SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
      }
    }
    switch auth {
    case .authorized: return .legacy(recognizer)
    case .notDetermined: throw AppleSpeechError("请到“增强设置 → 语音输入”点击“准备 Apple 本地语音”，授权本机听写。")
    case .denied: throw AppleSpeechError("请在系统设置的“隐私与安全性 → 语音识别”中允许语音助手。")
    case .restricted: throw AppleSpeechError("系统限制了语音识别授权。")
    @unknown default: throw AppleSpeechError("无法确认系统语音识别授权。")
    }
  }

  func start(onReady: @escaping () -> Void, onPartial: @escaping (String) -> Void,
             onFinal: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
    queue.async { [self] in
      guard self.state == .idle else { return }
      self.state = .preparing
      self.partial = onPartial
      self.final = onFinal
      self.failure = onError
      let emit: (AppleSpeechEvent) -> Void = { [weak self] event in
        guard let self else { return }
        self.queue.async { self.receive(event) }
      }
      self.setup = Task {
        do {
          let engine = try await Self.selectEngine(prepare: false)
          try Task.checkCancellation()
          let backend: AppleSpeechInput
          switch engine {
          case .analyzer(let locale):
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
              backend = try await AnalyzerSpeechInput(locale: locale, format: Self.format, emit: emit)
            } else { throw AppleSpeechError("当前 macOS 版本不支持 SpeechAnalyzer。") }
            #else
            throw AppleSpeechError("当前构建不包含 SpeechAnalyzer。")
            #endif
          case .legacy(let recognizer):
            backend = LegacySpeechInput(recognizer: recognizer, queue: self.queue, emit: emit)
          }
          self.queue.async {
            guard self.state == .preparing else { backend.cancel(); return }
            self.input = backend
            self.state = .listening
            self.setup = nil
            onReady()
          }
        } catch {
          self.queue.async { self.receive(.error(error.localizedDescription)) }
        }
      }
    }
  }

  func append(_ pcm: Data) {
    guard !pcm.isEmpty else { return }
    queue.async {
      guard self.state == .listening else { return }
      let samples = pcm.count / MemoryLayout<Int16>.size
      guard pcm.count.isMultiple(of: 2), let count = AVAudioFrameCount(exactly: samples),
            let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: count),
            let dest = buffer.int16ChannelData?[0] else {
        self.receive(.error("Apple 识别收到无效的 PCM 数据。")); return
      }
      buffer.frameLength = count
      pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: dest, count: pcm.count))
      do { try self.input?.append(buffer) }
      catch { self.receive(.error(error.localizedDescription)) }
    }
  }

  func finish() {
    queue.async {
      guard self.state == .listening else { return }
      self.state = .finishing
      self.input?.finish()
    }
  }

  func cancel() { queue.async { self.stop() } }

  private func receive(_ event: AppleSpeechEvent) {
    guard state != .stopped else { return }
    switch event {
    case .partial(let text):
      if state == .listening || state == .finishing { partial?(text) }
    case .final(let text):
      guard state == .finishing else { return }
      let deliver = final
      stop()
      deliver?(text)
    case .error(let message):
      let deliver = failure
      stop()
      deliver?(message)
    }
  }

  private func stop() {
    state = .stopped
    setup?.cancel(); setup = nil
    input?.cancel(); input = nil
    partial = nil; final = nil; failure = nil
  }
}

private enum AppleSpeechEvent { case partial(String), final(String), error(String) }
private protocol AppleSpeechInput: AnyObject, Sendable {
  func append(_ buffer: AVAudioPCMBuffer) throws
  func finish()
  func cancel()
}

#if compiler(>=6.2)
@available(macOS 26, *)
private final class AnalyzerSpeechInput: AppleSpeechInput, @unchecked Sendable {
  private let analyzer: SpeechAnalyzer
  private let continuation: AsyncStream<AnalyzerInput>.Continuation
  private let results: Task<String, Error>
  private let emit: (AppleSpeechEvent) -> Void
  private var finishTask: Task<Void, Never>?

  init(locale: Locale, format: AVAudioFormat, emit: @escaping (AppleSpeechEvent) -> Void) async throws {
    let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                   reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    let analyzer = SpeechAnalyzer(modules: [module])
    let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .bufferingOldest(256))
    try await analyzer.prepareToAnalyze(in: format)
    try Task.checkCancellation()
    try await analyzer.start(inputSequence: stream)
    self.analyzer = analyzer
    self.continuation = continuation
    self.emit = emit
    results = Task {
      var transcript = AppleSpeechTranscript()
      do {
        for try await result in module.results {
          transcript.replace(range: result.range, text: String(result.text.characters), final: result.isFinal)
          emit(.partial(transcript.text))
        }
        guard transcript.isFinal else { throw AppleSpeechError("Apple 尚未确认完整的最终结果，已保留草稿。") }
        return transcript.text
      } catch {
        emit(.error(error.localizedDescription))
        throw error
      }
    }
  }

  func append(_ buffer: AVAudioPCMBuffer) throws {
    guard case .enqueued = continuation.yield(AnalyzerInput(buffer: buffer)) else {
      throw AppleSpeechError("Apple 离线识别未能接收全部音频，已保留草稿。")
    }
  }
  func finish() {
    continuation.finish()
    finishTask = Task { [analyzer, results, emit] in
      do {
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let transcript = try await results.value
        try Task.checkCancellation()
        emit(.final(transcript))
      } catch {
        emit(.error(error.localizedDescription))
      }
    }
  }
  func cancel() {
    continuation.finish()
    results.cancel()
    finishTask?.cancel()
    Task { [analyzer] in await analyzer.cancelAndFinishNow() }
  }
}

// Updated ranges replace earlier hypotheses. A final result for one phrase
// cannot discard a later phrase, including one received before key release.
private struct AppleSpeechTranscript {
  private struct Segment { let range: CMTimeRange; let text: String; let final: Bool }
  private var segments = [Segment]()
  var text: String { segments.map(\.text).joined() }
  var isFinal: Bool { segments.allSatisfy(\.final) }

  mutating func replace(range: CMTimeRange, text: String, final: Bool) {
    func overlaps(_ segment: Segment) -> Bool {
      CMTimeCompare(segment.range.start, range.start) == 0 ||
        (CMTimeCompare(segment.range.start, range.end) < 0 && CMTimeCompare(range.start, segment.range.end) < 0)
    }
    if !final && segments.contains(where: { $0.final && overlaps($0) }) { return }
    segments.removeAll(where: overlaps)
    let index = segments.firstIndex { CMTimeCompare($0.range.start, range.start) > 0 } ?? segments.endIndex
    segments.insert(Segment(range: range, text: text, final: final), at: index)
  }
}
#endif

// Older recognizers limit each task's duration. Close the task ourselves so
// subsequent PCM can be retained while its final text is still in flight.
private final class LegacySpeechInput: AppleSpeechInput, @unchecked Sendable {
  private let recognizer: SFSpeechRecognizer
  private let queue: DispatchQueue
  private let emit: (AppleSpeechEvent) -> Void
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var task: SFSpeechRecognitionTask?
  private var framesInTask = 0
  private var currentTaskHasWords = false
  private var buffered = [AVAudioPCMBuffer]()
  private var bufferedFrames = 0
  private var prefix = ""
  private var closingTask = false
  private var finishing = false
  private var generation = 0

  init(recognizer: SFSpeechRecognizer, queue: DispatchQueue, emit: @escaping (AppleSpeechEvent) -> Void) {
    self.recognizer = recognizer; self.queue = queue; self.emit = emit
  }

  func append(_ buffer: AVAudioPCMBuffer) throws {
    if closingTask {
      guard bufferedFrames + Int(buffer.frameLength) <= 16000 * 10 else {
        throw AppleSpeechError("Apple 上一段听写未及时结束，后续音频未能完整处理，已保留草稿。")
      }
      buffered.append(buffer)
      bufferedFrames += Int(buffer.frameLength)
      return
    }
    if request == nil { try beginTask() }
    guard task?.state == .starting || task?.state == .running else {
      throw AppleSpeechError("Apple 听写提前结束，未能接收全部音频，已保留草稿。")
    }
    request?.append(buffer)
    framesInTask += Int(buffer.frameLength)
    if framesInTask >= 16000 * 45 { closeCurrentTask() }
  }

  private func beginTask() throws {
    guard recognizer.supportsOnDeviceRecognition else {
      throw AppleSpeechError("当前普通话语音资源不能在本机识别。")
    }
    let next = SFSpeechAudioBufferRecognitionRequest()
    next.requiresOnDeviceRecognition = true
    next.shouldReportPartialResults = true
    next.addsPunctuation = true
    next.taskHint = .dictation
    request = next
    framesInTask = 0
    currentTaskHasWords = false
    generation += 1
    let ticket = generation
    task = recognizer.recognitionTask(with: next) { [weak self] result, error in
      guard let self else { return }
      self.queue.async {
        guard self.generation == ticket else { return }
        if let error = error as NSError? {
          // Apple documents 1110 as "Failed to recognize any speech". A
          // deliberately closed, silent tail need not erase a confirmed phrase.
          if self.closingTask && !self.currentTaskHasWords &&
               error.domain == "kAFAssistantErrorDomain" && error.code == 1110 {
            self.completeTask(with: self.prefix)
          } else {
            self.emit(.error("Apple 本地听写失败：\(error.localizedDescription)"))
          }
        } else if let result {
          let words = result.bestTranscription.formattedString
          self.currentTaskHasWords = self.currentTaskHasWords || !words.isEmpty
          let text = self.prefix + words
          self.emit(.partial(text))
          if result.isFinal { self.completeTask(with: text) }
        }
      }
    }
  }

  private func completeTask(with text: String) {
    guard closingTask else {
      emit(.error("Apple 听写在收齐音频前结束，已保留草稿。"))
      return
    }
    generation += 1
    request = nil
    task = nil
    closingTask = false
    prefix = text
    let pending = buffered
    buffered = []
    bufferedFrames = 0
    do {
      for buffer in pending { try append(buffer) }
      if finishing { finish() }
    } catch { emit(.error(error.localizedDescription)) }
  }

  private func closeCurrentTask() {
    guard !closingTask else { return }
    guard task?.state == .running || task?.state == .starting else {
      emit(.error("Apple 听写提前停止接收音频，已保留草稿。"))
      return
    }
    closingTask = true
    request?.endAudio()
  }

  func finish() {
    finishing = true
    if request == nil { emit(.final(prefix)) }
    else { closeCurrentTask() }
  }

  func cancel() {
    generation += 1
    task?.cancel()
    task = nil
    request = nil
    buffered = []
  }
}
