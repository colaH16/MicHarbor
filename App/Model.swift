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
        }
        engine.start(library)
        for name in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in Task { @MainActor in self?.engine.sessionEvent(name) }
            }
        }
        loader.async {
            let list = Effect.catalog()
            DispatchQueue.main.async { self.catalog = list }
        }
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
        if next.muted { engine.configure(next) }
        commit(next)
    }

    private func commit(_ state: Library, prepared: (String, EffectChain)? = nil) {
        guard !locked else { problem = "설정 오류를 먼저 확인해 주세요."; return }
        do { try state.store() }
        catch {
            engine.retry() // Reload the persisted graph instead of retaining live editor changes.
            problem = "저장 실패 · " + error.localizedDescription
            if state.muted && !library.muted { library.muted = true }
            return
        }
        library = state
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

    func edit(_ item: Effect) {
        guard let mic = current, !busy, !editing else { return }
        prepare(mic) { [weak self] graph in
            guard let self, let unit = graph.unit(for: item.id) else {
                self?.problem = "이 효과를 열 수 없어요."
                return
            }
            self.editing = true
            self.engine.configure(self.library, replacement: (mic.id, graph))
            self.editor.open(unit: unit, name: item.displayName, owner: graph, nativeUI: item.manufacturer == kAudioUnitManufacturer_Apple) { [weak self] in
                guard let self else { return }
                self.engine.snapshot(graph) { result in
                    self.editing = false
                    do {
                        var edited = mic
                        edited.effects = try result.get()
                        // Replace even when the input changed while the window was open.
                        self.apply(edited)
                    } catch {
                        self.problem = "편집 상태를 저장하지 못했어요. " + error.localizedDescription
                        self.engine.retry()
                    }
                }
            }
        }
    }

    func quit() {
        if editing {
            editor.close()
            problem = "효과 편집을 마쳤어요. 저장 후 다시 종료해 주세요."
            return
        }
        engine.sessionEvent(NSWorkspace.sessionDidResignActiveNotification)
        NSApp.terminate(nil)
    }
}
