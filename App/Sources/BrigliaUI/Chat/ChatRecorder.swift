import AppKit
import AVFoundation
import Darwin

@MainActor
protocol ChatRecorder: AnyObject {
    func permission(_ reply: @escaping @MainActor (Bool) -> Void)
    func start(_ file: URL, interrupted: @escaping @MainActor () -> Void) throws
    func sample() -> (seconds: Int, level: Double, running: Bool)
    func stop()
}

@MainActor
final class Microphone: NSObject, ChatRecorder {
    private var recorder: AVAudioRecorder?
    private var lastTime = 0.0
    private var lastProgress = Date()
    private var interrupted: (@MainActor () -> Void)?

    func permission(_ reply: @escaping @MainActor (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { reply(granted) }
        }
    }

    func start(_ file: URL, interrupted: @escaping @MainActor () -> Void) throws {
        let input = try AVAudioRecorder(url: file, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000
        ])
        input.isMeteringEnabled = true
        guard input.prepareToRecord(), chmod(file.path, 0o600) == 0, input.record() else {
            input.stop()
            throw CocoaError(.fileWriteUnknown)
        }
        recorder = input
        lastTime = 0
        lastProgress = Date()
        self.interrupted = interrupted
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleeping(_:)),
            name: NSWorkspace.willSleepNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(deviceGone(_:)),
            name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
    }

    @objc private func sleeping(_ note: Notification) { interrupted?() }

    @objc private nonisolated func deviceGone(_ note: Notification) {
        guard let device = note.object as? AVCaptureDevice, device.hasMediaType(.audio) else { return }
        Task { @MainActor [weak self] in self?.interrupted?() }
    }

    func sample() -> (seconds: Int, level: Double, running: Bool) {
        guard let recorder else { return (0, 0, false) }
        recorder.updateMeters()
        // Some input interruptions leave isRecording set but stop the audio clock.
        let time = recorder.currentTime
        if time > lastTime {
            lastTime = time
            lastProgress = Date()
        }
        return (Int(lastTime), max(0, min(1, 1 + Double(recorder.averagePower(forChannel: 0)) / 60)),
                recorder.isRecording && Date().timeIntervalSince(lastProgress) < 2)
    }

    func stop() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        interrupted = nil
        recorder?.stop()
        recorder = nil
    }
}
