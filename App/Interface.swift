import SwiftUI
import AppKit
import Combine
import ServiceManagement
import AVFoundation
import AudioToolbox

@main
struct MicHarbor {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = StatusController()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class StatusController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = Model()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private var window: NSWindow?
    private var observation: AnyCancellable?

    private enum MenuIcon: String {
        case idle = "TideIdle", active = "TideActive", muted = "TideMuted"

        private var fallbackSymbol: String {
            switch self {
            case .idle: return "mic"
            case .active: return "mic.fill"
            case .muted: return "mic.slash.fill"
            }
        }

        @MainActor func load() -> NSImage? {
            // Resolves Name.png + Name@2x.png from Contents/Resources.
            guard let image = NSImage(named: rawValue) else {
                return NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: "MicHarbor")
            }
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            image.accessibilityDescription = "MicHarbor"
            return image
        }
    }
    private var shownIcon: MenuIcon?

    func applicationDidFinishLaunching(_ notification: Notification) {
        item.button?.target = self
        item.button?.action = #selector(show)
        observation = model.$library.combineLatest(model.$meter).sink { [weak self] library, meter in
            guard let self, let button = self.item.button else { return }
            if button.toolTip != meter.message { button.toolTip = meter.message }

            let icon: MenuIcon = library.muted ? .muted : (meter.active == nil ? .idle : .active)
            if self.shownIcon != icon {
                self.shownIcon = icon
                button.image = icon.load()
            }
        }
        if model.library.devices.isEmpty || model.problem != nil { show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    func windowWillClose(_ notification: Notification) { model.hide() }

    @objc private func show() {
        if window == nil {
            let panel = NSWindow(contentViewController: NSHostingController(rootView: Dashboard(model: model)))
            panel.delegate = self
            panel.title = "MicHarbor"
            panel.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            panel.titlebarAppearsTransparent = true
            panel.isReleasedWhenClosed = false
            panel.setContentSize(NSSize(width: 740, height: 600))
            panel.center()
            window = panel
        }
        model.watchOutputs()
        model.refreshLogin()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct Level: View {
    let label: String
    let peak: Float
    var body: some View {
        let db = 20 * log10(max(peak, 0.0001))
        HStack(spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(db >= -1 ? Color.orange : Color.mint)
                        .frame(width: geo.size.width * CGFloat(min(1, max(0, (db + 60) / 60))))
                }
            }.frame(height: 6)
            Text(db <= -80 ? "— dB" : String(format: "%.0f dB", db))
                .font(.caption.monospacedDigit()).frame(width: 48, alignment: .trailing)
        }.help("피크 레벨 · 0 dBFS는 최대치예요. 소리가 작을수록 더 큰 음수로 표시돼요.")
    }
}

struct Dashboard: View {
    private let appIcon: NSImage = NSApp.applicationIconImage
    @ObservedObject var model: Model
    @State private var presetName = ""
    @State private var saving = false
    @State private var deleting: Microphone?
    @State private var deletePreset = false
    private var disabled: Bool { model.busy || model.editing }
    private var choices: [InputDevice] { model.available.filter { !model.library.registered.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: appIcon).resizable().interpolation(.high)
                    .frame(width: 40, height: 40).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("MicHarbor").font(.title2.bold())
                    Text(model.meter.message).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("다시 시도") { model.retry() }
                Button { model.toggleMute() } label: {
                    Label(model.library.muted ? "음소거 해제" : "음소거",
                          systemImage: model.library.muted ? "mic.slash.fill" : "mic.fill")
                }.buttonStyle(.borderedProminent).tint(model.library.muted ? .orange : .teal)
            }.padding(.horizontal, 20).padding(.bottom, 16)
            HStack(spacing: 24) {
                Level(label: "입력", peak: model.meter.before)
                Level(label: "처리 후", peak: model.meter.after)
            }.padding(.horizontal, 22).padding(.bottom, 15)
            Divider()
            previewBar
            Divider()
            HStack(spacing: 0) {
                inputs.frame(width: 244).disabled(disabled)
                Divider()
                if let mic = model.current {
                    effects(mic).id(mic.id)
                } else {
                    ContentUnavailableView("마이크를 등록하세요", systemImage: "mic.badge.plus",
                        description: Text("왼쪽에서 입력을 추가하고 Discord나 OBS에서\n입력 장치로 MicHarbor를 선택하세요."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                Toggle("로그인 시 실행", isOn: Binding(get: { model.login == .enabled }, set: { _ in model.toggleLogin() }))
                    .toggleStyle(.checkbox)
                if model.login == .requiresApproval {
                    Button("시스템 설정에서 승인") { SMAppService.openSystemSettingsLoginItems() }
                }
                Spacer()
                Text("0.1.0 (4)").foregroundStyle(.secondary)
                Button("종료") { model.quit() }
            }.controlSize(.small).padding(14)
        }
        .frame(minWidth: 700, minHeight: 510)
        .alert("MicHarbor", isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {
            Button("확인") { model.problem = nil }
        } message: { Text(model.problem ?? "") }
        .alert("새 프리셋", isPresented: $saving) {
            TextField("이름", text: $presetName)
            Button("취소", role: .cancel) {}
            Button("저장") { model.savePreset(as: presetName) }
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("등록을 해제할까요?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { mic in
            Button("취소", role: .cancel) {}
            Button("등록 해제", role: .destructive) { model.remove(mic.id) }
        } message: { mic in Text("\(mic.name)의 저장된 프리셋과 편집 내용도 삭제됩니다.") }
        .alert("이 프리셋을 삭제할까요?", isPresented: $deletePreset) {
            Button("취소", role: .cancel) {}
            Button("삭제", role: .destructive) { model.change { $0.deleteCurrent() } }
        }
    }

    private var inputs: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("입력 우선순위").font(.headline)
                Spacer()
                Menu {
                    if choices.isEmpty { Text("추가할 마이크가 없어요") }
                    ForEach(choices) { item in Button(item.name) { model.register(item) } }
                } label: { Image(systemName: "plus") }.fixedSize().help("마이크 등록")
            }
            ScrollView {
                ForEach(Array(model.library.devices.enumerated()), id: \.element.id) { index, mic in
                    HStack(spacing: 7) {
                        Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mic.name).lineLimit(2)
                            let live = model.meter.active == mic.id
                            Text(live ? (model.meter.sending ? "● 송출 중" : "● 미리듣기 중") : model.available.contains(where: { $0.id == mic.id }) ? "연결됨" : "연결 안 됨")
                                .foregroundStyle(live ? Color.teal : Color.secondary).font(.caption)
                        }
                        Spacer()
                        Menu {
                            Button("위로") { model.move(mic.id, by: -1) }.disabled(index == 0)
                            Button("아래로") { model.move(mic.id, by: 1) }.disabled(index+1 == model.library.devices.count)
                            Divider()
                            Button("등록 해제…") { deleting = mic }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    }.padding(10).background(model.selected == mic.id ? Color.teal.opacity(0.14) : .clear,
                                            in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle()).onTapGesture { model.selected = mic.id }
                }
            }
            if model.auth != .authorized {
                Button(model.auth == .notDetermined ? "마이크 접근 허용…" : "마이크 권한 설정…") { model.microphoneAccess() }
            }
            Text("연결된 마이크 중 가장 위에 있는 장치를 사용합니다. 프리셋과 마지막 선택은 마이크별로 저장됩니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(16).background(.quaternary.opacity(0.45))
    }

    private var previewBar: some View {
        HStack(spacing: 12) {
            Button {
                if model.listening { model.stopListening() } else { model.startListening() }
            } label: {
                Label(model.listening ? "듣기 중단" : "미리듣기",
                      systemImage: model.listening ? "stop.fill" : "headphones")
            }
            .buttonStyle(.borderedProminent).tint(model.listening ? .orange : .teal)
            .disabled(!model.listening && !model.canListen)
            Picker("미리듣기 출력", selection: $model.outputID) {
                Text("출력 장치 선택").tag("")
                ForEach(model.outputs) { Text($0.name).tag($0.id) }
            }.labelsHidden().disabled(model.listening)
            Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
            Slider(value: $model.volume, in: 0...1).frame(width: 100)
                .accessibilityLabel("미리듣기 음량").help("송출 음량은 바뀌지 않아요.")
            Text(model.volume, format: .percent.precision(.fractionLength(0)))
                .font(.caption.monospacedDigit()).frame(width: 36)
            Text("헤드폰 사용 권장").font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 20).padding(.vertical, 10)
    }

    private func effects(_ mic: Microphone) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(mic.name).font(.headline).lineLimit(1)
            HStack {
                Menu {
                    ForEach(mic.presets) { preset in
                        Button(preset.name) { model.change { $0.load(preset) } }
                    }
                    Menu("다른 마이크에서 불러오기") {
                        let sources = model.library.devices.filter { $0.id != mic.id && !$0.presets.isEmpty }
                        if sources.isEmpty { Text("가져올 프리셋이 없어요") }
                        ForEach(sources) { source in
                            Menu(source.name) {
                                ForEach(source.presets) { preset in
                                    Button(preset.name) { model.change { $0.saveAs(preset.name, source: preset.effects) } }
                                }
                            }
                        }
                    }
                    Divider()
                    Button("선택한 프리셋 삭제…") { deletePreset = true }.disabled(mic.current == nil)
                } label: { Text((mic.current?.name ?? "현재 구성") + (model.dirty(mic) ? " •" : "")) }
                    .disabled(disabled)
                Button("새로 저장…") { presetName = ""; saving = true }.disabled(model.busy)
                Button("덮어쓰기") { model.savePreset() }
                    .disabled(model.busy || !model.dirty(mic))
            }
            Divider()
            ScrollView {
                VStack(spacing: 7) {
                    ForEach(Array(mic.effects.enumerated()), id: \.element.id) { index, effect in
                        row(effect, index, mic).disabled(disabled)
                    }
                }
            }
            if !mic.effects.contains(where: \.isLimiter) {
                HStack {
                    Text("큰 소리가 걱정되면 리미터를 사용하세요.").font(.caption)
                    Spacer()
                    Button("끝에 추가") { model.change { $0.effects.append(Effect.defaults[2]) } }.disabled(disabled)
                }
            }
            Menu("효과 추가") {
                ForEach(model.catalog) { effect in
                    Button(effect.name) {
                        model.change { mic in
                            var copy = effect
                            copy.id = UUID()
                            mic.effects.append(copy)
                        }
                    }
                }
            }.fixedSize().disabled(disabled)
            Text("Apple 내장 AU를 공식 지원합니다. 외부 AU는 마이크 소리를 처리할 수 있어요. 신뢰하는 효과만 선택하세요.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ effect: Effect, _ i: Int, _ mic: Microphone) -> some View {
        HStack {
            Toggle("", isOn: Binding(get: { effect.enabled }, set: { value in model.change { $0.effects[i].enabled = value } }))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(.teal)
            Text(effect.displayName).lineLimit(1)
            Spacer()
            Button { model.edit(effect) } label: { Image(systemName: "slider.horizontal.3") }.help("효과 편집")
            Menu {
                Button("위로") { model.change { $0.effects.swapAt(i, i-1) } }.disabled(i == 0)
                Button("아래로") { model.change { $0.effects.swapAt(i, i+1) } }.disabled(i+1 == mic.effects.count)
                Divider()
                Button("삭제") { model.change { $0.effects.remove(at: i) } }
            } label: { Image(systemName: "ellipsis") }.fixedSize().help("순서 변경 또는 삭제")
        }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
    }
}
