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
//   listen [--silence <seconds>] [--locale <id>] [--check]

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

final class Listener {
    let recognizer: SFSpeechRecognizer
    let engine = AVAudioEngine()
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

    func start() {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            // The input device changed (headphones in or out): tap it anew.
            self?.startEngine()
        }
        startEngine()
        begin()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        emit(["t": "ready", "onDevice": recognizer.supportsOnDeviceRecognition])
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
            guard let self else { return }
            self.lock.lock()
            let current = self.request
            self.lock.unlock()
            guard let current else { return }
            // The recognizer is handed one channel: with voice processing on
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
                current.append(buffer)
                return
            }
            single.frameLength = buffer.frameLength
            memcpy(target[0], source[0], Int(buffer.frameLength) * MemoryLayout<Float>.size)
            current.append(single)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            fail("The microphone could not start: \(error.localizedDescription)")
        }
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

var listener: Listener?

whenAuthorized {
    let found = localeId.map { SFSpeechRecognizer(locale: Locale(identifier: $0)) } ?? SFSpeechRecognizer()
    guard let recognizer = found else {
        fail("No speech recognizer for this language.")
    }
    guard recognizer.isAvailable else {
        fail("The speech recognizer is not available right now.")
    }
    let made = Listener(recognizer: recognizer)
    listener = made
    made.start()
}

Thread.detachNewThread {
    while let line = readLine() {
        let command = line.trimmingCharacters(in: .whitespacesAndNewlines)
        DispatchQueue.main.async {
            if command == "reset" { listener?.reset() }
            if command == "quit" { exit(0) }
        }
    }
    exit(0)
}

RunLoop.main.run()
