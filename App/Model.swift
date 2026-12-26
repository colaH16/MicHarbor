import SwiftUI
import ServiceManagement
import AVFoundation
import AudioToolbox

@MainActor
final class Model: ObservableObject {
    @Published private(set) var library = Library()
    @Published private(set) var meter = Meter()
    @Published private(set) var available: [InputDevice] = []
    @Published private(set) var auth = AVCaptureDevice.authorizationStatus(for: .audio)
    @Published private(set) var catalog: [Effect] = []
    @Published private(set) var busy = false
    @Published private(set) var login = SMAppService.mainApp.status
    @Published var selected: String?
    @Published var problem: String?
    @Published var editing = false
    @Published private(set) var outputs = [PreviewDevice]()
    @Published var outputID = ""
    @Published private(set) var listening = false
    @Published var volume: Float = 0.15 { didSet { feed?.gain(volume) } }
    @Published private var liveDirty: Bool?
    private var feed: PreviewFeed?
    private let playback = PreviewOutput()
    private var editingGraph: EffectChain?
    private var observer: Task<Void, Never>?
    private var closing = false
    private var locked = false
    private let engine = Engine()
    private let editor = EffectEditor()
    private let loader = DispatchQueue(label: "MicHarbor.preview", qos: .userInitiated)
    var current: Microphone? { library.devices.first { $0.id == selected } }

    init() {
        do { library = try Library.read() }
        catch {
            locked = true
            problem = "설정을 읽지 못해 입력을 중단했어요. 원래 설정 파일은 보존했어요."
        }
        selected = library.devices.first?.id
        engine.update = { [weak self] meter, inputs, auth in
            guard let self else { return }
            if self.meter != meter { self.meter = meter }
            if self.available != inputs { self.available = inputs }
            if self.auth != auth { self.auth = auth }
            if self.listening && (auth != .authorized || self.feed?.active != true) {
                self.stopListening()
            }
        }
        engine.start(library)
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor in
                    self?.stopListening()
                    self?.engine.sessionEvent(name)
                }
            }
        }
        loader.async {
            let list = Effect.catalog()
            DispatchQueue.main.async { self.catalog = list }
        }
    }

    func watchOutputs() {
        playback.watch { [weak self] outputs in
            guard let self else { return }
            if self.outputs != outputs {
                if let old = self.chosenOutput, !outputs.contains(old) {
                    self.stopListening()
                    self.outputID = ""
                }
                self.outputs = outputs
            }
        }
    }

    func hide() {
        stopListening()
        playback.hide()
    }

    private var chosenOutput: PreviewDevice? { outputs.first { $0.id == outputID } }
    var canListen: Bool {
        chosenOutput != nil && !library.muted && auth == .authorized &&
        available.contains { library.registered.contains($0.id) }
    }

    func startListening() {
        guard canListen, !listening, let device = chosenOutput else { return }
        let next = PreviewFeed()
        next.gain(volume)
        feed = next
        listening = true
        playback.start(device, feed: next) { [weak self] error in
            guard let self, self.feed === next else { return }
            guard error == nil, next.active, self.canListen, self.chosenOutput == device else {
                self.stopListening()
                self.problem = "미리듣기를 시작할 수 없어요. " + (error?.localizedDescription ?? "출력을 확인해 주세요.")
                return
            }
            self.engine.listen(next)
        }
    }

    func stopListening() {
        guard let feed else { return }
        feed.stop()
        self.feed = nil
        listening = false
        engine.listen(nil)
        playback.stop()
    }

    func retry() { engine.retry() }
    func microphoneAccess() {
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }
    func refreshLogin() { login = SMAppService.mainApp.status }
    func toggleLogin() {
        do {
            switch SMAppService.mainApp.status {
            case .enabled: try SMAppService.mainApp.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try SMAppService.mainApp.register()
            }
        } catch { problem = error.localizedDescription }
        refreshLogin()
    }
    func toggleMute() {
        var next = library
        next.muted.toggle()
        if next.muted { stopListening(); engine.configure(next) }
        commit(next)
    }

    private func commit(_ state: Library, prepared: (String, EffectChain)? = nil) {
        guard !locked else { problem = "설정 오류를 먼저 확인해 주세요."; return }
        do { try state.store() }
        catch {
            engine.useEditor(nil)
            engine.retry() // Reload the persisted graph instead of retaining live editor changes.
            problem = "저장 실패 · " + error.localizedDescription
            if state.muted && !library.muted { library.muted = true }
            return
        }
        if state.devices.isEmpty { stopListening() }
        library = state
        if let prepared, prepared.1 === editingGraph { engine.useEditor(prepared) }
        engine.configure(library, replacement: prepared)
    }

    func register(_ input: InputDevice) {
        guard !library.registered.contains(input.id), !busy, !editing else { return }
        var next = library
        next.devices.append(Microphone(id: input.id, name: input.name))
        commit(next)
        selected = input.id
    }

    func move(_ uid: String, by delta: Int) {
        guard let i = library.registered.firstIndex(of: uid), library.devices.indices.contains(i+delta) else { return }
        var next = library
        next.devices.swapAt(i, i+delta)
        commit(next)
    }

    func remove(_ uid: String) {
        guard !busy, !editing else { return }
        var next = library
        next.devices.removeAll { $0.id == uid }
        commit(next)
        if selected == uid { selected = library.devices.first?.id }
    }

    private func apply(_ mic: Microphone, ready: EffectChain? = nil) {
        guard let i = library.registered.firstIndex(of: mic.id) else { return }
        var next = library
        next.devices[i] = mic
        commit(next, prepared: ready.map { (mic.id, $0) })
    }

    // Validate a new graph without disrupting a current, known-good signal.
    func change(_ body: (inout Microphone) -> Void) {
        guard var mic = current, !busy, !editing else { return }
        let prior = mic.effects
        body(&mic)
        let needsSnapshot = mic.presets != current?.presets && mic.current != nil && mic.effects.contains { $0.state == nil }
        if prior == mic.effects && !needsSnapshot { apply(mic); return }
        let staged = mic
        prepare(staged) { [weak self] chain in
            guard let self else { return }
            do {
                var checked = staged
                if needsSnapshot, let index = checked.presets.firstIndex(where: { $0.id == checked.selected }) {
                    checked.effects = try chain.snapshot()
                    checked.presets[index].effects = checked.effects
                }
                self.apply(checked, ready: chain)
            } catch { self.problem = error.localizedDescription }
        }
    }

    private func prepare(_ mic: Microphone, completion: @escaping (EffectChain) -> Void) {
        busy = true
        loader.async {
            let result = Result { () throws -> EffectChain in
                let graph = try EffectChain(mic.effects)
                try graph.preflight()
                return graph
            }
            DispatchQueue.main.async {
                self.busy = false
                switch result {
                case .success(let graph): completion(graph)
                case .failure(let error): self.problem = "적용 실패 · 기존 구성을 유지했어요.\n" + error.localizedDescription
                }
            }
        }
    }

    func dirty(_ mic: Microphone) -> Bool { liveDirty ?? mic.dirty }

    func savePreset(as name: String? = nil) {
        guard !busy, !closing, let mic = current, name != nil || dirty(mic) else { return }
        guard let graph = editingGraph else {
            change { if let name { $0.saveAs(name) } else { $0.overwrite() } }
            return
        }
        busy = true
        engine.snapshot(graph) { [weak self] result in
            guard let self else { return }
            self.busy = false
            guard self.editingGraph === graph, var updated = self.current, updated.id == mic.id else { return }
            do {
                updated.effects = try result.get()
                if let name { updated.saveAs(name) } else { updated.overwrite() }
                self.apply(updated, ready: graph)
                self.liveDirty = self.current != updated
            } catch { self.problem = error.localizedDescription }
        }
    }

    func edit(_ item: Effect) {
        guard let mic = current, !busy, !editing else { return }
        prepare(mic) { [weak self] graph in
            guard let self, let unit = graph.unit(for: item.id) else {
                self?.problem = "이 효과를 열 수 없어요."
                return
            }
            self.editing = true
            self.editingGraph = graph
            self.engine.useEditor((mic.id, graph))
            self.engine.configure(self.library, replacement: (mic.id, graph))
            self.observeEditor(graph, item: item)
            self.editor.open(unit: unit, name: item.displayName, owner: graph,
                             nativeUI: item.manufacturer == kAudioUnitManufacturer_Apple) { [weak self] in
                self?.finishEditor(graph, uid: mic.id)
            }
        }
    }

    private func observeEditor(_ graph: EffectChain, item: Effect) {
        // At most one pending inspection, only while the editor is open. A save always
        // requests its own fresh snapshot, even between these UI updates.
        observer = Task { [weak self, engine] in
            // Only built-in effects are supported. Inspect untrusted plug-ins
            // less frequently to limit potentially slow ClassInfo calls.
            let interval: UInt64 = item.manufacturer == kAudioUnitManufacturer_Apple ? 250_000_000 : 1_000_000_000
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { return }
                let data: Data? = await withCheckedContinuation { resume in
                    engine.inspect(graph, id: item.id) { resume.resume(returning: $0) }
                }
                guard !Task.isCancelled, let self, self.editingGraph === graph,
                      var mic = self.current else { return }
                if let data, let i = mic.effects.firstIndex(where: { $0.id == item.id }) {
                    mic.effects[i].state = data
                    if self.liveDirty != mic.dirty { self.liveDirty = mic.dirty }
                }
            }
        }
    }

    private func finishEditor(_ graph: EffectChain, uid: String) {
        closing = true
        observer?.cancel()
        observer = nil
        engine.snapshot(graph) { [weak self] result in
            guard let self else { return }
            self.engine.useEditor(nil)
            self.editingGraph = nil
            self.editing = false
            self.closing = false
            self.liveDirty = nil
            // Earlier saves have completed on the same serial queue. Keep their
            // names, identities and selection when applying subsequent edits.
            guard var edited = self.current, edited.id == uid else { return }
            do {
                edited.effects = try result.get()
                self.apply(edited, ready: graph)
            } catch {
                self.problem = "편집 상태를 저장하지 못했어요. " + error.localizedDescription
                self.engine.retry()
            }
        }
    }

    func quit() {
        stopListening()
        if editing {
            editor.close()
            problem = "효과 편집을 마쳤어요. 저장 후 다시 종료해 주세요."
            return
        }
        engine.sessionEvent(NSWorkspace.sessionDidResignActiveNotification)
        NSApp.terminate(nil)
    }
}
