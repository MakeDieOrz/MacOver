//
//  Downloader.swift
//  PlayCover
//
//  Created by Amir Mohammadi on 9/26/1401 AP.
//

import Foundation
import Synchronization

nonisolated final class NativeDownloadManager: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = NativeDownloadManager()

    private struct ActiveDownload: Sendable {
        let task: URLSessionDownloadTask
        let destinationDirectory: URL
        let onProgress: @Sendable (CGFloat) -> Void
        let onCompletion: @Sendable (Error?, URL?) -> Void
    }

    private let activeDownloads = Mutex<[Int: ActiveDownload]>([:])
    private let sessionLock = Mutex<URLSession?>(nil)
    private var session: URLSession {
        sessionLock.withLock { cached in
            if let cached { return cached }
            let configuration = URLSessionConfiguration.default
            let created = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            cached = created
            return created
        }
    }

    private override init() {
        super.init()
    }

    func addDownload(
        url: URL,
        destinationURL: URL,
        onProgress: @escaping @Sendable (CGFloat) -> Void,
        onCompletion: @escaping @Sendable (Error?, URL?) -> Void
    ) {
        let task = session.downloadTask(with: url)
        let entry = ActiveDownload(
            task: task,
            destinationDirectory: destinationURL,
            onProgress: onProgress,
            onCompletion: onCompletion
        )
        activeDownloads.withLock { $0[task.taskIdentifier] = entry }
        task.resume()
    }

    func cancelAllDownloads() {
        let entries = activeDownloads.withLock { state -> [ActiveDownload] in
            let current = Array(state.values)
            state.removeAll()
            return current
        }
        for entry in entries {
            entry.task.cancel()
            FileManager.default.delete(at: entry.destinationDirectory)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let entry = activeDownloads.withLock { $0[downloadTask.taskIdentifier] }
        guard let entry else { return }
        let progress = CGFloat(totalBytesWritten) / CGFloat(totalBytesExpectedToWrite)
        entry.onProgress(progress)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Atomically claim and remove the entry before returning, since URLSession removes `location` on return.
        let entry = activeDownloads.withLock { $0.removeValue(forKey: downloadTask.taskIdentifier) }
        guard let entry else { return }

        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            FileManager.default.delete(at: entry.destinationDirectory)
            let statusDesc = HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            let err = NSError(
                domain: NSURLErrorDomain,
                code: NSURLErrorBadServerResponse,
                userInfo: [
                    NSLocalizedDescriptionKey: "Unable to download: \(httpResponse.statusCode) \(statusDesc)"
                ]
            )
            entry.onCompletion(err, nil)
            return
        }

        do {
            let fileManager = FileManager.default
            try fileManager.createDirectory(
                at: entry.destinationDirectory,
                withIntermediateDirectories: true
            )
            let fileName = "\(UUID().uuidString).ipa"
            let targetURL = entry.destinationDirectory.appendingPathComponent(fileName, isDirectory: false)
            guard targetURL.standardizedFileURL.deletingLastPathComponent()
                == entry.destinationDirectory.standardizedFileURL else {
                throw PlayCoverError.appCorrupted
            }
            if fileManager.fileExists(atPath: targetURL.path) {
                try fileManager.removeItem(at: targetURL)
            }
            try fileManager.moveItem(at: location, to: targetURL)
            entry.onCompletion(nil, targetURL)
        } catch {
            entry.onCompletion(error, nil)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let entry = activeDownloads.withLock { $0.removeValue(forKey: task.taskIdentifier) }
        guard let entry, let error else { return }
        if (error as NSError).domain == NSURLErrorDomain,
           (error as NSError).code == NSURLErrorCancelled {
            FileManager.default.delete(at: entry.destinationDirectory)
            return
        }
        entry.onCompletion(error, nil)
    }
}

nonisolated final class DownloadApp: Sendable {
    private struct WeakDependenciesBox: Sendable {
        weak var value: PlayCoverDependencies?
    }

    let url: URL?
    let app: SourceAppsData?
    let warning: String?
    private let dependenciesBox: Mutex<WeakDependenciesBox>

    private var dependencies: PlayCoverDependencies? {
        dependenciesBox.withLock { $0.value }
    }

    private let activeDownloadDirLock = Mutex<URL?>(nil)

    @MainActor
    init(
        url: URL?,
        app: SourceAppsData?,
        warning: String?,
        dependencies: PlayCoverDependencies? = nil
    ) {
        self.url = url
        self.app = app
        self.warning = warning
        self.dependenciesBox = Mutex(WeakDependenciesBox(value: dependencies))
        self.downloadVM = dependencies?.downloadVM ?? DownloadVM()
        self.installVM = dependencies?.installVM ?? InstallVM()
    }

    let downloadVM: DownloadVM
    let installVM: InstallVM
    let downloader = NativeDownloadManager.shared

    private func cleanupDownloadDir(_ dir: URL? = nil) {
        let target: URL? = if let dir {
            dir
        } else {
            activeDownloadDirLock.withLock {
                let current = $0
                $0 = nil
                return current
            }
        }
        if let target {
            FileManager.default.delete(at: target)
            activeDownloadDirLock.withLock {
                if $0 == target {
                    $0 = nil
                }
            }
        }
    }

    @MainActor
    func start() {
        if installVM.inProgress || downloadVM.inProgress {
            PlayCoverDiagnostics.reportError(PlayCoverError.waitInstallation)
            return
        }
        guard let url, let app else { return }
        if url.isFileURL {
            proceedInstall(url, deleteIPA: false)
            return
        }

        downloadVM.storeAppData = app
        downloadVM.next(.downloading, 0.0, 0.85)

        let presenter = dependencies?.alertPresenter ?? AlertPresenter()
        let installPrefs = dependencies?.installPreferences
        Task { @MainActor in
            if let warningMessage = warning {
                let response = await presenter.present(
                    PlayCoverAlertRequest(
                        title: NSLocalizedString(warningMessage, comment: ""),
                        message: String(
                            format: NSLocalizedString("alert.install.anyway", comment: ""),
                            arguments: [app.name]
                        ),
                        style: .warning,
                        buttons: [
                            PlayCoverAlertButton(title: NSLocalizedString("button.Yes", comment: "")),
                            PlayCoverAlertButton(title: NSLocalizedString("button.No", comment: ""), isCancel: true)
                        ],
                        defaultCancelIndex: 1
                    )
                )
                if response.buttonIndex == 1 {
                    downloadVM.next(.canceled, 0.95, 1.0)
                    downloadVM.storeAppData = nil
                    return
                }
            }
            let ipa = IPA(url: url)
            if await ipa.checkOfficialMacOS(
                app: IPA.Application.store(app),
                alertPresenter: presenter,
                installPreferences: installPrefs
            ) {
                cancel()
            } else {
                let (finalURL, urlIsValid) = await NetworkVM.isURLAccessible(url: url, popup: true)
                if urlIsValid, let newWrappedURL = finalURL {
                    proceedDownload(newWrappedURL)
                } else {
                    downloadVM.next(.failed, 0.95, 1.0)
                    downloadVM.storeAppData = nil
                }
            }
        }
    }

    func cancel() {
        downloader.cancelAllDownloads()
        cleanupDownloadDir()

        Task { @MainActor in
            downloadVM.next(.canceled, 0.95, 1.0)
            downloadVM.storeAppData = nil
        }
    }

    private func proceedDownload(_ finalURL: URL) {
        guard finalURL.isValidRemoteWebURL() else {
            PlayCoverDiagnostics.log("Refused download for unsupported URL scheme: \(finalURL)", isError: true)
            Task { @MainActor in
                downloadVM.next(.failed, 0, 1)
                downloadVM.storeAppData = nil
            }
            return
        }
        Task { @MainActor in
            self.downloadVM.storeAppData = self.app
            self.downloadVM.next(.downloading, 0.0, 0.85)
        }

        var tmpDir: URL?
        do {
            tmpDir = try FileManager.default.url(for: .itemReplacementDirectory,
                                                 in: .userDomainMask,
                                                 appropriateFor: FileManager.default.temporaryDirectory,
                                                 create: true)
            activeDownloadDirLock.withLock { $0 = tmpDir }

            let capturedChecksum = self.app?.checksum
            if let tmpDir = tmpDir {
                downloader.addDownload(url: finalURL,
                                       destinationURL: tmpDir,
                                       onProgress: { progress in
                    self.downloadVM.updateProgress(Double(progress) * 0.85)
                }, onCompletion: { error, fileURL in
                    Task { @MainActor in
                        self.downloadVM.next(.integrity, 0.85, 0.98)

                        if let error = error {
                            self.downloadVM.next(.failed, 0.95, 1.0)
                            self.downloadVM.storeAppData = nil
                            self.cleanupDownloadDir(tmpDir)
                            PlayCoverDiagnostics.reportError(error)
                            return
                        }

                        self.verifyChecksum(checksum: capturedChecksum,
                                            file: fileURL) { completing in
                            Task { @MainActor in
                                self.downloadVM.next(completing ? .finish : .failed, 0.95, 1.0)
                                if completing {
                                    self.proceedInstall(fileURL, downloadDir: tmpDir)
                                } else {
                                    self.downloadVM.storeAppData = nil
                                    self.cleanupDownloadDir(tmpDir)
                                }
                            }
                        }
                    }
                })
            }
        } catch {
            Task { @MainActor in
                self.downloadVM.next(.failed, 0.95, 1.0)
                self.downloadVM.storeAppData = nil
            }
            cleanupDownloadDir(tmpDir)
            PlayCoverDiagnostics.reportError(error)
        }
    }

    private func verifyChecksum(checksum: String?, file: URL?, completion: @escaping @Sendable (Bool) -> Void) {
        Task.detached(priority: .userInitiated) {
            guard let fileURL = file else {
                completion(false)
                return
            }
            if let rawOriginalSum = checksum?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawOriginalSum.isEmpty {
                let originalSum = rawOriginalSum.lowercased()
                guard let sha256 = fileURL.sha256?.lowercased() else {
                    self.checksumAlert(originalSum: originalSum, givenSum: "unavailable", completion: completion)
                    return
                }
                if originalSum != sha256 {
                    self.checksumAlert(originalSum: originalSum, givenSum: sha256, completion: completion)
                    return
                }
            }

            completion(true)
        }
    }

    private func checksumAlert(originalSum: String, givenSum: String, completion: @escaping @Sendable (Bool) -> Void) {
        let presenter = dependencies?.alertPresenter ?? AlertPresenter()
        Task { @MainActor in
            let response = await presenter.present(
                PlayCoverAlertRequest(
                    title: NSLocalizedString("playapp.download.differentChecksum", comment: ""),
                    message: String(
                        format: NSLocalizedString("playapp.download.differentChecksumDesc", comment: ""),
                        arguments: [originalSum, givenSum]
                    ),
                    style: .warning,
                    buttons: [
                        PlayCoverAlertButton(title: NSLocalizedString("button.Proceed", comment: "")),
                        PlayCoverAlertButton(title: NSLocalizedString("button.Cancel", comment: ""), isCancel: true)
                    ],
                    defaultCancelIndex: 1
                )
            )
            completion(response.buttonIndex == 0)
        }
    }

    private func proceedInstall(_ url: URL?, downloadDir: URL? = nil, deleteIPA: Bool = true) {
        if let url = url {
            let deps = dependencies
            Installer.install(ipaUrl: url, export: false, dependencies: deps, returnCompletion: { finalURL in
                Task { @MainActor in
                    if deleteIPA {
                        FileManager.default.delete(at: url)
                        self.cleanupDownloadDir(downloadDir)
                    }
                    deps?.appsVM.fetchApps()
                    deps?.storeVM.resolveSources()
                    if finalURL != nil {
                        deps?.notifyService.notify(
                            NSLocalizedString("notification.appInstalled", comment: ""),
                            NSLocalizedString("notification.appInstalled.message", comment: ""))
                    }
                    self.downloadVM.storeAppData = nil
                }
            })
        } else if deleteIPA {
            cleanupDownloadDir(downloadDir)
        }
    }
}
