import AppKit
import AudioToolbox

// Standalone AppKit regression test. Only the Apple effect is instantiated, without an input device.
@main @MainActor
struct EditorResize {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_MultiBandCompressor,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { fatalError("Missing Apple AU") }
        var instance: AudioUnit?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance,
              AudioUnitInitialize(unit) == noErr else { fatalError("Cannot open AU") }
        let editor = EffectEditor()
        var closes = 0
        func spin() { RunLoop.main.run(until: Date().addingTimeInterval(0.04)) }
        func show() -> NSWindow {
            let title = UUID().uuidString
            editor.open(unit: unit, name: title, owner: NSObject(), nativeUI: true) { closes += 1 }
            guard let window = NSApp.windows.first(where: { $0.title == title }) else { fatalError("Missing editor") }
            window.orderOut(nil)
            return window
        }
        let window = show()
        guard let container = window.contentView, !(container is NSScrollView),
              let view = container.subviews.first, window.styleMask.contains(.resizable)
        else { fatalError("Requires a screen large enough for the native editor") }
        print("Editor", type(of: view), container.frame.size)
        let original = window.frame
        for i in 0..<120 {
            var frame = original
            frame.size.width += CGFloat((i * 17) % 230 - 80)
            frame.size.height += CGFloat((i * 13) % 120 - 40)
            window.setFrame(frame, display: true)
            if i % 10 == 0 { spin() }
        }
        spin()
        let requested = NSSize(width: view.frame.width + 40, height: view.frame.height + 30)
        let before = window.frame
        view.setFrameSize(requested)
        precondition(window.frame == before, "Refit must not run inside the frame notification")
        spin()
        let settled = window.frame
        precondition(abs(view.frame.width - requested.width) < 1 &&
                     abs(view.frame.height - requested.height) < 1, "Plugin resize applied twice")
        precondition(abs(view.frame.width - container.frame.width) < 1 &&
                     abs(view.frame.height - container.frame.height) < 1)
        spin()
        precondition(window.frame == settled, "Resize feedback")
        view.setFrameSize(original.size)
        editor.close()
        let next = show()
        let nextFrame = next.frame
        spin()
        precondition(next.frame == nextFrame && closes == 1)
        editor.close()
        spin()
        precondition(closes == 2)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        print("PASS 120 window resizes, deferred fit, close and reopen")
    }
}
