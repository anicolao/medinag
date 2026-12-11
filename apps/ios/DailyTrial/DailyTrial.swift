import ActivityKit
@preconcurrency import AlarmKit
import AppIntents
import FirebaseAuth
import FirebaseCore
import FirebaseFirestore
import GoogleSignIn
import SwiftUI
import UserNotifications

private struct TrialError: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

struct DailySlot: Hashable, Comparable {
  let hour: Int
  let minute: Int
  init(_ raw: String) throws {
    let fields = raw.split(separator: ":")
    guard fields.count == 2, let h = Int(fields[0]), let m = Int(fields[1]),
      (0..<24).contains(h), (0..<60).contains(m),
      String(format: "%02d:%02d", h, m) == raw else { throw TrialError("Invalid schedule time: \(raw)") }
    hour = h; minute = m
  }
  var label: String { String(format: "%02d:%02d", hour, minute) }
  // Stable within this app, so opening/setup never generates duplicate alarms.
  // New namespace: build 38's registrations have no secondary intent. Install
  // and verify the replacement set before removing the older namespace.
  var id: UUID { UUID(uuidString: "32f5f717-78be-4cf1-8682-00000000\(String(format: "%02d%02d", hour, minute))")! }
  var schedule: Alarm.Schedule {
    .relative(.init(time: .init(hour: hour, minute: minute),
      repeats: .weekly([.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday])))
  }
  static func <(l: Self, r: Self) -> Bool { l.label < r.label }
  func matches(_ alarm: Alarm) -> Bool {
    guard alarm.id == id, case .relative(let s) = alarm.schedule,
      case .weekly(let days) = s.repeats else { return false }
    return s.time.hour == hour && s.time.minute == minute && Set(days).count == 7
  }
}

@MainActor
enum TrialLog {
  static func file() throws -> URL {
    try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
      appropriateFor: nil, create: true).appendingPathComponent("daily-alarm-trial.log")
  }
  static func note(_ text: String) throws {
    let url = try file()
    let stamp = Date().ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
    let line = "\(stamp) zone=\(TimeZone.current.identifier) build=\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?") \(text)\n"
    let bytes = Data(line.utf8)
    if !FileManager.default.fileExists(atPath: url.path) {
      try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    } else {
      let f = try FileHandle(forWritingTo: url)
      defer { try? f.close() }
      try f.seekToEnd(); try f.write(contentsOf: bytes); try f.synchronize()
    }
  }
}

struct DailyStop: LiveActivityIntent {
  static let title: LocalizedStringResource = "Acknowledge daily alarm"
  static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
  static var supportedModes: IntentModes { [.foreground(.deferred)] }
  @Parameter(title: "Scheduled local time") var slot: String
  @Parameter(title: "Follow-up identifier") var followID: String?
  init() {}
  init(_ slot: String, follow: UUID?) { self.slot = slot; followID = follow?.uuidString }
  func perform() async throws -> some IntentResult {
    // Persist the prompt before requesting the deferred foreground presentation.
    // Still open the app for a response if follow-up registration fails.
    do { try await TrialActions.shared.act(.stop, slot:slot, token:followID) }
    catch { await TrialActions.shared.note("daily_stop_error",error.localizedDescription,slot:slot) }
    return .result()
  }
}

@MainActor
final class Trial: ObservableObject {
  @Published var times: [String] = []
  @Published var message = ""
  @Published var busy = false
  @Published var logURL: URL?
  let manager = AlarmManager.shared
  func inventory() throws {
    let alarms = try manager.alarms
    times = alarms.compactMap { alarm in
      guard case .relative(let s) = alarm.schedule,
        let slot = try? DailySlot(String(format: "%02d:%02d", s.time.hour, s.time.minute)),
        slot.matches(alarm) else { return nil }
      return slot.label
    }.sorted()
    logURL = try TrialLog.file()
  }
  func observe() async {
    do {
      try inventory()
      var last: [UUID: Alarm.State] = [:]
      for await alarms in manager.alarmUpdates {
        for a in alarms where a.state != last[a.id] {
          TrialActions.shared.note("daily_os_state", "id=\(a.id) state=\(a.state); observed, not sound evidence")
        }
        for id in last.keys where !alarms.contains(where: { $0.id == id }) {
          TrialActions.shared.note("daily_os_absent", "id=\(id); not an acknowledgment")
        }
        last = Dictionary(uniqueKeysWithValues: alarms.map { ($0.id,$0.state) })
        try inventory()
      }
    } catch { message = error.localizedDescription }
  }
  func arm() async {
    guard !busy else { return }
    busy = true; defer { busy = false }
    do {
      if FirebaseApp.app() == nil { FirebaseApp.configure() }
      let user: FirebaseAuth.User
      if let existing = Auth.auth().currentUser { user = existing }
      else { user = try await GooglePatientAuthenticator.signIn() }
      let db = Firestore.firestore()
      let patient = try await db.document("patients/\(user.uid)").getDocument(source: .server)
      guard let admin = patient.get("followingAdministratorUid") as? String, !admin.isEmpty else {
        throw TrialError("This account is not linked to a schedule. Nothing was armed.")
      }
      let plan = db.document("administrators/\(admin)")
      let owner = try await plan.getDocument(source: .server)
      guard owner.get("published") as? Bool == true, owner.get("patientUid") as? String == user.uid else {
        throw TrialError("Your schedule is no longer shared. Use End trial to remove existing alarms.")
      }
      let doses = try await plan.collection("doses").whereField("active", isEqualTo: true).getDocuments(source: .server)
      var slots = Set<DailySlot>(), ids: [String:String] = [:]
      for doc in doses.documents {
        guard Set(doc.get("daysOfWeek") as? [Int] ?? []) == Set(1...7) else {
          throw TrialError("This trial only supports daily doses. No alarm changes were made.")
        }
        let slot = try DailySlot(doc.get("scheduledTime") as? String ?? "")
        guard slots.insert(slot).inserted else { throw TrialError("Two active doses have the same time.") }
        ids[slot.label] = doc.documentID
      }
      guard !slots.isEmpty else { throw TrialError("No active daily times. Use End trial to remove existing alarms.") }
      guard try await manager.requestAuthorization() == .authorized else { throw TrialError("Allow Alarms in Settings.") }
      guard let snooze = owner.get("snoozeIntervalMinutes") as? Int,
        let retry = TrialPlan.retryMinutes(owner.get("repeatIntervalMinutes")),
        retry > 0, snooze > retry, snooze <= 60 else { throw TrialError("Check the administrator's reminder intervals.") }
      let planConfig = TrialPlan(ids:ids, snooze:snooze, retry:retry)
      try StopSync.shared.bind(patient: user.uid, admin: admin, plan:planConfig)
      var desired = Set(slots.map(\.id))
      try TrialLog.note("setup_requested slots=\(slots.sorted().map(\.label).joined(separator: ","))")
      for s in slots.sorted() {
        if try manager.alarms.contains(where: s.matches) { continue }
        _ = try await manager.schedule(id:s.id, configuration:TrialActions.shared.config(slot:s.label,follow:nil,schedule:s.schedule))
      }
      guard try slots.allSatisfy({ slot in try manager.alarms.contains(where: slot.matches) }) else {
        throw TrialError("iOS did not confirm all daily schedules.")
      }
      // Once replacements are verified, retire only this bundle's older mechanisms.
      if let f = try StopSync.shared.box().read().follow, f.deadline > Date(),
        planConfig.latest(at:f.deadline) == f.dose, try manager.alarms.contains(where:{ $0.id == f.id }) { desired.insert(f.id) }
      for a in try manager.alarms where !desired.contains(a.id) { try manager.cancel(id: a.id) }
      let center = UNUserNotificationCenter.current()
      center.removeAllPendingNotificationRequests()
      center.removeAllDeliveredNotifications()
      guard await center.pendingNotificationRequests().isEmpty,
        Set(try manager.alarms.map(\.id)) == desired else { throw TrialError("Unexpected reminders remain; check setup again.") }
      try inventory()
      try TrialLog.note("os_daily_registrations_verified slots=\(times.joined(separator: ","))")
      TrialActions.shared.note("daily_armed", "slots=\(times.joined(separator: ",")); snooze=\(snooze); repeat=\(retry)")
      message = "Daily alarms verified. Stop to respond, or choose Yes, I will to snooze."
    } catch {
      try? inventory()
      message = "Setup not verified: \(error.localizedDescription)"
      TrialActions.shared.note("daily_setup_failed", error.localizedDescription)
    }
  }
  func end() {
    do {
      for alarm in try manager.alarms { try manager.cancel(id: alarm.id) }
      guard try manager.alarms.isEmpty else { throw TrialError("Some alarms remain.") }
      TrialActions.shared.note("daily_trial_ended", "Alarms removed")
      try StopSync.shared.box().change { $0.prompt = nil; $0.follow = nil; $0.plan = nil }
      TrialActions.shared.refresh(); try inventory(); message = "Daily trial ended."
    } catch { message = error.localizedDescription }
  }
}

@main
struct DailyTrialApp: App {
  @Environment(\.scenePhase) private var phase
  @StateObject var trial = Trial()
  @ObservedObject var actions = TrialActions.shared
  @State var confirmEnd = false
  var body: some Scene {
    WindowGroup {
      Form {
        if let dose = actions.prompt {
          Section("Medication scheduled for \(dose.slot)") {
            Button("Yes, I did") { Task { try await actions.act(.appDid, slot:dose.slot, token:nil, displayed:dose) } }
            Button("Yes, I will") { Task { try await actions.act(.appWill, slot:dose.slot, token:nil, displayed:dose) } }
          }.onAppear { actions.note("daily_prompt_presented", "Response screen appeared", slot:dose.slot,dose:dose) }
        } else {
        Section("Daily alarm trial") {
          Text("Load your linked schedule once. iPhone repeats each time daily without opening MediNag. Load again after schedule changes.")
          Button("Load and arm daily alarms") { Task { await trial.arm() } }.disabled(trial.busy)
          if trial.busy { ProgressView() }
          Text(trial.message)
        }
        Section("Daily times registered on this iPhone") {
          if trial.times.isEmpty { Text("None verified") }
          ForEach(trial.times, id: \.self) { Text($0) }
        }
        Section("Trial evidence") {
          Text("Stop opens the response screen. Only Yes, I did confirms medication taken. Either Yes, I will button snoozes.")
          if let url = trial.logURL, FileManager.default.fileExists(atPath: url.path) { ShareLink("Share trial log", item: url) }
          Button("End trial", role: .destructive) { confirmEnd = true }.disabled(trial.busy)
        }
        }
        if !actions.error.isEmpty { Text(actions.error) }
      }.task { actions.refresh(); StopSync.shared.kick(); await trial.observe() }
      .onChange(of: phase) { _, new in
        if new == .active { actions.refresh(); StopSync.shared.kick() }
        actions.note("daily_app_phase", String(describing:new))
      }
      .onOpenURL { _ = GIDSignIn.sharedInstance.handle($0) }
      .confirmationDialog("Remove MediNag alarms from this iPhone?", isPresented: $confirmEnd) {
        Button("Remove alarms", role: .destructive) { trial.end() }
      }
    }
  }
}
