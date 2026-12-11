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
