// Modified from Stardive's App/AudioInputMonitor.swift: messages in Arabic, and the classic interruption notification so it also builds with Xcode 26.
import AVFoundation

/// One monitor per session. A stopped engine can leave a perfectly healthy speech
/// connection open, so network failures alone can't tell us when the mic is gone.
@MainActor
final class AudioInputMonitor {
    private let center: NotificationCenter
    private var observers: [NSObjectProtocol] = []
    private let pause: () -> Void
    private let resume: () async throws -> Void
    private let fail: (String) -> Void
    private var restart: Task<Void, Never>?
    private var interrupted = false
    private var lastCount = 0
    private var lastBuffer = ContinuousClock.now
    private var retried = false
    private(set) var paused = false

    init(center: NotificationCenter = .default, engine: @escaping () -> AVAudioEngine?,
         pause: @escaping () -> Void, resume: @escaping () async throws -> Void,
         fail: @escaping (String) -> Void) {
        self.center = center
        self.pause = pause
        self.resume = resume
        self.fail = fail
        observe(AVAudioSession.interruptionNotification) { monitor, notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
            switch AVAudioSession.InterruptionType(rawValue: raw) {
            case .began: monitor.interruptionBegan()
            case .ended:
                let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                monitor.interruptionEnded(resume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
            default: break
            }
        }
        observe(AVAudioSession.routeChangeNotification) { monitor, notification in
            guard let raw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            switch AVAudioSession.RouteChangeReason(rawValue: raw) {
            case .newDeviceAvailable, .oldDeviceUnavailable, .routeConfigurationChange, .noSuitableRouteForCategory:
                monitor.recover()
            default: break
            }
        }
        observe(.AVAudioEngineConfigurationChange) { monitor, notification in
            guard let current = engine(), notification.object as? AVAudioEngine === current else { return }
            monitor.recover()
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { monitor, _ in monitor.recover() }
    }

    func interruptionBegan() {
        guard !interrupted, !observers.isEmpty else { return }
        interrupted = true
        suspend()
    }

    func interruptionEnded(resume: Bool) {
        guard interrupted, !observers.isEmpty else { return }
        interrupted = false
        if resume {
            recover()
        } else {
            failed("انقطع المايك. اضغط تشغيل مرة ثانية.")
        }
    }

    private func observe(_ name: Notification.Name, _ handle: @escaping (AudioInputMonitor, Notification) -> Void) {
        observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
            // Never tear down the engine on its internal notification thread.
            DispatchQueue.main.async {
                guard let self, !self.observers.isEmpty else { return }
                handle(self, note)
            }
        })
    }

    func check(buffers: Int, now: ContinuousClock.Instant = .now) {
        guard !paused, !observers.isEmpty else { return }
        if buffers != lastCount {
            lastCount = buffers
            lastBuffer = now
            retried = false
        } else if now - lastBuffer >= .seconds(2) {
            if retried {
                failed("المايك ما يعطي صوت. اضغط تشغيل مرة ثانية.")
            } else {
                retried = true
                recover()
            }
        }
    }

    private func suspend() {
        restart?.cancel()
        restart = nil
        paused = true
        pause()
    }

    private func recover() {
        guard !interrupted, restart == nil else { return }
        if !paused { suspend() }
        restart = Task { [weak self] in
            // A single route switch often posts several engine and session notifications.
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !Task.isCancelled else { return }
            do {
                try await resume()
                guard !Task.isCancelled else { return }
                lastBuffer = .now
                paused = false
                restart = nil
            } catch {
                guard !Task.isCancelled else { return }
                failed("ما قدرت أرجع المايك. \(error.localizedDescription)")
            }
        }
    }

    private func failed(_ message: String) {
        stop()
        fail(message)
    }

    func stop() {
        observers.forEach(center.removeObserver)
        observers.removeAll()
        restart?.cancel()
        restart = nil
    }
}
