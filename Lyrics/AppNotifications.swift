import OSLog
import UserNotifications

@MainActor
final class AppNotifications: NSObject, UNUserNotificationCenterDelegate {
    private static let shared = AppNotifications()
    private let center = UNUserNotificationCenter.current()
    private let logger = Logger(subsystem: "app.rxlab.LyricStudio", category: "Notifications")
    private var authorizationTask: Task<Bool, Never>?

    static func configure() {
        shared.center.delegate = shared
    }

    /// Ask in the context of the first job so its notification can arrive as soon as it finishes.
    static func prepare() {
        _ = shared.authorization()
    }

    static func post(title: String, body: String) {
        let service = shared
        let authorization = service.authorization()
        Task {
            guard await authorization.value else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            do {
                try await service.center.add(request)
            } catch {
                service.logger.error("Could not deliver local notification: \(error.localizedDescription)")
            }
        }
    }

    private func authorization() -> Task<Bool, Never> {
        if let authorizationTask { return authorizationTask }
        let task = Task {
            defer { authorizationTask = nil }
            switch await center.notificationSettings().authorizationStatus {
            case .authorized, .provisional:
                return true
            case .notDetermined:
                do {
                    return try await center.requestAuthorization(options: [.alert, .sound])
                } catch {
                    logger.error("Could not request notification permission: \(error.localizedDescription)")
                    return false
                }
            default:
                return false
            }
        }
        authorizationTask = task
        return task
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
