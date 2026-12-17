import ActivityKit
@preconcurrency import AlarmKit
import AppIntents
import SwiftUI
import OSLog

@MainActor
final class TrialActions: ObservableObject {
  static let shared = TrialActions()
  @Published var snapshot = StopOutbox.State()
  var changing = Set<UUID>()
  @Published var error = ""
  private let manager = AlarmManager.shared
  private var sync: StopSync { .shared }
  private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown" }
  func refresh() {
    do {
      let state = try sync.box().read()
      snapshot = state
    } catch { self.error = error.localizedDescription }
  }
  func note(_ kind: String, _ detail: String, slot: String = "", dose: TrialDose? = nil) {
    do { try record(kind, detail, slot: slot, dose: dose, at: Date()) }
    catch { self.error = error.localizedDescription }
  }
  private func record(_ kind: String, _ detail: String, slot: String, dose: TrialDose?, at: Date,
                      change: (inout StopOutbox.State) -> Void = { _ in }) throws {
    try? TrialLog.note("\(kind) \(slot) \(detail)")
    try sync.box().change { state in
      guard let owner = state.owner else { return }
      change(&state)
      state.pending.append(.init(owner: owner, slot: slot, zone: TimeZone.current.identifier,
        build: build, tapped: at, kind: kind, detail: String(detail.prefix(650)), dose: dose))
    }
    sync.kick()
  }
  func config(slot: String, follow: UUID?, schedule: Alarm.Schedule) -> AlarmManager.AlarmConfiguration<PrototypeMetadata> {
    let attr = AlarmAttributes<PrototypeMetadata>(presentation: AlarmPresentation(alert: .init(
      title: "Medication reminder", secondaryButton: AlarmButton(text: "Yes, I will", textColor: .white,
      systemImageName: "zzz"), secondaryButtonBehavior: .custom)), metadata: nil, tintColor: .teal)
    return .init(schedule: schedule, attributes: attr, stopIntent: DailyStop(slot, follow: follow),
      secondaryIntent: TrialWill(slot, follow: follow), sound: .default)
  }
  enum Action: String { case stop = "daily_alarm_stop", alarmWill = "daily_alarm_will",
    appDid = "daily_app_did", appWill = "daily_app_will" }
  func act(_ action: Action, slot: String, token: String?, displayed: TrialDose? = nil) async throws {
    let now = Date()
    let state = try sync.box().read()
    let early = action == .appDid && displayed != nil && displayed == state.early(at:now)
    guard let plan = state.plan, let dose = early ? displayed : plan.latest(at: now),
      dose.slot == slot, (state.completed?.due ?? .distantPast) < dose.due,
      displayed != nil || token != nil || state.follow?.dose != dose,
      token == nil || (token == dose.backupID.uuidString && state.follow?.dose != dose)
        || (state.follow?.id.uuidString == token && state.follow?.dose == dose),
      displayed == nil || (displayed == dose && (early || state.active(at:now) == dose)) else {
      note("daily_stale_action_ignored", "action=\(action.rawValue)", slot:slot)
      refresh(); return
    }
    let target = action == .appDid ? nil : plan.follow(for:dose, at:now, snoozed:action != .stop)
    let source = displayed != nil ? (early ? "early" : "app") :
      (token == dose.backupID.uuidString ? "backup" : (token == nil ? "primary" : "follow"))
    // Commit the user's action, durable prompt and outbox in one local write before any await.
    try record(action.rawValue, "due=\(dose.due.ISO8601Format()); source=\(source); sourceAlarm=\(token ?? "recurring"); next=\(target?.deadline.ISO8601Format() ?? "none")",
      slot:slot, dose:dose, at:now) {
      $0.prompt = action == .stop ? dose : nil
      if action == .appDid { $0.completed = dose }
      $0.follow = target
    }
    refresh()
    if let target { changing.insert(target.id) }
    defer { if let target { changing.remove(target.id) } }
    do {
      if !early {
        let slotTime = try DailySlot(slot)
        for primary in try manager.alarms where slotTime.owns(primary) && primary.state == .alerting {
          do { try manager.stop(id:primary.id) }
          catch { note("daily_primary_stop_failed", error.localizedDescription, slot:slot,dose:dose) }
        }
      }
      if let target {
        _ = try await manager.schedule(id:target.id,
          configuration:config(slot:slot, follow:target.id, schedule:.fixed(target.deadline)))
        guard try sync.box().read().follow == target else {
          if try manager.alarms.contains(where: { $0.id == target.id }) { try manager.cancel(id:target.id) }
          return
        }
        guard try manager.alarms.contains(where: { $0.id == target.id && $0.schedule == .fixed(target.deadline) }) else {
          throw NSError(domain:"DailyTrial",code:2,userInfo:[NSLocalizedDescriptionKey:"Follow-up not found at expected time in AlarmKit."])
        }
        note("daily_follow_registered", "id=\(target.id); deadline=\(target.deadline.ISO8601Format()); not delivery", slot:slot,dose:dose)
      }
      // Do not retire the backup until the response is durable and any
      // replacement reminder is verified. Never cancel the recurring primary.
      if try manager.alarms.contains(where: { $0.id == dose.backupID }) {
        try manager.cancel(id:dose.backupID)
        note("daily_backup_cancelled", "id=\(dose.backupID); source=\(source)", slot:slot,dose:dose)
      }
      if let old = state.follow, try manager.alarms.contains(where: { $0.id == old.id }) {
        try manager.cancel(id:old.id)
        note("daily_follow_cancelled", "id=\(old.id)", slot:slot,dose:old.dose)
      }
      await Trial.shared.reconcile()
    } catch {
      if let target, (try? manager.alarms.contains(where: { $0.id == target.id })) != true {
        try? sync.box().change { if $0.follow == target { $0.follow = nil; $0.prompt = dose } }
        refresh()
      }
      self.error = error.localizedDescription
      note("daily_follow_failed", error.localizedDescription, slot:slot,dose:dose)
      throw error
    }
  }
}

struct TrialWill: LiveActivityIntent {
  static let title: LocalizedStringResource = "Yes, I will"
  static var supportedModes: IntentModes { [.background] }
  static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
  @Parameter(title:"Scheduled local time") var slot: String
  @Parameter(title:"Follow-up identifier") var followID: String?
  init() {}
  init(_ slot: String, follow: UUID?) { self.slot = slot; self.followID = follow?.uuidString }
  func perform() async throws -> some IntentResult {
    try await TrialActions.shared.act(.alarmWill, slot:slot, token:followID)
    return .result()
  }
}
