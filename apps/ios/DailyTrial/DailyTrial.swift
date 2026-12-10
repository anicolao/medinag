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
  var id: UUID { UUID(uuidString: "32f5f717-78be-4cf1-8681-00000000\(String(format: "%02d%02d", hour, minute))")! }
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
  @Parameter(title: "Scheduled local time") var slot: String
  init() {}
  init(_ slot: String) { self.slot = slot }
  func perform() async throws -> some IntentResult {
    let tapped = Date()
    try? await TrialLog.note("stop_acknowledged slot=\(slot) (response, not medication confirmation)")
    try await StopSync.shared.capture(slot: slot, at: tapped)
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
          try TrialLog.note("os_state_observed id=\(a.id) state=\(a.state) (not sound evidence)")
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
      var slots = Set<DailySlot>()
      for doc in doses.documents {
        guard Set(doc.get("daysOfWeek") as? [Int] ?? []) == Set(1...7) else {
          throw TrialError("This trial only supports daily doses. No alarm changes were made.")
        }
        slots.insert(try DailySlot(doc.get("scheduledTime") as? String ?? ""))
      }
      guard !slots.isEmpty else { throw TrialError("No active daily times. Use End trial to remove existing alarms.") }
      guard try await manager.requestAuthorization() == .authorized else { throw TrialError("Allow Alarms in Settings.") }
      try StopSync.shared.bind(patient: user.uid, admin: admin)
      let desired = Set(slots.map(\.id))
      try TrialLog.note("setup_requested slots=\(slots.sorted().map(\.label).joined(separator: ","))")
      for s in slots.sorted() {
        if try manager.alarms.contains(where: s.matches) { continue }
        let attr = AlarmAttributes<PrototypeMetadata>(
          presentation: AlarmPresentation(alert: .init(title: "MediNag reminder")),
          metadata: nil, tintColor: .teal)
        _ = try await manager.schedule(id: s.id, configuration: .init(
          schedule: s.schedule, attributes: attr, stopIntent: DailyStop(s.label), sound: .default))
      }
      guard try slots.allSatisfy({ slot in try manager.alarms.contains(where: slot.matches) }) else {
        throw TrialError("iOS did not confirm all daily schedules.")
      }
      // Once replacements are verified, retire only this bundle's older mechanisms.
      for a in try manager.alarms where !desired.contains(a.id) { try manager.cancel(id: a.id) }
      let center = UNUserNotificationCenter.current()
      center.removeAllPendingNotificationRequests()
      center.removeAllDeliveredNotifications()
      guard await center.pendingNotificationRequests().isEmpty,
        Set(try manager.alarms.map(\.id)) == desired else { throw TrialError("Unexpected reminders remain; check setup again.") }
      try inventory()
      try TrialLog.note("os_daily_registrations_verified slots=\(times.joined(separator: ","))")
      message = "Daily times verified with iOS. Tap Stop when you notice each alarm."
    } catch {
      try? inventory()
      message = "Setup not verified: \(error.localizedDescription)"
      try? TrialLog.note("setup_failed \(error.localizedDescription)")
    }
  }
  func end() {
    do {
      for alarm in try manager.alarms { try manager.cancel(id: alarm.id) }
      guard try manager.alarms.isEmpty else { throw TrialError("Some alarms remain.") }
      try TrialLog.note("trial_ended"); try inventory(); message = "Daily trial ended."
    } catch { message = error.localizedDescription }
  }
}

@main
struct DailyTrialApp: App {
  @Environment(\.scenePhase) private var phase
  @StateObject var trial = Trial()
  @State var confirmEnd = false
  var body: some Scene {
    WindowGroup {
      Form {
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
          Text("Tap Stop when you notice an alarm. Responses sync automatically, including after an offline tap. This is not confirmation of medication taken or sound.")
          if let url = trial.logURL, FileManager.default.fileExists(atPath: url.path) { ShareLink("Share trial log", item: url) }
          Button("End trial", role: .destructive) { confirmEnd = true }.disabled(trial.busy)
        }
      }.task { StopSync.shared.kick(); await trial.observe() }
      .onChange(of: phase) { _, new in if new == .active { StopSync.shared.kick() } }
      .onOpenURL { _ = GIDSignIn.sharedInstance.handle($0) }
      .confirmationDialog("Remove MediNag alarms from this iPhone?", isPresented: $confirmEnd) {
        Button("Remove alarms", role: .destructive) { trial.end() }
      }
    }
  }
}
