import AppKit
import AudioToolbox
import CoreAudioKit

/// Hosts one Audio Unit editor window. The owner (effect chain) is retained until its UI is gone.
@MainActor
final class EffectEditor: NSObject, NSWindowDelegate {
    private typealias ViewFactory = @convention(c) (AnyObject, Selector, AudioUnit, NSSize) -> AnyObject?
    private static let minimumSize = NSSize(width: 240, height: 80)
    private static let preferredSize = NSSize(width: 640, height: 420)

    private var window: NSWindow?
    private var editorView: NSView?
    private var factory: NSObject?
    private var owner: AnyObject?
    private var changed: (() -> Void)?
    private var keepAlive: EffectEditor? // Survive until the window closes, even if the caller drops us.
    private weak var pendingWindow: NSWindow?
    private var isFitting = false

    func open(unit: AudioUnit, name: String, owner: AnyObject, nativeUI: Bool, changed: @escaping () -> Void) {
        close()
        let custom = nativeUI ? makeCocoaView(unit) : nil
        // AUGenericView supplies sliders, checkboxes and popup menus for indexed parameters.
        let generic: NSView? = custom == nil ? AUGenericView(audioUnit: unit) : nil
        let view = custom ?? generic ?? NSTextField(labelWithString: "No editor is available for this effect.")
        let size = usableSize(of: view)
        view.setFrameSize(size)

        let limit = (NSScreen.main?.visibleFrame.size).map { NSSize(width: $0.width * 0.9, height: $0.height * 0.85) }
            ?? NSSize(width: 1000, height: 700)
        let scrolls = custom == nil || size.width > limit.width || size.height > limit.height
        let gutter: CGFloat = scrolls ? 18 : 0
        let content = NSRect(x: 0, y: 0, width: min(size.width + gutter, limit.width),
                             height: min(size.height + gutter, limit.height))
        let resizable = scrolls || view.autoresizingMask.contains(.width) || view.autoresizingMask.contains(.height)
        var style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if resizable { style.insert(.resizable) }

        let window = NSWindow(contentRect: content, styleMask: style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = name.isEmpty ? "Effect" : name
        window.contentMinSize = NSSize(width: min(content.width, Self.minimumSize.width),
                                       height: min(content.height, Self.minimumSize.height))
        if scrolls {
            let scroll = NSScrollView(frame: content)
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = view
            window.contentView = scroll
            view.scroll(NSPoint(x: 0, y: view.isFlipped ? 0 : size.height)) // Start at the top.
        } else {
            let container = NSView(frame: content)
            view.setFrameOrigin(.zero)
            container.addSubview(view)
            window.contentView = container
            view.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(editorResized),
                                                   name: NSView.frameDidChangeNotification, object: view)
        }
        window.delegate = self
        (self.window, editorView, self.owner, self.changed, keepAlive) = (window, view, owner, changed, self)
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() } // Cleanup happens in windowWillClose, shared with the close button.

    func windowWillClose(_ notification: Notification) {
        guard let window, notification.object as? NSWindow === window else { return }
        NotificationCenter.default.removeObserver(self)
        pendingWindow = nil
        window.delegate = nil
        editorView?.removeFromSuperview()
        window.contentView = NSView()
        let retained: [AnyObject?] = [owner, factory, window, self]
        let callback = changed
        (self.window, editorView, factory, owner, changed, keepAlive) = (nil, nil, nil, nil, nil, nil)
        callback?()
        // Plug-in views may be autoreleased; keep the audio unit's owner until a later main-queue turn.
        DispatchQueue.main.async { withExtendedLifetime(retained) {} }
    }

    /// Settles a user resize once; changes during the drag are ignored.
    func windowDidEndLiveResize(_ notification: Notification) { scheduleFit() }

    /// Follows plug-ins that resize their own view. This can fire inside AppKit's layout pass, so never
    /// resize the window synchronously here. Bursts coalesce into one deferred fit.
    @objc private func editorResized() {
        guard window?.inLiveResize == false else { return }
        scheduleFit()
    }

    private func scheduleFit() {
        guard !isFitting, let window, pendingWindow !== window else { return }
        pendingWindow = window
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.pendingWindow === window else { return }
            self.pendingWindow = nil
            guard self.window === window else { return }
            self.fitWindowToEditor()
        }
    }

    /// Matches the window to the editor, keeping the title bar in place.
    private func fitWindowToEditor() {
        guard let window, !window.inLiveResize, !window.styleMask.contains(.fullScreen),
              let view = editorView, let container = window.contentView, view.superview === container else { return }
        let current = container.frame.size
        let size = view.frame.size
        guard size.width.isFinite, size.height.isFinite, size.width >= 1, size.height >= 1,
              abs(size.width - current.width) > 0.5 || abs(size.height - current.height) > 0.5 else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        // Otherwise autoresizing would apply the size change to the editor a second time.
        isFitting = true
        let autoresizes = container.autoresizesSubviews
        container.autoresizesSubviews = false
        defer {
            container.autoresizesSubviews = autoresizes
            isFitting = false
        }
        view.setFrameOrigin(.zero)
        window.setFrame(frame, display: true)
    }

    private func usableSize(of view: NSView) -> NSSize {
        func valid(_ s: NSSize) -> Bool {
            s.width.isFinite && s.height.isFinite && s.width >= 20 && s.height >= 20 && max(s.width, s.height) <= 16_000
        }
        if valid(view.frame.size) { return view.frame.size }
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        return valid(fitting) ? fitting : (view is NSTextField ? NSSize(width: 320, height: 80) : Self.preferredSize)
    }

    /// AudioUnitCocoaViewInfo is a CFURLRef followed by one or more CFStringRefs, all owned by the caller.
    private func makeCocoaView(_ unit: AudioUnit) -> NSView? {
        let stride = MemoryLayout<UnsafeRawPointer?>.stride
        var size: UInt32 = 0
        guard AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, nil) == noErr,
              Int(size) >= stride * 2 else { return nil }
        let capacity = Int(size)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: stride)
        defer { buffer.deallocate() }
        memset(buffer, 0, capacity)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, buffer, &size) == noErr
        else { return nil }
        // Take ownership of every returned reference exactly once, tolerating null slots.
        let objects: [AnyObject?] = (0..<(min(capacity, Int(size)) / stride)).map { index in
            buffer.load(fromByteOffset: index * stride, as: UnsafeRawPointer?.self)
                .map { Unmanaged<AnyObject>.fromOpaque($0).takeRetainedValue() }
        }
        guard let first = objects.first, let url = first as? URL,
              let bundle = Bundle(url: url), bundle.isLoaded || bundle.load() else { return nil }
        // AUCocoaUIBase's factory method, called dynamically so informal conformances also work.
        let selector = NSSelectorFromString("uiViewForAudioUnit:withSize:")
        for case let className as String in objects.dropFirst() {
            guard let type = bundle.classNamed(className) as? NSObject.Type else { continue }
            let candidate = type.init()
            guard candidate.responds(to: selector), let method = candidate.method(for: selector) else { continue }
            let create = unsafeBitCast(method, to: ViewFactory.self)
            if let view = create(candidate, selector, unit, Self.preferredSize) as? NSView {
                factory = candidate // Some plug-ins expect their factory to outlive the view.
                return view
            }
        }
        return nil
    }
}
