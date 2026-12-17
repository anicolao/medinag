import FirebaseAuth
import FirebaseCore
import FirebaseFirestore
import Foundation
import Network
import UIKit

@MainActor
final class StopSync {
  static let shared = StopSync()
  private let path = NWPathMonitor()
  private var work: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var background = UIBackgroundTaskIdentifier.invalid
  private init() {
    path.pathUpdateHandler = { p in
      if p.status == .satisfied { Task { @MainActor in StopSync.shared.kick() } }
    }
    path.start(queue: DispatchQueue(label: "medinag.daily-stop-connectivity"))
  }
  func box() throws -> StopOutbox {
    try StopOutbox(file: TrialLog.file().deletingLastPathComponent().appendingPathComponent("daily-stop-outbox.json"))
  }
  func bind(patient: String, admin: String, plan: TrialPlan) throws {
    let owner = StopOutbox.Owner(patient: patient, administrator: admin)
    try box().change {
      if $0.owner != owner || $0.plan == nil {
        $0.prompt = nil; $0.completed = nil; $0.follow = nil; $0.armedSince = Date()
      } else if $0.plan?.ids != plan.ids {
        let now = Date()
        if plan.latest(at:now) != $0.plan?.latest(at:now) {
          $0.prompt = nil; $0.follow = nil; $0.armedSince = now
        }
      }
      $0.armedSince = $0.armedSince ?? .distantPast
      $0.owner = owner; $0.plan = plan
    }
    kick()
  }
  func capture(slot: String, at date: Date) throws {
    try box().enqueue(slot, at: date, zone: TimeZone.current.identifier,
      build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown")
    kick()
  }
  func kick() {
    guard work == nil else { return }
    do { guard !(try box().read().pending.isEmpty) else { return } }
    catch { try? TrialLog.note("outbox_read_failed \(error.localizedDescription)"); return }
    retry?.cancel(); retry = nil
    if FirebaseApp.app() == nil { FirebaseApp.configure() }
    background = UIApplication.shared.beginBackgroundTask(withName: "Sync alarm response") { [weak self] in
      Task { @MainActor in self?.endBackground() }
    }
    work = Task {
      defer { work = nil; endBackground() }
      do {
        let outbox = try box()
        while let user = Auth.auth().currentUser,
          let receipt = try outbox.read().pending.first(where: { $0.owner.patient == user.uid }) {
          try await Self.commit(receipt)
          try outbox.change { $0.pending.removeAll { $0.id == receipt.id } }
        }
        if !(try outbox.read().pending.isEmpty) { scheduleRetry() }
      } catch {
        try? TrialLog.note("stop_upload_deferred \(error.localizedDescription)")
        scheduleRetry()
      }
    }
  }
  private func endBackground() {
    if background != .invalid { UIApplication.shared.endBackgroundTask(background); background = .invalid }
  }
  private func scheduleRetry() {
    retry?.cancel()
    retry = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
      self?.kick()
    }
  }
  nonisolated private static func commit(_ r: StopOutbox.Receipt) async throws {
    let db = Firestore.firestore()
    let ref = db.document("administrators/\(r.owner.administrator)/deviceEvents/\(r.id.uuidString)")
    _ = try await db.runTransaction { tx, errorPointer in
      do {
        // If the previous commit succeeded but ACK/local deletion didn't, adopt
        // the existing record. Never replace its original receivedAt.
        guard !(try tx.getDocument(ref)).exists else { return nil }
        let kind = r.kind ?? "daily_alarm_stop"
        var applied = ""
        if let dose = r.dose, ["daily_app_did", "daily_app_will", "daily_alarm_will"].contains(kind) {
          let event = db.document("administrators/\(r.owner.administrator)/medicationEvents/\(dose.eventID)")
          let snapshot = try tx.getDocument(event)
          if let time = snapshot.get("scheduledTime") as? Timestamp, time.dateValue() == dose.due,
             ["pending","snoozed"].contains(snapshot.get("status") as? String ?? "") {
            if kind == "daily_app_did" {
              tx.updateData(["status":"completed","completedAt":Timestamp(date:r.tapped),
                "updatedAt":FieldValue.serverTimestamp()], forDocument:event)
            } else {
              tx.updateData(["status":"snoozed","snoozeCount":FieldValue.increment(Int64(1)),
                "lastSnoozedAt":Timestamp(date:r.tapped),"updatedAt":FieldValue.serverTimestamp()], forDocument:event)
            }
            applied = "; medicationEventUpdated=true"
          } else { applied = "; medicationEventUpdated=false" }
        }
        tx.setData(["patientUid": r.owner.patient, "kind": kind,
          "eventId": r.dose?.eventID ?? "daily-\(r.slot)", "observedAt": Timestamp(date: r.tapped),
          "detail": "scheduledLocalTime=\(r.slot); timeZone=\(r.zone); \(r.detail ?? "action=stop")\(applied)",
          "receivedAt": FieldValue.serverTimestamp(), "build": r.build], forDocument: ref)
      } catch { errorPointer?.pointee = error as NSError }
      return nil
    }
  }
}
