//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//

import SwiftUI
import UIKit

public final class DownloadHelper: ObservableObject {
    @Published var downloadProgress: Float = 0.0
    @Published var downloadedSize: Int64 = 0
    @Published var totalSize: Int64 = 0
    @Published var isDownloading = false
    @Published var isPaused = false
    @Published var cancelled = false
    @Published var speedBytesPerSec: Double = 0
    @Published var etaSeconds: Double = 0
    @Published var lowStoragePromptShow = false
    @Published var lowStorageFreeText = ""
    @Published var lowStorageNeedText = ""

    private var activeSession: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var resumeData: Data?
    private var continuation: CheckedContinuation<Void, Error>?
    private var lowStorageContinuation: CheckedContinuation<Bool, Never>?
    private var destinationURL: URL?

    private var lastSampleTime: Date = Date()
    private var lastSampleBytes: Int64 = 0

    func download(url: URL, to: URL) async throws {
        // 1. Pre-check available disk space via quick HEAD request
        if let warning = await checkLowStorageIfNeeded(for: url) {
            let proceed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                Task { @MainActor in
                    self.lowStorageFreeText = warning.freeText
                    self.lowStorageNeedText = warning.needText
                    self.lowStorageContinuation = cont
                    self.lowStoragePromptShow = true
                }
            }
            if !proceed {
                await MainActor.run { self.cancelled = true }
                return
            }
        }

        await MainActor.run {
            self.cancelled = false
            self.isPaused = false
            self.downloadProgress = 0.0
            self.downloadedSize = 0
            self.totalSize = 0
            self.speedBytesPerSec = 0
            self.etaSeconds = 0
            self.resumeData = nil
            self.destinationURL = to
            self.lastSampleTime = Date()
            self.lastSampleBytes = 0
            self.isDownloading = true
            UIApplication.shared.isIdleTimerDisabled = true
        }

        defer {
            Task { @MainActor in
                UIApplication.shared.isIdleTimerDisabled = false
                self.isDownloading = false
                self.isPaused = false
            }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
            let bgConfig = URLSessionConfiguration.background(withIdentifier: "com.sidelink.download.\(UUID().uuidString)")
            bgConfig.isDiscretionary = false
            bgConfig.sessionSendsLaunchEvents = true
            bgConfig.waitsForConnectivity = true

            let delegate = DownloadDelegate(
                progressCallback: { [weak self] progress, downloaded, total in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.downloadProgress = progress.isFinite ? max(0, min(1, progress)) : 0
                        self.downloadedSize = downloaded
                        self.totalSize = total

                        let now = Date()
                        let dt = now.timeIntervalSince(self.lastSampleTime)
                        if dt >= 0.6 {
                            let deltaBytes = max(0, downloaded - self.lastSampleBytes)
                            let instantSpeed = Double(deltaBytes) / dt
                            self.speedBytesPerSec = self.speedBytesPerSec > 0
                                ? (self.speedBytesPerSec * 0.6 + instantSpeed * 0.4)
                                : instantSpeed
                            if self.speedBytesPerSec > 0 && total > downloaded {
                                self.etaSeconds = Double(total - downloaded) / self.speedBytesPerSec
                            } else {
                                self.etaSeconds = 0
                            }
                            self.lastSampleTime = now
                            self.lastSampleBytes = downloaded
                        }
                    }
                },
                completeCallback: { [weak self] tempFileURL, error, savedResumeData in
                    guard let self else { return }
                    if let savedResumeData, !self.cancelled {
                        Task { @MainActor in
                            self.resumeData = savedResumeData
                            if !self.isPaused {
                                // Network interruption with resumeData available: pause so user can tap Resume
                                self.isPaused = true
                            }
                        }
                        return
                    }

                    if let error {
                        self.finishContinuation(error: error)
                        return
                    }

                    if let tempFileURL {
                        do {
                            let fm = FileManager.default
                            if fm.fileExists(atPath: to.path) {
                                try fm.removeItem(at: to)
                            }
                            try fm.moveItem(at: tempFileURL, to: to)
                            self.finishContinuation(error: nil)
                        } catch {
                            self.finishContinuation(error: error)
                        }
                    }
                }
            )

            let session = URLSession(configuration: bgConfig, delegate: delegate, delegateQueue: .main)
            self.activeSession = session
            let task = session.downloadTask(with: url)
            self.downloadTask = task
            task.resume()
        }
    }

    func resolveLowStoragePrompt(proceed: Bool) {
        lowStoragePromptShow = false
        let cont = lowStorageContinuation
        lowStorageContinuation = nil
        cont?.resume(returning: proceed)
    }

    func pause() {
        guard isDownloading, !isPaused, let task = downloadTask else { return }
        isPaused = true
        task.cancel { [weak self] data in
            Task { @MainActor [weak self] in
                self?.resumeData = data
            }
        }
    }

    func resume() {
        guard isDownloading, isPaused, let session = activeSession else { return }
        isPaused = false
        lastSampleTime = Date()
        lastSampleBytes = downloadedSize
        if let data = resumeData {
            resumeData = nil
            let task = session.downloadTask(withResumeData: data)
            downloadTask = task
            task.resume()
        }
    }

    func cancel() {
        cancelled = true
        isPaused = false
        resumeData = nil
        downloadTask?.cancel()
        activeSession?.invalidateAndCancel()
        activeSession = nil
        isDownloading = false
        UIApplication.shared.isIdleTimerDisabled = false
        finishContinuation(error: nil)
    }

    private func finishContinuation(error: Error?) {
        guard let cont = continuation else { return }
        continuation = nil
        activeSession?.finishTasksAndInvalidate()
        activeSession = nil
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume()
        }
    }

    private func checkLowStorageIfNeeded(for url: URL) async -> (freeText: String, needText: String)? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 3.5
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.expectedContentLength > 50 * 1024 * 1024 else {
            return nil
        }

        let needed = Int64(Double(http.expectedContentLength) * 1.45)
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        guard let vals = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = vals.volumeAvailableCapacityForImportantUsage,
              free > 0, free < needed else {
            return nil
        }

        let fmt = ByteCountFormatter()
        fmt.allowedUnits = [.useMB, .useGB]
        fmt.countStyle = .file
        return (fmt.string(fromByteCount: free), fmt.string(fromByteCount: needed))
    }
}

struct DownloadAlert: View {
    @ObservedObject var helper: DownloadHelper

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .edgesIgnoringSafeArea(.all)

            VStack(spacing: 14) {
                HStack {
                    Image(systemName: helper.isPaused ? "pause.circle.fill" : "arrow.down.circle.fill")
                        .font(.title2)
                        .foregroundColor(.accentColor)
                    Text("lc.download.downloading".loc)
                        .font(.headline)
                    Spacer()
                    Text("\(Int(helper.downloadProgress * 100))%")
                        .font(.system(.subheadline, design: .monospaced).bold())
                        .foregroundColor(.accentColor)
                }

                ProgressView(value: helper.downloadProgress, total: 1)

                VStack(spacing: 4) {
                    Text("\(formatBytes(helper.downloadedSize)) / \(helper.totalSize > 0 ? formatBytes(helper.totalSize) : "...")")
                        .font(.subheadline.monospacedDigit())
                    if helper.speedBytesPerSec > 0 && !helper.isPaused {
                        Text("\(formatBytes(Int64(helper.speedBytesPerSec)))/s  •  \(formatETA(helper.etaSeconds))")
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.secondary)
                    }
                }

                HStack(spacing: 14) {
                    if helper.isPaused {
                        Button {
                            helper.resume()
                        } label: {
                            Label("sl.download.resume".loc, systemImage: "play.fill")
                                .font(.footnote.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor))
                                .foregroundColor(.white)
                        }
                    } else {
                        Button {
                            helper.pause()
                        } label: {
                            Label("sl.download.pause".loc, systemImage: "pause.fill")
                                .font(.footnote.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .tertiarySystemFill)))
                                .foregroundColor(.primary)
                        }
                    }

                    Button {
                        helper.cancel()
                    } label: {
                        Text("lc.common.cancel".loc)
                            .font(.footnote.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.15)))
                            .foregroundColor(.red)
                    }
                }
            }
            .padding(18)
            .frame(width: 320)
            .background(Color(UIColor.secondarySystemBackground))
            .cornerRadius(18)
            .shadow(radius: 16)
            .padding()
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func formatETA(_ sec: Double) -> String {
        guard sec.isFinite && sec > 0 else { return "" }
        let s = Int(sec)
        if s >= 3600 {
            return String(format: "%dh %dm", s / 3600, (s % 3600) / 60)
        } else if s >= 60 {
            return String(format: "%dm %ds", s / 60, s % 60)
        }
        return "\(s)s"
    }
}

public struct DownloadAlertModifier: ViewModifier {
    @ObservedObject var helper: DownloadHelper
    @State var show = false

    public func body(content: Content) -> some View {
        ZStack {
            content
            if show {
                DownloadAlert(helper: helper)
            }
        }
        .onChange(of: helper.isDownloading) { newVal in
            withAnimation(.easeInOut(duration: 0.15)) {
                show = newVal
            }
        }
        .alert("sl.download.lowStorageTitle".loc, isPresented: $helper.lowStoragePromptShow) {
            Button("sl.download.continueAnyway".loc) {
                helper.resolveLowStoragePrompt(proceed: true)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                helper.resolveLowStoragePrompt(proceed: false)
            }
        } message: {
            Text("sl.download.lowStorageMsg".localizeWithFormat(helper.lowStorageFreeText, helper.lowStorageNeedText))
        }
    }
}

class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    let progressCallback: (Float, Int64, Int64) -> Void
    let completeCallback: (URL?, Error?, Data?) -> Void

    init(progressCallback: @escaping (Float, Int64, Int64) -> Void,
         completeCallback: @escaping (URL?, Error?, Data?) -> Void) {
        self.progressCallback = progressCallback
        self.completeCallback = completeCallback
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let progress = totalBytesExpectedToWrite > 0 ? Float(totalBytesWritten) / Float(totalBytesExpectedToWrite) : 0
        progressCallback(progress, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let httpResponse = downloadTask.response as? HTTPURLResponse {
            let statusCode = httpResponse.statusCode
            if (200...299).contains(statusCode) {
                completeCallback(location, nil, nil)
            } else {
                completeCallback(nil, NSError(domain: "", code: statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP Error: \(statusCode)"]), nil)
            }
        } else {
            completeCallback(nil, NSError(domain: "", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]), nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error as NSError? {
            let resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
            completeCallback(nil, error, resumeData)
        }
    }
}

extension View {
    public func downloadAlert(helper: DownloadHelper) -> some View {
        self.modifier(DownloadAlertModifier(helper: helper))
    }
}
