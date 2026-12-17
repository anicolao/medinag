import Foundation

/// Serialized by the caller (MainActor). A stop is deleted only after server ACK.
struct StopOutbox {
  struct Owner: Codable, Equatable { let patient, administrator: String }
  struct Receipt: Codable {
    var id = UUID()
    let owner: Owner
    let slot, zone, build: String
    let tapped: Date
    var kind: String?
    var detail: String?
    var dose: TrialDose?
  }
  struct State: Codable {
    var owner: Owner?; var pending: [Receipt] = []
    var plan: TrialPlan?
    var armedSince: Date?
    var prompt: TrialDose?
    var completed: TrialDose?
    var follow: TrialFollow?
  }
  let file: URL
  func read() throws -> State {
    do { return try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return State() }
  }
  func change(_ modify: (inout State) throws -> Void) throws {
    var state = try read()
    try modify(&state)
    try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
  func enqueue(_ slot: String, at date: Date, zone: String, build: String) throws {
    try change { state in
      guard let owner = state.owner else {
        throw NSError(domain: "MediNagDailyTrial", code: 1,
          userInfo: [NSLocalizedDescriptionKey: "Load the daily schedule once to enable server logging."])
      }
      state.pending.append(Receipt(owner: owner, slot: slot, zone: zone, build: build, tapped: date))
    }
  }
}

struct TrialDose: Codable, Equatable {
  let slot, eventID: String
  let due: Date
}
struct TrialFollow: Codable, Equatable {
  var id = UUID()
  let dose: TrialDose
  let deadline: Date
}
struct TrialPlan: Codable, Equatable {
  // Existing plan documents predate this optional field. Match the dashboard
  // and Firestore rule default; reject malformed values instead of guessing.
  static func retryMinutes(_ raw: Any?) -> Int? { raw == nil ? 3 : raw as? Int }
  let ids: [String:String]
  let snooze, retry: Int
  func next(after now: Date, excluding completed: TrialDose? = nil,
            calendar: Calendar = .autoupdatingCurrent) -> TrialDose? {
    ids.compactMap { slot, id -> TrialDose? in
      let hm = slot.split(separator: ":").compactMap { Int($0) }
      guard hm.count == 2 else { return nil }
      let start = completed.flatMap { $0.slot == slot ? max(now, $0.due) : nil } ?? now
      guard let due = calendar.nextDate(after:start,
        matching:DateComponents(hour:hm[0], minute:hm[1], second:0), matchingPolicy:.nextTime) else { return nil }
      let c = calendar.dateComponents([.year,.month,.day], from:due)
      return TrialDose(slot:slot, eventID:id + String(format:"_%04d%02d%02d",c.year!,c.month!,c.day!), due:due)
    }.min { $0.due < $1.due }
  }
  func latest(at now: Date, calendar: Calendar = .autoupdatingCurrent) -> TrialDose? {
    ids.compactMap { slot, id -> TrialDose? in
      let hm = slot.split(separator: ":").compactMap { Int($0) }
      guard hm.count == 2, let due = calendar.nextDate(after: now.addingTimeInterval(0.001),
        matching: DateComponents(hour: hm[0], minute: hm[1], second: 0), matchingPolicy: .nextTime,
        direction: .backward), due <= now else { return nil }
      let c = calendar.dateComponents([.year,.month,.day], from: due)
      return TrialDose(slot: slot, eventID: id + String(format: "_%04d%02d%02d", c.year!, c.month!, c.day!), due: due)
    }.max { $0.due < $1.due }
  }
  func follow(for dose: TrialDose, at now: Date, snoozed: Bool) -> TrialFollow? {
    guard latest(at: now) == dose else { return nil }
    let step = TimeInterval((snoozed ? snooze : retry) * 60)
    guard step > 0 else { return nil }
    let deadline = dose.due.addingTimeInterval((floor(now.timeIntervalSince(dose.due) / step) + 1) * step)
    guard latest(at: deadline) == dose else { return nil }
    return TrialFollow(dose: dose, deadline: deadline)
  }
}

extension TrialDose {
  var backupTime: Date { due.addingTimeInterval(240) }
  var backupID: UUID {
    UUID(uuidString: String(format:"ba4c0000-78be-4cf1-8682-%012llx", Int64(due.timeIntervalSince1970)))!
  }
}

extension StopOutbox.State {
  func active(at now: Date) -> TrialDose? {
    guard let dose = plan?.latest(at:now), completed != dose,
      (completed?.due ?? .distantPast) < dose.due,
      dose.due >= (armedSince ?? .distantPast) || prompt == dose || follow?.dose == dose else { return nil }
    if let follow, follow.dose == dose, follow.deadline > now, prompt != dose { return nil }
    return dose
  }

  func early(at now: Date) -> TrialDose? {
    guard active(at:now) == nil, let dose = plan?.next(after:now, excluding:completed),
      dose.due.timeIntervalSince(now) <= 900 else { return nil }
    return dose
  }

  // One future backup per daily slot. Keep an already-firing backup separately
  // until a real action replaces it or a more recent dose supersedes it.
  func backups(at now: Date) -> [TrialDose] {
    guard let plan else { return [] }
    var result = [TrialDose]()
    for (slot,id) in plan.ids {
      let single = TrialPlan(ids:[slot:id], snooze:plan.snooze, retry:plan.retry)
      guard var dose = single.next(after:now.addingTimeInterval(-240)) else { continue }
      if dose == completed || dose == follow?.dose || dose == prompt || dose.due < (armedSince ?? .distantPast) {
        guard let tomorrow = single.next(after:dose.due) else { continue }
        dose = tomorrow
      }
      if plan.latest(at:dose.backupTime) == dose { result.append(dose) }
    }
    return result.sorted { $0.due < $1.due }
  }
}
