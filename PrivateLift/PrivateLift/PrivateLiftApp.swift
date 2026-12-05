//
//  PrivateLiftApp.swift
//  PrivateLift
//
//  Created by Jeremiah Nelson on 5/31/26.
//

import SwiftUI
import SwiftData
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

@inline(__always)
func debugLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print(message())
    #endif
}

class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationDelegate()

    override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        debugLog("[Notification] willPresent fired: \(notification.request.content.title) — \(notification.request.content.body)")
        // Show banner + sound + list (Notification Center) even when the app is in the foreground
        completionHandler([.banner, .sound, .list])
    }
}

@main
struct PersonalLiftApp: App {
    @State private var database: DatabaseLoader

    init() {
        // Set up notification delegate before anything else
        _ = NotificationDelegate.shared
        // Notification permission is requested the first time a rest timer starts
        // (RestTimerManager), when the prompt has an obvious reason, not at first launch.

        // Load now, not on first appear: background launches (Watch set transfers, fetch) need the
        // store too. If the phone has not been unlocked since boot, this waits instead of failing.
        let loader = DatabaseLoader()
        loader.load()
        _database = State(initialValue: loader)
    }

    var body: some Scene {
        WindowGroup {
            DatabaseGate(database: database)
        }
    }
}

/// Owns the ModelContainer. A failed or deferred load is retried when the phone is unlocked
/// and whenever the app becomes active, so a transient failure never needs a destructive reset.
@MainActor
@Observable
final class DatabaseLoader {
    enum Status {
        case loading
        /// Store exists but data protection hides it (no unlock since boot). Retried on unlock.
        case waitingForUnlock
        case loaded(ModelContainer)
        case failed(String)
    }

    private(set) var state: Status = .loading
    @ObservationIgnored private var unlockObserver: NSObjectProtocol?

    let appSupport: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init() {
        #if canImport(UIKit)
        unlockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.load() }
        }
        #endif
    }

    var container: ModelContainer? {
        if case .loaded(let container) = state { return container }
        return nil
    }

    /// Safe to call repeatedly; does nothing once loaded.
    func load() {
        guard container == nil else { return }

        // Probe before touching SwiftData or UserDefaults: both are unreadable before first unlock,
        // and UserDefaults would report iCloudSyncEnabled = false and get that written back.
        if StoreFiles.isStoreLocked(in: appSupport) {
            debugLog("Store is protected until first unlock; deferring load.")
            state = .waitingForUnlock
            return
        }

        // Daily snapshot of the closed store files, before SwiftData opens them.
        var todaysSnapshot: URL? = nil
        do { todaysSnapshot = try StoreFiles.snapshotIfDue(in: appSupport) } catch {
            debugLog("Daily store snapshot failed: \(error.localizedDescription)")
        }

        // RoutineTemplate / RoutineExerciseTarget were removed in 1.3.3 (never shown in the UI);
        // SwiftData's lightweight migration drops their tables from existing stores.
        let schema = Schema([
            UserPreferences.self,
            WorkoutSession.self,
            WorkoutSet.self,
            CustomExercise.self
        ])

        // ── Single store URL ──────────────────────────────────────────────────────
        // Both "local only" and "iCloud sync" modes point at the SAME SQLite file.
        // Toggling iCloud simply tells CloudKit to start/stop syncing that file.
        // No data is lost, no migration is required.
        let storeURL = StoreFiles.storeURL(in: appSupport)

        let iCloudEnabled = UserDefaults.standard.bool(forKey: "iCloudSyncEnabled")
        let cloudKitMode: ModelConfiguration.CloudKitDatabase = iCloudEnabled ? .automatic : .none
        let config = ModelConfiguration(url: storeURL, cloudKitDatabase: cloudKitMode)

        var resolvedContainer: ModelContainer? = nil
        var failureMessage: String? = nil

        do {
            resolvedContainer = try ModelContainer(for: schema, configurations: [config])
            debugLog("ModelContainer initialized successfully. iCloud Sync: \(iCloudEnabled)")
            // Clear any previous sync error now that we loaded cleanly
            UserDefaults.standard.removeObject(forKey: "iCloudSyncError")
        } catch {
            if iCloudEnabled {
                // iCloud init failed — record the error and fall back to local-only
                // on the same file so data is never lost.
                let nsError = error as NSError
                let detail = "Error: \(nsError.localizedDescription) (Code \(nsError.code), Domain: \(nsError.domain))"
                debugLog("iCloud ModelContainer failed: \(detail). Falling back to local-only...")
                UserDefaults.standard.set(detail, forKey: "iCloudSyncError")
                UserDefaults.standard.set(false, forKey: "iCloudSyncEnabled")

                let fallback = ModelConfiguration(url: storeURL, cloudKitDatabase: .none)
                do {
                    resolvedContainer = try ModelContainer(for: schema, configurations: [fallback])
                    debugLog("Local-only ModelContainer fallback initialized successfully.")
                } catch {
                    failureMessage = Self.describe(error, prefix: "Could not initialize fallback database")
                }
            } else {
                failureMessage = Self.describe(error, prefix: "Could not initialize local database")
            }
        }

        guard let container = resolvedContainer else {
            let message = failureMessage ?? "Unknown storage error."
            debugLog(message)
            // A copy of a store that will not open is not a restore point; the original stays in place.
            if let todaysSnapshot { try? FileManager.default.removeItem(at: todaysSnapshot) }
            state = .failed(message)
            return
        }
        state = .loaded(container)

        // Configure context-dependent services now that the store is open
        let context = container.mainContext
        WatchConnectivityManager.shared.configure(context: context)

        let fetchDescriptor = FetchDescriptor<UserPreferences>()
        if let prefs = (try? context.fetch(fetchDescriptor))?.first {
            if prefs.iCloudSyncEnabled != iCloudEnabled {
                prefs.iCloudSyncEnabled = iCloudEnabled
                try? context.save()
                debugLog("Synchronized DB iCloudSyncEnabled → \(iCloudEnabled)")
            }
        }
    }

    /// SwiftDataError's description is just "error 1"; the underlying Core Data/SQLite error is the useful part.
    private static func describe(_ error: Error, prefix: String) -> String {
        let ns = error as NSError
        var text = "\(prefix): \(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            text += "\nUnderlying: \(underlying.localizedDescription) [\(underlying.domain) \(underlying.code)]"
        }
        return text
    }

    /// Moves the current store aside (never deletes) and starts with an empty one.
    func startFresh() throws {
        try StoreFiles.moveAside(in: appSupport, label: "reset")
        load()
    }

    func restore(snapshot: URL) throws {
        try StoreFiles.restore(snapshot: snapshot, in: appSupport)
        load()
    }
}

/// Shows the app once the store is open, and retries the load each time the app becomes active.
struct DatabaseGate: View {
    let database: DatabaseLoader
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch database.state {
            case .loaded(let container):
                ContentView()
                    .modelContainer(container)
            case .loading, .waitingForUnlock:
                ProgressView("Opening your workouts…")
            case .failed(let message):
                DatabaseRecoveryView(database: database, errorMessage: message)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { database.load() }
        }
    }
}

struct DatabaseRecoveryView: View {
    let database: DatabaseLoader
    let errorMessage: String
    @State private var copied = false
    @State private var confirmStartFresh = false
    @State private var actionError: String?

    private var latestSnapshot: URL? { StoreFiles.dailySnapshots(in: database.appSupport).first }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .scaledFont(size: 54)
                    .foregroundColor(.red)
                    .accessibilityHidden(true)

                Text("Can't Open Your Workouts")
                    .font(.title)
                    .fontWeight(.black)
                    .multilineTextAlignment(.center)

                Text("Your workout data has not been deleted. This is often temporary: try again, or close Personal Lift completely and reopen it.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)

                Text(errorMessage)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding()
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(8)
                    .padding(.horizontal)

                VStack(spacing: 12) {
                    Button {
                        database.load()
                    } label: {
                        Label("Try Again", systemImage: "arrow.clockwise")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.blue)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }

                    if let snapshot = latestSnapshot {
                        Button {
                            run { try database.restore(snapshot: snapshot) }
                        } label: {
                            Label("Restore Backup from \(StoreFiles.snapshotDay(snapshot))", systemImage: "clock.arrow.circlepath")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding()
                                .background(Color.blue.opacity(0.15))
                                .foregroundColor(.blue)
                                .cornerRadius(12)
                        }
                    }

                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = errorMessage
                        copied = true
                        #endif
                    } label: {
                        Label(copied ? "Copied to Clipboard" : "Copy Diagnostic Details", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.blue.opacity(0.15))
                            .foregroundColor(.blue)
                            .cornerRadius(12)
                    }

                    Button(role: .destructive) {
                        confirmStartFresh = true
                    } label: {
                        Text("Start Fresh…")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal)
            }
            .padding()
        }
        .confirmationDialog("Start with an empty database?", isPresented: $confirmStartFresh, titleVisibility: .visible) {
            Button("Start Fresh", role: .destructive) {
                run { try database.startFresh() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current workouts will not appear in the app. They are moved to a backup folder on this iPhone, not deleted, so they can still be recovered. Try Again first if you have not.")
        }
        .alert("Couldn't Complete That", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
    }

    private func run(_ action: () throws -> Void) {
        do { try action() } catch { actionError = error.localizedDescription }
    }
}
