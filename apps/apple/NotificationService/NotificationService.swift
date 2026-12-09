import AppCore
import LocalStore
import Messaging
import UserNotifications

/// Notification Service Extension: decrypts the push, stores the message for the app, and rewrites
/// the notification. Never log push data, message text or names.
///
/// Limits: about 24 MB of memory and 30 s. `NotificationBudget` holds the numbers; one push is
/// processed per launch. The content handler is called exactly once: by the processing task, or
/// by `serviceExtensionTimeWillExpire` with the generic fallback, whichever comes first.
final class NotificationService: UNNotificationServiceExtension {
    private let delivery = Delivery()

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // This process never uploads: its event lines go to a file in the app group, which the app uploads.
        if let group = MessagingLocations.appGroupID, let container = StoreLocation.appGroup(group) {
            AppEvent.mirror(to: ExtensionLogFile(container: container))
        }
        let content = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        delivery.start(handler: contentHandler, content: content)
        // Check the push before opening anything: a malformed or oversize `d` costs no memory.
        guard let push = NotificationBudget.decodePush(request.content.userInfo["d"]) else {
            AppEvent.log(.push, "received", .fail, .reason("malformed"))
            delivery.finish(.fallback)
            return
        }
        AppEvent.log(.push, "received", .ok)
        let deadline = NotificationBudget.deadline(from: Date())
        let delivery = delivery
        delivery.keep(Task.detached(priority: .userInitiated) {
            let outcome = await NSEWiring.process(pushData: push, deadline: deadline)
            delivery.finish(outcome)
        })
    }

    override func serviceExtensionTimeWillExpire() {
        AppEvent.log(.push, "extension_timeout", .fail)
        delivery.expire()
    }
}

/// Owns the system's content handler and the best-attempt content. All access goes through the
/// lock; the `OnceGate` makes sure the handler runs exactly once.
private final class Delivery: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = OnceGate()
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?
    private var task: Task<Void, Never>?
    private var expired = false
    private var startedAt = Date()
    private let strings = NotificationStrings.localized()

    func start(handler: @escaping (UNNotificationContent) -> Void, content: UNMutableNotificationContent) {
        lock.withLock {
            self.handler = handler
            self.content = content
            self.startedAt = Date()
        }
    }

    func keep(_ task: Task<Void, Never>) {
        let alreadyExpired = lock.withLock { () -> Bool in
            self.task = task
            return expired
        }
        if alreadyExpired { task.cancel() }
    }

    /// Time is up: stop working and show the generic notice. A decrypted outcome that already won
    /// the gate is left alone.
    func expire() {
        lock.withLock { expired = true; return task }?.cancel()
        deliver(.fallback(strings))
    }

    func finish(_ outcome: NotificationOutcome) {
        deliver(NotificationPresentation(outcome: outcome, filtering: Self.filtering, strings: strings))
    }

    #if NSE_FILTERING_YES
    private static let filtering = true
    #else
    private static let filtering = false
    #endif

    private func deliver(_ presentation: NotificationPresentation) {
        gate.run {
            let (handler, content) = lock.withLock { (self.handler, self.content) }
            guard let handler else { return }
            switch presentation {
            case .empty:
                handler(UNNotificationContent())
            case .content(let title, let body, let threadID, let sound, let messageID):
                let content = content ?? UNMutableNotificationContent()
                // A random message ID (no content): lets the app remove this notification when the message expires.
                if let messageID { content.userInfo[NotificationMessageKey.userInfo] = messageID }
                let settings = NSESettings.read()
                if let threadID, threadID != NotificationProcessor.devicesThreadID {
                    // A chat's message: one thread per chat, Reply only when unlocked, silent when muted.
                    let plan = NotificationPlan.content(
                        chatID: threadID, sender: title, text: body,
                        muted: settings.mutedChatIDs.contains(threadID), appLockOn: settings.appLockOn,
                        isRequest: settings.requestChatIDs.contains(threadID), preview: NSESettings.preview())
                    content.title = plan.hidesContent ? strings.fallbackTitle : plan.title
                    let genericBody = plan.hidesContent || (plan.bodyNeedsTranslation && plan.body == NotificationPlan.hiddenText)
                    content.body = genericBody ? strings.fallbackBody : plan.body
                    content.threadIdentifier = plan.threadIdentifier
                    content.categoryIdentifier = plan.category
                    content.sound = sound && !plan.silent ? UNNotificationSound.default : nil
                } else {
                    content.title = title
                    content.body = body
                    if let threadID { content.threadIdentifier = threadID }
                    // The generic fallback names nobody and has no Reply.
                    if threadID == nil { content.categoryIdentifier = NotificationPlan.lockedCategory }
                    content.sound = sound ? UNNotificationSound.default : nil
                }
                AppEvent.log(.push, "shown", .ok, .kind(threadID == nil ? "generic" : "chat"))
                handler(content)
            case .call(let payload, let contact):
                let content = content ?? UNMutableNotificationContent()
                let ringedAt = lock.withLock { startedAt }
                NotificationService.applyCall(
                    payload, from: contact, to: content, ringedAt: ringedAt, appLockOn: NSESettings.read().appLockOn,
                    preview: NSESettings.preview())
                handler(content)
            }
        }
        // The notification is handed over: only now are the buffered event lines written to the app-group file
        // (one write), so logging never delays or breaks delivery.
        AppEvent.flushMirror()
    }
}
