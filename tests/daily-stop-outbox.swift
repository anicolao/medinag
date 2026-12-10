// Component check using the shipping disk implementation, not an AlarmKit callback test.
import Foundation
@main struct OutboxCheck {
  static func main() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appendingPathComponent("outbox")
    let local = StopOutbox(file: url)
    let original = Date(timeIntervalSince1970: 1796842800.125)
    try local.change { $0.owner = .init(patient: "patient1", administrator: "admin1") }
    try local.enqueue("07:00", at: original, zone: "America/Toronto", build: "38")
    let before = try local.read().pending[0]
    let restored = StopOutbox(file: url)
    try restored.change { $0.owner = .init(patient: "patient2", administrator: "admin2") }
    try restored.enqueue("13:00", at: original, zone: "America/Toronto", build: "38")
    let after = try restored.read().pending
    precondition(after.count == 2 && after[0].id == before.id && after[0].tapped == original)
    precondition(after[0].owner == before.owner && after[0].zone == "America/Toronto" && after[0].slot == "07:00")
    try restored.change { $0.pending.removeAll { $0.id == before.id } }
    let remaining = try restored.read().pending
    precondition(remaining.count == 1 && remaining[0].owner.patient == "patient2")
    print("Stop receipt survives restart offline with original UUID, owner and timestamp; ACK removes only that receipt.")
  }
}
