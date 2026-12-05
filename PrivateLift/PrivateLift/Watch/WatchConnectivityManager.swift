// WatchConnectivityManager.swift
import Foundation
import WatchConnectivity
import SwiftData
import CoreData

/// Manages communication between the iPhone app and the Apple Watch extension.
final class WatchConnectivityManager: NSObject, WCSessionDelegate {
    static let shared = WatchConnectivityManager()
    private var session: WCSession?
    private var modelContext: ModelContext?
    private var isObserverSetup = false
    /// Sets that arrived before the store was open (e.g. a background launch before first unlock).
    /// WatchConnectivity treats a transfer as delivered once the delegate returns, so dropping it loses the set.
    // ponytail: memory only; if iOS ends the process before the store opens these are lost.
    // Upgrade path: append to a file with FileProtectionType.none and replay it in configure(context:).
    @MainActor private var pendingWatchSets: [[String: Any]] = []

    private override init() {
        super.init()
        if WCSession.isSupported() {
            session = WCSession.default
            session?.delegate = self
            session?.activate()
        }
    }

    /// Provide the SwiftData model context so we can fetch data.
    func configure(context: ModelContext) {
        self.modelContext = context
        setupObserver()
        Task { @MainActor in
            let pending = pendingWatchSets
            pendingWatchSets.removeAll()
            for set in pending { saveSetFromWatch(set) }
            sendUserDataToWatch()
        }
    }

    private func setupObserver() {
        guard !isObserverSetup else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(contextDidSave),
            name: .NSManagedObjectContextDidSave,
            object: nil
        )
        isObserverSetup = true
    }

    @objc private func contextDidSave(notification: Notification) {
        // Run on MainActor to safely read from ModelContext
        Task { @MainActor in
            sendUserDataToWatch()
        }
    }

    // MARK: - WCSessionDelegate
    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated {
            Task { @MainActor in
                sendUserDataToWatch()
            }
        }
    }

    #if os(iOS)
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif

    // MARK: - User Info (Background Queued Transfers)
    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String : Any]) {
        Task { @MainActor in
            saveSetFromWatch(userInfo)
        }
    }

    // MARK: - Message Handling (Interactive Fallback)
    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        guard let request = message["request"] as? String else { return }

        switch request {
        case "todaySummary":
            Task { @MainActor in
                let summary = fetchTodaySummary()
                replyHandler(["summary": summary])
            }
        case "exercises":
            Task { @MainActor in
                let list = fetchExercises()
                replyHandler(["exercises": list])
            }
        case "logSet":
            Task { @MainActor in
                saveSetFromWatch(message)
                replyHandler(["success": true])
            }
        default:
            break
        }
    }

    // MARK: - Data Synchronization

    @MainActor
    func sendUserDataToWatch() {
        guard let session = session, session.activationState == .activated else { return }
        
        let summary = fetchTodaySummary()
        let exercises = fetchExercises()
        
        let prefsFetch = FetchDescriptor<UserPreferences>()
        let weightUnit = (try? modelContext?.fetch(prefsFetch))?.first?.weightUnit ?? "lbs"
        
        let payload: [String: Any] = [
            "todaySummary": summary,
            "exercises": exercises,
            "weightUnit": weightUnit
        ]
        
        do {
            try session.updateApplicationContext(payload)
            debugLog("WatchConnectivityManager: successfully updated application context on watch: \(payload)")
        } catch {
            debugLog("WatchConnectivityManager: failed to update application context: \(error.localizedDescription)")
        }
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    @MainActor
    private func fetchTodaySummary() -> [String: Any] {
        guard let context = modelContext else { return ["setCount": 0, "totalWeight": 0.0] }
        let today = WatchConnectivityManager.dayFormatter.string(from: Date())
        let fetch = FetchDescriptor<WorkoutSet>(predicate: #Predicate { $0.session?.dateString == today })
        let sets = (try? context.fetch(fetch)) ?? []
        let totalWeight = sets.reduce(0.0) { $0 + ($1.weight * Double($1.reps)) }
        return ["setCount": sets.count, "totalWeight": totalWeight]
    }

    @MainActor
    private func fetchExercises() -> [[String: Any]] {
        guard let context = modelContext else { return [] }
        let fetch = FetchDescriptor<CustomExercise>(sortBy: [SortDescriptor(\.orderIndex)])
        let exercises = (try? context.fetch(fetch)) ?? []
        return exercises.map { ex in
            [
                "name": ex.name,
                "displayName": ex.displayName,
                "colorHex": ex.colorHex
            ]
        }
    }

    @MainActor
    private func saveSetFromWatch(_ message: [String: Any]) {
        guard let context = modelContext else {
            debugLog("WatchConnectivityManager: store not open yet; holding set until it is")
            pendingWatchSets.append(message)
            return
        }
        guard let exercise = message["exercise"] as? String else {
            debugLog("WatchConnectivityManager Error: 'exercise' is missing or not a String in message: \(message)")
            return
        }
        guard let weightNum = message["weight"] as? NSNumber else {
            debugLog("WatchConnectivityManager Error: 'weight' is missing or not a number in message: \(message)")
            return
        }
        guard let repsNum = message["reps"] as? NSNumber else {
            debugLog("WatchConnectivityManager Error: 'reps' is missing or not a number in message: \(message)")
            return
        }
        guard let rpeNum = message["rpe"] as? NSNumber else {
            debugLog("WatchConnectivityManager Error: 'rpe' is missing or not a number in message: \(message)")
            return
        }
        guard let setType = message["setType"] as? String else {
            debugLog("WatchConnectivityManager Error: 'setType' is missing or not a String in message: \(message)")
            return
        }

        let weight = weightNum.doubleValue
        let reps = repsNum.intValue
        let rpe = rpeNum.doubleValue

        let timestamp = message["timestamp"] as? Date ?? Date()
        let today = WatchConnectivityManager.dayFormatter.string(from: timestamp)
        let sessionFetch = FetchDescriptor<WorkoutSession>(predicate: #Predicate { $0.dateString == today })

        do {
            let session: WorkoutSession
            if let existing = try context.fetch(sessionFetch).first {
                session = existing
            } else {
                session = WorkoutSession(dateString: today)
                context.insert(session)
            }

            let newSet = WorkoutSet(
                exercise: exercise,
                weight: weight,
                reps: reps,
                rpe: rpe,
                setType: setType,
                timestamp: timestamp
            )
            newSet.session = session
            context.insert(newSet)
            try context.save()
            if let prefs = (try? context.fetch(FetchDescriptor<UserPreferences>()))?.first, prefs.appleHealthEnabled {
                HealthKitService.shared.syncSession(dateString: session.dateString, sets: session.sets ?? [], unit: prefs.weightUnit)
            }
            debugLog("WatchConnectivityManager: saved set logged from watch: \(exercise) \(weight)x\(reps)")
        } catch {
            debugLog("WatchConnectivityManager: failed to save watch set: \(error.localizedDescription)")
        }
    }
}
