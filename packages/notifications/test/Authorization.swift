// Appended to Notifications.swift by authorization.test.mjs. The system's callbacks
// are held, then released on a background queue and joined before inspecting calls.
import ObjectiveC

private final class Settings: UNNotificationSettings {
    static var authorization = UNAuthorizationStatus.notDetermined
    override var authorizationStatus: UNAuthorizationStatus { Self.authorization }
    override var alertSetting: UNNotificationSetting { .enabled }
    override var soundSetting: UNNotificationSetting { .enabled }
    override var badgeSetting: UNNotificationSetting { .enabled }
    override var timeSensitiveSetting: UNNotificationSetting { .enabled }
    override var scheduledDeliverySetting: UNNotificationSetting { .disabled }
    override var showPreviewsSetting: UNShowPreviewsSetting { .whenAuthenticated }
}

private final class Center: UNUserNotificationCenter {
    static var reads: [(UNNotificationSettings) -> Void] = []
    static var asks: [(UNAuthorizationOptions, (Bool, Error?) -> Void)] = []
    static var posts: [(UNNotificationRequest, ((Error?) -> Void)?)] = []

    override func getNotificationSettings(completionHandler: @escaping (UNNotificationSettings) -> Void) {
        Self.reads.append(completionHandler)
    }

    override func requestAuthorization(options: UNAuthorizationOptions, completionHandler: @escaping (Bool, Error?) -> Void) {
        Self.asks.append((options, completionHandler))
    }

    override func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: ((Error?) -> Void)? = nil) {
        Self.posts.append((request, completionHandler))
    }

    static var categories: Set<UNNotificationCategory> = []
    static var categoryWrites = 0
    override func getNotificationCategories(completionHandler: @escaping (Set<UNNotificationCategory>) -> Void) {
        completionHandler(Self.categories)
    }

    override func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        Self.categories = categories
        Self.categoryWrites += 1
    }

    static var removed: [String] = []
    override func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        Self.removed.append("pending " + identifiers.joined(separator: ","))
    }

    override func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        Self.removed.append("delivered " + identifiers.joined(separator: ","))
    }
}

private extension NotificationsModule {
    static func testAuthorization() -> Int {
        let center = class_createInstance(Center.self, 0) as! Center
        let current = class_getClassMethod(UNUserNotificationCenter.self, NSSelectorFromString("currentNotificationCenter"))!
        let replacement = imp_implementationWithBlock({ (_: AnyObject) in center } as @convention(block) (AnyObject) -> UNUserNotificationCenter)
        let original = method_setImplementation(current, replacement)
        defer {
            method_setImplementation(current, original)
            imp_removeBlock(replacement)
        }
        var failures = 0
        func check(_ ok: Bool, _ message: String) {
            if !ok { failures += 1; print("FAIL: \(message)") }
        }
        func background(_ body: @escaping () -> Void) {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue(label: "notification-answer").async { body(); done.signal() }
            check(done.wait(timeout: .now() + 5) == .success, "background callback completed")
            var drained = false
            DispatchQueue.main.async { drained = true }
            let deadline = Date().addingTimeInterval(5)
            while !drained, Date() < deadline { _ = RunLoop.main.run(mode: .default, before: deadline) }
            check(drained, "main queue completed")
        }
        func read(_ authorization: UNAuthorizationStatus) {
            check(Center.reads.count == 1, "one pending settings read, got \(Center.reads.count)")
            guard !Center.reads.isEmpty else { return }
            Settings.authorization = authorization
            let settings = class_createInstance(Settings.self, 0) as! Settings
            let answer = Center.reads.removeFirst()
            background { answer(settings) }
        }
        func run(_ name: String, _ authorization: UNAuthorizationStatus, previous: String,
                 grant: Bool = true, permissionError: Error? = nil, postError: Error? = nil, scheduled: Bool = false) {
            let before = failures
            Center.reads = []; Center.asks = []; Center.posts = []
            var changes: [String] = [], logs: [String] = [], replies: [[String: Any]] = []
            let context = ExactPackageContext(agent: false, session: name, changed: {
                check(Thread.isMainThread, "\(name): status change on main thread")
                changes.append($0)
            }, log: {
                check(Thread.isMainThread, "\(name): log on main thread")
                logs.append($0)
            }, now: { 0 }, activation: { event, args, navigate in
                ["event": event, "args": args, "navigate": navigate ?? ""]
            })
            let module = NotificationsModule(context: context)
            module.said = previous
            var args: [String: Any] = ["title": "Finished", "body": "Ready", "tag": "thread", "silent": true, "data": "payload", "navigate": "/thread"]
            if scheduled { args["showTrigger"] = (Date().timeIntervalSince1970 + 120) * 1000 }
            module.show(args) {
                check(Thread.isMainThread, "\(name): reply on main thread")
                replies.append($0)
            }
            check(Center.asks.isEmpty && Center.posts.isEmpty && replies.isEmpty, "\(name): read authorization before asking or posting")
            guard Center.reads.count == 1 else {
                check(false, "\(name): posting must read authorization first")
                return
            }
            read(authorization)
            let asks = authorization == .notDetermined
            check(Center.asks.count == (asks ? 1 : 0), "\(name): only notDetermined asks")
            if asks {
                check(Center.posts.isEmpty && replies.isEmpty && changes.isEmpty, "\(name): wait for the permission answer")
                guard let (options, answer) = Center.asks.first else { return }
                check(options == [.alert, .sound, .badge], "\(name): request the posting options")
                background { answer(grant, permissionError) }
            }
            let allowed = asks ? grant : authorization != .denied
            check(Center.posts.count == (allowed ? 1 : 0), "\(name): post only while granted")
            check(changes.isEmpty, "\(name): wait for fresh settings before announcing")
            let finalAuthorization = asks ? (permissionError != nil ? .notDetermined : grant ? .authorized : .denied) : authorization
            read(finalAuthorization)
            let state = finalAuthorization == .notDetermined ? "prompt" : finalAuthorization == .denied ? "denied" : "granted"
            check(changes == (previous == state ? [] : ["notifications.notificationStatus"]), "\(name): announce a changed permission once")
            if allowed, let (request, answer) = Center.posts.first {
                check(replies.isEmpty, "\(name): wait for the posting answer")
                check(request.identifier == "thread" && request.content.title == "Finished" && request.content.body == "Ready"
                      && request.content.sound == nil, "\(name): preserve the post's content")
                check(request.content.userInfo["event"] as? String == "notificationclick"
                      && request.content.userInfo["navigate"] as? String == "/thread", "\(name): preserve activation")
                check((request.trigger != nil) == scheduled, "\(name): preserve the schedule")
                // pinkoo (C16): the lists read the post's tag, data and instant back.
                let listed = NotificationsModule.listed(request)
                check(listed?["tag"] as? String == "thread" && listed?["data"] as? String == "payload"
                      && listed?["title"] as? String == "Finished" && listed?["body"] as? String == "Ready"
                      && (listed?["showTrigger"] is NSNull) == !scheduled, "\(name): listed as posted, got \(listed ?? [:])")
                check(answer != nil, "\(name): the post has a completion handler")
                background { answer?(postError) }
                let expectedLog = scheduled ? "showNotification: scheduled" : "showNotification: shown"
                check(logs == (postError == nil ? [expectedLog] : []), "\(name): log only an accepted post")
            } else {
                check(logs.isEmpty, "\(name): no log for a denied post")
            }
            check(replies.count == 1, "\(name): reply once")
            let expectedError: String? = allowed ? (postError == nil ? nil : "UnknownError") : "NotAllowedError"
            check(replies.first?["error"] as? String == expectedError, "\(name): propagate the result")
            if let postError {
                check(replies.first?["message"] as? String == postError.localizedDescription, "\(name): preserve the posting error")
            } else if allowed {
                check(replies.first?.isEmpty == true, "\(name): successful post answers nothing")
            }
            check(Center.reads.isEmpty, "\(name): every settings read answered")
            print("\(failures == before ? "PASS" : "FAIL") \(name)")
        }
        run("authorized", .authorized, previous: "granted")
        run("provisional", .provisional, previous: "granted")
        // The macOS SDK does not name iOS's ephemeral authorization (4).
        run("ephemeral", UNAuthorizationStatus(rawValue: 4)!, previous: "granted")
        run("denied", .denied, previous: "granted")
        run("undetermined then granted", .notDetermined, previous: "prompt", scheduled: true)
        run("undetermined then denied", .notDetermined, previous: "prompt", grant: false)
        let error = NSError(domain: "notifications-test", code: 1, userInfo: [NSLocalizedDescriptionKey: "posting failed"])
        run("permission request failed", .notDetermined, previous: "prompt", grant: false, permissionError: error)
        run("posting failed under provisional", .provisional, previous: "denied", postError: error)
        // pinkoo (C15): the status carries the time-sensitive, summary and previews settings.
        Center.reads = []
        var said: [String: Any]?
        let reader = NotificationsModule(context: ExactPackageContext(agent: false, session: "status", changed: { _ in }, log: { _ in },
                                                                      now: { 0 }, activation: { _, _, _ in [:] }))
        reader.status { said = $0 }
        read(.authorized)
        let apple = said?["apple"] as? [String: Any]
        check(apple?["timeSensitiveSetting"] as? String == "enabled" && apple?["scheduledDeliverySetting"] as? String == "disabled"
              && apple?["showPreviewsSetting"] as? String == "whenAuthenticated" && apple?["alertSetting"] as? String == "enabled",
              "status: the time-sensitive, summary and previews settings, got \(apple ?? [:])")
        print("\(apple?["showPreviewsSetting"] as? String == "whenAuthenticated" ? "PASS" : "FAIL") status settings")
        // pinkoo (C17): many tags in one call each, empty tags dropped, and the lists' readers asked again.
        var topics: [String] = []
        let closer = NotificationsModule(context: ExactPackageContext(agent: false, session: "close", changed: { topics.append($0) }, log: { _ in },
                                                                      now: { 0 }, activation: { _, _, _ in [:] }))
        Center.removed = []
        closer.close(["dose:1", "", "dose:2"])
        closer.close(["", ""])
        check(Center.removed == ["pending dose:1,dose:2", "delivered dose:1,dose:2"], "close: one call each, got \(Center.removed)")
        check(topics == ["notifications.pendingNotifications", "notifications.deliveredNotifications"], "close: the lists change, got \(topics)")
        print("\(Center.removed.count == 2 ? "PASS" : "FAIL") close many")
        // pinkoo (C18): a post's category options name a derived category, registered with its list's actions
        // beside the others, once; the post names it.
        let before = failures
        let taken = UNNotificationAction(identifier: "taken=r1", title: "Tomei", options: [.foreground])
        let list = UNNotificationCategory(identifier: "taken,later", actions: [taken], intentIdentifiers: [], options: [])
        let embedder = UNNotificationCategory(identifier: "embedder", actions: [], intentIdentifiers: [], options: [])
        Center.categories = [list, embedder]
        Center.categoryWrites = 0
        let options = NotificationsModule.categoryOptions(["hiddenPreviewsBodyPlaceholder": "Hora do remédio", "customDismissAction": true])!
        var named: [String] = []
        NotificationsModule.registerDerived("taken,later", options) { named.append($0) }
        NotificationsModule.registerDerived("taken,later", options) { named.append($0) }
        check(named.count == 2 && named[0] == named[1] && named[0].hasPrefix("taken,later="), "derived: one stable identifier, got \(named)")
        check(Center.categoryWrites == 1, "derived: registered once, got \(Center.categoryWrites) writes")
        let derived = Center.categories.first { $0.identifier == named.first }
        check(derived?.actions == [taken] && derived?.hiddenPreviewsBodyPlaceholder == "Hora do remédio"
              && derived?.options.contains(.customDismissAction) == true, "derived: the list's actions and the options")
        check(Center.categories.contains(list) && Center.categories.contains(embedder), "derived: the other categories stay")
        check(NotificationsModule.categoryOptions(["sound": "chime.caf"]) == nil && NotificationsModule.categoryOptions(nil) == nil
              && NotificationsModule.categoryOptions(["hiddenPreviewsBodyPlaceholder": ""]) == nil, "derived: no options, no category")
        let plain = NotificationsModule.derivedCategory("", .init(dismiss: false, placeholder: "Hora"))
        check(plain.hasPrefix("=") && plain != NotificationsModule.derivedCategory("", .init(dismiss: true, placeholder: "Hora"))
              && plain != NotificationsModule.derivedCategory("", .init(dismiss: false, placeholder: "Hora!")), "derived: the options set the digest")
        // A post with the options names the derived category; one without keeps its list's.
        Center.reads = []; Center.posts = []
        let poster = NotificationsModule(context: ExactPackageContext(agent: false, session: "derived", changed: { _ in }, log: { _ in },
                                                                      now: { 0 }, activation: { _, _, _ in [:] }))
        poster.show(["title": "Hora", "tag": "dose:1", "actions": [["action": "taken"], ["action": "later"]],
                     "apple": ["hiddenPreviewsBodyPlaceholder": "Hora do remédio", "customDismissAction": true]]) { _ in }
        read(.authorized)
        read(.authorized)
        poster.show(["title": "Hora", "tag": "dose:2", "actions": [["action": "taken"], ["action": "later"]]]) { _ in }
        read(.authorized)
        read(.authorized)
        let posted = Center.posts.map(\.0.content.categoryIdentifier)
        check(posted == [named.first ?? "?", "taken,later"], "derived: the posts name their categories, got \(posted)")
        print("\(failures == before ? "PASS" : "FAIL") derived categories")
        return failures
    }
}

// pinkoo (C14): the platform's words a post carries.
private extension NotificationsModule {
    static func testWords() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ message: String) {
            if !ok { failures += 1; print("FAIL: \(message)") }
        }
        let context = ExactPackageContext(agent: false, session: "words", changed: { _ in }, log: { _ in }, now: { 0 },
                                          activation: { _, _, _ in [:] })
        let module = NotificationsModule(context: context)
        let chime = UNNotificationSound(named: UNNotificationSoundName("chime.caf"))
        func sounded(_ words: [String: Any], silent: Bool = false) -> UNNotificationSound? {
            let content = UNMutableNotificationContent()
            content.sound = silent ? nil : .default
            module.apply(words, to: content)
            return content.sound
        }
        check(sounded(["sound": "chime.caf"]) == chime, "a named sound plays that file")
        check(sounded(["sound": "assets/sounds/chime.caf"]) == chime, "an app path names its file")
        check(sounded(["sound": "chime.caf"], silent: true) == nil, "silent still wins over a named sound")
        check(sounded(["sound": ""]) == .default, "an empty name keeps the system's sound")
        check(sounded([:]) == .default, "no name keeps the system's sound")
        print("\(failures == 0 ? "PASS" : "FAIL") words")
        return failures
    }
}

// pinkoo (C16): what the lists answer of a request.
private extension NotificationsModule {
    static func testListed() -> Int {
        var failures = 0
        func check(_ ok: Bool, _ message: String) {
            if !ok { failures += 1; print("FAIL: \(message)") }
        }
        func request(_ identifier: String, _ listed: [String: Any]?, body: String = "", trigger: UNNotificationTrigger? = nil) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.title = "Hora"
            content.body = body
            if let listed { content.userInfo = ["exact": ["event": "notificationclick"], listedKey: listed] }
            return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        }
        let later = UNTimeIntervalNotificationTrigger(timeInterval: 600, repeats: false)
        let full = listed(request("dose:1", ["tag": "dose:1", "data": "{}", "at": 1_800_000_000_000.0], body: "Pílula", trigger: later))
        check(full?["tag"] as? String == "dose:1" && full?["data"] as? String == "{}" && full?["title"] as? String == "Hora"
              && full?["body"] as? String == "Pílula" && (full?["showTrigger"] as? Double) == 1_800_000_000_000, "a scheduled post, got \(full ?? [:])")
        let bare = listed(request("dose:2", ["tag": "dose:2"]))
        check(bare?["data"] is NSNull && bare?["body"] is NSNull && bare?["showTrigger"] is NSNull, "absent fields are null, got \(bare ?? [:])")
        check(listed(request(UUID().uuidString, ["tag": ""])) == nil, "an untagged post is not listed")
        check(listed(request("other", nil)) == nil, "a post without the key is not listed")
        print("\(failures == 0 ? "PASS" : "FAIL") listed")
        return failures
    }
}

@main private struct AuthorizationTests {
    static func main() {
        let failures = NotificationsModule.testAuthorization() + NotificationsModule.testWords() + NotificationsModule.testListed()
        print("notification authorization: \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
