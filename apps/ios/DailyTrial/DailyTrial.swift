import ActivityKit
@preconcurrency import AlarmKit
import AppIntents
import FirebaseAuth
import FirebaseCore
import FirebaseFirestore
import GoogleSignIn
import SwiftUI
import UIKit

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
  // Keep build 40's recurring alarm IDs and intents across upgrades.
  var id: UUID { UUID(uuidString: "32f5f717-78be-4cf1-8682-00000000\(String(format: "%02d%02d", hour, minute))")! }
  // A second identity lets us verify the replacement before retiring the old one.
  func primaryID(skipping date: Date?) -> UUID {
    guard let date else { return id }
    let day = Calendar.current.component(.weekday,from:date)
    return UUID(uuidString:id.uuidString.replacingOccurrences(of:"32F5F717",with:"32F5F72\(day)"))!
  }
  func owns(_ alarm: Alarm) -> Bool {
    guard case .relative(let s) = alarm.schedule else { return false }
    return s.time.hour == hour && s.time.minute == minute && alarm.id.uuidString.hasPrefix("32F5F7")
  }
  private func days(skipping date: Date?) -> [Locale.Weekday] {
    var days: [Locale.Weekday] = [.sunday,.monday,.tuesday,.wednesday,.thursday,.friday,.saturday]
    if let date { days.remove(at:Calendar.current.component(.weekday,from:date)-1) }
    return days
  }
  func schedule(skipping date: Date?) -> Alarm.Schedule {
    .relative(.init(time:.init(hour:hour, minute:minute),repeats:.weekly(days(skipping:date))))
  }
  static func <(l: Self, r: Self) -> Bool { l.label < r.label }
  func matches(_ alarm: Alarm, skipping date: Date?) -> Bool {
    guard alarm.id == primaryID(skipping:date), case .relative(let s) = alarm.schedule,
      case .weekly(let actual) = s.repeats else { return false }
    return s.time.hour == hour && s.time.minute == minute && Set(actual) == Set(days(skipping:date))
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
  static let shared = Trial()
  var managerDenied: Bool { manager.authorizationState == .denied }
  private let manager = AlarmManager.shared
  private let actions = TrialActions.shared
  private let sync = StopSync.shared
  private var listeners: [ListenerRegistration] = []
  private var watching: StopOutbox.Owner?
  private var loading = false, reload = false
  private var installing = false, rerun = false
  @Published var problem = ""
  @Published var signInNeeded = false

  func observe() async {
    var last: [UUID: Alarm.State] = [:]
    for await alarms in manager.alarmUpdates {
      for a in alarms where a.state != last[a.id] {
        actions.note("daily_os_state", "id=\(a.id) state=\(a.state); observed, not sound evidence")
      }
      for id in last.keys where !alarms.contains(where: { $0.id == id }) {
        actions.note("daily_os_absent", "id=\(id); not an acknowledgment")
      }
      last = Dictionary(uniqueKeysWithValues: alarms.map { ($0.id,$0.state) })
    }
  }

  func start(interactive: Bool = false) async {
    if loading { reload = true; return }
    loading = true
    defer { loading = false }
    do {
      if FirebaseApp.app() == nil { FirebaseApp.configure() }
      if interactive { _ = try await GooglePatientAuthenticator.signIn() }
      guard let user = Auth.auth().currentUser else { signInNeeded = true; return }
      signInNeeded = false
      actions.refresh()
      sync.kick()
      if actions.snapshot.owner?.patient != nil && actions.snapshot.owner?.patient != user.uid { try unlink() }
      if manager.authorizationState == .notDetermined { _ = try await manager.requestAuthorization() }
      guard manager.authorizationState == .authorized else { throw TrialError("Allow alarms in Settings.") }
      if actions.snapshot.owner?.patient == user.uid { await reconcile() }
      repeat {
        reload = false
        try await load(patient:user.uid)
      } while reload
    } catch {
      problem = error.localizedDescription
      actions.note("daily_setup_failed",problem)
    }
  }

  private func load(patient uid: String) async throws {
    let db = Firestore.firestore()
    let patient = db.document("patients/\(uid)")
    let link = try await patient.getDocument(source:.server)
    guard let admin = link.get("followingAdministratorUid") as? String, !admin.isEmpty else {
      try unlink()
      throw TrialError("No linked schedule.")
    }
    let owner = StopOutbox.Owner(patient:uid, administrator:admin)
    let ref = db.document("administrators/\(admin)")
    let doses = ref.collection("doses").whereField("active", isEqualTo:true)
    if watching != owner {
      listeners.forEach { $0.remove() }
      watching = owner
      listeners = [
        patient.addSnapshotListener { _, error in Task { @MainActor in Trial.shared.changed(error != nil) } },
        ref.addSnapshotListener { _, error in Task { @MainActor in Trial.shared.changed(error != nil) } },
        doses.addSnapshotListener { _, error in Task { @MainActor in Trial.shared.changed(error != nil) } }
      ]
    }
    let account = try await ref.getDocument(source:.server)
    guard account.get("published") as? Bool == true, account.get("patientUid") as? String == uid else {
      try unlink()
      throw TrialError("Schedule no longer shared.")
    }
    guard let snooze = account.get("snoozeIntervalMinutes") as? Int,
      let retry = TrialPlan.retryMinutes(account.get("repeatIntervalMinutes")),
      retry > 0, snooze > retry, snooze <= 60 else { throw TrialError("Invalid reminder intervals.") }
    let docs = try await doses.getDocuments(source:.server)
    var ids: [String:String] = [:]
    for doc in docs.documents {
      guard Set(doc.get("daysOfWeek") as? [Int] ?? []) == Set(1...7) else {
        throw TrialError("Only daily schedules are supported.")
      }
      let slot = try DailySlot(doc.get("scheduledTime") as? String ?? "")
      guard ids[slot.label] == nil else { throw TrialError("Duplicate dose time.") }
      ids[slot.label] = doc.documentID
    }
    guard Auth.auth().currentUser?.uid == uid else { return }
    try sync.bind(patient:uid,admin:admin,plan:TrialPlan(ids:ids,snooze:snooze,retry:retry))
    actions.refresh()
    await reconcile()
  }

  private func changed(_ failed: Bool) {
    if failed { watching = nil; return }
    Task { await start() }
  }
  private func unlink() throws {
    try sync.box().change { $0.owner = nil; $0.plan = nil; $0.follow = nil; $0.prompt = nil; $0.completed = nil }
    actions.refresh()
    for a in try manager.alarms { try manager.cancel(id:a.id) }
  }

  func reconcile() async {
    if installing { rerun = true; return }
    installing = true
    defer { installing = false }
    repeat {
      rerun = false
      do { try await install() }
      catch {
        problem = error.localizedDescription
        actions.note("daily_setup_failed",problem)
      }
    } while rerun
  }

  private func install() async throws {
    let state = try sync.box().read()
    guard let plan = state.plan, manager.authorizationState == .authorized else { return }
    let now = Date()
    var keep = Set<UUID>()
    let slots = try plan.ids.keys.sorted().map(DailySlot.init)
    for slot in slots {
      let omit = state.completed.flatMap { $0.slot == slot.label && $0.due > now ? $0.due : nil }
      let schedule = slot.schedule(skipping:omit)
      let primary = slot.primaryID(skipping:omit)
      keep.insert(primary)
      if try manager.alarms.contains(where: { slot.matches($0, skipping:omit) }) { continue }
      _ = try await manager.schedule(id:primary,configuration:actions.config(slot:slot.label,follow:nil,schedule:schedule))
      guard try manager.alarms.contains(where: { slot.matches($0, skipping:omit) }) else {
        throw TrialError("Daily alarm not verified.")
      }
      for old in try manager.alarms where slot.owns(old) && old.id != primary {
        try manager.cancel(id:old.id)
      }
      actions.note("daily_primary_registered","id=\(primary); skipped=\(String(describing:omit))",slot:slot.label)
    }
    let current = plan.latest(at:now)
    if let f = state.follow, f.dose == current, f.dose != state.completed {
      keep.insert(f.id)
      if f.deadline > now, !actions.changing.contains(f.id),
        try !manager.alarms.contains(where: { $0.id == f.id }) {
        _ = try await manager.schedule(id:f.id,configuration:actions.config(slot:f.dose.slot,follow:f.id,schedule:.fixed(f.deadline)))
        actions.note("daily_follow_recovered","id=\(f.id)",slot:f.dose.slot,dose:f.dose)
      }
    }
    if let current, current != state.completed, state.follow?.dose != current, current != state.prompt,
       try manager.alarms.contains(where: { $0.id == current.backupID && current.backupTime <= now }) {
      keep.insert(current.backupID)
    }
    for dose in state.backups(at:now) {
      keep.insert(dose.backupID)
      if try manager.alarms.contains(where: { $0.id == dose.backupID && $0.schedule == .fixed(dose.backupTime) }) { continue }
      guard dose.backupTime > Date() else { rerun = true; return }
      let config = actions.config(slot:dose.slot,follow:dose.backupID,schedule:.fixed(dose.backupTime))
      _ = try await manager.schedule(id:dose.backupID,configuration:config)
      guard try manager.alarms.contains(where: { $0.id == dose.backupID && $0.schedule == .fixed(dose.backupTime) }) else {
        throw TrialError("Backup not verified.")
      }
      actions.note("daily_backup_registered","id=\(dose.backupID); deadline=\(dose.backupTime.ISO8601Format())",slot:dose.slot,dose:dose)
    }
    let fresh = try sync.box().read()
    guard fresh.plan != nil else {
      for a in try manager.alarms { try manager.cancel(id:a.id) }
      return
    }
    guard fresh.plan == plan, fresh.follow == state.follow, fresh.completed == state.completed else {
      rerun = true; return
    }
    if let f = fresh.follow, actions.changing.contains(f.id) { return }
    for a in try manager.alarms {
      if !keep.contains(a.id) {
        try manager.cancel(id:a.id)
        actions.note("daily_alarm_retired","id=\(a.id)")
      } else if a.state == .alerting, let slot = slots.first(where: { $0.owns(a) }),
        current?.slot != slot.label || current == state.completed || state.follow?.dose == current {
        try manager.stop(id:a.id)
        actions.note("daily_primary_retired","id=\(a.id)",slot:slot.label)
      }
    }
    problem = ""
  }
}

@main
struct DailyTrialApp: App {
  @Environment(\.scenePhase) private var phase
  @ObservedObject var trial = Trial.shared
  @ObservedObject var actions = TrialActions.shared

  private func button(_ title: String, _ action: TrialActions.Action, _ dose: TrialDose) -> some View {
    Button {
      Task {
        do { try await actions.act(action,slot:dose.slot,token:nil,displayed:dose) }
        catch { actions.note("daily_response_failed",error.localizedDescription,slot:dose.slot,dose:dose) }
      }
    } label: {
      Text(title).font(.title.bold()).frame(maxWidth:.infinity,minHeight:86)
    }
    .buttonStyle(.borderedProminent).tint(.teal).foregroundStyle(.black)
    .accessibilityLabel(title)
  }

  @ViewBuilder private func patient(at now: Date) -> some View {
    let state = actions.snapshot
    if trial.signInNeeded {
      Button("Sign in with Google") { Task { await trial.start(interactive:true) } }
    } else if let dose = state.active(at:now) {
      VStack(spacing:24) {
        button("Yes, I did",.appDid,dose)
        button("Yes, I will",.appWill,dose)
      }.id(dose.eventID).onAppear {
        actions.note("daily_prompt_presented","Response screen appeared",slot:dose.slot,dose:dose)
      }
    } else if trial.managerDenied {
      Text("Allow alarms in Settings.")
    } else if let plan = state.plan, let next = plan.next(after:now, excluding:state.completed) {
      let follow = state.follow
      let snoozed = follow?.dose == plan.latest(at:now) && (follow?.deadline ?? .distantPast) > now
      let time = snoozed ? (follow?.deadline ?? next.due) : next.due
      VStack(spacing:22) {
        Text(snoozed ? "Next reminder" : "Next dose").font(.title2)
        if !Calendar.current.isDateInToday(time) { Text(time,format:.dateTime.weekday(.wide)) }
        Text(time,style:.time).font(.system(size:62,weight:.semibold,design:.rounded))
          .minimumScaleFactor(0.5).lineLimit(1)
        if let early = state.early(at:now), !snoozed { button("Yes, I did",.appDid,early) }
      }
    } else if !trial.problem.isEmpty {
      Text(trial.problem)
    } else if state.plan != nil {
      Text("No upcoming dose")
    }
  }

  var body: some Scene {
    WindowGroup {
      TimelineView(.periodic(from:.now,by:1)) { context in
        patient(at:context.date).padding(28)
      }
      .task { await trial.observe() }
      .task(id:phase) {
        if phase == .active { await trial.start() }
      }
      .onChange(of:phase) { _, new in actions.note("daily_app_phase",String(describing:new)) }
      .onReceive(NotificationCenter.default.publisher(for:UIApplication.significantTimeChangeNotification)) { _ in
        Task { await trial.start() }
      }
      .onOpenURL { _ = GIDSignIn.sharedInstance.handle($0) }
    }
  }
}
