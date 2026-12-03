import FirebaseAuth
import FirebaseFirestore
import Foundation
import OSLog
import UIKit
import UserNotifications

/// A real APNs wake and an already-running Firestore listener are deliberately
/// separate evidence sources. Neither is proof of audible presentation.
@MainActor
final class PhoneStatus: NSObject {
  static let shared = PhoneStatus()
  private var token: String?
  private var pushError = ""
  private let logger = Logger(subsystem: "org.boardgamescafe.medinag", category: "PhoneStatus")
  private var listener: ListenerRegistration?
  private var listeningFor = ""
  private var handling = Set<String>()
  private var listenerReady = false
  private struct Receipt: Codable, Sendable {
    let id: String, administratorID: String, patientID: String, deviceID: String, source: String
    let received: Date
    var outcome: String?
  }
  private var receipts: [Receipt] = []
  private var receiptFile: URL? { try? PatientAlarmDisk.url().deletingLastPathComponent().appendingPathComponent("phone-pings.json") }
  override init() {
    super.init()
    if let url = receiptFile, let data = try? Data(contentsOf: url),
      let saved = try? JSONDecoder().decode([Receipt].self, from: data) { receipts = saved }
  }
  private func save() throws {
    guard let url = receiptFile else { throw CocoaError(.fileNoSuchFile) }
    try JSONEncoder().encode(receipts).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
  func register(_ application: UIApplication) {
    #if !E2E
    application.registerForRemoteNotifications()
    #endif
  }
  func registered(_ data: Data) {
    token = data.map { String(format: "%02x", $0) }.joined()
    pushError = ""
    PatientSession.shared.scheduleFlush()
  }
  func registrationFailed(_ error: Error) {
    pushError = error.localizedDescription
    PatientSession.shared.scheduleFlush()
  }
  func reportUploadFailure(_ error: Error) {
    pushError = "Phone status upload failed: \(error.localizedDescription)"
    logger.error("\(self.pushError, privacy: .public)")
  }
  func stop() { listener?.remove(); listener = nil; listeningFor = ""; listenerReady = false }

  func observe(_ state: PatientAlarmState, forceRestart: Bool = false) {
    guard FirebaseBootstrap.configure(), let context = state.context,
      Auth.auth().currentUser?.uid == context.patientID else { stop(); return }
    let key = "\(context.patientID)/\(context.plan.id)/\(state.deviceID)"
    guard forceRestart || key != listeningFor else { return }
    stop(); listeningFor = key
    listener = Firestore.firestore().collection("administrators/\(context.plan.id)/phonePings")
      .whereField("patientUid", isEqualTo: context.patientID)
      .addSnapshotListener(includeMetadataChanges: true) { snapshot, _ in
        // This path is only a foreground fallback, not a simulated APNs wake.
        Task { @MainActor in
          guard UIApplication.shared.applicationState == .active else { return }
          if let snapshot, !snapshot.metadata.isFromCache && !self.listenerReady {
            self.listenerReady = true
            PatientSession.shared.scheduleFlush()
          }
          for doc in snapshot?.documents ?? [] {
            guard doc.data()["deviceId"] as? String == state.deviceID,
              doc.data()["completedAt"] == nil,
              let requested = doc.data()["requestedAt"] as? Timestamp,
              Date().timeIntervalSince(requested.dateValue()) < 120 else { continue }
            _ = await self.receive(id: doc.documentID, administratorID: context.plan.id,
              deviceID: state.deviceID, source: "firestore_foreground")
          }
        }
      }
  }
  func receive(id: String, administratorID: String, deviceID: String, source: String) async -> Bool {
    let cached = await PatientAlarmEngine.shared.snapshot()
    guard let context = cached.context, context.plan.id == administratorID,
      cached.deviceID == deviceID, !id.contains("/"), !handling.contains(id) else { return false }
    handling.insert(id); defer { handling.remove(id) }
    if receipts.contains(where: { $0.id == id && $0.outcome != nil }) { return true }
    do {
      if !receipts.contains(where: { $0.id == id }) {
        receipts.append(.init(id: id, administratorID: administratorID, patientID: context.patientID,
          deviceID: deviceID, source: source, received: Date()))
        try save() // retain actual receipt even if offline or process expires
      }
      _ = await PatientAlarmEngine.shared.run(.reconcile) // cached registration before any network
      PatientSession.shared.scheduleFlush()
      guard Auth.auth().currentUser?.uid == context.patientID else { return false }
      // A receipt is evidence of execution, not of a completed reconciliation.
      // Publish the durable receipt before the slower server refresh/readback;
      // the cached OS repair above still has priority over all network work.
      if let receipt = receipts.first(where: { $0.id == id }) {
        try await Self.acknowledge(receipt, database: Firestore.firestore())
      }
      let directory = FirebasePatientDirectory()
      async let refreshedContext = directory.backgroundRefreshContext(userID: context.patientID, source: .server)
      async let refreshedEvents = FirebaseFollowedPlanRepository(administratorID: administratorID).fetchEvents(source: .server)
      let fresh = try await refreshedContext
      try Task.checkCancellation()
      guard let fresh, fresh.administratorID == administratorID else { return false }
      var updated = context
      updated.plan.snoozeIntervalMinutes = fresh.snoozeIntervalMinutes
      updated.plan.repeatIntervalMinutes = fresh.repeatIntervalMinutes
      let events = try await refreshedEvents
      try Task.checkCancellation()
      guard Auth.auth().currentUser?.uid == context.patientID,
        (await PatientAlarmEngine.shared.snapshot()).context?.patientID == context.patientID else { return false }
      let result = await PatientAlarmEngine.shared.run(.importEvents(updated, events))
      // Initial permission setup can finish without an SDK error but still
      // have zero registrations. Never label that a verified future alert.
      let verified = result.lastFailure == nil && result.verifiedAlarmIDs.count == 1
        && (result.verifiedThrough ?? .distantPast) > Date()
      if let index = receipts.firstIndex(where: { $0.id == id }) {
        receipts[index].outcome = verified ? "verified" : "failed"
        try save()
      }
      try await upload(result, source: source)
      await PatientSession.shared.reload()
      return verified
    } catch { PatientSession.shared.scheduleFlush(); return false }
  }

  func upload(_ state: PatientAlarmState, source: String = "app_execution") async throws {
    guard let context = state.context, Auth.auth().currentUser?.uid == context.patientID else { return }
    let db = Firestore.firestore()
    if let token {
      try await db.document("patients/\(context.patientID)/pushDevices/\(state.deviceID)")
        .setData(["token": token,
          "environment": Bundle.main.object(forInfoDictionaryKey: "MEDINAGPushEnvironment") as? String ?? "production",
          "updatedAt": FieldValue.serverTimestamp()])
    }
    let center = UNUserNotificationCenter.current()
    let pending = await center.pendingNotificationRequests()
    let settings = await center.notificationSettings()
    let request = pending.min { (($0.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() ?? .distantFuture) < (($1.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() ?? .distantFuture) }
    let report: [String: Any] = [
      "patientUid": context.patientID, "deviceId": state.deviceID, "schedulerMode": "single",
      "lastSeenAt": FieldValue.serverTimestamp(), "observedAt": Timestamp(date: Date()),
      "nextAlertAt": (request?.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate().map { Timestamp(date: $0) } as Any? ?? NSNull(),
      "nextEventId": request?.content.userInfo["eventID"] as? String ?? "",
      "nextRequestId": request?.identifier ?? "", "pendingCount": pending.count,
      "nextDoseAt": state.nextDose(at: Date()).map { Timestamp(date: $0.scheduledTime) } as Any? ?? NSNull(),
      "authorized": settings.authorizationStatus == .authorized,
      "soundEnabled": settings.soundSetting == .enabled,
      "criticalEnabled": settings.criticalAlertSetting == .enabled,
      "timeZone": TimeZone.autoupdatingCurrent.identifier,
      "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
      "lastFailure": state.lastFailure ?? "", "source": source,
      "pushError": pushError.hasPrefix("Phone status upload failed:") ? "" : pushError,
      "foregroundListenerReady": listenerReady && UIApplication.shared.applicationState == .active,
    ]
    try await db.document("administrators/\(context.plan.id)/phoneStatus/\(context.patientID)").setData(report, merge: true)
    if pushError.hasPrefix("Phone status upload failed:") { pushError = "" }
    // Idempotent immutable receipt timestamp. Server receipt is distinct from
    // the device's original timestamp when an offline outbox is uploaded later.
    for receipt in receipts where receipt.patientID == context.patientID && receipt.administratorID == context.plan.id {
      try await Self.acknowledge(receipt, database: db)
      if receipt.outcome != nil { receipts.removeAll { $0.id == receipt.id }; try save() }
    }
  }
  nonisolated private static func acknowledge(_ receipt: Receipt, database db: Firestore) async throws {
      let ref = db.document("administrators/\(receipt.administratorID)/phonePings/\(receipt.id)")
      _ = try await db.runTransaction { transaction, error in
        do {
          let doc = try transaction.getDocument(ref)
          guard doc.exists, doc.data()?["deviceId"] as? String == receipt.deviceID else { return nil }
          var data: [String: Any] = [:]
          if doc.data()?["receivedAt"] == nil {
            data = ["receivedAt": FieldValue.serverTimestamp(), "receivedOnDeviceAt": Timestamp(date: receipt.received), "receiptSource": receipt.source]
          }
          if let outcome = receipt.outcome, doc.data()?["completedAt"] == nil {
            data["completedAt"] = FieldValue.serverTimestamp(); data["outcome"] = outcome
          }
          if !data.isEmpty { transaction.updateData(data, forDocument: ref) }
          return nil
        } catch let failure { error?.pointee = failure as NSError; return nil }
      }
  }
}

extension PatientAppDelegate {
  func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    PhoneStatus.shared.registered(deviceToken)
  }
  func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    PhoneStatus.shared.registrationFailed(error)
  }
  func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
    fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
    guard userInfo["kind"] as? String == "medinag-phone-ping",
      let id = userInfo["pingId"] as? String, let admin = userInfo["administratorId"] as? String,
      let device = userInfo["deviceId"] as? String else { completionHandler(.noData); return }
    let completion = PingCompletion(completionHandler)
    let work = Task { @MainActor in
      let success = await PhoneStatus.shared.receive(id: id, administratorID: admin, deviceID: device, source: "apns")
      completion.finish(success ? .newData : .failed)
    }
    // A real runtime deadline, not a test delay. Never strand UIKit's callback
    // behind an offline Firestore request. Late continuations check cancellation.
    DispatchQueue.main.asyncAfter(deadline: .now() + 25) { work.cancel(); completion.finish(.failed) }
  }
}
@MainActor private final class PingCompletion {
  private var callback: ((UIBackgroundFetchResult) -> Void)?
  init(_ callback: @escaping (UIBackgroundFetchResult) -> Void) { self.callback = callback }
  func finish(_ result: UIBackgroundFetchResult) { let call = callback; callback = nil; call?(result) }
}
