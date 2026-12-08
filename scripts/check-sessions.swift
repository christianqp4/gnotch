// Checks that a sessions.json decodes the way GNotch decodes it, before anyone writes it in place.
// Usage: swift scripts/check-sessions.swift [path]   (default: the real file, read only)
// Prints OK and the count, or FAIL with every block that would make the app read the file as empty.
// Also warns when two blocks overlap. Exit code 1 on FAIL.
// Keep these structs in step with DeepWorkSession and PauseSpan in Sources/GNotch/Models.swift.
import Foundation

struct PauseSpan: Codable { var start: Date; var end: Date; var auto: Bool? }
struct Session: Codable {
    var id: UUID; var start: Date; var end: Date; var duration: TimeInterval; var plannedMinutes: Int?
    var task: String; var intensity: Int; var tags: [String]; var notes: String
    var manual: Bool?; var pauses: [PauseSpan]?; var location: String?
}
struct FileFormat: Codable { var version: Int; var sessions: [Session] }

let path = CommandLine.arguments.count > 1 ? CommandLine.arguments[1]
    : NSHomeDirectory() + "/Library/Application Support/GNotch/sessions.json"
guard let data = FileManager.default.contents(atPath: path) else { print("FAIL can't read \(path)"); exit(1) }
let dec = JSONDecoder()
dec.dateDecodingStrategy = .iso8601

func describe(_ error: Error) -> String {
    guard let e = error as? DecodingError else { return "\(error)" }
    switch e {
    case .keyNotFound(let k, _): return "missing \(k.stringValue)"
    case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
        return "\(c.codingPath.map(\.stringValue).joined(separator: ".")): \(c.debugDescription)"
    @unknown default: return "\(e)"
    }
}

do {
    let file = try dec.decode(FileFormat.self, from: data)
    print("OK \(file.sessions.count) sessions")
    let sorted = file.sessions.sorted { $0.start < $1.start }
    for (a, b) in zip(sorted, sorted.dropFirst()) where b.start < a.end {
        print("  overlap: «\(a.task)» \(a.start)–\(a.end) and «\(b.task)» from \(b.start)")
    }
} catch {
    print("FAIL GNotch would show this file empty: \(describe(error))")
    // Find every broken block, not just the first one.
    if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let items = root["sessions"] as? [Any] {
        for (i, item) in items.enumerated() {
            guard let one = try? JSONSerialization.data(withJSONObject: item) else { continue }
            do { _ = try dec.decode(Session.self, from: one) } catch {
                let task = (item as? [String: Any])?["task"] as? String ?? "?"
                print("  block \(i) «\(task)»: \(describe(error))")
            }
        }
    }
    exit(1)
}
