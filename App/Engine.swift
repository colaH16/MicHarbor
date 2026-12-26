import Foundation
import AVFoundation
import AppKit

struct Meter: Equatable {
    var message = "장치 확인 중"
    var sending = false
    var active: String?
    var before: Float = 0
    var after: Float = 0
    var dropped: UInt64 = 0
}

private final class Capture {
    let queue = mhCreate()!
    var tap: InputTap?
    let device: InputDevice
    let started = ProcessInfo.processInfo.systemUptime

    init(_ device: InputDevice) throws {
        self.device = device
        let ring = queue
        tap = try InputTap(device: device) { pointer, frames, rate in
            mhPush(ring, pointer, Int32(frames), rate)
        }
        try tap?.start()
    }

    deinit {
        tap?.stop()
        tap = nil
        mhDestroy(queue)
    }
}

// Owns the data path on a serial audio worker, never the HAL's render callback.
// Device discovery and preparation of replacement effects use separate queues.
final class Engine {
    private let work = DispatchQueue(label: "MicHarbor.process", qos: .userInteractive)
    private let probe = DispatchQueue(label: "MicHarbor.devices", qos: .userInitiated)
    private let prepare = DispatchQueue(label: "MicHarbor.effects", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var monitor: DispatchSourceTimer?
    private var library = Library()
    private var session = SessionGate()
    private var resigned = false
    private var nextTick = 0.0
    private var failedInput: String?
    private var link: Link?
    private var authenticated = false
    private var key = UUID()
    private var devices = [InputDevice]()
    private var selection = Selection()
    private var tap: Capture?
    private var backoff = Backoff()
    private var chainReadyAt = 0.0
    private var chain: EffectChain?
    private var editorGraph: (String, EffectChain)?
    private var preview: PreviewFeed?
    private var revision: UInt64 = 0
    private var building = false
    private var recovery = Recovery()
    private var failure: String?
    private var permission: AVAuthorizationStatus = .notDetermined
    private var connection = "장치 확인 중"
    private var meter = Meter()
    private var input = [Float](repeating: 0, count: 480)
    private var output = [Float](repeating: 0, count: 480)
    private var lastPublish = 0.0
    private var lastGood = 0.0
    private var probeAt = 0.0
    private var lastFrame = 0.0
    var update: ((Meter, [InputDevice], AVAuthorizationStatus) -> Void)?

    func start(_ state: Library) {
        work.async { [self] in
            library = state
            session.foreground = Self.onConsole()
            let tick = DispatchSource.makeTimerSource(queue: work)
            tick.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            tick.setEventHandler { [weak self] in autoreleasepool { self?.tick() } }
            timer = tick
            tick.resume()
        }
        let check = DispatchSource.makeTimerSource(queue: probe)
        check.schedule(deadline: .now(), repeating: .milliseconds(200), leeway: .milliseconds(25))
        var lastScan = -10.0
        var inputs = [InputDevice]()
        check.setEventHandler { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now-lastScan >= 0.75 {
                if let fresh = try? InputDevice.available() { inputs = fresh }
                lastScan = now
            }
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            let result = Result { try Link.discover() }
            let fresh = inputs
            self.work.async {
                let current = try? result.get()
                if current != self.link {
                    self.reset()
                    self.link = current
                }
                self.session.foreground = !self.resigned && Self.onConsole()
                self.probeAt = ProcessInfo.processInfo.systemUptime
                self.permission = auth
                self.devices = fresh
                switch result {
                case .success: self.connection = "수신 앱 대기 중"
                case .failure(let error): self.connection = error.localizedDescription
                }
                self.manage()
                self.publish()
            }
        }
        monitor = check
        check.resume()
    }

    func listen(_ feed: PreviewFeed?) {
        work.async { [self] in
            preview = feed
            manage()
            publish()
        }
    }

    func useEditor(_ graph: (String, EffectChain)?) {
        work.async { self.editorGraph = graph }
    }

    func inspect(_ graph: EffectChain, id: UUID, completion: @escaping (Data?) -> Void) {
        work.async {
            let state = try? graph.editorState(id)
            DispatchQueue.main.async { completion(state) }
        }
    }

    func snapshot(_ graph: EffectChain, completion: @escaping (Result<[Effect], Error>) -> Void) {
        work.async {
            let result = Result { try graph.snapshot() }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func onConsole() -> Bool {
        guard let entry = CGSessionCopyCurrentDictionary() as? [String: Any],
              let uid = entry[kCGSessionUserIDKey as String] as? NSNumber,
              uid.uint32Value == getuid() else { return false }
        return entry[kCGSessionOnConsoleKey as String] as? Bool == true
    }

    func sessionEvent(_ name: Notification.Name) {
        work.async { [self] in
            switch name {
            case NSWorkspace.sessionDidResignActiveNotification: resigned = true
            case NSWorkspace.sessionDidBecomeActiveNotification: resigned = false
            case NSWorkspace.willSleepNotification: session.awake = false
            case NSWorkspace.didWakeNotification: session.awake = true
            default: return
            }
            session.foreground = !resigned && Self.onConsole()
            // Never attach using stale demand from a previous session.
            probeAt = 0
            reset()
            manage()
        }
    }

    func configure(_ state: Library, replacement: (String, EffectChain)? = nil) {
        work.async { [self] in
            let id = tap?.device.id ?? failedInput
            let old = library.devices.first { $0.id == id }
            library = state
            let new = library.devices.first { $0.id == id }
            // Persisting the live graph must not restart it or drain the sender.
            let replacing = id != nil && replacement?.0 == id
            let alreadyLive = replacing && chain != nil && replacement?.1 === chain
            if !alreadyLive && (old?.effects != new?.effects || replacing) {
                invalidate()
                if let replacement, replacement.0 == tap?.device.id, new != nil {
                    do { try replacement.1.resetHistory() }
                    catch { fail(error, temporary: false); publish(); return }
                    chain = replacement.1
                    chainReadyAt = ProcessInfo.processInfo.systemUptime
                }
            }
            manage()
            publish()
        }
    }

    func retry() {
        work.async { self.backoff = Backoff(); self.reset(); self.manage() }
    }

    private func invalidate() {
        preview?.flush()
        revision &+= 1
        building = false
        chain = nil
        failure = nil
        recovery = Recovery()
        meter = Meter()
        lastFrame = 0
        failedInput = nil
        nextTick = 0
        lastGood = 0
        if authenticated { try? link?.send(key: key) }
    }

    private func reset() {
        invalidate()
        tap = nil
        authenticated = false
        key = UUID()
    }

    private func idle(_ text: String) {
        if tap != nil || chain != nil || building || authenticated { reset() }
        meter.message = text
    }

    private func fail(_ error: Error, temporary: Bool) {
        preview?.flush()
        chain = nil
        lastFrame = 0
        if authenticated { try? link?.send(key: key) }
        lastGood = 0
        recovery.failure(now: ProcessInfo.processInfo.systemUptime, transient: temporary)
        if recovery.exhausted {
            failedInput = tap?.device.id
            tap = nil
            authenticated = false
            key = UUID()
        }
        failure = error.localizedDescription
        meter = Meter(message: recovery.exhausted ? "처리 중지 · \(failure!)" : "재시도 \(recovery.attempts)/3 · \(failure!)")
    }

    private func manage() {
        let now = ProcessInfo.processInfo.systemUptime
        guard session.permitsCapture, !library.muted else { return idle(session.permitsCapture ? "음소거" : "세션 대기 중") }
        guard let link, session.demand(external: link.running, preview: preview?.active == true,
                                       muted: library.muted) else { return idle(connection) }
        guard now-probeAt < 1 else { return idle("가상 장치 응답 대기 중") }
        guard !library.devices.isEmpty else { return idle("마이크를 등록해 주세요") }
        guard permission == .authorized else { return idle("마이크 권한 필요") }
        backoff.keepConnected(Set(devices.map(\.id)))
        if let tap {
            let noCallback = now-tap.started > 0.7 && mhAge(tap.queue)>0.55
            let noFrames = chain != nil && lastFrame == 0 && now-chainReadyAt > 1
            if noCallback || noFrames { backoff.failed(tap.device.id, now: now) }
        }
        let candidates = devices.filter { backoff.ready($0.id, now: now) }
        guard let uid = selection.update(order: library.registered, live: Set(candidates.map(\.id)), now: now),
              let device = candidates.first(where: { $0.id == uid }),
              let mic = library.devices.first(where: { $0.id == uid }) else {
            return idle("등록한 마이크 연결 대기 중")
        }
        if recovery.exhausted {
            guard let failedInput, failedInput != uid else {
                meter.message = "처리 중지 · " + (failure ?? "다시 시도해 주세요")
                return
            }
            reset()
        }
        if tap?.device != device {
            if tap != nil { reset() }
            if !authenticated {
                if recovery.exhausted || now < recovery.next { return }
                do { try link.verify() } catch { fail(error, temporary: false); return }
                do {
                    if link.running {
                        try link.send(key: key)
                        authenticated = true
                    }
                } catch { fail(error, temporary: true); return }
            }
            do {
                tap = try Capture(device)
            } catch {
                backoff.failed(uid, now: now)
                idle("입력 연결 실패 · " + error.localizedDescription)
                return
            }
        }
        if chain == nil && !building && now >= recovery.next {
            if let editorGraph, editorGraph.0 == uid, recovery.attempts == 0 {
                do { try editorGraph.1.resetHistory() }
                catch { fail(error, temporary: false); return }
                chain = editorGraph.1
                chainReadyAt = now
                return
            }
            building = true
            let generation = revision
            meter.message = "효과 준비 중"
            prepare.async { [weak self] in
                let result = Result { () throws -> EffectChain in
                    let graph = try EffectChain(mic.effects)
                    try graph.preflight()
                    return graph
                }
                guard let self else { return }
                self.work.async {
                    guard self.revision == generation else { return }
                    self.building = false
                    switch result {
                    case .success(let unit):
                        self.chain = unit
                        self.chainReadyAt = ProcessInfo.processInfo.systemUptime
                    case .failure(let error):
                        if case EffectError.audioUnit = error { self.fail(error, temporary: true) }
                        else { self.fail(error, temporary: false) }
                    }
                }
            }
        }
    }

    private func tick() {
        guard let tap, let link else { return }
        if !link.running && preview?.active != true { idle(connection); publish(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if now-probeAt > 1 { idle("가상 장치 응답 대기 중"); publish(); return }
        guard let chain else {
            // Discard samples captured during preparation or recovery.
            _ = mhPull(tap.queue, &input, 480)
            return
        }
        if lastFrame > 0 && now-lastFrame > 0.12 {
            fail(LinkError("입력 처리 지연"), temporary: true)
            return
        }
        if nextTick == 0 { nextTick = now }
        let due = min(3, 1 + Int(max(0, now-nextTick)/0.010))
        nextTick = max(nextTick + Double(due)*0.010, now-0.010)
        for _ in 0..<due {
            guard mhPull(tap.queue, &input, 480) else { nextTick = 0; return }
            lastFrame = now
            do {
                try chain.render(input, &output, frames: output.count)
                guard output.allSatisfy(\.isFinite) else { throw LinkError("효과 출력 오류") }
                guard ProcessInfo.processInfo.systemUptime-now < 0.08 else { throw LinkError("효과 처리 시간 초과") }
                if link.running { try link.send(key: key, samples: output) }
                preview?.push(output)
                if lastGood == 0 { lastGood = now }
                if now-lastGood > 1 {
                    recovery = Recovery()
                    failure = nil
                    backoff.clear(tap.device.id)
                }
                meter.sending = link.running
                meter.active = tap.device.id
                meter.message = (link.running ? "전송 중 · " : "미리듣기 중 · ") + tap.device.name
                meter.before = max(meter.before*0.85, input.reduce(Float.zero) { max($0, abs($1)) })
                meter.after = max(meter.after*0.85, output.reduce(Float.zero) { max($0, abs($1)) })
                meter.dropped = mhDropped(tap.queue)
                if now-lastPublish > 0.1 { publish() }
            } catch {
                fail(error, temporary: true)
                publish()
                return
            }
        }
    }

    private func publish() {
        lastPublish = ProcessInfo.processInfo.systemUptime
        let report = meter, inputs = devices, auth = permission, notify = update
        DispatchQueue.main.async { notify?(report, inputs, auth) }
    }
}
