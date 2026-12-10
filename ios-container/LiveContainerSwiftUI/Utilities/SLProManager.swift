import Foundation
import SwiftUI
import UIKit

final class SLProManager: ObservableObject {
    static let shared = SLProManager()

    private static let proKeyDefaultsKey = "SLProSubscriptionKey"
    private static let proUdidDefaultsKey = "SLProDeviceUdid"
    private static let proBaseUrlDefaultsKey = "SLProApiBaseUrl"
    private static let proLastVerifiedDefaultsKey = "SLProLastVerifiedTimestamp"
    private static let proExpiresAtDefaultsKey = "SLProExpiresAtIso"
    private static let defaultApiBaseUrl = "https://www.sidelinktool.me"

    static let localDevVpnAppStoreUrl = "https://apps.apple.com/app/localdevvpn/id6755608044"

    @Published var isChecking: Bool = false
    @Published var isAuthorized: Bool = false
    @Published var statusMessage: String = ""
    @Published var expiresAtIso: String? = nil
    @Published var daysRemaining: Int? = nil
    @Published var hoursRemaining: Int? = nil
    @Published var anisetteUrl: String? = nil
    @Published var subscriptionKey: String = ""
    @Published var deviceUdid: String = ""

    private init() {
        loadBundledConfigIfNeeded()
        installBundledPairingIfNeeded()
    }

    var apiBaseUrl: String {
        let saved = LCUtils.appGroupUserDefault.string(forKey: Self.proBaseUrlDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let saved, !saved.isEmpty {
            return saved.hasSuffix("/") ? String(saved.dropLast()) : saved
        }
        return Self.defaultApiBaseUrl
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

        subscriptionKey = (defaults.string(forKey: Self.proKeyDefaultsKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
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
            LCPath.docPath.appendingPathComponent("SideStore/Documents/ALTPairingFile.plist"),
            LCPath.docPath.appendingPathComponent("SideStore/Documents/ALTPairingFile.mobiledevicepairing"),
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
        let fm = FileManager.default
        let bundledSources: [(ext: String, data: Data)] = ["plist", "mobiledevicepairing"].compactMap { ext in
            guard let url = Bundle.main.url(forResource: "ALTPairingFile", withExtension: ext),
                  let data = try? Data(contentsOf: url),
                  !data.isEmpty else {
                return nil
            }
            return (ext, data)
        }

        guard let primaryData = bundledSources.first?.data else {
            return
        }

        let sideStoreDocs = LCPath.docPath.appendingPathComponent("SideStore/Documents", isDirectory: true)
        try? fm.createDirectory(at: sideStoreDocs, withIntermediateDirectories: true)

        let destinations: [URL] = [
            sideStoreDocs.appendingPathComponent("ALTPairingFile.mobiledevicepairing"),
            sideStoreDocs.appendingPathComponent("ALTPairingFile.plist"),
            LCPath.lcGroupDocPath.appendingPathComponent("ALTPairingFile.mobiledevicepairing"),
        ]

        for dest in destinations where !fm.fileExists(atPath: dest.path) {
            try? primaryData.write(to: dest, options: .atomic)
        }
    }

    func saveSubscriptionKey(_ rawKey: String) {
        let clean = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        subscriptionKey = clean
        LCUtils.appGroupUserDefault.set(clean, forKey: Self.proKeyDefaultsKey)
        LCUtils.appGroupUserDefault.synchronize()
    }

    func verifySubscription(keyOverride: String? = nil) async -> (authorized: Bool, message: String) {
        await MainActor.run {
            loadBundledConfigIfNeeded()
            if let keyOverride {
                saveSubscriptionKey(keyOverride)
            }
            isChecking = true
        }

        let activeKey = (keyOverride ?? subscriptionKey).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let udid = resolveDeviceUdid()

        guard !activeKey.isEmpty else {
            let msg = "يرجى إدخال كود اشتراك SideLink Pro (يوم / أسبوع / شهر) لتفعيل التجديد الذاتي."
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
            let reason = (json["reason"] as? String) ?? (valid ? "الاشتراك ساري والخدمة مفعلة." : "انتهت صلاحية الاشتراك.")
            let expIso = json["expiresAt"] as? String
            let days = json["daysRemaining"] as? Int
            let hours = json["hoursRemaining"] as? Int
            let aniUrl = json["anisetteUrl"] as? String

            await MainActor.run {
                isChecking = false
                isAuthorized = valid
                expiresAtIso = expIso
                daysRemaining = days
                hoursRemaining = hours
                anisetteUrl = aniUrl
                statusMessage = reason
                if valid {
                    LCUtils.appGroupUserDefault.set(Date().timeIntervalSince1970, forKey: Self.proLastVerifiedDefaultsKey)
                    if let expIso {
                        LCUtils.appGroupUserDefault.set(expIso, forKey: Self.proExpiresAtDefaultsKey)
                    } else {
                        LCUtils.appGroupUserDefault.removeObject(forKey: Self.proExpiresAtDefaultsKey)
                    }
                    if let bound = json["boundUdid"] as? String, !bound.isEmpty {
                        deviceUdid = bound
                        LCUtils.appGroupUserDefault.set(bound, forKey: Self.proUdidDefaultsKey)
                    }
                    LCUtils.appGroupUserDefault.synchronize()
                }
            }
            return (valid, reason)
        } catch {
            let msg = "تعذر الاتصال بسيرفر التحقق: \(error.localizedDescription)"
            await MainActor.run {
                isChecking = false
                isAuthorized = false
                statusMessage = msg
            }
            return (false, msg)
        }
    }

    func openLocalDevVPN() {
        if let appUrl = URL(string: Self.localDevVpnAppStoreUrl) {
            UIApplication.shared.open(appUrl)
        }
    }

    var formattedRemainingText: String {
        if let days = daysRemaining, let hours = hoursRemaining {
            if days > 0 {
                return "متبقي \(days) يوم"
            }
            return "متبقي \(max(0, hours)) ساعة"
        }
        if isAuthorized && (expiresAtIso == nil || expiresAtIso?.isEmpty == true) {
            return "اشتراك مدى الحياة"
        }
        return statusMessage.isEmpty ? "يتطلب التحقق عبر الإنترنت" : statusMessage
    }
}

struct SLProRenewalSheet: View {
    @ObservedObject private var proManager = SLProManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var keyInput: String = ""
    @State private var isLaunchingSideStore: Bool = false
    @State private var copiedAnisette: Bool = false
    @State private var alertMessage: String = ""
    @State private var showAlert: Bool = false

    var body: some View {
        NavigationView {
            Form {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: proManager.isAuthorized ? "checkmark.seal.fill" : "crown.fill")
                            .font(.system(size: 28))
                            .foregroundColor(proManager.isAuthorized ? .green : .orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(proManager.isAuthorized ? "اشتراك التجديد الذاتي مفعل" : "تفعيل التجديد الذاتي (Pro)")
                                .font(.headline)
                            Text(proManager.formattedRemainingText)
                                .font(.caption)
                                .foregroundColor(proManager.isAuthorized ? .green : .secondary)
                        }
                        Spacer()
                        if proManager.isChecking {
                            ProgressView()
                        }
                    }

                    if !proManager.deviceUdid.isEmpty {
                        HStack {
                            Text("معرّف الجهاز (UDID)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(proManager.deviceUdid)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                } header: {
                    Text("حالة اشتراك SideLink Pro")
                }

                Section {
                    TextField("SL-VIP-XXXX-XXXX-XXXX", text: $keyInput)
                        .textInputAutocapitalization(.characters)
                        .disableAutocorrection(true)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))

                    Button {
                        Task {
                            let res = await proManager.verifySubscription(keyOverride: keyInput)
                            if !res.authorized {
                                alertMessage = res.message
                                showAlert = true
                            }
                        }
                    } label: {
                        HStack {
                            Image(systemName: "key.fill")
                            Text(proManager.isChecking ? "جاري التحقق..." : "تحقق وتفعيل الكود")
                        }
                    }
                    .disabled(proManager.isChecking)
                } header: {
                    Text("كود الاشتراك (يوم / أسبوع / شهر)")
                } footer: {
                    Text("عند انتهاء الاشتراك، يمكنك تجديد الكود وإدخاله هنا أو الاستمرار في التجديد مجاناً عبر برنامج الويندوز.")
                }

                Section {
                    Button {
                        proManager.openLocalDevVPN()
                    } label: {
                        HStack {
                            Image(systemName: "shield.lefthalf.filled")
                                .foregroundColor(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("تثبيت / فتح تطبيق LocalDevVPN")
                                    .foregroundColor(.primary)
                                Text("شغّل LocalDevVPN قبل التجديد واغلقه بعدها مباشرة")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .foregroundColor(.blue)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("تجديد أوتوماتيك بدون فتح VPN يدوياً (Shortcuts):")
                            .font(.caption.bold())
                        Text("1. Set VPN -> Connect (LocalDevVPN)\n2. SideLink -> Refresh All Apps\n3. Set VPN -> Disconnect (LocalDevVPN)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)

                    if let aniUrl = proManager.anisetteUrl, proManager.isAuthorized {
                        Button {
                            UIPasteboard.general.string = aniUrl
                            copiedAnisette = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copiedAnisette = false
                            }
                        } label: {
                            HStack {
                                Image(systemName: copiedAnisette ? "checkmark.circle.fill" : "doc.on.doc")
                                Text(copiedAnisette ? "تم نسخ رابط Anisette الخاص باشتراكك" : "نسخ رابط Anisette المخصص لاشتراكك")
                            }
                        }
                    }
                } header: {
                    Text("إعداد LocalDevVPN والأتمتة")
                }

                Section {
                    Button {
                        launchSelfRenewEngine()
                    } label: {
                        HStack {
                            Spacer()
                            if isLaunchingSideStore {
                                ProgressView()
                                    .padding(.trailing, 6)
                            } else {
                                Image(systemName: "arrow.clockwise.circle.fill")
                            }
                            Text("فتح محرك التجديد الذاتي الآن")
                                .fontWeight(.bold)
                            Spacer()
                        }
                        .foregroundColor(.white)
                        .padding(.vertical, 6)
                    }
                    .listRowBackground(proManager.isAuthorized ? Color.blue : Color.gray)
                    .disabled(isLaunchingSideStore || proManager.isChecking)
                }
            }
            .navigationTitle("التجديد الذاتي Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("إغلاق") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                keyInput = proManager.subscriptionKey
                Task {
                    _ = await proManager.verifySubscription()
                }
            }
            .alert("تنبيه الاشتراك", isPresented: $showAlert) {
                Button("حسناً", role: .cancel) {}
            } message: {
                Text(alertMessage)
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func launchSelfRenewEngine() {
        isLaunchingSideStore = true
        Task {
            let res = await proManager.verifySubscription(keyOverride: keyInput)
            await MainActor.run {
                isLaunchingSideStore = false
                if res.authorized {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        LCUtils.launchAuthorizedSideStore(delegate: nil)
                    }
                } else {
                    alertMessage = res.message
                    showAlert = true
                }
            }
        }
    }
}

