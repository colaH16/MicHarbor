import Foundation
import AudioToolbox

@main
enum Tests {
    static func main() throws {
        // AC-007. Waking must not resume an inactive user's capture.
        var gate = SessionGate()
        precondition(!gate.permitsCapture)
        gate.foreground = true
        precondition(gate.permitsCapture)
        gate.awake = false
        gate.foreground = false
        gate.awake = true
        precondition(!gate.permitsCapture)
        gate.foreground = true
        gate.awake = false
        precondition(!gate.permitsCapture)
        // AC-001, AC-010
        var selection = Selection()
        let mics = ["usb", "backup", "third"]
        func choose(_ live: Set<String>, _ at: Double) -> String? {
            selection.update(order: mics, live: live, now: at)
        }
        precondition(choose(["internal"], 0) == nil)
        precondition(choose(Set(mics), 1) == "usb")
        precondition(choose(["backup","third"], 2) == "backup")
        precondition(choose(["third"], 3) == "third")
        precondition(choose(Set(mics), 4) == "third")
        precondition(choose(Set(mics), 5) == "usb")
        precondition(choose([], 6) == nil)
        precondition(choose(["usb"], 7) == "usb")
        var backoff = Backoff()
        backoff.failed("usb", now: 0)
        precondition(!backoff.ready("usb", now: 1) && backoff.ready("backup", now: 1))
        backoff.failed("usb", now: 2)
        precondition(!backoff.ready("usb", now: 5) && backoff.ready("usb", now: 6))
        backoff.keepConnected(["backup"])
        precondition(backoff.ready("usb", now: 5))
        // AC-020, AC-023
        var recovery = Recovery()
        for i in 1...3 {
            recovery.failure(now: Double(i), transient: true)
            precondition(recovery.attempts == i && !recovery.exhausted)
        }
        recovery.failure(now: 4, transient: true)
        precondition(recovery.exhausted)
        recovery = Recovery()
        recovery.failure(now: 0, transient: false)
        precondition(recovery.exhausted && recovery.attempts == 0)

        gate = SessionGate()
        precondition(!gate.demand(external: false, preview: true, muted: false))
        gate.foreground = true
        for external in [false, true] {
            for preview in [false, true] {
                precondition(gate.demand(external: external, preview: preview, muted: false) == (external || preview))
                precondition(!gate.demand(external: external, preview: preview, muted: true))
            }
        }
        gate.awake = false
        precondition(!gate.demand(external: true, preview: true, muted: false))
        // AC-007, AC-017, AC-019, AC-026, AC-027
        var a = Microphone(id: "one", name: "Microphone")
        precondition(a.effects.map(\.subtype) == [0x766f6973,0x6d636d70,0x6c6d7472])
        precondition(a.effects.allSatisfy(\.enabled))
        a.effects[1].state = Data([3,4,5])
        a.effects[1].enabled = false
        a.saveAs("Call")
        let p = a.presets[0]
        var b = Microphone(id: "two", name: "Microphone")
        b.saveAs("Call")
        b.saveAs(p.name, source: p.effects)
        precondition(b.presets.count == 2 && b.current?.name == "Call (2)")
        precondition(p.id != b.selected && p.effects[0].id != b.effects[0].id)
        precondition(b.effects[1].state == a.effects[1].state)
        b.effects.removeLast()
        b.effects.swapAt(0,1)
        precondition(b.dirty && !a.dirty)
        b.saveAs("No limiter")
        let library = Library(devices: [a,b], muted: true)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = folder.appendingPathComponent("Config.plist")
        defer { try? FileManager.default.removeItem(at: folder) }
        try library.store(url)
        let read = try Library.read(url)
        precondition(library == read && read.muted)
        precondition(!read.devices[1].effects.contains(where: \.isLimiter))
        b.deleteCurrent()
        precondition(a.current == p && b.current == nil)
        print("PASS input selection, retry, mute, presets, limiter and disk round-trip")
        if CommandLine.arguments.contains("--apple-au") { try audio() }
    }

    static func audio() throws {
        // AC-005, AC-009, AC-017, AC-019, AC-023, AC-024. Synthetic input only.
        // A signal heard in preview must not leak through an open delay effect
        // when an external receiver starts. Confirm the test has a real tail.
        let delay = Effect(subtype: kAudioUnitSubType_Delay, manufacturer: kAudioUnitManufacturer_Apple, name: "Delay")
        let delayed = try EffectChain([delay])
        let unit = delayed.unit(for: delay.id)!
        precondition(AudioUnitSetParameter(unit, kDelayParam_WetDryMix, kAudioUnitScope_Global, 0, 100, 0) == noErr)
        precondition(AudioUnitSetParameter(unit, kDelayParam_DelayTime, kAudioUnitScope_Global, 0, 0.05, 0) == noErr)
        let quiet = [Float](repeating: 0, count: 480)
        var block = quiet
        func tail(reset: Bool) throws -> Float {
            try delayed.resetHistory()
            for _ in 0..<40 { try delayed.render(quiet, &block, frames: 480) }
            try delayed.render([Float](repeating: 0.2, count: 480), &block, frames: 480)
            if reset { try delayed.resetHistory() }
            var peak: Float = 0
            for _ in 0..<50 {
                try delayed.render(quiet, &block, frames: 480)
                peak = max(peak, block.map { abs($0) }.max()!)
            }
            return peak
        }
        let control = try tail(reset: false)
        let cleared = try tail(reset: true)
        precondition(control > 0.01 && cleared < 0.00001)
        print("PASS delay tail cleared before editor graph reuse")
        let effects = Effect.defaults
        let chain = try EffectChain(effects)
        try chain.preflight()
        try chain.resetHistory()
        let id = effects[1].id
        guard let compressor = chain.unit(for: id) else { fatalError("Missing compressor") }
        let parameter = AudioUnitParameterID(kMultibandCompressorParam_Postgain)
        precondition(AudioUnitSetParameter(compressor, parameter, kAudioUnitScope_Global, 0, 3, 0) == noErr)
        let state = try chain.snapshot()
        precondition(state.allSatisfy { $0.state != nil })
        var mic = Microphone(id: "test", name: "Synthetic", effects: state)
        mic.overwrite()
        precondition(mic.presets.isEmpty && !mic.dirty)
        mic.saveAs("Live")
        let selected = mic.selected
        func adjust(_ value: Float) throws {
            precondition(AudioUnitSetParameter(compressor, parameter, kAudioUnitScope_Global, 0, value, 0) == noErr)
            mic.effects[1].state = try chain.editorState(id)
        }
        try adjust(6)
        precondition(mic.dirty)
        try adjust(3)
        precondition(!mic.dirty)
        try adjust(7)
        mic.effects = try chain.snapshot()
        mic.overwrite()
        precondition(!mic.dirty && mic.selected == selected && mic.presets.count == 1)
        try adjust(9)
        precondition(mic.dirty)
        mic.saveAs("Live")
        precondition(mic.presets.count == 2 && mic.current?.name == "Live (2)")
        let saved = try EffectChain(mic.presets[0].effects)
        var stored: Float = 0
        precondition(AudioUnitGetParameter(saved.unit(for: id)!, parameter, kAudioUnitScope_Global, 0, &stored) == noErr)
        precondition(abs(stored-7) < 0.01)
        try saved.preflight()
        let reloaded = try saved.snapshot()
        precondition(reloaded == mic.presets[0].effects, "AU state drift")
        print("PASS edit, revert, overwrite and save as while AU remains open")
        let restored = try EffectChain(state)
        var gain: Float = 0
        precondition(AudioUnitGetParameter(restored.unit(for: id)!, parameter, kAudioUnitScope_Global, 0, &gain) == noErr)
        precondition(abs(gain-3) < 0.01)
        var bad = state
        bad[1].state = Data([1])
        precondition((try? EffectChain(bad)) == nil)
        let input = (0..<480).map { Float(sin(Double($0)*Double.pi/48)*0.1) }
        var out = [Float](repeating: 0, count: 480)
        for _ in 0..<200 {
            try restored.render(input, &out, frames: 480)
            precondition(out.allSatisfy(\.isFinite))
        }
        let limiter = try EffectChain([effects[2]])
        for _ in 0..<20 { try limiter.render(input, &out, frames: 480) }
        precondition(out.contains { abs($0)>0.01 })
        let passthrough = try EffectChain([])
        try passthrough.render(input, &out, frames: 480)
        precondition(input == out)
        print("PASS Apple chain render, AU state, limiter output and empty chain")
    }
}
