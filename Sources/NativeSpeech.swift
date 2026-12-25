import Foundation
import AVFoundation
import Speech
import WebKit

/// Native microphone + speech recognition for the web UI.
///
/// Compared with Safari's webkitSpeechRecognition this owns the AVAudioSession:
/// while the learner speaks the session is `.playAndRecord` with Bluetooth (HFP)
/// allowed, so a connected headset is used for both input and output; when no
/// headset is present the output is explicitly overridden to the speaker.
/// As soon as capture ends the session returns to `.playback`, which puts a
/// Bluetooth headset back into high quality (A2DP) for Mia's spoken reply.
final class NativeSpeech: NSObject, SFSpeechRecognizerDelegate {
    private weak var webView: WKWebView?
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var active = false
    private var tapInstalled = false
    private var lastText = ""
    private var stopTimer: DispatchWorkItem?

    static func configurePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    func attach(webView: WKWebView) {
        self.webView = webView
    }

    private func emit(_ type: String, _ extra: [String: Any] = [:]) {
        var payload = extra
        payload["type"] = type
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let json = String(data: data, encoding: .utf8) else { return }
        let script = "window.__miaNativeSpeechEvent && window.__miaNativeSpeechEvent(\(json));"
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    func start(lang: String, continuous: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.beginAfterAuthorization()
        }
    }

    private func beginAfterAuthorization() {
        cleanup(restorePlayback: false, notify: false)
        let group = DispatchGroup()
        if SFSpeechRecognizer.authorizationStatus() != .authorized {
            group.enter()
            SFSpeechRecognizer.requestAuthorization { _ in group.leave() }
        }
        if AVAudioSession.sharedInstance().recordPermission != .granted {
            group.enter()
            AVAudioSession.sharedInstance().requestRecordPermission { _ in group.leave() }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            guard SFSpeechRecognizer.authorizationStatus() == .authorized,
                  AVAudioSession.sharedInstance().recordPermission == .granted else {
                self.emit("error", ["error": "not-allowed"])
                self.emit("end")
                return
            }
            self.beginCapture()
        }
    }

    private func beginCapture() {
        lastText = ""
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            try session.setActive(true)
        } catch {
            emit("error", ["error": "audio-capture", "message": error.localizedDescription])
            emit("end")
            return
        }

        let externalPorts: [AVAudioSession.Port] = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headphones, .airPlay]
        let hasExternalOutput = session.currentRoute.outputs.contains { externalPorts.contains($0.portType) }
        if !hasExternalOutput {
            try? session.overrideOutputAudioPort(.speaker)
        }

        guard let recognizer = recognizer, recognizer.isAvailable else {
            emit("error", ["error": "network"])
            emit("end")
            restorePlaybackSession()
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        self.request = request

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            cleanup(restorePlayback: true, notify: false)
            emit("error", ["error": "audio-capture"])
            emit("end")
            return
        }
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
            request?.append(buffer)
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            cleanup(restorePlayback: true, notify: false)
            emit("error", ["error": "audio-capture", "message": error.localizedDescription])
            emit("end")
            return
        }
        active = true

        emit("start")
        emit("audiostart")

        self.task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, self.active else { return }
                if let result = result {
                    let text = result.bestTranscription.formattedString
                    self.lastText = text
                    let isFinal = result.isFinal
                    self.emit("result", ["text": text, "isFinal": isFinal])
                    if isFinal {
                        self.finish()
                    }
                    return
                }
                if let error = error {
                    let ns = error as NSError
                    let isSilence = ns.domain == "kAFAssistantErrorDomain" && (ns.code == 1110 || ns.code == 203)
                    if isSilence {
                        self.finish()
                    } else {
                        self.finish(errorCode: self.mapError(ns))
                    }
                }
            }
        }
    }

    private func mapError(_ error: NSError) -> String {
        switch error.code {
        case 201, 202, 203, 204, 1101: return "no-speech"
        case 216, 301, 1700: return "not-allowed"
        default: return "network"
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.active else { return }
            self.request?.endAudio()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.active else { return }
                self.finish()
            }
            self.stopTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: work)
        }
    }

    func abort() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.finish(errorCode: nil, silent: true)
        }
    }

    private func finish(errorCode: String? = nil, silent: Bool = false) {
        guard active || task != nil else { return }
        cleanup(restorePlayback: true, notify: !silent)
        if let code = errorCode {
            emit("error", ["error": code])
        }
        if !silent {
            emit("end")
        }
    }

    private func cleanup(restorePlayback: Bool, notify: Bool) {
        stopTimer?.cancel()
        stopTimer = nil
        active = false
        let pendingTask = task
        task = nil
        pendingTask?.cancel()
        request?.endAudio()
        request = nil
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning {
            engine.stop()
        }
        if restorePlayback {
            restorePlaybackSession()
        }
    }

    private func restorePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(true)
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }
}
