import Foundation
import SwiftUI
import UIKit
import Security
import Darwin
import UniformTypeIdentifiers
#if canImport(AppIntents)
import AppIntents
#endif

private final class SLRenewCallbackBridge {
    weak var manager: SLProManager?
    init(manager: SLProManager) {
        self.manager = manager
    }
}

private let slProgressCallback: sl_progress_cb_t = { ctx, percent, messagePtr in
    guard let ctx else { return }
    let bridge = Unmanaged<SLRenewCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
    let message = messagePtr.map { String(cString: $0) } ?? ""
    Task { @MainActor in
        bridge.manager?.renewProgress = Double(max(0, min(100, Int(percent)))) / 100.0
        if !message.isEmpty {
            bridge.manager?.renewStatusText = message
        }
    }
}

private let slTwoFaCallback: sl_twofa_cb_t = { ctx, promptJsonPtr, outBuf, bufLen in
    guard let ctx, let outBuf, bufLen > 1 else { return 0 }
    let bridge = Unmanaged<SLRenewCallbackBridge>.fromOpaque(ctx).takeUnretainedValue()
    guard let manager = bridge.manager else { return 0 }
    let promptJson = promptJsonPtr.map { String(cString: $0) } ?? "{}"
    guard let code = manager.requestTwoFactorCodeBlocking(promptJson: promptJson) else {
        return 0
    }
    let clean = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !clean.isEmpty else { return 0 }
    let utf8 = Array(clean.utf8)
    let copyCount = min(utf8.count, Int(bufLen) - 1)
    for idx in 0..<copyCount {
        outBuf[idx] = CChar(bitPattern: utf8[idx])
    }
    outBuf[copyCount] = 0
    return 1
}

final class SLProManager: ObservableObject {
    static let shared = SLProManager()

    private static let proKeyDefaultsKey = "SLProSubscriptionKey"
    private static let proUdidDefaultsKey = "SLProDeviceUdid"
    private static let proBaseUrlDefaultsKey = "SLProApiBaseUrl"
    private static let proExpiresAtDefaultsKey = "SLProExpiresAtIso"
    private static let appleEmailDefaultsKey = "SLProAppleIdEmail"
    private static let appleSavedFlagKey = "SLProAppleIdVerified"
    private static let keychainService = "com.sidelink.container.pro.appleid"
    private static let defaultApiBaseUrl = "https://www.sidelinktool.me"
    private static let defaultVpnTargetIp = "10.7.0.1"

    static let localDevVpnAppStoreUrl = "https://apps.apple.com/app/localdevvpn/id6755608044"

    @Published var isChecking: Bool = false
    @Published var isAuthorized: Bool = false
    @Published var statusMessage: String = ""
    @Published var expiresAtIso: String? = nil
    @Published var daysRemaining: Int? = nil
    @Published var hoursRemaining: Int? = nil
    @Published var subscriptionKey: String = ""
    @Published var deviceUdid: String = ""

    @Published var appleEmail: String = ""
    @Published var applePassword: String = ""
    @Published var hasSavedAppleCredentials: Bool = false
    @Published var isAppleAuthenticated: Bool = false

    @Published var isRenewing: Bool = false
    @Published var isSigningInApple: Bool = false
    @Published var renewProgress: Double = 0.0
    @Published var renewStatusText: String = ""
    @Published var lastRenewSucceeded: Bool? = nil
    @Published var vpnActive: Bool = false
    @Published var hasRemotePairing: Bool = false
    @Published var hasLockdownPairing: Bool = false

    @Published var twoFaPromptPresented: Bool = false
    @Published var twoFaPromptHint: String = "أدخل رمز التحقق المكوّن من 6 أرقام المرسل لأجهزتك."
    @Published var twoFaErrorNote: String = ""
    @Published var twoFaCodeInput: String = ""
    @Published var twoFaIsSms: Bool = false
    @Published var twoFaIsUnknown: Bool = false
    @Published var twoFaTrustedNumbers: [(id: UInt32, label: String)] = []

    private let twoFaLock = NSLock()
    private var twoFaSemaphore: DispatchSemaphore?
    private var pendingTwoFaCode: String?

    private init() {
        loadBundledConfigIfNeeded()
        installBundledPairingIfNeeded()
        loadSavedAppleCredentials()
        refreshEnvironmentState()
    }

    var apiBaseUrl: String {
        let saved = LCUtils.appGroupUserDefault.string(forKey: Self.proBaseUrlDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved, !saved.isEmpty {
            return saved.hasSuffix("/") ? String(saved.dropLast()) : saved
        }
        return Self.defaultApiBaseUrl
    }

    var renewStorageDirectory: URL {
        let dir = LCPath.docPath.appendingPathComponent("SideLinkRenewStore", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var pairingDirectory: URL {
        let dir = LCPath.docPath.appendingPathComponent("SideLinkPairing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var remotePairingFileUrl: URL {
        pairingDirectory.appendingPathComponent("SideLinkRemotePairing.plist")
    }

    var lockdownPairingFileUrl: URL {
        pairingDirectory.appendingPathComponent("ALTPairingFile.plist")
    }

    func refreshEnvironmentState() {
        vpnActive = checkLocalDevVpnActive()
        hasRemotePairing = FileManager.default.fileExists(atPath: remotePairingFileUrl.path)
        hasLockdownPairing = FileManager.default.fileExists(atPath: lockdownPairingFileUrl.path)
    }

    func checkLocalDevVpnActive() -> Bool {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return false
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let addr = current.pointee
            let name = String(cString: addr.ifa_name)
            if name.hasPrefix("utun"), let sa = addr.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    if ip.hasPrefix("10.7.") {
                        return true
                    }
                }
            }
            ptr = addr.ifa_next
        }
        return false
    }

    func loadBundledConfigIfNeeded() {
        let defaults = LCUtils.appGroupUserDefault
        if let configUrl = Bundle.main.url(forResource: "SideLinkProConfig", withExtension: "plist"),
           let dict = NSDictionary(contentsOf: configUrl) as? [String: Any] {
            if let bundledKey = (dict["VipKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
               !bundledKey.isEmpty {
                let current = defaults.string(forKey: Self.proKeyDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if current.isEmpty {
                    defaults.set(bundledKey, forKey: Self.proKeyDefaultsKey)
                }
            }
            if let bundledUdid = (dict["DeviceUdid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
               !bundledUdid.isEmpty {
                defaults.set(bundledUdid, forKey: Self.proUdidDefaultsKey)
            }
            if let bundledBaseUrl = (dict["ApiBaseUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !bundledBaseUrl.isEmpty {
                defaults.set(bundledBaseUrl, forKey: Self.proBaseUrlDefaultsKey)
            }
        }

        subscriptionKey = (defaults.string(forKey: Self.proKeyDefaultsKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        deviceUdid = resolveDeviceUdid()
        expiresAtIso = defaults.string(forKey: Self.proExpiresAtDefaultsKey)
    }

    func resolveDeviceUdid() -> String {
        let defaults = LCUtils.appGroupUserDefault
        if let saved = defaults.string(forKey: Self.proUdidDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           !saved.isEmpty {
            return saved
        }

        let pairingCandidates: [URL] = [
            lockdownPairingFileUrl,
            LCPath.docPath.appendingPathComponent("ALTPairingFile.plist"),
            Bundle.main.bundleURL.appendingPathComponent("ALTPairingFile.plist"),
            Bundle.main.bundleURL.appendingPathComponent("ALTPairingFile.mobiledevicepairing"),
        ]

        for url in pairingCandidates {
            if let data = try? Data(contentsOf: url),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
               let udid = (plist["UDID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
               !udid.isEmpty {
                defaults.set(udid, forKey: Self.proUdidDefaultsKey)
                return udid
            }
        }

        if let idfv = UIDevice.current.identifierForVendor?.uuidString.uppercased(), !idfv.isEmpty {
            return "IDFV-\(idfv)"
        }
        return ""
    }

    func installBundledPairingIfNeeded() {
        let _ = pairingDirectory

        // 1. RemotePairing plist (iOS 17.4+ / 18+ RSD tunnel over LocalDevVPN)
        // Always sync from bundle if changed so re-installing via USB replaces any stale pairing keys.
        let rpCandidates: [URL?] = [
            Bundle.main.url(forResource: "SideLinkRemotePairing", withExtension: "plist"),
            Bundle.main.url(forResource: "RPPairing", withExtension: "plist"),
        ]
        if let rpSource = rpCandidates.compactMap({ $0 }).first,
           let rpData = try? Data(contentsOf: rpSource),
           !rpData.isEmpty {
            let existingRp = try? Data(contentsOf: remotePairingFileUrl)
            if existingRp != rpData {
                try? rpData.write(to: remotePairingFileUrl, options: .atomic)
            }
        }

        // 2. Traditional Lockdown pairing plist fallback
        let lockdownCandidates: [URL?] = [
            Bundle.main.url(forResource: "ALTPairingFile", withExtension: "plist"),
            Bundle.main.url(forResource: "ALTPairingFile", withExtension: "mobiledevicepairing"),
        ]
        if let ldSource = lockdownCandidates.compactMap({ $0 }).first,
           let ldData = try? Data(contentsOf: ldSource),
           !ldData.isEmpty {
            let existingLd = try? Data(contentsOf: lockdownPairingFileUrl)
            if existingLd != ldData {
                try? ldData.write(to: lockdownPairingFileUrl, options: .atomic)
            }
        }

        refreshEnvironmentState()
    }

    func saveSubscriptionKey(_ rawKey: String) {
        let clean = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        subscriptionKey = clean
        LCUtils.appGroupUserDefault.set(clean, forKey: Self.proKeyDefaultsKey)
        LCUtils.appGroupUserDefault.synchronize()
    }

    // MARK: - Keychain Apple ID Credentials

    func loadSavedAppleCredentials() {
        let defaults = LCUtils.appGroupUserDefault
        let savedEmail = (defaults.string(forKey: Self.appleEmailDefaultsKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        appleEmail = savedEmail
        isAppleAuthenticated = defaults.bool(forKey: Self.appleSavedFlagKey)

        if !savedEmail.isEmpty, let pwd = readPasswordFromKeychain(account: savedEmail) {
            applePassword = pwd
            hasSavedAppleCredentials = true
        } else {
            hasSavedAppleCredentials = false
        }
    }

    func saveAppleCredentials(email: String, password: String, verified: Bool) {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEmail.isEmpty, !password.isEmpty else { return }
        LCUtils.appGroupUserDefault.set(cleanEmail, forKey: Self.appleEmailDefaultsKey)
        LCUtils.appGroupUserDefault.set(verified, forKey: Self.appleSavedFlagKey)
        LCUtils.appGroupUserDefault.synchronize()
        writePasswordToKeychain(account: cleanEmail, password: password)
        appleEmail = cleanEmail
        applePassword = password
        hasSavedAppleCredentials = true
        isAppleAuthenticated = verified
    }

    func clearSavedAppleCredentials() {
        let existingEmail = appleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !existingEmail.isEmpty {
            deletePasswordFromKeychain(account: existingEmail)
        }
        LCUtils.appGroupUserDefault.removeObject(forKey: Self.appleEmailDefaultsKey)
        LCUtils.appGroupUserDefault.set(false, forKey: Self.appleSavedFlagKey)
        LCUtils.appGroupUserDefault.synchronize()
        applePassword = ""
        hasSavedAppleCredentials = false
        isAppleAuthenticated = false
    }

    private func writePasswordToKeychain(account: String, password: String) {
        guard let data = password.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    private func readPasswordFromKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func deletePasswordFromKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - 2FA Semaphore Bridge

    func requestTwoFactorCodeBlocking(promptJson: String) -> String? {
        var hint = "أدخل رمز التحقق المكوّن من 6 أرقام المرسل إلى أجهزة Apple أو من الإعدادات ← حساب Apple."
        var errorNote = ""
        var isSms = false
        var isUnknown = false
        var parsedNumbers: [(id: UInt32, label: String)] = []

        if let data = promptJson.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            isSms = (obj["sms"] as? Bool) ?? false
            isUnknown = (obj["unknown"] as? Bool) ?? false
            let selectedId = (obj["selected_number_id"] as? NSNumber)?.uint32Value

            if let arr = obj["numbers"] as? [[String: Any]] {
                for item in arr {
                    if let numId = (item["id"] as? NSNumber)?.uint32Value {
                        let dial = (item["numberWithDialCode"] as? String) ?? "رقم #\(numId)"
                        parsedNumbers.append((id: numId, label: dial))
                    }
                }
            }

            if let lastErr = obj["last_error"] as? String, !lastErr.isEmpty {
                errorNote = lastErr
            }

            if isUnknown {
                hint = "أدخل رمز التحقق المكون من 6 أرقام (من جهازك أو الإعدادات) أو اختر وسيلة إرسال:"
            } else if isSms {
                let targetPhone = parsedNumbers.first(where: { $0.id == selectedId })?.label ?? "رقمك الموثوق"
                hint = "أدخل رمز التحقق SMS المكوّن من 6 أرقام المرسل إلى (\(targetPhone)):"
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        twoFaLock.lock()
        twoFaSemaphore = semaphore
        pendingTwoFaCode = nil
        twoFaLock.unlock()

        Task { @MainActor in
            self.twoFaPromptHint = hint
            self.twoFaErrorNote = errorNote
            self.twoFaIsSms = isSms
            self.twoFaIsUnknown = isUnknown
            self.twoFaTrustedNumbers = parsedNumbers
            self.twoFaCodeInput = ""
            try? await Task.sleep(nanoseconds: 350_000_000)
            self.twoFaPromptPresented = true
        }

        _ = semaphore.wait(timeout: .now() + 180)

        twoFaLock.lock()
        let code = pendingTwoFaCode
        twoFaSemaphore = nil
        pendingTwoFaCode = nil
        twoFaLock.unlock()

        Task { @MainActor in
            self.twoFaPromptPresented = false
        }
        return code
    }

    @MainActor
    func submitTwoFactorAction(_ value: String) {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
        twoFaLock.lock()
        pendingTwoFaCode = clean.isEmpty ? nil : clean
        let sem = twoFaSemaphore
        twoFaLock.unlock()
        twoFaPromptPresented = false
        sem?.signal()
    }

    @MainActor
    func submitTwoFactorCode() {
        submitTwoFactorAction(twoFaCodeInput)
    }

    @MainActor
    func cancelTwoFactorPrompt() {
        twoFaLock.lock()
        pendingTwoFaCode = nil
        let sem = twoFaSemaphore
        twoFaLock.unlock()
        twoFaPromptPresented = false
        sem?.signal()
    }

    // MARK: - Server Subscription Verification

    func verifySubscription(keyOverride: String? = nil) async -> (authorized: Bool, message: String) {
        await MainActor.run {
            loadBundledConfigIfNeeded()
            if let keyOverride {
                saveSubscriptionKey(keyOverride)
            }
            isChecking = true
        }

        let activeKey = (keyOverride ?? subscriptionKey)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let udid = resolveDeviceUdid()

        guard !activeKey.isEmpty else {
            let msg = "التجديد الذاتي من الموبايل يتطلب اشتراك — أدخل كود الاشتراك (يوم / أسبوع / شهر) للتفعيل."
            await MainActor.run {
                isChecking = false
                isAuthorized = false
                statusMessage = msg
            }
            return (false, msg)
        }

        guard let endpoint = URL(string: "\(apiBaseUrl)/api/mobile/pro-status") else {
            let msg = "عنوان خادم التحقق غير صالح."
            await MainActor.run {
                isChecking = false
                isAuthorized = false
                statusMessage = msg
            }
            return (false, msg)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "key": activeKey,
            "udid": udid,
            "bind": true
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                let msg = "تعذر قراءة استجابة السيرفر."
                await MainActor.run {
                    isChecking = false
                    isAuthorized = false
                    statusMessage = msg
                }
                return (false, msg)
            }

            let valid = (json["valid"] as? Bool) ?? false
            let reason = (json["reason"] as? String) ?? (valid ? "الاشتراك ساري والتجديد الذاتي مفعل." : "انتهت صلاحية الاشتراك.")
            let expIso = json["expiresAt"] as? String
            let days = json["daysRemaining"] as? Int
            let hours = json["hoursRemaining"] as? Int

            await MainActor.run {
                isChecking = false
                isAuthorized = valid
                expiresAtIso = expIso
                daysRemaining = days
                hoursRemaining = hours
                statusMessage = reason
                if let expIso {
                    LCUtils.appGroupUserDefault.set(expIso, forKey: Self.proExpiresAtDefaultsKey)
                }
            }
            return (valid, reason)
        } catch {
            let msg = "تعذر الاتصال بخادم الاشتراك: \(error.localizedDescription)"
            await MainActor.run {
                isChecking = false
                isAuthorized = false
                statusMessage = msg
            }
            return (false, msg)
        }
    }

    // MARK: - Native Rust Apple Login & Self-Renewal

    func signInAppleId(email: String, password: String) async -> (success: Bool, message: String) {
        let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanEmail.isEmpty, !password.isEmpty else {
            return (false, "أدخل بريد Apple ID وكلمة المرور أولاً.")
        }

        let sub = await verifySubscription()
        guard sub.authorized else {
            await MainActor.run {
                renewStatusText = sub.message
                lastRenewSucceeded = false
            }
            return (false, sub.message)
        }

        await MainActor.run {
            isSigningInApple = true
            renewStatusText = "جاري التحقق من حساب Apple ID..."
            lastRenewSucceeded = nil
        }

        let keyCopy = subscriptionKey
        let udidCopy = resolveDeviceUdid()
        let baseUrlCopy = apiBaseUrl
        let storagePathCopy = renewStorageDirectory.path
        let bridge = SLRenewCallbackBridge(manager: self)

        let result: (Int32, String) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ctxPtr = Unmanaged.passRetained(bridge).toOpaque()
                defer { Unmanaged<SLRenewCallbackBridge>.fromOpaque(ctxPtr).release() }

                var outMsgPtr: UnsafeMutablePointer<CChar>? = nil
                let rc = cleanEmail.withCString { emailC in
                    password.withCString { passC in
                        keyCopy.withCString { keyC in
                            udidCopy.withCString { udidC in
                                baseUrlCopy.withCString { urlC in
                                    storagePathCopy.withCString { storC in
                                        sl_apple_login(emailC, passC, keyC, udidC, urlC, storC, slTwoFaCallback, ctxPtr, &outMsgPtr)
                                    }
                                }
                            }
                        }
                    }
                }

                let msg: String
                if let outMsgPtr {
                    msg = String(cString: outMsgPtr)
                    sl_string_free(outMsgPtr)
                } else {
                    msg = rc == 0 ? "تم تسجيل دخول Apple ID بنجاح." : "فشل تسجيل الدخول."
                }
                continuation.resume(returning: (rc, msg))
            }
        }

        let ok = (result.0 == 0)
        await MainActor.run {
            isSigningInApple = false
            renewStatusText = result.1
            lastRenewSucceeded = ok
            if ok {
                saveAppleCredentials(email: cleanEmail, password: password, verified: true)
            }
        }
        return (ok, result.1)
    }

    func runNativeSelfRenew() async -> (success: Bool, message: String) {
        let email = appleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = applePassword
        guard !email.isEmpty, !password.isEmpty else {
            let msg = "احفظ حساب Apple ID وكلمة المرور أولاً قبل بدء التجديد."
            await MainActor.run {
                renewStatusText = msg
                lastRenewSucceeded = false
            }
            return (false, msg)
        }

        let sub = await verifySubscription()
        guard sub.authorized else {
            await MainActor.run {
                renewStatusText = sub.message
                lastRenewSucceeded = false
            }
            return (false, sub.message)
        }

        await MainActor.run {
            installBundledPairingIfNeeded()
            refreshEnvironmentState()
            isRenewing = true
            renewProgress = 0.04
            renewStatusText = "جاري تجهيز التجديد عبر LocalDevVPN..."
            lastRenewSucceeded = nil
        }

        let keyCopy = subscriptionKey
        let udidCopy = resolveDeviceUdid()
        let baseUrlCopy = apiBaseUrl
        let storagePathCopy = renewStorageDirectory.path
        let bundleAppPathCopy = Bundle.main.bundlePath
        let rpPathCopy = FileManager.default.fileExists(atPath: remotePairingFileUrl.path) ? remotePairingFileUrl.path : ""
        let ldPathCopy = FileManager.default.fileExists(atPath: lockdownPairingFileUrl.path) ? lockdownPairingFileUrl.path : ""
        let targetIpCopy = Self.defaultVpnTargetIp
        let bridge = SLRenewCallbackBridge(manager: self)

        let result: (Int32, String) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ctxPtr = Unmanaged.passRetained(bridge).toOpaque()
                defer { Unmanaged<SLRenewCallbackBridge>.fromOpaque(ctxPtr).release() }

                var outMsgPtr: UnsafeMutablePointer<CChar>? = nil
                let rc = email.withCString { emailC in
                    password.withCString { passC in
                        keyCopy.withCString { keyC in
                            udidCopy.withCString { udidC in
                                baseUrlCopy.withCString { urlC in
                                    storagePathCopy.withCString { storC in
                                        bundleAppPathCopy.withCString { appC in
                                            rpPathCopy.withCString { rpC in
                                                ldPathCopy.withCString { ldC in
                                                    targetIpCopy.withCString { ipC in
                                                        sl_self_renew_install(
                                                            emailC,
                                                            passC,
                                                            keyC,
                                                            udidC,
                                                            urlC,
                                                            storC,
                                                            appC,
                                                            rpC,
                                                            ldC,
                                                            ipC,
                                                            slTwoFaCallback,
                                                            slProgressCallback,
                                                            ctxPtr,
                                                            &outMsgPtr
                                                        )
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                let msg: String
                if let outMsgPtr {
                    msg = String(cString: outMsgPtr)
                    sl_string_free(outMsgPtr)
                } else {
                    msg = rc == 0 ? "تم تجديد SideLink بنجاح لمدة 7 أيام جديدة." : "تعذر إتمام التجديد."
                }
                continuation.resume(returning: (rc, msg))
            }
        }

        let ok = (result.0 == 0)
        await MainActor.run {
            isRenewing = false
            renewProgress = ok ? 1.0 : renewProgress
            renewStatusText = result.1
            lastRenewSucceeded = ok
            if ok {
                saveAppleCredentials(email: email, password: password, verified: true)
                AppDelegate.syncUsbInjectedCertificateIfPresent()
            }
            refreshEnvironmentState()
        }
        return (ok, result.1)
    }

    func runFastCertRefresh() async -> (success: Bool, message: String) {
        let email = appleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = applePassword
        guard !email.isEmpty, !password.isEmpty else {
            let msg = "احفظ حساب Apple ID وكلمة المرور أولاً قبل تحديث الشهادة."
            await MainActor.run {
                renewStatusText = msg
                lastRenewSucceeded = false
            }
            return (false, msg)
        }

        let sub = await verifySubscription()
        guard sub.authorized else {
            await MainActor.run {
                renewStatusText = sub.message
                lastRenewSucceeded = false
            }
            return (false, sub.message)
        }

        await MainActor.run {
            isRenewing = true
            renewProgress = 0.08
            renewStatusText = "جاري جلب وتحديث شهادة الـ 7 أيام..."
            lastRenewSucceeded = nil
        }

        let keyCopy = subscriptionKey
        let udidCopy = resolveDeviceUdid()
        let baseUrlCopy = apiBaseUrl
        let storagePathCopy = renewStorageDirectory.path
        let bridge = SLRenewCallbackBridge(manager: self)

        let result: (Int32, String) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let ctxPtr = Unmanaged.passRetained(bridge).toOpaque()
                defer { Unmanaged<SLRenewCallbackBridge>.fromOpaque(ctxPtr).release() }

                var outMsgPtr: UnsafeMutablePointer<CChar>? = nil
                let rc = email.withCString { emailC in
                    password.withCString { passC in
                        keyCopy.withCString { keyC in
                            udidCopy.withCString { udidC in
                                baseUrlCopy.withCString { urlC in
                                    storagePathCopy.withCString { storC in
                                        sl_refresh_cert_only(
                                            emailC,
                                            passC,
                                            keyC,
                                            udidC,
                                            urlC,
                                            storC,
                                            slTwoFaCallback,
                                            slProgressCallback,
                                            ctxPtr,
                                            &outMsgPtr
                                        )
                                    }
                                }
                            }
                        }
                    }
                }

                let msg: String
                if let outMsgPtr {
                    msg = String(cString: outMsgPtr)
                    sl_string_free(outMsgPtr)
                } else {
                    msg = rc == 0 ? "تم تجديد شهادة الـ 7 أيام وتفعيلها فوراً!" : "تعذر تحديث الشهادة."
                }
                continuation.resume(returning: (rc, msg))
            }
        }

        let ok = (result.0 == 0)
        await MainActor.run {
            isRenewing = false
            renewProgress = ok ? 1.0 : renewProgress
            renewStatusText = result.1
            lastRenewSucceeded = ok
            if ok {
                saveAppleCredentials(email: email, password: password, verified: true)
                AppDelegate.syncUsbInjectedCertificateIfPresent()
            }
            refreshEnvironmentState()
        }
        return (ok, result.1)
    }

    func openLocalDevVpnOrStore() {
        let schemeCandidates = [
            URL(string: "localdevvpn://"),
            URL(string: "LocalDevVPN://"),
            URL(string: Self.localDevVpnAppStoreUrl),
        ].compactMap { $0 }

        func tryOpen(_ idx: Int) {
            guard idx < schemeCandidates.count else { return }
            UIApplication.shared.open(schemeCandidates[idx], options: [:]) { success in
                if !success {
                    tryOpen(idx + 1)
                }
            }
        }
        tryOpen(0)
    }

    func openAppleShortcuts() {
        if let url = URL(string: "shortcuts://") {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    var remainingText: String {
        if let days = daysRemaining {
            if days > 3650 { return "مدى الحياة" }
            if days >= 1 { return "\(days) يوم" }
        }
        if let hours = hoursRemaining {
            return "\(max(1, hours)) ساعة"
        }
        return isAuthorized ? "مفعل" : "غير مفعل"
    }
}

#if canImport(AppIntents)
@available(iOS 16.0, *)
struct SideLinkSelfRenewIntent: AppIntent {
    static var title: LocalizedStringResource = "تجديد SideLink التلقائي"
    static var description = IntentDescription("يتحقق من اشتراك التجديد الذاتي ويجدد شهادة وتطبيق SideLink تلقائياً عبر LocalDevVPN.")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let auth = await SLProManager.shared.verifySubscription()
        guard auth.authorized else {
            return .result(dialog: IntentDialog("التجديد يتطلب اشتراك مفعل: \(auth.message)"))
        }
        let result = await SLProManager.shared.runNativeSelfRenew()
        return .result(dialog: IntentDialog("\(result.message)"))
    }
}
#endif

struct SLProRenewalSheet: View {
    @ObservedObject private var proManager = SLProManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var keyInput: String = ""
    @State private var emailInput: String = ""
    @State private var passwordInput: String = ""

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(proManager.isAuthorized ? Color.green.opacity(0.16) : Color.orange.opacity(0.16))
                                .frame(width: 44, height: 44)
                            Image(systemName: proManager.isAuthorized ? "checkmark.seal.fill" : "crown.fill")
                                .foregroundColor(proManager.isAuthorized ? .green : .orange)
                                .font(.title2)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("التجديد الذاتي للشهادة والتطبيق")
                                .font(.headline)
                            Text(proManager.isAuthorized ? "الاشتراك ساري (\(proManager.remainingText)) — التجديد مفعل ✅" : "يتطلب اشتراك — أدخل كود التفعيل لتجديد الشهادة من الموبايل")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 4)

                    if !proManager.deviceUdid.isEmpty {
                        HStack {
                            Text("معرّف الآيفون")
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(String(proManager.deviceUdid.prefix(12)) + "…")
                                .font(.caption.monospaced())
                                .foregroundColor(.secondary)
                        }
                    }
                } header: {
                    Text("اشتراك التجديد الذاتي")
                }

                Section {
                    TextField("SL-XXXX-XXXX-XXXX", text: $keyInput)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())

                    Button {
                        Task {
                            _ = await proManager.verifySubscription(keyOverride: keyInput)
                        }
                    } label: {
                        HStack {
                            if proManager.isChecking {
                                ProgressView().padding(.trailing, 6)
                            }
                            Text(proManager.isChecking ? "جاري التحقق..." : "تفعيل / التحقق من الاشتراك")
                                .bold()
                        }
                    }
                    .disabled(proManager.isChecking || keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if !proManager.statusMessage.isEmpty {
                        Text(proManager.statusMessage)
                            .font(.caption)
                            .foregroundColor(proManager.isAuthorized ? .green : .red)
                    }
                } header: {
                    Text("كود الاشتراك (يوم / أسبوع / شهر)")
                }

                Section {
                    TextField("Apple ID Email", text: $emailInput)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    SecureField("كلمة مرور Apple ID", text: $passwordInput)

                    Button {
                        Task {
                            _ = await proManager.signInAppleId(email: emailInput, password: passwordInput)
                        }
                    } label: {
                        HStack {
                            if proManager.isSigningInApple {
                                ProgressView().padding(.trailing, 6)
                            }
                            Image(systemName: proManager.isAppleAuthenticated ? "checkmark.circle.fill" : "person.badge.key.fill")
                            Text(proManager.isSigningInApple ? "جاري تسجيل الدخول..." : (proManager.hasSavedAppleCredentials ? "تحديث وتوثيق Apple ID" : "تسجيل الدخول وحفظ الحساب"))
                        }
                    }
                    .disabled(
                        proManager.isSigningInApple
                        || proManager.isRenewing
                        || !proManager.isAuthorized
                        || emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || passwordInput.isEmpty
                    )

                    if proManager.hasSavedAppleCredentials {
                        HStack {
                            Image(systemName: "lock.shield.fill")
                                .foregroundColor(.green)
                            Text("بيانات Apple ID محفوظة بأمان داخل Keychain")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Button("حذف", role: .destructive) {
                                proManager.clearSavedAppleCredentials()
                                emailInput = ""
                                passwordInput = ""
                            }
                            .font(.caption)
                        }
                    }
                } header: {
                    Text("حساب Apple ID (يُحفظ مرة واحدة)")
                }

                Section {
                    HStack {
                        Image(systemName: proManager.vpnActive ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(proManager.vpnActive ? .green : .orange)
                        Text(proManager.vpnActive ? "LocalDevVPN متصل الآن (10.7.0.x)" : "شغّل LocalDevVPN قبل الضغط على تجديد")
                            .font(.subheadline)
                        Spacer()
                        Button("فحص") {
                            proManager.refreshEnvironmentState()
                        }
                        .font(.caption)
                    }

                    HStack {
                        Image(systemName: (proManager.hasRemotePairing || proManager.hasLockdownPairing) ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .foregroundColor((proManager.hasRemotePairing || proManager.hasLockdownPairing) ? .green : .red)
                        Text((proManager.hasRemotePairing || proManager.hasLockdownPairing)
                             ? (proManager.hasRemotePairing ? "ملف RemotePairing مدمج وجاهز تلقائياً" : "ملف Pairing مدمج وجاهز")
                             : "أعد التثبيت من SideLink على الكمبيوتر لإدماج ملف التوصيل")
                            .font(.caption)
                    }

                    Button {
                        proManager.openLocalDevVpnOrStore()
                    } label: {
                        Label("فتح / تثبيت LocalDevVPN", systemImage: "network.badge.shield.half.filled")
                    }

                    Button {
                        Task {
                            proManager.saveAppleCredentials(email: emailInput, password: passwordInput, verified: proManager.isAppleAuthenticated)
                            _ = await proManager.runFastCertRefresh()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if proManager.isRenewing {
                                ProgressView().padding(.trailing, 6)
                            } else {
                                Image(systemName: "bolt.shield.fill")
                            }
                            Text(proManager.isRenewing ? "جاري التحديث..." : "تحديث الشهادة فقط (ثانيتين - بدون VPN)")
                                .bold()
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(
                        proManager.isRenewing
                        || proManager.isSigningInApple
                        || !proManager.isAuthorized
                        || emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || passwordInput.isEmpty
                    )

                    Button {
                        Task {
                            proManager.saveAppleCredentials(email: emailInput, password: passwordInput, verified: proManager.isAppleAuthenticated)
                            _ = await proManager.runNativeSelfRenew()
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if proManager.isRenewing {
                                ProgressView().padding(.trailing, 6)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            }
                            Text(proManager.isRenewing ? "جاري التجديد..." : "تجديد تطبيق SideLink نفسه لـ 7 أيام (عبر LocalDevVPN)")
                                .bold()
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        proManager.isRenewing
                        || proManager.isSigningInApple
                        || !proManager.isAuthorized
                        || emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || passwordInput.isEmpty
                    )

                    if proManager.isRenewing || proManager.renewProgress > 0 {
                        ProgressView(value: proManager.renewProgress)
                            .progressViewStyle(.linear)
                    }

                    if !proManager.renewStatusText.isEmpty {
                        Text(proManager.renewStatusText)
                            .font(.caption)
                            .foregroundColor(proManager.lastRenewSucceeded == false ? .red : (proManager.lastRenewSucceeded == true ? .green : .secondary))
                    }
                } header: {
                    Text("التجديد عبر LocalDevVPN")
                }

                Section {
                    Text("للتشغيل التلقائي بضغطة واحدة بدون فتح LocalDevVPN يدوياً كل مرة:\n1) افتح تطبيق الاختصارات (Shortcuts)\n2) أنشئ Automation أو Shortcut بالترتيب:\n• Connect LocalDevVPN\n• تجديد SideLink التلقائي\n• Disconnect LocalDevVPN")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Button {
                        proManager.openAppleShortcuts()
                    } label: {
                        Label("فتح تطبيق الاختصارات (Shortcuts)", systemImage: "square.stack.3d.up.fill")
                    }
                } header: {
                    Text("أتمتة التجديد بضغطة واحدة")
                }
            }
            .navigationTitle("التجديد الذاتي")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("إغلاق") { dismiss() }
                }
            }
            .onAppear {
                keyInput = proManager.subscriptionKey
                emailInput = proManager.appleEmail
                passwordInput = proManager.applePassword
                proManager.refreshEnvironmentState()
                Task {
                    _ = await proManager.verifySubscription()
                }
            }
            .sheet(isPresented: $proManager.twoFaPromptPresented) {
                NavigationView {
                    Form {
                        Section {
                            Text(proManager.twoFaPromptHint)
                                .font(.subheadline)
                            if !proManager.twoFaErrorNote.isEmpty {
                                Text(proManager.twoFaErrorNote)
                                    .font(.caption)
                                    .foregroundColor(.orange)
                            }
                            TextField("123456", text: $proManager.twoFaCodeInput)
                                .keyboardType(.numberPad)
                                .font(.title2.monospaced())
                            Button("تأكيد الرمز") {
                                proManager.submitTwoFactorCode()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(proManager.twoFaCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        } header: {
                            Text("تحقق Apple ذو الخطوتين (2FA)")
                        } footer: {
                            Text("تقدر دايماً تجيب رمز 6 أرقام من: الإعدادات ← اسمك/حساب Apple ← تسجيل الدخول والأمان ← المصادقة ← الحصول على رمز التحقق.")
                        }

                        Section {
                            Button {
                                proManager.submitTwoFactorAction("d")
                            } label: {
                                Label("إرسال إشعار لأجهزتي الموثوقة (Apple Devices)", systemImage: "iphone.and.arrow.forward")
                            }

                            if !proManager.twoFaIsUnknown {
                                Button {
                                    proManager.submitTwoFactorAction("r")
                                } label: {
                                    Label("إعادة إرسال الرمز", systemImage: "arrow.clockwise")
                                }
                            }

                            ForEach(proManager.twoFaTrustedNumbers, id: \.id) { item in
                                Button {
                                    proManager.submitTwoFactorAction("p\(item.id)")
                                } label: {
                                    Label("إرسال رسالة SMS إلى \(item.label)", systemImage: "message.fill")
                                }
                            }
                        } header: {
                            Text("طرق إرسال الرمز المتاحة")
                        }

                        Section {
                            Button("إلغاء", role: .cancel) {
                                proManager.cancelTwoFactorPrompt()
                            }
                        }
                    }
                    .navigationTitle("رمز التحقق")
                    .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
    }
}

// MARK: - Container Backup & Data Restore Manager

struct SLBackupFileItem: Identifiable, Hashable {
    let id: String
    let name: String
    let url: URL
    let sizeBytes: Int64
    let sizeText: String
    let date: Date
    let isFullBackup: Bool
}

final class SLBackupManager: ObservableObject {
    static let shared = SLBackupManager()

    @Published var savedBackups: [SLBackupFileItem] = []
    @Published var isBusy: Bool = false
    @Published var busyText: String = ""

    private init() {
        refreshBackupList()
    }

    var backupsDirectory: URL {
        let dir = LCPath.docPath.appendingPathComponent("SideLinkBackups", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func refreshBackupList() {
        let fm = FileManager.default
        let dir = backupsDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            DispatchQueue.main.async { self.savedBackups = [] }
            return
        }

        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file

        var items: [SLBackupFileItem] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "slbackup" || ext == "zip" else { continue }
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(vals?.fileSize ?? 0)
            let date = vals?.contentModificationDate ?? Date.distantPast
            let name = url.lastPathComponent
            items.append(SLBackupFileItem(
                id: url.path,
                name: name,
                url: url,
                sizeBytes: size,
                sizeText: formatter.string(fromByteCount: size),
                date: date,
                isFullBackup: name.hasPrefix("SideLink_Full_")
            ))
        }
        items.sort { $0.date > $1.date }

        if Thread.isMainThread {
            self.savedBackups = items
        } else {
            DispatchQueue.main.async {
                self.savedBackups = items
            }
        }
    }

    func deleteBackup(_ item: SLBackupFileItem) throws {
        try FileManager.default.removeItem(at: item.url)
        refreshBackupList()
    }

    // MARK: - Keychain Export / Restore

    private func sanitizePlistValue(_ val: Any) -> Any? {
        if val is Data || val is String || val is NSNumber || val is Date {
            return val
        }
        if let arr = val as? [Any] {
            return arr.compactMap { sanitizePlistValue($0) }
        }
        if let dict = val as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                if let clean = sanitizePlistValue(v) {
                    out[k] = clean
                }
            }
            return out
        }
        return nil
    }

    func exportKeychainItems(forContainerFolder folderName: String) -> [[String: Any]] {
        let classes: [(CFString, String)] = [
            (kSecClassGenericPassword, "genp"),
            (kSecClassInternetPassword, "inet"),
        ]
        var exported: [[String: Any]] = []
        for (secClass, tag) in classes {
            let query: [String: Any] = [
                kSecClass as String: secClass,
                "alis": folderName,
                kSecReturnAttributes as String: true,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let rows = result as? [[String: Any]] else {
                continue
            }
            let skipKeys: Set<String> = [
                kSecAttrAccessGroup as String,
                kSecAttrCreationDate as String,
                kSecAttrModificationDate as String,
                "alis",
                "m_Limit",
                "cdat",
                "mdat",
                "agrp",
            ]
            for row in rows {
                var clean: [String: Any] = ["_slSecClass": tag]
                for (k, v) in row where !skipKeys.contains(k) {
                    if let safeVal = sanitizePlistValue(v) {
                        clean[k] = safeVal
                    }
                }
                exported.append(clean)
            }
        }
        return exported
    }

    func restoreKeychainItems(_ items: [[String: Any]], toContainerFolder folderName: String, keychainGroupId: Int) {
        LCUtils.removeAppKeychain(dataUUID: folderName)
        guard !items.isEmpty else { return }

        let team = LCSharedUtils.teamIdentifier() ?? ""
        let accessGroup: String? = team.isEmpty ? nil : (
            keychainGroupId <= 0
            ? "\(team).com.kdt.livecontainer.shared"
            : "\(team).com.kdt.livecontainer.shared.\(keychainGroupId)"
        )

        for raw in items {
            let tag = (raw["_slSecClass"] as? String) ?? "genp"
            let secClass: CFString = (tag == "inet") ? kSecClassInternetPassword : kSecClassGenericPassword
            var item: [String: Any] = [:]
            for (k, v) in raw where k != "_slSecClass" {
                item[k] = v
            }
            item[kSecClass as String] = secClass
            item["alis"] = folderName
            if let accessGroup {
                item[kSecAttrAccessGroup as String] = accessGroup
            }
            SecItemDelete(item as CFDictionary)
            let status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecParam || status == errSecMissingEntitlement {
                var fallback = item
                fallback.removeValue(forKey: kSecAttrAccessGroup as String)
                SecItemDelete(fallback as CFDictionary)
                _ = SecItemAdd(fallback as CFDictionary, nil)
            }
        }
    }

    // MARK: - Rust Streaming Zip Helpers

    private func runRustZipCreate(srcDir: URL, destZip: URL, skipCsv: String) throws {
        var outMsgPtr: UnsafeMutablePointer<CChar>? = nil
        let rc = srcDir.path.withCString { srcC in
            destZip.path.withCString { dstC in
                skipCsv.withCString { skipC in
                    sl_backup_create_zip(srcC, dstC, skipC, &outMsgPtr)
                }
            }
        }
        let msg: String
        if let outMsgPtr {
            msg = String(cString: outMsgPtr)
            sl_string_free(outMsgPtr)
        } else {
            msg = rc == 0 ? "OK" : "فشل ضغط النسخة الاحتياطية."
        }
        if rc != 0 {
            throw NSError(domain: "SLBackup", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private func runRustZipExtract(srcZip: URL, destDir: URL) throws {
        var outMsgPtr: UnsafeMutablePointer<CChar>? = nil
        let rc = srcZip.path.withCString { srcC in
            destDir.path.withCString { dstC in
                sl_backup_extract_zip(srcC, dstC, &outMsgPtr)
            }
        }
        let msg: String
        if let outMsgPtr {
            msg = String(cString: outMsgPtr)
            sl_string_free(outMsgPtr)
        } else {
            msg = rc == 0 ? "OK" : "فشل فك ضغط النسخة الاحتياطية."
        }
        if rc != 0 {
            throw NSError(domain: "SLBackup", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    // MARK: - Per-Container Backup & Restore

    func backupContainer(_ container: LCContainer, label: String) async throws -> URL {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            throw NSError(domain: "SLBackup", code: 2, userInfo: [NSLocalizedDescriptionKey: "lc.container.inUseBy %@".localizeWithFormat(usingLC)])
        }

        await MainActor.run {
            self.isBusy = true
            self.busyText = "جاري إنشاء نسخة احتياطية للحاوية..."
        }
        defer {
            Task { @MainActor in
                self.isBusy = false
                self.busyText = ""
            }
        }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let rawName = "\(label)_\(container.name)"
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: " ", with: "_")
        let safePrefix = String(rawName.prefix(40))
        let destURL = backupsDirectory.appendingPathComponent("\(safePrefix)_\(df.string(from: Date())).slbackup")
        let metaURL = container.containerURL.appendingPathComponent("_SLContainerBackupMeta.plist")

        let keychainItems = exportKeychainItems(forContainerFolder: container.folderName)
        let metaDict: [String: Any] = [
            "kind": "container",
            "folderName": container.folderName,
            "containerName": container.name,
            "appIdentifier": container.appIdentifier ?? "",
            "createdAt": Date(),
            "keychainItems": keychainItems,
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: metaDict, format: .binary, options: 0) {
            try? data.write(to: metaURL, options: .atomic)
        }
        defer {
            try? FileManager.default.removeItem(at: metaURL)
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.runRustZipCreate(
                        srcDir: container.containerURL,
                        destZip: destURL,
                        skipCsv: "Library/Caches,tmp"
                    )
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        refreshBackupList()
        return destURL
    }

    func restoreContainer(_ container: LCContainer, from backupURL: URL) async throws {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            throw NSError(domain: "SLBackup", code: 2, userInfo: [NSLocalizedDescriptionKey: "lc.container.inUseBy %@".localizeWithFormat(usingLC)])
        }

        await MainActor.run {
            self.isBusy = true
            self.busyText = "جاري استعادة بيانات الحاوية..."
        }
        defer {
            Task { @MainActor in
                self.isBusy = false
                self.busyText = ""
            }
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("SLRestore_\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: stagingDir)
        }

        let didAccess = backupURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { backupURL.stopAccessingSecurityScopedResource() }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.runRustZipExtract(srcZip: backupURL, destDir: stagingDir)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        // Handle archives wrapped in a single parent directory
        var payloadRoot = stagingDir
        let topEntries = (try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        if topEntries.count == 1,
           let only = topEntries.first,
           (try? only.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
           only.lastPathComponent != "Documents",
           only.lastPathComponent != "Library" {
            payloadRoot = only
        }

        let metaURL = payloadRoot.appendingPathComponent("_SLContainerBackupMeta.plist")
        var restoredKeychain: [[String: Any]] = []
        if fm.fileExists(atPath: metaURL.path),
           let data = try? Data(contentsOf: metaURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let kc = dict["keychainItems"] as? [[String: Any]] {
            restoredKeychain = kc
        }

        let targetRoot = container.containerURL
        try fm.createDirectory(at: targetRoot, withIntermediateDirectories: true)

        for existing in try fm.contentsOfDirectory(at: targetRoot, includingPropertiesForKeys: nil) {
            if existing.lastPathComponent == "LCContainerInfo.plist" { continue }
            try fm.removeItem(at: existing)
        }

        for item in try fm.contentsOfDirectory(at: payloadRoot, includingPropertiesForKeys: nil) {
            let name = item.lastPathComponent
            if name == "LCContainerInfo.plist" || name == "_SLContainerBackupMeta.plist" || name == "__MACOSX" {
                continue
            }
            let dest = targetRoot.joinOrAppend(name)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: item, to: dest)
        }

        restoreKeychainItems(restoredKeychain, toContainerFolder: container.folderName, keychainGroupId: container.keychainGroupId)
    }

    // MARK: - Full Container Backup & Restore

    func createFullBackup(includeApps: Bool) async throws -> URL {
        await MainActor.run {
            self.isBusy = true
            self.busyText = includeApps ? "جاري عمل نسخة احتياطية شاملة..." : "جاري نسخ بيانات جميع التطبيقات..."
        }
        defer {
            Task { @MainActor in
                self.isBusy = false
                self.busyText = ""
            }
        }

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let prefix = includeApps ? "SideLink_Full_" : "SideLink_DataOnly_"
        let destURL = backupsDirectory.appendingPathComponent("\(prefix)\(df.string(from: Date())).slbackup")

        var containerKeychains: [String: Any] = [:]
        for app in DataManager.shared.model.apps + DataManager.shared.model.hiddenApps {
            for c in app.uiContainers {
                let items = exportKeychainItems(forContainerFolder: c.folderName)
                if !items.isEmpty {
                    containerKeychains[c.folderName] = [
                        "keychainGroupId": c.keychainGroupId,
                        "items": items,
                    ]
                }
            }
        }

        let metaURL = LCPath.docPath.appendingPathComponent("_SLFullBackupMeta.plist")
        let metaDict: [String: Any] = [
            "kind": "full",
            "includeApps": includeApps,
            "createdAt": Date(),
            "containersKeychain": containerKeychains,
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: metaDict, format: .binary, options: 0) {
            try? data.write(to: metaURL, options: .atomic)
        }
        defer {
            try? FileManager.default.removeItem(at: metaURL)
        }

        var skips = "SideLinkBackups,SideLinkRenewStore,SideLinkPairing,Library/Caches,tmp,cert.p12,pass.txt,SideLinkRemotePairing.plist,ALTPairingFile.plist"
        if !includeApps {
            skips += ",Applications"
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.runRustZipCreate(srcDir: LCPath.docPath, destZip: destURL, skipCsv: skips)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        refreshBackupList()
        return destURL
    }

    func restoreFullBackup(from backupURL: URL) async throws {
        await MainActor.run {
            self.isBusy = true
            self.busyText = "جاري استعادة النسخة الاحتياطية..."
        }
        defer {
            Task { @MainActor in
                self.isBusy = false
                self.busyText = ""
            }
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("SLFullRestore_\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fm.removeItem(at: stagingDir)
        }

        let didAccess = backupURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { backupURL.stopAccessingSecurityScopedResource() }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try self.runRustZipExtract(srcZip: backupURL, destDir: stagingDir)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        let protectedNames: Set<String> = [
            "SideLinkBackups",
            "SideLinkRenewStore",
            "SideLinkPairing",
            "cert.p12",
            "pass.txt",
            "SideLinkRemotePairing.plist",
            "ALTPairingFile.plist",
            "_SLFullBackupMeta.plist",
            "__MACOSX",
        ]

        let metaURL = stagingDir.appendingPathComponent("_SLFullBackupMeta.plist")
        var containersKeychain: [String: [String: Any]] = [:]
        if fm.fileExists(atPath: metaURL.path),
           let data = try? Data(contentsOf: metaURL),
           let dict = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let kcMap = dict["containersKeychain"] as? [String: [String: Any]] {
            containersKeychain = kcMap
        }

        for item in try fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) {
            let name = item.lastPathComponent
            if protectedNames.contains(name) { continue }
            let dest = LCPath.docPath.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.moveItem(at: item, to: dest)
        }

        for (folderName, entry) in containersKeychain {
            let groupId = (entry["keychainGroupId"] as? Int) ?? -1
            let items = (entry["items"] as? [[String: Any]]) ?? []
            restoreKeychainItems(items, toContainerFolder: folderName, keychainGroupId: groupId)
        }
    }

    // MARK: - UI Presentation Helpers (Share & Pick Backup File)

    @MainActor
    static func topmostViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive } ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    @MainActor
    func shareFile(_ url: URL) {
        guard let vc = Self.topmostViewController() else { return }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = vc.view
            pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 1, height: 1)
        }
        vc.present(activity, animated: true)
    }

    @MainActor
    func pickBackupFile(onPicked: @escaping (URL) -> Void) {
        guard let vc = Self.topmostViewController() else { return }
        var types: [UTType] = [.zip, .data]
        if let slType = UTType(filenameExtension: "slbackup") {
            types.insert(slType, at: 0)
        }
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        let delegate = SLBackupPickerDelegate { urls in
            if let first = urls.first {
                onPicked(first)
            }
        }
        objc_setAssociatedObject(picker, &SLBackupPickerDelegate.assocKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        picker.delegate = delegate
        vc.present(picker, animated: true)
    }
}

private extension URL {
    func joinOrAppend(_ component: String) -> URL {
        appendingPathComponent(component)
    }
}

private final class SLBackupPickerDelegate: NSObject, UIDocumentPickerDelegate {
    static var assocKey: UInt8 = 0
    let onDone: ([URL]) -> Void

    init(onDone: @escaping ([URL]) -> Void) {
        self.onDone = onDone
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        onDone(urls)
    }
}
