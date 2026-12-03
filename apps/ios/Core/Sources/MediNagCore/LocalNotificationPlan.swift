import Foundation

/// Pure planning, shared by the ordinary trial and the future entitled build.
/// Example dates belong in unit tests; real E2E occurrences enter via the dashboard.
public enum LocalNotificationPlan {
  public static let capacity = 1
  public struct Slot: Sendable, Equatable {
    public let eventID: String
    public let deadline: Date
  }
  public struct Plan: Sendable {
    public let slots: [Slot]
    public let complete: Bool
  }
  public static func make(events: [MedicationEvent], at now: Date, repeatInterval: TimeInterval,
    budget: Int = capacity) -> Plan {
    let ordered = events.sorted { $0.scheduledTime < $1.scheduledTime }
    let latest = ordered.last { $0.scheduledTime <= now }
    // A completed newest occurrence must never uncover an older pending one.
    let selectedEvents = ordered.filter { $0.status != .completed && ($0.scheduledTime > now || $0.id == latest?.id) }
    var candidates: [Slot] = []
    for event in selectedEvents {
      let origin = AlertTiming.reminder(for: event, snoozeInterval: event.snoozeIntervalSeconds ?? 600)
      let successor = ordered.first { $0.scheduledTime > event.scheduledTime }?.scheduledTime ?? .distantFuture
      // Only the next initial alert or explicitly chosen future snooze. Never
      // spend the sole slot replaying an ignored old dose instead of preparing
      // the next one. Ignored-alert repeats are not promised by this model.
      if origin >= now && origin < successor {
        candidates.append(.init(eventID: event.id, deadline: origin))
      }
    }
    let limit = max(0, min(capacity, budget))
    return Plan(slots: Array(candidates.sorted { $0.deadline < $1.deadline }.prefix(limit)),
      complete: candidates.isEmpty || limit > 0)
  }
}
