import UIKit
import SwiftUI
import Intents
import UserNotifications

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        application.shortcutItems = nil
        UserDefaults.standard.removeObject(forKey: "LCNeedToAcquireJIT")
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
            if DataManager.shared.model.isJITModalOpen && !UserDefaults.standard.bool(forKey: "LCKeepSelectedWhenQuit"){
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
            }
        }
        
        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }

        if UserDefaults.standard.object(forKey: "LCSwitchAppWithoutAsking") == nil {
            UserDefaults.standard.set(true, forKey: "LCSwitchAppWithoutAsking")
        }
        if UserDefaults.standard.object(forKey: "LCOpenWebPageWithoutAsking") == nil {
            UserDefaults.standard.set(true, forKey: "LCOpenWebPageWithoutAsking")
        }

        Self.syncUsbInjectedCertificateIfPresent()
        Self.scheduleCertExpiryReminderIfNeeded()
        Self.sendContainerLaunchTelemetry()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Self.syncUsbInjectedCertificateIfPresent()
        }
        
        return true
    }

    static func scheduleCertExpiryReminderIfNeeded() {
        if let certDate = LCUtils.appGroupUserDefault.object(forKey: "LCCertificateUpdateDate") as? Date {
            scheduleCertExpiryReminder(from: certDate)
        }
    }

    static func scheduleCertExpiryReminder(from certUpdateDate: Date) {
        let reminderDate = certUpdateDate.addingTimeInterval(6 * 24 * 60 * 60)
        guard reminderDate > Date() else { return }

        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }
            center.removePendingNotificationRequests(withIdentifiers: ["SideLinkCertExpiryReminder"])
            let content = UNMutableNotificationContent()
            content.title = "sl.cert.notifTitle".loc
            content.body = "sl.cert.notifBody".loc
            content.sound = .default

            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: reminderDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let req = UNNotificationRequest(identifier: "SideLinkCertExpiryReminder", content: content, trigger: trigger)
            center.add(req, withCompletionHandler: nil)
        }
    }

    static func sendContainerLaunchTelemetry() {
        let now = Date().timeIntervalSince1970
        let lastPing = UserDefaults.standard.double(forKey: "SLTelemetryLastPing")
        guard now - lastPing >= 1800 else { return }
        UserDefaults.standard.set(now, forKey: "SLTelemetryLastPing")

        guard let url = URL(string: "https://www.sidelinktool.me/api/app/telemetry") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 6

        let versionStr = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let payload: [String: Any] = [
            "clientId": UIDevice.current.identifierForVendor?.uuidString ?? "ios-unknown",
            "clientVersion": versionStr,
            "deviceModel": UIDevice.current.model,
            "iosVersion": UIDevice.current.systemVersion,
            "action": "ios_container_launch",
            "status": "success"
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
    }

    static func syncUsbInjectedCertificateIfPresent() {
        let fm = FileManager.default
        let candidateDirs = [
            LCPath.docPath,
            LCPath.docPath.appendingPathComponent("SideStore"),
            Bundle.main.bundleURL,
        ]
        // Prefer the newest cert.p12 across Documents (USB/Self-Renew) and Bundle.main (embedded install)
        let sortedDirs = candidateDirs.sorted { lhs, rhs in
            let lDate = (try? lhs.appendingPathComponent("cert.p12").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.appendingPathComponent("cert.p12").resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for dir in sortedDirs {
            let p12URL = dir.appendingPathComponent("cert.p12")
            guard fm.fileExists(atPath: p12URL.path),
                  let certData = try? Data(contentsOf: p12URL),
                  !certData.isEmpty else {
                continue
            }

            let existing = LCUtils.certificateData()
            let passURL = dir.appendingPathComponent("pass.txt")
            let rawPass = (try? String(contentsOf: passURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let password = (rawPass?.isEmpty == false) ? rawPass! : "sidelink"
            let fileDate = (try? p12URL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            let savedDate = (LCUtils.appGroupUserDefault.object(forKey: "LCCertificateUpdateDate") as? Date) ?? .distantPast

            if existing == certData && LCSharedUtils.certificatePassword() == password {
                if fileDate > savedDate {
                    LCUtils.appGroupUserDefault.set(fileDate, forKey: "LCCertificateUpdateDate")
                    Self.scheduleCertExpiryReminder(from: fileDate)
                }
                return
            }

            if let teamId = LCUtils.getCertTeamId(withKeyData: certData, password: password), !teamId.isEmpty {
                let nowDate = Date()
                LCUtils.appGroupUserDefault.set(certData, forKey: "LCCertificateData")
                LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
                LCUtils.appGroupUserDefault.set(nowDate, forKey: "LCCertificateUpdateDate")
                UserDefaults.standard.set(teamId, forKey: "LCCertificateTeamId")
                Self.scheduleCertExpiryReminder(from: nowDate)
                return
            }
        }
    }
    
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is ViewAppIntent: return ViewAppIntentHandler()
        default:
            return nil
        }
    }
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        self.window = (scene as? UIWindowScene)?.keyWindow
    }
    
}


@objc extension UIApplication {
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        newOptions!._setRequestFullscreen(UIScreen.main.bounds == self.keyWindow!.bounds)
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}

public class ViewAppIntentHandler: NSObject, ViewAppIntentHandling
{
    public func provideAppOptionsCollection(for intent: ViewAppIntent, with completion: @escaping (INObjectCollection<App>?, Error?) -> Void)
    {
        completion(INObjectCollection(items:[]), nil)
    }
}
