import Foundation

// A new ID is issued only for an explicit start. Changing the repeat preference
// must never move the deadline or turn a finished session back on.
struct BatteryTimer {
    enum Mode: String { case once, every, idle }
    static let choices = [15, 30, 60, 120]
    var minutes = 0
    var id = ""
    var mode = Mode.once
    var legacy = false

    init(_ fields: [Substring] = []) {
        guard fields.count == 3 || fields.count == 4,
              let value = Int(fields[1]), Self.choices.contains(value) || value == 5 || value == 0,
              UUID(uuidString: String(fields[2])) != nil else { return }
        legacy = fields.count == 3
        minutes = value
        id = String(fields[2])
        mode = legacy ? .once : (Mode(rawValue: String(fields[3])) ?? .idle)
    }

    var repeats: Bool { mode == .every }

    mutating func select(_ duration: Int) {
        if duration == 0 {
            mode = .idle
            return
        }
        minutes = duration
        mode = repeats ? .every : .once
        id = UUID().uuidString
        legacy = false
    }

    func serialized(enabled: Bool) -> String {
        let flag = enabled ? "1" : "0"
        guard !id.isEmpty else { return flag + "\n" }
        return "\(flag)\n\(minutes) \(id) \(mode.rawValue)\n"
    }

    // -1 reserves the next unplug, 0 means consumed, positive values are absolute deadlines.
    func session(_ record: String?) -> Int? {
        let parts = record?.split(whereSeparator: \.isWhitespace) ?? []
        guard parts.count == 2, parts[0] == id else { return nil }
        return Int(parts[1])
    }

    static func nextRefresh(seconds: TimeInterval) -> TimeInterval {
        guard seconds > 0 else { return 3 }
        return max(0.05, seconds - (ceil(seconds / 60) - 1) * 60)
    }

    func selectedMinutes(session: Int?, now: Int) -> Int {
        guard mode != .idle, let session else { return 0 }
        return session == -1 || session > now ? minutes : 0
    }
}
