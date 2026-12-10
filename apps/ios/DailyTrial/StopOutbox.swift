import Foundation

/// Serialized by the caller (MainActor). A stop is deleted only after server ACK.
struct StopOutbox {
  struct Owner: Codable, Equatable { let patient, administrator: String }
  struct Receipt: Codable {
    var id = UUID()
    let owner: Owner
    let slot, zone, build: String
    let tapped: Date
  }
  struct State: Codable { var owner: Owner?; var pending: [Receipt] = [] }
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
