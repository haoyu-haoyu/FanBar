// User-named configurations, alongside the six built-in presets.
//
// Kept in the app's own support directory rather than in /etc/fanctl.json: the
// daemon has no use for a profile it is not running, `fanctl apply` refuses any
// key it does not honour, and saving a profile should never need root.

import Foundation

struct NamedProfile: Codable, Equatable, Identifiable {
    var name: String
    var config: FanConfig
    var id: String { name }
}

enum ProfileStore {
    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FanBar/profiles.json")

    /// `nil` means "could not be read", which is NOT the same as "there are
    /// none". Collapsing the two let a single unreadable entry present as an
    /// empty list, and the next save then rewrote the file from that empty
    /// list — atomically destroying every other profile.
    static func loadOrFail() -> [NamedProfile]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([NamedProfile].self, from: d)
    }

    static func load() -> [NamedProfile] { loadOrFail() ?? [] }

    @discardableResult
    private static func write(_ list: [NamedProfile]) -> Bool {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let d = try? e.encode(list) else { return false }
        // Atomic: a half-written file would lose every saved profile, not just
        // the one being added.
        return (try? d.write(to: url, options: .atomic)) != nil
    }

    /// Saving under an existing name replaces it — that is what "save" means for
    /// a named slot, and a silent duplicate would be worse.
    @discardableResult
    static func save(_ name: String, _ config: FanConfig) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !isReserved(n) else { return false }
        guard var list = loadOrFail() else { return false }
        if let i = list.firstIndex(where: { $0.name == n }) { list[i].config = config }
        else { list.append(NamedProfile(name: n, config: config)) }
        return write(list)
    }

    @discardableResult
    static func remove(_ name: String) -> Bool {
        guard let list = loadOrFail() else { return false }
        return write(list.filter { $0.name != name })
    }

    /// The picker's placeholder for "not any saved profile". A profile by this
    /// name would put two rows with the same tag in the menu.
    static let customTag = "自定义"

    /// A custom profile may not shadow a built-in one: `presetName` resolves
    /// built-ins first, so the custom entry would be unreachable in the picker.
    static func isBuiltIn(_ name: String) -> Bool {
        Preset.allCases.contains { $0.rawValue == name }
    }

    static func isReserved(_ name: String) -> Bool { isBuiltIn(name) || name == customTag }

    static func config(_ name: String) -> FanConfig? {
        load().first { $0.name == name }?.config
    }
}
