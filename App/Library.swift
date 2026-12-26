import Foundation
import AudioToolbox

struct Preset: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var effects: [Effect]
}

struct Microphone: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var effects = Effect.defaults
    var presets: [Preset] = []
    var selected: UUID?
    var current: Preset? { presets.first { $0.id == selected } }
    var dirty: Bool { current.map { $0.effects != effects } ?? false }

    mutating func overwrite() {
        guard dirty, let i = presets.firstIndex(where: { $0.id == selected }) else { return }
        presets[i].effects = effects
    }

    mutating func load(_ preset: Preset) {
        selected = preset.id
        effects = preset.effects
    }

    mutating func saveAs(_ name: String, source: [Effect]? = nil) {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return }
        var title = base
        var suffix = 2
        while presets.contains(where: { $0.name == title }) {
            title = "\(base) (\(suffix))"
            suffix += 1
        }
        // A copy has its own preset ID and its own effect instances.
        let copy = source?.map { item -> Effect in
            var effect = item
            effect.id = UUID()
            return effect
        }
        let preset = Preset(name: title, effects: copy ?? effects)
        presets.append(preset)
        load(preset)
    }

    mutating func deleteCurrent() {
        presets.removeAll { $0.id == selected }
        selected = nil
    }
}

extension Effect {
    var isLimiter: Bool {
        manufacturer == kAudioUnitManufacturer_Apple && subtype == kAudioUnitSubType_PeakLimiter
    }
    var displayName: String { name.replacingOccurrences(of: "Apple: ", with: "") }
}

struct Library: Codable, Equatable {
    var devices: [Microphone] = []
    var muted = false
    var registered: [String] { devices.map(\.id) }

    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MicHarbor/Library.plist")
    }

    static func read(_ url: URL = file) throws -> Library {
        guard FileManager.default.fileExists(atPath: url.path) else { return Library() }
        let config = try PropertyListDecoder().decode(Library.self, from: Data(contentsOf: url))
        guard Set(config.registered).count == config.devices.count,
              !config.registered.contains("app.cola16.MicHarbor.input") else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return config
    }

    func store(_ url: URL = file) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try PropertyListEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }
}

// Only registered, usable devices participate. Sound level never signals disconnection.
struct Selection {
    private var since: [String: Double] = [:]
    private(set) var active: String?

    mutating func update(order: [String], live: Set<String>, now: Double) -> String? {
        let available = order.filter(live.contains)
        since = since.filter { available.contains($0.key) }
        for uid in available where since[uid] == nil { since[uid] = now }
        if let active, let index = available.firstIndex(of: active) {
            if let better = available.prefix(index).first(where: { now - (since[$0] ?? now) >= 1 }) {
                self.active = better
            }
        } else {
            active = available.first
        }
        return active
    }
}

struct SessionGate {
    func demand(external: Bool, preview: Bool, muted: Bool) -> Bool {
        permitsCapture && !muted && (external || preview)
    }

    var foreground = false
    var awake = true
    var permitsCapture: Bool { foreground && awake }
}

struct Recovery {
    private(set) var attempts = 0
    private(set) var next = 0.0
    mutating func failure(now: Double, transient: Bool) {
        guard transient, attempts < 3 else { next = .infinity; return }
        next = now + [0.15, 0.35, 0.8][attempts]
        attempts += 1
    }
    var exhausted: Bool { !next.isFinite }
}

// A failing connected input must not interrupt a healthy fallback every few seconds.
struct Backoff {
    private var failures: [String: Int] = [:]
    private var next: [String: Double] = [:]
    mutating func failed(_ uid: String, now: Double) {
        let n = min(failures[uid, default: 0], 5)
        next[uid] = now + min(60, 2 * Double(1 << n))
        failures[uid] = n + 1
    }
    func ready(_ uid: String, now: Double) -> Bool { now >= next[uid, default: 0] }
    mutating func clear(_ uid: String) {
        failures[uid] = nil
        next[uid] = nil
    }
    mutating func keepConnected(_ live: Set<String>) {
        for key in Array(failures.keys) where !live.contains(key) { clear(key) }
    }
}
