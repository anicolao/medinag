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
    var utc = Calendar(identifier:.gregorian); utc.timeZone = TimeZone(secondsFromGMT:0)!
    let iso = ISO8601DateFormatter()
    let plan = TrialPlan(ids:["08:00":"a","08:21":"b"], snooze:10, retry:3)
    precondition(TrialPlan.retryMinutes(nil) == 3 && TrialPlan.retryMinutes(4) == 4 && TrialPlan.retryMinutes("bad") == nil)
    func at(_ time:String) -> Date { iso.date(from:"2026-12-11T" + time + ":00Z")! }
    let anchor = plan.latest(at:at("08:00"),calendar:utc)!
    precondition(anchor.eventID == "a_20261211" && anchor.due == at("08:00"))
    // follow() uses the patient's local calendar; run these fixtures under TZ=UTC.
    precondition(plan.follow(for:anchor,at:at("08:03"),snoozed:true)?.deadline == at("08:10"))
    precondition(plan.follow(for:anchor,at:at("08:12"),snoozed:true)?.deadline == at("08:20"))
    precondition(plan.follow(for:anchor,at:at("08:12"),snoozed:false)?.deadline == at("08:15"))
    precondition(plan.follow(for:anchor,at:at("08:20"),snoozed:true) == nil)
    precondition(plan.follow(for:anchor,at:at("08:22"),snoozed:true) == nil)
    print("Original dose anchor, exact boundaries, Stop retry, and supersession passed.")
  }
}
