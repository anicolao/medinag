import ActivityKit
@preconcurrency import AlarmKit
import AppIntents
import SwiftUI
import OSLog

@MainActor
final class TrialActions: ObservableObject {
  static let shared = TrialActions()
  @Published var prompt: TrialDose?
  @Published var error = ""
  private let manager = AlarmManager.shared
  private var sync: StopSync { .shared }
  private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown" }
  func refresh() {
    do {
      let state = try sync.box().read()
      prompt = state.plan?.latest(at: Date()) == state.prompt ? state.prompt : nil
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
      title: "MediNag reminder", secondaryButton: AlarmButton(text: "Yes, I will", textColor: .white,
      systemImageName: "zzz"), secondaryButtonBehavior: .custom)), metadata: nil, tintColor: .teal)
    return .init(schedule: schedule, attributes: attr, stopIntent: DailyStop(slot, follow: follow),
      secondaryIntent: TrialWill(slot, follow: follow), sound: .default)
  }
  enum Action: String { case stop = "daily_alarm_stop", alarmWill = "daily_alarm_will",
    appDid = "daily_app_did", appWill = "daily_app_will" }
  func act(_ action: Action, slot: String, token: String?, displayed: TrialDose? = nil) async throws {
    let now = Date()
    let state = try sync.box().read()
    guard let plan = state.plan, let dose = plan.latest(at: now), dose.slot == slot,
      state.completed != dose,
      token == nil || (state.follow?.id.uuidString == token && state.follow?.dose == dose),
      displayed == nil || (state.prompt == displayed && displayed == dose) else {
      note("daily_stale_action_ignored", "action=\(action.rawValue)", slot:slot)
      refresh(); return
    }
    let target = action == .appDid ? nil : plan.follow(for:dose, at:now, snoozed:action != .stop)
    // Commit the user's action, durable prompt and outbox in one local write before any await.
    try record(action.rawValue, "due=\(dose.due.ISO8601Format()); sourceAlarm=\(token ?? "recurring"); next=\(target?.deadline.ISO8601Format() ?? "none")",
      slot:slot, dose:dose, at:now) {
      $0.prompt = action == .stop ? dose : nil
      if action == .appDid { $0.completed = dose }
      $0.follow = target
    }
    refresh()
    do {
      if let old = state.follow, try manager.alarms.contains(where: { $0.id == old.id }) {
        try manager.cancel(id:old.id)
        note("daily_follow_cancelled", "id=\(old.id)", slot:slot, dose:dose)
      }
      if action == .alarmWill, token == nil {
        let id = try DailySlot(slot).id
        if try manager.alarms.contains(where: { $0.id == id && $0.state == .alerting }) {
          try manager.stop(id:id) // stop this presentation, never cancel the recurring schedule
        }
      }
      guard let target else { return }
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
    } catch {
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
