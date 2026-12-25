// The handsfree mod's ears: listens on the default microphone, transcribes
// with the system's speech recognizer (on the device where it can), and
// writes one JSON object per line to stdout:
//
//   {"t":"ready"}                 listening has begun
//   {"t":"partial","text":"..."}  the utterance so far
//   {"t":"final","text":"..."}    an utterance, ended by a pause
//   {"t":"error","message":"..."} it cannot go on (it exits after this)
//
// Lines on stdin: "reset" drops the utterance in progress, "quit" exits.
// A closed stdin exits too, so the helper never outlives the mod.
//
// Two recognizers: the system's SpeechAnalyzer (macOS 26 and later, in
// below, compiled in with -D ANALYZER) and, before that or with
// --classic, SFSpeechRecognizer.
//
//   listen [--silence <seconds>] [--locale <id>] [--echo-cancel] [--classic] [--check]

import AVFoundation
import Foundation
import Speech

setvbuf(stdout, nil, _IOLBF, 0)

func emit(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object),
          let line = String(data: data, encoding: .utf8) else { return }
    print(line)
    fflush(stdout)
}

func fail(_ message: String) -> Never {
    emit(["t": "error", "message": message])
    exit(1)
}

var silence: TimeInterval = 1.2
var localeId: String? = nil
var isCheck = false
var isEchoCancelled = false
var isClassic = false
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--silence":
        if let value = arguments.first.flatMap(Double.init) { silence = max(0.3, value); arguments.removeFirst() }
    case "--locale":
        if let value = arguments.first { localeId = value; arguments.removeFirst() }
    case "--check":
        isCheck = true
    case "--echo-cancel":
        isEchoCancelled = true
    case "--classic":
        isClassic = true
    default:
        break
    }
}

func speechStatusName(_ status: SFSpeechRecognizerAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "authorized"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "unknown"
    }
}

func micStatusName(_ status: AVAuthorizationStatus) -> String {
    switch status {
    case .authorized: return "authorized"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "unknown"
    }
}

if isCheck {
    let recognizer = localeId.map { SFSpeechRecognizer(locale: Locale(identifier: $0)) } ?? SFSpeechRecognizer()
    emit([
        "t": "check",
        "speech": speechStatusName(SFSpeechRecognizer.authorizationStatus()),
        "microphone": micStatusName(AVCaptureDevice.authorizationStatus(for: .audio)),
        "recognizer": recognizer != nil,
        "onDevice": recognizer?.supportsOnDeviceRecognition ?? false,
        "locale": recognizer?.locale.identifier ?? "",
    ])
    exit(0)
}

/// What turns the microphone's sound into utterances.
protocol Hearing: AnyObject {
    /// One buffer of one channel, on the audio thread.
    func feed(_ buffer: AVAudioPCMBuffer)
    /// Starts hearing; called once, on the main thread, the microphone running.
    func start()
    /// Drops the utterance in progress.
    func reset()
}

/// The default input device, tapped, one channel handed on.
final class Microphone {
    let engine = AVAudioEngine()
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    func start() {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            // The input device changed (headphones in or out): tap it anew.
            self?.startEngine()
        }
        startEngine()
    }

    func startEngine() {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        engine.stop()
        if isEchoCancelled {
            // The system's voice processing takes what the speakers play out
            // of what the microphone hears, so the mod's own voice is not
            // transcribed and the person can talk over it.
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                    enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                emit(["t": "note", "message": "Echo cancellation is not available: \(error.localizedDescription)"])
            }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            fail("No microphone input is available.")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let onBuffer = self?.onBuffer else { return }
            // A recognizer is handed one channel: with voice processing on
            // the input has several that carry the same signal, and it hears
            // nothing in a buffer of that shape.
            guard buffer.format.channelCount > 1,
                  let source = buffer.floatChannelData,
                  let mono = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate,
                      channels: 1, interleaved: false),
                  let single = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength),
                  let target = single.floatChannelData
            else {
                onBuffer(buffer)
                return
            }
            single.frameLength = buffer.frameLength
            memcpy(target[0], source[0], Int(buffer.frameLength) * MemoryLayout<Float>.size)
            onBuffer(single)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            fail("The microphone could not start: \(error.localizedDescription)")
        }
    }
}

/// SFSpeechRecognizer: one recognition task per utterance.
final class ClassicListener: Hearing {
    let recognizer: SFSpeechRecognizer
    let lock = NSLock()
    var request: SFSpeechAudioBufferRecognitionRequest?
    var task: SFSpeechRecognitionTask?
    var generation = 0
    var text = ""
    var lastChange = Date()
    var failures = 0
    var begunAt = Date()

    init(recognizer: SFSpeechRecognizer) {
        self.recognizer = recognizer
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let current = request
        lock.unlock()
        current?.append(buffer)
    }

    func start() {
        begin()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        emit(["t": "ready", "recognizer": "classic", "onDevice": recognizer.supportsOnDeviceRecognition])
    }

    func begin() {
        generation += 1
        let mine = generation
        text = ""
        begunAt = Date()
        let next = SFSpeechAudioBufferRecognitionRequest()
        next.shouldReportPartialResults = true
        next.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition {
            next.requiresOnDeviceRecognition = true
        }
        lock.lock()
        request = next
        lock.unlock()
        task = recognizer.recognitionTask(with: next) { [weak self] result, error in
            let heard = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasFailed = error != nil
            if let failure = error as NSError?, failure.domain == "kLSRErrorDomain", failure.code == 201 {
                fail("Dictation is turned off on this Mac. Turn it on in System Settings > Keyboard > Dictation, then run /handsfree on.")
            }
            DispatchQueue.main.async {
                guard let self, mine == self.generation else { return }
                if let heard, heard != self.text {
                    self.text = heard
                    self.lastChange = Date()
                    self.failures = 0
                    emit(["t": "partial", "text": heard])
                }
                if isFinal || hasFailed {
                    self.finish(hasFailed: hasFailed)
                }
            }
        }
    }

    func end() {
        generation += 1
        lock.lock()
        let current = request
        request = nil
        lock.unlock()
        current?.endAudio()
        task?.cancel()
        task = nil
    }

    func finish(hasFailed: Bool = false) {
        let heard = text.trimmingCharacters(in: .whitespacesAndNewlines)
        end()
        text = ""
        if !heard.isEmpty {
            emit(["t": "final", "text": heard])
            begin()
            return
        }
        guard hasFailed else {
            begin()
            return
        }
        // A task that ends having heard nothing (a long silence does this) is
        // started again after a breath; one that never starts gives up.
        // One that listened a while first was only a long silence.
        failures = Date().timeIntervalSince(begunAt) > 5 ? 0 : failures + 1
        if failures > 40 {
            fail("Speech recognition keeps failing to start.")
        }
        let wait = min(2.0, 0.25 * Double(failures))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.task == nil else { return }
            self.begin()
        }
    }

    func reset() {
        end()
        text = ""
        begin()
    }

    func tick() {
        if !text.isEmpty, Date().timeIntervalSince(lastChange) >= silence {
            finish()
        }
    }
}

#if ANALYZER
/// SpeechAnalyzer with a SpeechTranscriber: one analyzer per utterance.
@available(macOS 26.0, *)
final class AnalyzerListener: Hearing {
    enum Unavailable: Error, LocalizedError {
        case locale(String)
        var errorDescription: String? {
            switch self {
            case .locale(let id): return "it has no model for \(id)"
            }
        }
    }

    /// One utterance: an analyzer of its own, fed until the pause that ends it.
    final class Utterance {
        let analyzer: SpeechAnalyzer
        let input: AsyncStream<AnalyzerInput>.Continuation
        var settled = ""
        var text = ""
        var isConcluded = false

        init(analyzer: SpeechAnalyzer, input: AsyncStream<AnalyzerInput>.Continuation) {
            self.analyzer = analyzer
            self.input = input
        }
    }

    let locale: Locale
    let format: AVAudioFormat?
    let lock = NSLock()
    var feeding: AsyncStream<AnalyzerInput>.Continuation?
    var converter: AVAudioConverter?
    var noise: Float = 0.002
    var lastVoice = Date.distantPast
    var current: Utterance?
    /// Utterances whose pause has come and whose last words are settling.
    var closing: [Utterance] = []
    var lastChange = Date()
    var failures = 0
    var begunAt = Date()

    static func transcriber(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale, transcriptionOptions: [],
            reportingOptions: [.volatileResults], attributeOptions: [])
    }

    /// Finds the model for the language, fetching it once where the system
    /// has not yet, and the audio format it wants.
    static func make(locale wanted: Locale) async throws -> AnalyzerListener {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else {
            throw Unavailable.locale(wanted.identifier)
        }
        let probe = transcriber(locale)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
            emit(["t": "note", "message": "Downloading the speech model for \(locale.identifier) (once)."])
            try await request.downloadAndInstall()
        }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [probe])
        return AnalyzerListener(locale: locale, format: format)
    }

    init(locale: Locale, format: AVAudioFormat?) {
        self.locale = locale
        self.format = format
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        // How loud the buffer is, against a floor that follows the room: the
        // transcript trails the voice, so the pause is told from the sound.
        var level: Float = 0
        if let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 {
            var sum: Float = 0
            for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
            level = (sum / Float(buffer.frameLength)).squareRoot()
        }

        lock.lock()
        if level < noise * 2 {
            noise = noise * 0.98 + level * 0.02
        } else {
            noise *= 1.002
        }
        if level > max(0.006, noise * 3.5) {
            lastVoice = Date()
        }
        let current = feeding
        var changer = converter
        if let format, buffer.format != format, changer == nil || changer?.inputFormat != buffer.format {
            changer = AVAudioConverter(from: buffer.format, to: format)
            converter = changer
        }
        lock.unlock()

        guard let current else { return }
        guard let format, buffer.format != format, let changer else {
            current.yield(AnalyzerInput(buffer: buffer))
            return
        }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var isHanded = false
        var failure: NSError?
        changer.convert(to: converted, error: &failure) { _, status in
            if isHanded {
                status.pointee = .noDataNow
                return nil
            }
            isHanded = true
            status.pointee = .haveData
            return buffer
        }
        if failure == nil, converted.frameLength > 0 {
            current.yield(AnalyzerInput(buffer: converted))
        }
    }

    func start() {
        begin()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        emit(["t": "ready", "recognizer": "analyzer", "onDevice": true, "locale": locale.identifier])
    }

    func begin() {
        begunAt = Date()
        let hears = Self.transcriber(locale)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let utterance = Utterance(analyzer: SpeechAnalyzer(modules: [hears]), input: continuation)
        current = utterance
        lock.lock()
        feeding = continuation
        lock.unlock()
        Task { @MainActor [weak self] in
            var hasFailed = false
            do {
                try await utterance.analyzer.start(inputSequence: stream)
                for try await result in hears.results {
                    let piece = String(result.text.characters)
                    let heard: String
                    if result.isFinal {
                        utterance.settled += piece
                        heard = utterance.settled
                    } else {
                        heard = utterance.settled + piece
                    }
                    let shown = heard.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard shown != utterance.text else { continue }
                    utterance.text = shown
                    if let self, utterance === self.current, !utterance.isConcluded {
                        self.lastChange = Date()
                        self.failures = 0
                        if !shown.isEmpty { emit(["t": "partial", "text": shown]) }
                    }
                }
            } catch {
                // An utterance dropped by a reset ends this way by design.
                if !utterance.isConcluded, !(error is CancellationError) {
                    hasFailed = true
                    emit(["t": "note", "message": "The recognizer stopped: \(error.localizedDescription)"])
                }
            }
            guard let self else { return }
            self.conclude(utterance)
            if utterance === self.current {
                // It ended without a pause of ours: start over, slowly if it
                // keeps happening.
                self.current = nil
                self.restart(hasFailed: hasFailed)
            }
        }
    }

    /// Says the utterance once, when its analyzer has settled its last words.
    func conclude(_ utterance: Utterance) {
        closing.removeAll { $0 === utterance }
        guard !utterance.isConcluded else { return }
        utterance.isConcluded = true
        if !utterance.text.isEmpty {
            emit(["t": "final", "text": utterance.text])
        }
    }

    /// Stops feeding the utterance and lets its analyzer finish what it heard.
    func close(_ utterance: Utterance) {
        lock.lock()
        if feeding != nil, utterance === current { feeding = nil }
        lock.unlock()
        utterance.input.finish()
        closing.append(utterance)
        Task { @MainActor [weak self] in
            try? await utterance.analyzer.finalizeAndFinishThroughEndOfInput()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self?.conclude(utterance)
        }
    }

    func restart(hasFailed: Bool) {
        failures = Date().timeIntervalSince(begunAt) > 5 ? 0 : failures + 1
        if failures > 40 {
            fail("Speech recognition keeps failing to start.")
        }
        let wait = hasFailed ? min(2.0, 0.25 * Double(failures)) : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.current == nil else { return }
            self.begin()
        }
    }

    func reset() {
        // What was heard before now is dropped whole, the utterances still
        // settling included.
        for settling in closing {
            settling.isConcluded = true
            Task { await settling.analyzer.cancelAndFinishNow() }
        }
        closing = []
        if let dropped = current {
            dropped.isConcluded = true
            lock.lock()
            feeding = nil
            lock.unlock()
            dropped.input.finish()
            Task { await dropped.analyzer.cancelAndFinishNow() }
        }
        current = nil
        begin()
    }

    func tick() {
        guard let utterance = current, !utterance.text.isEmpty else { return }
        lock.lock()
        let quiet = Date().timeIntervalSince(lastVoice)
        lock.unlock()
        let unchanged = Date().timeIntervalSince(lastChange)
        // The pause: no voice for the time asked and the words settled, or
        // the words unchanged for long in a room too loud to tell.
        guard (quiet >= silence && unchanged >= 0.4) || unchanged >= max(4, silence * 3) else { return }
        close(utterance)
        current = nil
        begin()
    }
}
#endif

func whenAuthorized(_ run: @escaping () -> Void) {
    SFSpeechRecognizer.requestAuthorization { status in
        guard status == .authorized else {
            fail("Speech recognition is \(speechStatusName(status)). Allow it for your terminal in System Settings > Privacy & Security > Speech Recognition.")
        }
        AVCaptureDevice.requestAccess(for: .audio) { isGranted in
            guard isGranted else {
                fail("The microphone is not allowed. Allow it for your terminal in System Settings > Privacy & Security > Microphone.")
            }
            DispatchQueue.main.async(execute: run)
        }
    }
}

let microphone = Microphone()
var hearing: Hearing?

func listen(with made: Hearing) {
    hearing = made
    microphone.onBuffer = { [weak made] buffer in made?.feed(buffer) }
    microphone.start()
    made.start()
}

func listenClassic() {
    let found = localeId.map { SFSpeechRecognizer(locale: Locale(identifier: $0)) } ?? SFSpeechRecognizer()
    guard let recognizer = found else {
        fail("No speech recognizer for this language.")
    }
    guard recognizer.isAvailable else {
        fail("The speech recognizer is not available right now.")
    }
    listen(with: ClassicListener(recognizer: recognizer))
}

whenAuthorized {
    #if ANALYZER
    if #available(macOS 26.0, *), !isClassic {
        let wanted = localeId.map { Locale(identifier: $0) } ?? Locale.current
        Task { @MainActor in
            do {
                listen(with: try await AnalyzerListener.make(locale: wanted))
            } catch {
                emit(["t": "note", "message": "The newer recognizer is not available (\(error.localizedDescription)); using the classic one."])
                listenClassic()
            }
        }
        return
    }
    #endif
    listenClassic()
}

Thread.detachNewThread {
    while let line = readLine() {
        let command = line.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async {
            if command == "reset" { hearing?.reset() }
            if command == "quit" { exit(0) }
        }
    }
    exit(0)
}

RunLoop.main.run()
