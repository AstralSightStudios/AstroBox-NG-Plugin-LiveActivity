import Foundation
@preconcurrency import ActivityKit

private func macLiveActivityLog(_ message: String) {
    fputs("[live-activity][macOS] \(message)\n", stderr)
}

private func isRunningInLiveActivityCapableAppBundle() -> Bool {
    guard Bundle.main.bundleURL.pathExtension == "app" else {
        return false
    }
    guard let supported = Bundle.main.object(forInfoDictionaryKey: "NSSupportsLiveActivities") as? Bool,
          supported else {
        return false
    }
    return true
}

@available(macOS 27.3, *)
private enum MacLiveActivityCommand: Sendable {
    case cleanupOrphans
    case endStale(Activity<LiveActivityAttributes>)
    case update(UpdateLiveActivityRequest)
    case remove(RemoveLiveActivityRequest)
}

@available(macOS 27.3, *)
private final class MacActivityManager: @unchecked Sendable {
    static let shared = MacActivityManager()

    private let lock = NSLock()
    private var activitiesById: [String: Activity<LiveActivityAttributes>] = [:]
    private var endingActivityIds: Set<String> = []

    private let commandContinuation: AsyncStream<MacLiveActivityCommand>.Continuation
    private var commandProcessor: Task<Void, Never>?

    private init() {
        let (stream, continuation) = AsyncStream.makeStream(of: MacLiveActivityCommand.self)
        self.commandContinuation = continuation

        self.commandProcessor = Task.detached(priority: .userInitiated) { [weak self] in
            for await command in stream {
                guard !Task.isCancelled, let self else { break }
                switch command {
                case .cleanupOrphans:
                    await self.performCleanupOrphans()
                case .endStale(let staleActivity):
                    await staleActivity.end(nil, dismissalPolicy: .immediate)
                case .update(let request):
                    await self.performUpdate(activityId: request.activityId, newState: request.state)
                case .remove(let request):
                    await self.performEnd(activityId: request.activityId)
                }
            }
        }
    }

    deinit {
        commandContinuation.finish()
        commandProcessor?.cancel()
    }

    func isAvailable() -> Bool {
        guard isRunningInLiveActivityCapableAppBundle() else {
            return false
        }
        return ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func scheduleCleanupOrphans() {
        guard isAvailable() else { return }
        commandContinuation.yield(.cleanupOrphans)
    }

    /// Synchronously requests a new Live Activity.
    /// Returns `0` on success, `1` when unavailable/disabled.
    func createActivity(with request: CreateLiveActivityRequest) -> Int32 {
        guard isAvailable() else {
            macLiveActivityLog("Live Activities unavailable or disabled; skipping.")
            return 1
        }

        switch request.activityContent {
        case .taskQueue(let taskQueueData):
            let attributes = LiveActivityAttributes(
                id: taskQueueData.id,
                type: .taskQueue,
                title: taskQueueData.title,
                text: taskQueueData.text,
                taskName: taskQueueData.taskName,
                taskType: taskQueueData.taskType,
                taskIcon: taskQueueData.taskIcon
            )
            let contentState = LiveActivityAttributes.ContentState(stateItems: taskQueueData.state)
            let content = ActivityContent(state: contentState, staleDate: nil)

            // If an older activity with the same business id exists, queue its
            // teardown before registering the fresh instance.
            let oldActivity: Activity<LiveActivityAttributes>? = withLock {
                endingActivityIds.remove(taskQueueData.id)
                return activitiesById.removeValue(forKey: taskQueueData.id)
            }
            if let oldActivity {
                macLiveActivityLog("Replacing existing live activity ID \(taskQueueData.id).")
                commandContinuation.yield(.endStale(oldActivity))
            }

            do {
                let activity = try Activity.request(
                    attributes: attributes,
                    content: content,
                    pushType: nil
                )
                withLock {
                    activitiesById[taskQueueData.id] = activity
                    endingActivityIds.remove(taskQueueData.id)
                }
                macLiveActivityLog("Created macOS live activity ID=\(taskQueueData.id) systemId=\(activity.id)")
                return 0
            } catch {
                macLiveActivityLog("Activity.request failed: \(error.localizedDescription)")
                return 1
            }
        }
    }

    func enqueueUpdate(_ request: UpdateLiveActivityRequest) {
        commandContinuation.yield(.update(request))
    }

    func enqueueRemove(_ request: RemoveLiveActivityRequest) {
        commandContinuation.yield(.remove(request))
    }

    private func performCleanupOrphans() async {
        let allActivities = Activity<LiveActivityAttributes>.activities
        guard !allActivities.isEmpty else { return }

        // Only end activities not owned by the current process session so an
        // early create call can never be wiped out by cold-launch cleanup.
        let ownedSystemIds: Set<String> = withLock {
            Set(activitiesById.values.map(\.id))
        }
        let orphans = allActivities.filter { !ownedSystemIds.contains($0.id) }
        guard !orphans.isEmpty else { return }

        macLiveActivityLog("Cold launch: ending \(orphans.count) orphaned live activity(ies).")
        for orphan in orphans {
            await orphan.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func performUpdate(activityId: String, newState: [String: String]) async {
        let activity: Activity<LiveActivityAttributes>? = withLock {
            if endingActivityIds.contains(activityId) {
                return nil
            }
            if let existing = activitiesById[activityId] {
                return existing
            }
            if let recovered = Activity<LiveActivityAttributes>.activities.first(where: { $0.attributes.id == activityId }) {
                activitiesById[activityId] = recovered
                return recovered
            }
            return nil
        }

        guard let activity else {
            return
        }

        let updatedState = LiveActivityAttributes.ContentState(stateItems: newState)
        let content = ActivityContent(state: updatedState, staleDate: nil)
        await activity.update(content)
    }

    private func performEnd(activityId: String) async {
        let activity: Activity<LiveActivityAttributes>? = withLock {
            endingActivityIds.insert(activityId)
            if let existing = activitiesById[activityId] {
                return existing
            }
            if let recovered = Activity<LiveActivityAttributes>.activities.first(where: { $0.attributes.id == activityId }) {
                activitiesById[activityId] = recovered
                return recovered
            }
            return nil
        }

        guard let activity else {
            withLock {
                endingActivityIds.remove(activityId)
            }
            return
        }

        await activity.end(nil, dismissalPolicy: .immediate)

        withLock {
            if activitiesById[activityId]?.id == activity.id {
                activitiesById[activityId] = nil
            }
            endingActivityIds.remove(activityId)
        }
        macLiveActivityLog("Ended macOS live activity ID=\(activityId)")
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

// MARK: - C FFI exported to Rust

@_cdecl("ab_macos_live_activity_is_available")
public func abMacosLiveActivityIsAvailable() -> Bool {
    if #available(macOS 27.3, *) {
        return MacActivityManager.shared.isAvailable()
    }
    return false
}

@_cdecl("ab_macos_live_activity_cleanup_orphans")
public func abMacosLiveActivityCleanupOrphans() {
    if #available(macOS 27.3, *) {
        MacActivityManager.shared.scheduleCleanupOrphans()
    }
}

@_cdecl("ab_macos_live_activity_create")
public func abMacosLiveActivityCreate(_ jsonPtr: UnsafePointer<CChar>?) -> Int32 {
    guard #available(macOS 27.3, *) else {
        return 1
    }
    guard let jsonPtr else {
        return -1
    }
    let jsonData = Data(String(cString: jsonPtr).utf8)
    do {
        let request = try JSONDecoder().decode(CreateLiveActivityRequest.self, from: jsonData)
        return MacActivityManager.shared.createActivity(with: request)
    } catch {
        macLiveActivityLog("Failed to decode CreateLiveActivityRequest: \(error)")
        return -1
    }
}

@_cdecl("ab_macos_live_activity_update")
public func abMacosLiveActivityUpdate(_ jsonPtr: UnsafePointer<CChar>?) -> Int32 {
    guard #available(macOS 27.3, *) else {
        return 1
    }
    guard let jsonPtr else {
        return -1
    }
    let jsonData = Data(String(cString: jsonPtr).utf8)
    do {
        let request = try JSONDecoder().decode(UpdateLiveActivityRequest.self, from: jsonData)
        MacActivityManager.shared.enqueueUpdate(request)
        return 0
    } catch {
        macLiveActivityLog("Failed to decode UpdateLiveActivityRequest: \(error)")
        return -1
    }
}

@_cdecl("ab_macos_live_activity_remove")
public func abMacosLiveActivityRemove(_ jsonPtr: UnsafePointer<CChar>?) -> Int32 {
    guard #available(macOS 27.3, *) else {
        return 1
    }
    guard let jsonPtr else {
        return -1
    }
    let jsonData = Data(String(cString: jsonPtr).utf8)
    do {
        let request = try JSONDecoder().decode(RemoveLiveActivityRequest.self, from: jsonData)
        MacActivityManager.shared.enqueueRemove(request)
        return 0
    } catch {
        macLiveActivityLog("Failed to decode RemoveLiveActivityRequest: \(error)")
        return -1
    }
}
