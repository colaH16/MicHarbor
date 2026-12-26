import Foundation

/// The engine and HAL each hold a reference until their own callbacks have stopped.
/// A stopped feed cannot be reused, including after a fast unplug/replug.
final class PreviewFeed {
    let queue = mhCreate()!
    var active: Bool { !mhMonitorStopped(queue) }
    func gain(_ value: Float) { mhMonitorGain(queue, value) }
    func push(_ output: [Float]) {
        if active { mhPush(queue, output, Int32(output.count), 48000) }
    }
    func flush() { mhMonitorFlush(queue) }
    func stop() { mhMonitorStop(queue) }
    deinit { mhDestroy(queue) }
}

/// Discovery and AUHAL startup/teardown must never block the sender or UI.
final class PreviewOutput {
    private let io = DispatchQueue(label: "MicHarbor.output")
    private var player: PreviewPlayer?
    private var scan: DispatchSourceTimer?

    func watch(_ notify: @escaping ([PreviewDevice]) -> Void) {
        hide()
        let timer = DispatchSource.makeTimerSource(queue: io)
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.setEventHandler {
            let outputs = (try? PreviewDevice.available()) ?? []
            DispatchQueue.main.async { notify(outputs) }
        }
        scan = timer
        timer.resume()
    }

    func hide() {
        scan?.cancel()
        scan = nil
    }

    func start(_ device: PreviewDevice, feed: PreviewFeed, completion: @escaping (Error?) -> Void) {
        io.async { [self] in
            guard feed.active else { return }
            do {
                player = try PreviewPlayer(device: device, feed: feed)
                DispatchQueue.main.async { completion(nil) }
            } catch {
                DispatchQueue.main.async { completion(error) }
            }
        }
    }

    func stop() { io.async { self.player = nil } }
}
