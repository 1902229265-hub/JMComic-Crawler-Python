import SwiftUI
import UIKit
import ZIPFoundation
import Foundation
import os

extension Notification.Name {
    static let pocketDownloadCommitted = Notification.Name("app.pocketjm.download.committed")
}

// One persistent job with foreground and system transfer lanes;
// image restoration and bookshelf publication happen in the foreground.
struct BackgroundPage: Codable, Sendable {
    let url: String
    let headers: [String: String]
    let scramble: Int32
    let suffix: String
    let decode: Bool
    let identity: String
    var hosts: [String]? = nil
}
private struct SavedPlanPrefix: Encodable, Sendable { let pages:[BackgroundPage] }
private struct RefreshRequest: Encodable, Sendable {
    let targets:[String]
    let pages:[BackgroundPage]
}
private struct BackgroundPlan: Decodable, Sendable {
    var title: String?
    var pages: [BackgroundPage]?
    var error: String? = nil
    var albumSeconds: Double? = nil
    var firstChapterSeconds: Double? = nil
}
struct BackgroundJob: Codable, Sendable {
    let id: UUID
    let code: String
    let title: String
    var pages: [BackgroundPage]
    var sizes: [Int: Int64] = [:]
    var attempts: [Int: Int] = [:]
    var failures: [Int: String] = [:]
    var paused = false
    var startedAt: Date? = nil
    var plannedAt: Date? = nil
    var firstPageAt: Date? = nil
    var transferFinishedAt: Date? = nil
    var planComplete: Bool? = nil
    // nil also decodes every pre-hybrid manifest in the original system-only mode.
    var hybridMode: Int? = nil
    var previewOnly: Bool? = nil
    var firstSubmittedAt: Date? = nil
    var albumSeconds: Double? = nil
    var firstChapterSeconds: Double? = nil
}
private struct RestoreCheckpoint: Codable, Equatable {
    struct Stamp: Codable, Equatable {
        let size: Int64
        let inode: UInt64
        let modification: Date
        static func read(_ url:URL) throws -> Stamp {
            let attributes = try FileManager.default.attributesOfItem(atPath:url.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let modification = attributes[.modificationDate] as? Date else { throw Issue("无法读取文件状态") }
            return Stamp(size:size,inode:inode,modification:modification)
        }
    }
    let raw: Stamp
    let decoded: Stamp
}
private struct RestoreFailure: LocalizedError {
    let index: Int
    let message: String
    var errorDescription: String? { "第 \(index + 1) 页：\(message)" }
}

// URLSession delegate callbacks and all mutable job state are on the main queue.
@MainActor
final class BackgroundDownloads: NSObject, ObservableObject, @preconcurrency URLSessionDownloadDelegate {
    static let shared = BackgroundDownloads(())
    nonisolated static let identifier = "app.pocketjm.reader.background.pages.v1"
    nonisolated static let maxPage: Int64 = 33_554_432
    nonisolated static let maxTotal: Int64 = 1_073_741_824
    private(set) var job: BackgroundJob?
    @Published private(set) var progressRevision = 0
    private var progressUpdate: Task<Void,Never>?
    private var persistUpdate: Task<Void,Never>?
    private let manifestQueue = DispatchQueue(label:"app.pocketjm.manifest", qos:.utility)
    private var manifestGeneration = 0
    private var recoveryNeeded = false
    private var automaticRecoveryAttempts = 0
    private var automaticReconnectAttempted = false
    private var preparationCancelled = false
    @Published private(set) var planning = false
    private(set) var discoveryPlanningCode:String?
    private var connectionGeneration = UUID()
    private var connectionTimeout: Task<Void,Never>?
    @Published private(set) var busy = false
    var active: Int { window.count }
    var foregroundCount: Int { window.foreground.count }
    var systemCount: Int { window.system.count }
    var foregroundLimit: Int { window.limit }
    @Published private(set) var message = ""
    private(set) var performance = ""
    private(set) var preparedCount = 0
    private(set) var preparingPage = false
    private var pipelineAllowed = false
    private var preparedIndices = Set<Int>()
    private var deferredIndices = Set<Int>()
    private var readyToPrepare = Set<Int>()
    private var preparedBytes: Int64 = 0
    private var preparationSeconds: Double = 0
    private var storedBytes: Int64 = 0
    private var window = TransferWindow()
    private var pendingSubmission: IndexSet { window.pending }
    private var startingMode: Int?
    private var speed = ReceiptRate()
    private var ranking = ImageHostRanking()
    private var firstMetrics = false
    private var handoffLease: UIBackgroundTaskIdentifier = .invalid
    private var leaseKey = UUID()
    private var isInBackground = false
    private var needsRecoveryScan = false
    private var directStorage: URLSession?
    private var directSession: URLSession {
        if let directStorage { return directStorage }
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 16
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 45
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let created = URLSession(configuration:config,delegate:self,delegateQueue:.main)
        directStorage = created
        return created
    }
    private var submissionPump: Task<Void,Never>?
    var queuedCount:Int { pendingSubmission.count }
    var connectionReady:Bool { connected && !connecting }
    private var retryable = Set<Int>()
    private var completion: (() -> Void)?
    private var connected = false
    private var connecting = false
    private var completionsDuringConnect = Set<Int>()
    private var storageFailed = false
    private var automaticSaveAttempted: UUID?
    private let logger = Logger(subsystem:"app.pocketjm.reader",category:"BackgroundDownloads")

    private nonisolated static let root = Shelf.root.deletingLastPathComponent().appendingPathComponent("BackgroundPages", isDirectory: true)
    private var manifest: URL { Self.root.appendingPathComponent("job.json") }
    private nonisolated static func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
    private nonisolated static func raw(_ id: UUID, _ index: Int) -> URL { folder(id).appendingPathComponent("\(index).raw") }
    private var sessionStorage: URLSession?
    private var session: URLSession {
        if let sessionStorage { return sessionStorage }
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = true
        // A modest limit; iOS may schedule fewer transfers. No extra concurrent
        // decoders, and explicit access/rate-limit responses still pause the job.
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let created = URLSession(configuration: config, delegate: self, delegateQueue: .main)
        sessionStorage = created
        return created
    }

    private init(_ ignored: Void) {
        super.init()
        _ = DownloadDiagnostics.shared
        isInBackground = UIApplication.shared.applicationState == .background
        busy = true
        let launchStarted = ProcessInfo.processInfo.systemUptime
        Task {
            defer {
                busy = false; connect(); publishProgress(immediate:true)
                let elapsed = (ProcessInfo.processInfo.systemUptime-launchStarted)*1000
                logger.info("Startup job recovery ms=\(elapsed)")
            }
            do {
                let loaded = try await Task.detached(priority:.utility) { try Self.loadSavedJob() }.value
                job = loaded
                if let loaded {
                    DownloadDiagnostics.shared.inventory(loaded, event: "打开已有任务")
                    window.configure(mode:loaded.hybridMode,background:isInBackground)
                    needsRecoveryScan = loaded.hybridMode != nil && !loaded.paused
                    storedBytes = loaded.sizes.values.reduce(0,+)
                    pipelineAllowed = true
                    let prepared = try await Task.detached(priority:.utility) {
                        try Self.scanPrepared(loaded)
                    }.value
                    preparedIndices = prepared.0
                    preparedBytes = prepared.1
                    preparedCount = prepared.0.count
                    readyToPrepare = Set(loaded.sizes.keys).subtracting(prepared.0)
                }
            } catch {
                message = "无法读取后台任务记录，原始数据已保留：\(error.localizedDescription)"
                storageFailed = true
            }
        }
    }

    private nonisolated static func loadSavedJob() throws -> BackgroundJob? {
        let fm = FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:true,
                               attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        var directory = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        let manifest = directory.appendingPathComponent("job.json")
        guard fm.fileExists(atPath:manifest.path) else { return nil }
        var saved = try JSONDecoder().decode(BackgroundJob.self,from:Data(contentsOf:manifest))
        guard Routes.validNumber(saved.code) == saved.code, valid(saved.pages) else { throw Issue("后台任务记录无效") }
        saved.sizes = try scanReceived(saved)
        let count = saved.sizes.values.reduce(0,+)
        guard count <= maxTotal else { throw Issue("后台任务超过 1 GB") }
        return saved
    }

    private nonisolated static func scanReceived(_ job:BackgroundJob) throws -> [Int:Int64] {
        var sizes:[Int:Int64] = [:]
        for index in job.pages.indices {
            if let size = try? raw(job.id,index).resourceValues(forKeys:[.fileSizeKey]).fileSize,
               size > 0, Int64(size) <= maxPage {
                sizes[index] = Int64(size)
            } else if !FileManager.default.fileExists(atPath:raw(job.id,index).path),
                      let checkpoint = try? JSONDecoder().decode(RestoreCheckpoint.self,from:Data(contentsOf:folder(job.id).appendingPathComponent("\(index).restored.json"))),
                      let saved = try? RestoreCheckpoint.Stamp.read(Book(id:job.id,title:job.title,count:0).page(index)),
                      saved == checkpoint.decoded, saved.size > 0, saved.size <= maxPage,
                      checkpoint.raw.size > 0, checkpoint.raw.size <= maxPage {
                let book = Book(id:job.id,title:job.title,count:0)
                if let bytes = try? Data(contentsOf:book.page(index),options:.mappedIfSafe),
                   (try? book.validate(bytes,at:index)) != nil { sizes[index] = checkpoint.raw.size }
            }
        }
        return sizes
    }
    private nonisolated static func scanPrepared(_ job:BackgroundJob) throws -> (Set<Int>,Int64) {
        var indices = Set<Int>()
        var bytes:Int64 = 0
        let book = Book(id:job.id,title:job.title,count:0)
        for index in job.sizes.keys {
            let cp = folder(job.id).appendingPathComponent("\(index).restored.json")
            if let data = try? Data(contentsOf:cp),
               let checkpoint = try? JSONDecoder().decode(RestoreCheckpoint.self,from:data),
               ((try? RestoreCheckpoint.Stamp.read(raw(job.id,index))) == checkpoint.raw ||
                 !FileManager.default.fileExists(atPath:raw(job.id,index).path)),
               let stamp = try? RestoreCheckpoint.Stamp.read(book.page(index)), stamp == checkpoint.decoded,
               stamp.size > 0, stamp.size <= maxPage {
                guard bytes <= maxTotal - stamp.size else { throw Issue("还原后文件大小超限") }
                indices.insert(index); bytes += stamp.size
            }
        }
        return (indices,bytes)
    }

    private func publishProgress(immediate:Bool = false) {
        if immediate {
            progressUpdate?.cancel(); progressUpdate = nil
            progressRevision &+= 1
            return
        }
        guard progressUpdate == nil else { return }
        progressUpdate = Task {
            try? await Task.sleep(nanoseconds:250_000_000)
            guard !Task.isCancelled else { return }
            progressUpdate = nil
            progressRevision &+= 1
        }
    }

    private nonisolated static func valid(_ pages: [BackgroundPage]) -> Bool {
        (1...2000).contains(pages.count) && pages.allSatisfy {
            guard let url = URL(string: $0.url), url.scheme == "https", url.host != nil, url.user == nil,
                  url.path.hasPrefix("/media/"), $0.scramble >= 0,
                  [".jpg",".jpeg",".webp",".png",".gif",".bmp",".heic"].contains($0.suffix) else { return false }
            return !$0.headers.keys.contains { ["cookie","authorization","token","tokenparam","host","connection","content-length"].contains($0.lowercased()) }
        }
    }

    private func storageError(_ error:Error) {
        storageFailed = true
        message = "无法保存任务进度，已停止新增请求：\(error.localizedDescription)"
        job?.paused = true
        stopSubmission()
        cancelOwnedTasks()
        publishProgress(immediate:true)
    }

    private func persist() -> Bool {
        guard let job else { return false }
        persistUpdate?.cancel(); persistUpdate = nil
        manifestGeneration &+= 1
        let destination = manifest
        do {
            // Critical transitions are ordered behind any pending coalesced
            // write. Progress-only updates never perform this on the UI queue.
            try manifestQueue.sync {
                try JSONEncoder().encode(job).write(to:destination,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
            }
            return true
        } catch { storageError(error); return false }
    }

    private func persistProgress() {
        publishProgress()
        guard persistUpdate == nil, !storageFailed else { return }
        persistUpdate = Task {
            try? await Task.sleep(nanoseconds:750_000_000)
            guard !Task.isCancelled, let snapshot = job else { return }
            persistUpdate = nil
            let generation = manifestGeneration
            let destination = manifest
            manifestQueue.async { [weak self] in
                do {
                    try JSONEncoder().encode(snapshot).write(to:destination,options:[.atomic,.completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    DispatchQueue.main.async {
                        guard let self, self.manifestGeneration == generation, self.job?.id == snapshot.id else { return }
                        self.storageError(error)
                    }
                }
            }
        }
    }

    private func removeManifest() throws {
        persistUpdate?.cancel(); persistUpdate = nil
        manifestGeneration &+= 1
        let destination = manifest
        try manifestQueue.sync { try FileManager.default.removeItem(at:destination) }
    }

    func connect(force:Bool = false) {
        guard !busy, !connecting, !connected || force else { return }
        if !pendingSubmission.isEmpty { recoveryNeeded = true }
        stopSubmission()
        let generation = UUID()
        connectionGeneration = generation
        connected = false
        connecting = true
        if !storageFailed { busy = true }
        let queriedSession = session
        connectionTimeout = Task {
            try? await Task.sleep(nanoseconds:15_000_000_000)
            guard !Task.isCancelled, connectionGeneration == generation, connecting else { return }
            connectionGeneration = UUID()
            connecting = false
            connected = false
            busy = false
            message = "系统任务核对超时，请重试连接（已保留文件）"
            publishProgress(immediate:true)
        }
        queriedSession.getAllTasks { tasks in
            DispatchQueue.main.async {
                guard self.connectionGeneration == generation, self.sessionStorage === queriedSession else { return }
                self.connectionTimeout?.cancel()
                self.connectionTimeout = nil
                // The system list is authoritative; completions received
                // after enumeration are excluded, including stale tasks.
                self.window.clearSystem()
                for task in tasks {
                    guard task.state != .completed, !self.completionsDuringConnect.contains(task.taskIdentifier) else { continue }
                    if let index = self.index(task), self.job?.sizes[index] == nil,
                       self.window.claim(index,task.taskIdentifier,.system,now:ProcessInfo.processInfo.systemUptime) {
                        if self.job?.paused == true || self.storageFailed { task.cancel() }
                    } else { task.cancel() }
                }
                self.connecting = false
                self.connected = true
                self.completionsDuringConnect.removeAll()
                if let job = self.job, !self.storageFailed {
                    if self.active == 0 && job.sizes.count < job.pages.count {
                        self.message = "已恢复任务记录，可续传未完成的页面。"
                    }
                    _ = self.persist()
                }
                self.busy = false
                self.publishProgress(immediate:true)
                self.resumeAfterEnumeration()
                if self.recoveryNeeded && self.active == 0 { self.recoverIfPossible() }
                self.activate()
            }
        }
    }

    private func cancelOwnedTasks() {
        guard let job else { return }
        let tag = job.id.uuidString + ":"
        let systemIDs = Set(window.system.values), localIDs = Set(window.foreground.values)
        for (store,ids) in [(directStorage,localIDs),(sessionStorage,systemIDs)] {
            store?.getAllTasks { tasks in
                for task in tasks where ids.contains(task.taskIdentifier) && task.taskDescription?.hasPrefix(tag) == true {
                    task.cancel()
                }
            }
        }
        endLease()
    }

    private func resumeAfterEnumeration() {
        guard needsRecoveryScan, connected, !connecting, !busy, !storageFailed,
              let job, job.hybridMode != nil, !job.paused,
              UIApplication.shared.applicationState == .active else { return }
        needsRecoveryScan = false
        // Raw files and checkpoints were scanned at startup, daemon tasks enumerated.
        // The transient foreground session does not survive a process restart.
        speed.reset(ProcessInfo.processInfo.systemUptime,storedBytes,job.sizes.count)
        scheduleMissing(reset:false)
    }

    private func endLease() {
        guard handoffLease != .invalid else { return }
        let old = handoffLease
        handoffLease = .invalid
        leaseKey = UUID()
        UIApplication.shared.endBackgroundTask(old)
    }
    private func releaseIfIdle() {
        if pendingSubmission.isEmpty && foregroundCount == 0 && !planning && handoffLease != .invalid {
            if job != nil { _ = persist() }
            endLease()
        }
    }
    func enteredBackground() {
        DownloadDiagnostics.shared.flush()
        guard !isInBackground else { return }
        isInBackground = true
        window.setBackground(true)
        guard (job?.hybridMode != nil || (planning && startingMode != nil)),
              job?.paused != true, !storageFailed else { return }
        let key = UUID()
        leaseKey = key
        handoffLease = UIApplication.shared.beginBackgroundTask(withName:"Pocket JM handoff") { [weak self] in
            Task { @MainActor in
                guard let self, self.leaseKey == key else { return }
                if self.job != nil { _ = self.persist() }
                self.endLease()
            }
        }
        // Let in-flight requests finish. Never cancel/re-fetch a valid page just
        // because the scene is changing. The next batch now uses the daemon.
        if job != nil { guard persist() else { endLease(); return } }
        logger.info("Handoff direct=\(self.foregroundCount) system=\(self.systemCount) queued=\(self.queuedCount)")
        pumpSubmission()
        releaseIfIdle()
    }

    func foreground() {
        let returning = isInBackground
        isInBackground = false
        window.setBackground(false)
        endLease()
        if job?.hybridMode != nil || (planning && startingMode != nil) {
            if returning {
                speed.reset(ProcessInfo.processInfo.systemUptime,storedBytes,job?.sizes.count ?? 0)
                logger.info("Return direct=\(self.foregroundCount) system=\(self.systemCount) queued=\(self.queuedCount)")
            }
            // Don't tear down or block the pump if the user returns halfway through handoff.
            if !connected && !connecting && !busy { connect(force:true); return }
            resumeAfterEnumeration()
            pumpSubmission()
            activate()
            return
        }
        guard !busy, !connecting, pendingSubmission.isEmpty else { return }
        if job != nil { connect(force:true) }
        else { activate() }
    }

    private func recoverIfPossible() {
        guard let job, !job.paused, UIApplication.shared.applicationState == .active,
              active == 0, pendingSubmission.isEmpty, !busy, !preparingPage, !storageFailed,
              Self.canResubmitAfterReconnect(needed:recoveryNeeded,connected:connected,connecting:connecting,
                  attempts:automaticRecoveryAttempts,missing:job.pages.count-job.sizes.count) else { return }
        recoveryNeeded = false
        automaticRecoveryAttempts += 1
        message = "后台连接已恢复，重新提交缺少的页面…"
        scheduleMissing(reset:false)
    }

    // Background URLSession transfers can finish while the UI is suspended.
    // Only restore/commit while active, and do not repeatedly auto-retry a corrupt page.
    func activate() {
        guard UIApplication.shared.applicationState == .active, !busy, !preparingPage,
              !storageFailed, let job, !job.paused else { return }
        if recoveryNeeded && active == 0 {
            // The session can invalidate during asynchronous resume/restore.
            // Never consume the automatic resubmission allowance before a
            // successful system-task enumeration; bound reconnect attempts too.
            if !connected && !connecting && !automaticReconnectAttempted {
                automaticReconnectAttempted = true
                connect(force:true)
                return
            }
            recoverIfPossible()
        }
        if active == 0 && pendingSubmission.isEmpty && job.planComplete != false && job.sizes.count == job.pages.count {
            guard automaticSaveAttempted != job.id else { return }
            automaticSaveAttempted = job.id
            save { _ in }
        } else {
            prepareAvailablePage()
        }
    }

    // Keep only one decoder in flight. The system owns network transfers, and
    // we never start a new decode while inactive, throttled or on low power.
    // After a process restart, final restoration safely reuses disk checkpoints.
    private func prepareAvailablePage() {
        guard pipelineAllowed, !preparingPage, !busy, !storageFailed,
              UIApplication.shared.applicationState == .active,
              Self.canPrepare(lowPower:ProcessInfo.processInfo.isLowPowerModeEnabled,
                              thermal:ProcessInfo.processInfo.thermalState),
              let job, !job.paused, let index = readyToPrepare.popFirst() else { return }
        preparingPage = true
        let remaining = Self.maxTotal - preparedBytes
        let started = ProcessInfo.processInfo.systemUptime
        Task {
            defer {
                preparationSeconds += ProcessInfo.processInfo.systemUptime - started
                preparingPage = false
                publishProgress()
                if discardRequested { discardRequested = false; discard() }
                else if resumeRequested { resumeRequested = false; resume() }
                else { activate() }
            }
            do {
                let bytes = try await Task.detached(priority: .utility) {
                    let book = Book(id: job.id, title: job.title, count: 0)
                    try FileManager.default.createDirectory(at: book.folder, withIntermediateDirectories: true)
                    return try Self.restorePage(job, index: index, book: book, budget: remaining)
                }.value
                preparedIndices.insert(index)
                preparedBytes += bytes
                preparedCount = preparedIndices.count
                publishProgress()
            } catch {
                // A single failure must not block other in-flight downloads.
                // Final restore provides the authoritative error and retry path.
                deferredIndices.insert(index)
                if let failure = error as? RestoreFailure, failure.message == "图片还原失败" {
                    markInvalidPage(index,jobID:job.id)
                }
                logger.notice("Pre-restore page \(index + 1) deferred: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func markInvalidPage(_ index:Int,jobID:UUID) {
        guard job?.id == jobID else { return }
        do {
            let raw = Self.raw(jobID,index)
            let quarantined = Self.folder(jobID).appendingPathComponent("\(index).invalid")
            let fm = FileManager.default
            if fm.fileExists(atPath:raw.path) {
                if fm.fileExists(atPath:quarantined.path) { try fm.removeItem(at:quarantined) }
                try fm.moveItem(at:raw,to:quarantined)
            }
            let book = Book(id:jobID,title:job?.title ?? "",count:0)
            let checkpoint = Self.folder(jobID).appendingPathComponent("\(index).restored.json")
            if fm.fileExists(atPath:checkpoint.path) { try fm.removeItem(at:checkpoint) }
            if preparedIndices.remove(index) != nil,
               let size = try? RestoreCheckpoint.Stamp.read(book.page(index)).size { preparedBytes = max(0,preparedBytes-size) }
            preparedCount = preparedIndices.count
            readyToPrepare.remove(index)
            storedBytes = max(0,storedBytes-(job?.sizes.removeValue(forKey:index) ?? 0))
            job?.transferFinishedAt = nil
            job?.failures[index] = "图片还原失败"
            _ = persist()
            message = "第 \(index+1) 页还原失败，已保留其他页面，可重试缺页。"
        } catch { message = error.localizedDescription }
    }

    private nonisolated static func canResubmitAfterReconnect(needed:Bool,connected:Bool,connecting:Bool,attempts:Int,missing:Int) -> Bool {
        needed && connected && !connecting && attempts < 1 && missing > 0
    }

    private nonisolated static func canPrepare(lowPower: Bool, thermal: ProcessInfo.ThermalState) -> Bool {
        !lowPower && (thermal == .nominal || thermal == .fair)
    }

    private nonisolated static func shouldRetry(paused: Bool, storageFailed: Bool, attempts: Int,
                                                httpTransient: Bool, priorFailure: Bool, error: NSError?) -> Bool {
        guard !paused, !storageFailed, attempts < 3 else { return false }
        if httpTransient { return true }
        guard !priorFailure, let error, error.domain == NSURLErrorDomain else { return false }
        return [NSURLErrorTimedOut,NSURLErrorNetworkConnectionLost,NSURLErrorNotConnectedToInternet,
                NSURLErrorCannotConnectToHost,NSURLErrorCannotFindHost,NSURLErrorDNSLookupFailed].contains(error.code)
    }

    private func resetPreparation(allowed: Bool) {
        pipelineAllowed = allowed
        preparedIndices.removeAll()
        deferredIndices.removeAll()
        readyToPrepare.removeAll()
        preparedBytes = 0
        preparedCount = 0
        preparationSeconds = 0
    }

    func finishEvents(_ callback: @escaping () -> Void) {
        completion = callback
        if !busy { connect() }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DownloadDiagnostics.shared.flush()
        guard sessionStorage === session else { return }
        // The app delegate supplies a handler for a background wake; an
        // ordinary foreground completion has no handler and must not be
        // carried forward into a later, unrelated wake.
        if job != nil { _ = persist() }
        let callback = completion
        completion = nil
        callback?()
    }

    func urlSession(_ session:URLSession,didBecomeInvalidWithError error:Error?) {
        if directStorage === session {
            if let error { DownloadDiagnostics.shared.sessionError(error, stage: "混合前台会话失效") }
            directStorage = nil
            let lost = window.foreground
            for (index,task) in lost {
                window.finish(index,task,.foreground,success:false,now:ProcessInfo.processInfo.systemUptime)
                if job?.sizes[index] == nil {
                    job?.failures[index] = "前台连接已中断，可重试缺页"
                }
            }
            if job != nil { _ = persist() }
            pumpSubmission()
            activate()
            return
        }
        guard sessionStorage === session else { return }
        stopSubmission()
        sessionStorage = nil
        connected = false
        if connecting { busy = false }
        connecting = false
        connectionGeneration = UUID()
        connectionTimeout?.cancel()
        connectionTimeout = nil
        window.clearSystem()
        recoveryNeeded = job != nil && job?.paused == false
        if let error {
            DownloadDiagnostics.shared.sessionError(error, stage: "系统后台会话失效")
            let detail = error as NSError
            message = "后台会话失效（\(detail.domain) \(detail.code)），已保留页面"
            logger.error("Background invalidation code=\(detail.code)")
        }
        if job != nil { _ = persist() }
        if let callback = completion { completion = nil; callback() }
        publishProgress(immediate:true)
        if !busy { activate() }
    }

    private func index(_ task: URLSessionTask) -> Int? {
        guard let job, let tag = task.taskDescription else { return nil }
        let parts = tag.split(separator: ":")
        guard parts.count == 2, String(parts[0]) == job.id.uuidString,
              let index = Int(parts[1]), job.pages.indices.contains(index) else { return nil }
        return index
    }

    func start(_ code: String, hybridMode: Int? = nil) {
        guard !busy, !storageFailed, job == nil, Routes.validNumber(code) == code else { return }
        guard connected else { connect(force:true); return }
        startingMode = hybridMode
        window.configure(mode:hybridMode,background:isInBackground)
        firstMetrics = false
        ranking = ImageHostRanking()
        continuePlanning(code,id:UUID(),startedAt:Date())
    }

    private nonisolated static func samePage(_ a:BackgroundPage,_ b:BackgroundPage) -> Bool {
        a.identity == b.identity && a.scramble == b.scramble && a.suffix == b.suffix && a.decode == b.decode
    }

    private func acceptPlan(_ plan:BackgroundPlan,code:String,id:UUID,startedAt:Date,complete:Bool,preview:Bool = false) throws {
        guard let pages = plan.pages, Self.valid(pages), Set(pages.map(\.identity)).count == pages.count else {
            throw Issue("后台图片计划无效")
        }
        let previous = job?.pages.count ?? 0
        if let existing = job {
            guard existing.id == id else { throw Issue("任务已变化") }
            // Partial plans are prefixes, never renumber already submitted pages.
            if pages.count < existing.pages.count {
                guard !complete, zip(pages,existing.pages).allSatisfy({ Self.samePage($0.0,$0.1) }) else { throw Issue("章节布局变化，已保留原任务") }
                return
            }
            guard zip(existing.pages,pages).allSatisfy({ Self.samePage($0.0,$0.1) }) else {
                throw Issue("章节布局变化，已保留原任务")
            }
            if pages.count > existing.pages.count { job?.pages.append(contentsOf:pages.dropFirst(existing.pages.count)) }
            job?.planComplete = complete
            if complete {
                job?.plannedAt = Date()
                job?.albumSeconds = plan.albumSeconds
                job?.firstChapterSeconds = plan.firstChapterSeconds
            }
        } else {
            job = BackgroundJob(id:id,code:code,title:plan.title ?? "JM "+code,pages:pages,
                                startedAt:startedAt,plannedAt:complete ? Date() : nil,planComplete:complete,hybridMode:startingMode,
                                albumSeconds:plan.albumSeconds,firstChapterSeconds:plan.firstChapterSeconds)
            storedBytes = 0
            speed.reset(ProcessInfo.processInfo.systemUptime,0,0)
            performance = ""
            resetPreparation(allowed:true)
            automaticRecoveryAttempts = 0
            automaticReconnectAttempted = false
            automaticSaveAttempted = nil
            recoveryNeeded = false
        }
        job?.previewOnly = preview
        guard !storageFailed else { throw Issue("无法持久化任务") }
        if job?.paused == true { return }
        if complete && previous == pages.count {
            _ = persist()
        } else { scheduleMissing(reset:false,from:previous) }
        guard !storageFailed else { throw Issue("无法持久化任务") }
        if !complete { message = "已准备 \(pages.count) 页并提交下载，继续解析章节…" }
    }

    private func continuePlanning(_ code:String,id:UUID,startedAt:Date) {
        busy = true
        discoveryPlanningCode = code
        planning = true
        if let job { startingMode = job.hybridMode }
        preparationCancelled = false
        message = "准备章节，已解析部分优先开始下载…"
        let directory = Self.folder(id)
        let chunks = directory.appendingPathComponent("plan-parts")
        let prefix = directory.appendingPathComponent("plan-prefix.json")
        let initialPages = job?.previewOnly == true ? nil : job?.pages
        let hybridPlan = startingMode != nil
        let planningStart = ProcessInfo.processInfo.systemUptime
        Task {
            defer {
                busy = false
                discoveryPlanningCode = nil
                planning = false
                releaseIfIdle()
                publishProgress(immediate:true)
                if !connected { connect(force:true) }
                else { activate() }
            }
            do {
                try await Task.detached(priority:.utility) {
                    let fm = FileManager.default
                    try fm.createDirectory(at:directory,withIntermediateDirectories:true,
                                           attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
                    if fm.fileExists(atPath:chunks.path) { try fm.removeItem(at:chunks) }
                    if let initialPages { try JSONEncoder().encode(SavedPlanPrefix(pages:initialPages)).write(to:prefix,options:.atomic) }
                    else if fm.fileExists(atPath:prefix.path) { try fm.removeItem(at:prefix) }
                }.value
                guard !preparationCancelled else { throw Issue("已取消准备") }
                if job?.id == id {
                    job?.paused = false
                    speed.reset(ProcessInfo.processInfo.systemUptime,storedBytes,job?.sizes.count ?? 0)
                    scheduleMissing(reset:true)
                    guard !storageFailed else { throw Issue("无法保存续传任务") }
                }
                let worker = Task.detached(priority:.userInitiated) {
                    let raw = PJRun(code,directory.path,hybridPlan ? -4 : -3)
                    return try JSONDecoder().decode(BackgroundPlan.self,from:Data(raw.utf8))
                }
                let collector = Task {
                    var cursor = 0
                    var received = 0
                    var identities = Set<String>()
                    var previewRead = !hybridPlan || job != nil
                    while !Task.isCancelled && !preparationCancelled && !storageFailed {
                        do {
                            let next = cursor
                            let readPreview = !previewRead
                            // Drain contiguous completed chapters in one snapshot. Avoid
                            // validating, persisting and scheduling every prefix separately.
                            let incoming = try await Task.detached(priority:.userInitiated) { () -> (plans:[BackgroundPlan],preview:BackgroundPlan?) in
                                var plans = [BackgroundPlan]()
                                for offset in 0..<16 {
                                    let file = chunks.appendingPathComponent("\(next+offset).json")
                                    guard FileManager.default.fileExists(atPath:file.path) else { break }
                                    plans.append(try JSONDecoder().decode(BackgroundPlan.self,from:Data(contentsOf:file)))
                                }
                                if readPreview && plans.isEmpty {
                                    let file = chunks.appendingPathComponent("preview.json")
                                    if FileManager.default.fileExists(atPath:file.path) {
                                        let preview = try JSONDecoder().decode(BackgroundPlan.self,from:Data(contentsOf:file))
                                        return ([],preview)
                                    }
                                }
                                return (plans,nil)
                            }.value
                            guard !Task.isCancelled, !preparationCancelled else { return }
                            let batch = incoming.plans
                            if let preview = incoming.preview {
                                previewRead = true
                                try acceptPlan(preview,code:code,id:id,startedAt:startedAt,complete:false,preview:true)
                            } else if let chunk = batch.first {
                                previewRead = true
                                var added = [BackgroundPage]()
                                for part in batch {
                                    guard let pages = part.pages, Self.valid(pages),
                                          pages.count <= 2000 - received - added.count,
                                          pages.allSatisfy({ identities.insert($0.identity).inserted }) else {
                                        throw Issue("章节准备数据无效")
                                    }
                                    added.append(contentsOf:pages)
                                }
                                if let current = job {
                                    guard current.id == id, !current.paused, received <= current.pages.count else {
                                        throw Issue("任务已变化，已停止准备")
                                    }
                                    let overlap = min(added.count,current.pages.count - received)
                                    for i in 0..<overlap where !Self.samePage(current.pages[received+i],added[i]) {
                                        throw Issue("章节布局变化，已保留原任务")
                                    }
                                    if added.count > overlap {
                                        self.job?.pages.append(contentsOf:added.dropFirst(overlap))
                                        self.job?.previewOnly = false
                                        scheduleMissing(reset:false,from:current.pages.count)
                                        message = "已准备 \(received+added.count) 页，继续解析章节…"
                                    } else if current.previewOnly == true && received + added.count == current.pages.count {
                                        self.job?.previewOnly = false
                                    }
                                } else {
                                    try acceptPlan(BackgroundPlan(title:chunk.title,pages:added),code:code,id:id,startedAt:startedAt,complete:false)
                                }
                                received += added.count
                                cursor += batch.count
                            } else {
                                try await Task.sleep(nanoseconds:cursor == 0 ? 25_000_000 : 150_000_000)
                            }
                        } catch is CancellationError { return }
                        catch {
                            message = error.localizedDescription
                            preparationCancelled = true
                            PJCancel()
                            return
                        }
                    }
                }
                let result = await worker.result
                collector.cancel()
                await collector.value
                defer { try? FileManager.default.removeItem(at:chunks); try? FileManager.default.removeItem(at:prefix) }
                guard !preparationCancelled else { throw Issue("章节准备已取消，已提交页面保留") }
                let plan = try result.get()
                if let error = plan.error { throw Issue(error) }
                try acceptPlan(plan,code:code,id:id,startedAt:startedAt,complete:true)
                if let current = job, current.sizes.count == current.pages.count { job?.transferFinishedAt = current.transferFinishedAt ?? Date(); _ = persist() }
                let elapsed = ProcessInfo.processInfo.systemUptime - planningStart
                logger.info("Planning completed pages=\(self.job?.pages.count ?? 0) seconds=\(elapsed)")
                message = String(format:"章节准备完成 · %.2f 秒，继续下载。",elapsed)
                if let album = plan.albumSeconds, let chapter = plan.firstChapterSeconds {
                    message += String(format:" 作品 %.2f 秒 · 首章 %.2f 秒",album,chapter)
                }
            } catch {
                message = error.localizedDescription
                if job == nil { try? FileManager.default.removeItem(at:directory) }
            }
        }
    }

    func cancelPreparation() {
        guard planning || (busy && message.contains("刷新")) || (busy && message.contains("核对本地")) else { return }
        preparationCancelled = true
        PJCancel()
        message = "正在取消准备，已保留任务与图片…"
    }

    private var resumeRequested = false
    func resume() {
        guard !busy, active == 0, pendingSubmission.isEmpty, !storageFailed, let current = job else { return }
        if !connected {
            connect(force:true)
            return
        }
        if preparingPage {
            resumeRequested = true
            message = "等待当前图片还原完成后续传…"
            return
        }
        DownloadDiagnostics.shared.inventory(current, event: "手动续传前")
        if current.planComplete == false {
            continuePlanning(current.code,id:current.id,startedAt:current.startedAt ?? Date())
            return
        }
        busy = true
        preparationCancelled = false
        message = "核对本地页面及下载计划…"
        let started = ProcessInfo.processInfo.systemUptime
        Task {
            defer { busy = false; publishProgress(immediate:true); activate() }
            do {
                let local = try await Task.detached(priority:.utility) {
                    var candidate = current
                    candidate.sizes = try Self.scanReceived(current)
                    let prepared = try Self.scanPrepared(candidate)
                    return (candidate,prepared)
                }.value
                guard !preparationCancelled, job?.id == current.id else { throw Issue("续传已取消") }
                guard local.0.sizes.values.reduce(0,+) <= Self.maxTotal else { throw Issue("后台任务超过 1 GB") }
                // Only confirmed stale addresses are refreshed. Transient
                // network errors and service disconnects reuse the saved plan.
                let stale = current.pages.indices.filter {
                    local.0.sizes[$0] == nil && ["HTTP 404","HTTP 410"].contains(current.failures[$0] ?? "")
                }
                DownloadDiagnostics.shared.resumePlan(local.0, refreshed: stale)
                if !stale.isEmpty {
                    message = "正在刷新 \(stale.count) 个失效页面的所属章节…"
                    let updated = try await Task.detached(priority:.userInitiated) {
                        let request = RefreshRequest(targets:stale.map{current.pages[$0].identity},pages:current.pages)
                        let directory = Self.folder(current.id)
                        let file = directory.appendingPathComponent("refresh-request.json")
                        try JSONEncoder().encode(request).write(to:file,options:.atomic)
                        defer { try? FileManager.default.removeItem(at:file) }
                        let reply = PJRun(current.code,directory.path,-2)
                        let plan = try JSONDecoder().decode(BackgroundPlan.self,from:Data(reply.utf8))
                        if let error = plan.error { throw Issue(error) }
                        guard let pages = plan.pages, Self.valid(pages), pages.count == stale.count,
                              Set(pages.map(\.identity)).count == pages.count else { throw Issue("失效地址刷新结果无效") }
                        return pages
                    }.value
                    guard !preparationCancelled, job?.id == current.id else { throw Issue("续传已取消") }
                    let byIdentity = Dictionary(uniqueKeysWithValues:updated.map { ($0.identity,$0) })
                    var refreshed = current.pages
                    for index in stale {
                        let old = current.pages[index]
                        guard let new = byIdentity[old.identity], new.scramble == old.scramble,
                              new.suffix == old.suffix, new.decode == old.decode else { throw Issue("页序或还原参数发生变化，已保留原任务") }
                        DownloadDiagnostics.shared.refreshed(current.id, page: index, old: URL(string: old.url), new: URL(string: new.url))
                        refreshed[index] = new
                    }
                    job?.pages = refreshed
                }
                job?.sizes = local.0.sizes
                storedBytes = local.0.sizes.values.reduce(0,+)
                preparedIndices = local.1.0
                preparedBytes = local.1.1
                preparedCount = preparedIndices.count
                deferredIndices.removeAll()
                readyToPrepare = Set(local.0.sizes.keys).subtracting(preparedIndices)
                pipelineAllowed = true
                job?.paused = false
                recoveryNeeded = !connected
                automaticRecoveryAttempts = 0
                automaticReconnectAttempted = false
                automaticSaveAttempted = nil
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                logger.info("Resume preparation seconds=\(elapsed) received=\(local.0.sizes.count) stale=\(stale.count)")
                message = String(format:"已核对 %d 页 · 准备 %.2f 秒，续传缺页",local.0.sizes.count,elapsed)
                speed.reset(ProcessInfo.processInfo.systemUptime,storedBytes,local.0.sizes.count)
                scheduleMissing(reset:true)
            } catch {
                DownloadDiagnostics.shared.sessionError(error, stage: "续传准备失败")
                message = error.localizedDescription
            }
        }
    }

    private func scheduleMissing(reset: Bool, from lower: Int = 0) {
        guard let job, !job.paused else { return }
        let missing = (lower..<job.pages.count).filter {
            job.sizes[$0] == nil && !window.hasOwner($0) && !pendingSubmission.contains($0)
        }
        if reset {
            for index in missing {
                self.job?.attempts[index] = 0
                self.job?.failures.removeValue(forKey:index)
            }
        }
        guard connected && !connecting else {
            recoveryNeeded = true
            _ = persist()
            return
        }
        // Persist page identities before starting new transfers. Attempts are
        // charged only on actual submission, never for backlog dropped by iOS.
        guard persist() else { return }
        for index in missing where (self.job?.attempts[index] ?? 0) < 3 {
            let reason = self.job?.failures[index]
            if reason == nil || reason == "后台传输服务断开" { window.submit(index) }
        }
        pumpSubmission()
        publishProgress(immediate:true)
    }
    private func stopSubmission() {
        submissionPump?.cancel()
        submissionPump = nil
        window.clearPending()
        publishProgress()
    }
    private func pumpSubmission() {
        guard submissionPump == nil, !pendingSubmission.isEmpty, window.capacity > 0,
              connected, !connecting, !storageFailed, job?.paused == false else { return }
        submissionPump = Task {
            while !Task.isCancelled, connected, !connecting, !storageFailed, job?.paused == false,
                  !pendingSubmission.isEmpty, window.capacity > 0 {
                let batch = Array(pendingSubmission.prefix(window.capacity))
                for index in batch {
                    window.skip(index)
                    enqueue(index)
                }
                if !pendingSubmission.isEmpty && window.capacity > 0 {
                    try? await Task.sleep(nanoseconds:5_000_000)
                }
            }
            guard !Task.isCancelled else { return }
            submissionPump = nil
            releaseIfIdle()
            publishProgress()
            activate()
        }
    }

    private func enqueue(_ index: Int, delayed: Bool = false) {
        guard connected, !connecting, let job, !job.paused, !storageFailed, job.sizes[index] == nil,
              !window.hasOwner(index), let url = URL(string:job.pages[index].url) else { return }
        // earliestBeginDate is a system-session feature. Retries retain the old backoff.
        let lane: TransferWindow.Lane = delayed ? .system : window.lane
        let target = lane == .foreground && job.hybridMode == 16
            ? ranking.requestURL(url,candidates:job.pages[index].hosts ?? [],index:index,now:ProcessInfo.processInfo.systemUptime)
            : url
        var request = URLRequest(url:target)
        for (key,value) in job.pages[index].headers { request.setValue(value, forHTTPHeaderField:key) }
        let task = (lane == .foreground ? directSession : session).downloadTask(with:request)
        task.taskDescription = "\(job.id.uuidString):\(index)"
        let now = ProcessInfo.processInfo.systemUptime
        guard window.claim(index,task.taskIdentifier,lane,now:now) else { task.cancel(); return }
        DownloadDiagnostics.shared.submitting(job.id, index: index, target: target)
        self.job?.attempts[index,default:0] += 1
        if delayed { task.earliestBeginDate = Date().addingTimeInterval(3 * Double(self.job?.attempts[index] ?? 1)) }
        if job.firstSubmittedAt == nil {
            self.job?.firstSubmittedAt = Date()
            let elapsed = Date().timeIntervalSince(job.startedAt ?? Date())
            logger.info("First request submitted seconds=\(elapsed) direct=\(lane == .foreground)")
            speed.reset(now,storedBytes,job.sizes.count)
        }
        task.resume()
        publishProgress()
    }

    private func owner(_ session: URLSession, _ task: URLSessionTask) -> (Int, TransferWindow.Lane)? {
        guard let index = index(task) else { return nil }
        let lane: TransferWindow.Lane
        if session === sessionStorage { lane = .system }
        else if session === directStorage { lane = .foreground }
        else { return nil }
        guard window.accepts(index,task.taskIdentifier,lane,reconciling:connecting || !connected) else { return nil }
        return (index,lane)
    }

    private var discardRequested = false
    func discard() {
        guard !busy, active == 0, pendingSubmission.isEmpty, let job else { return }
        guard connected else { connect(force:true); return }
        if preparingPage {
            discardRequested = true
            resumeRequested = false
            message = "等待当前图片还原完成后删除已确认的任务…"
            return
        }
        do {
            try removeManifest()
            self.job = nil
            storedBytes = 0
            resetPreparation(allowed: false)
            performance = ""
            try? FileManager.default.removeItem(at: Self.folder(job.id))
            if !FileManager.default.fileExists(atPath:Book(id:job.id,title:job.title,count:0).folder.appendingPathComponent("book.json").path) {
                try? FileManager.default.removeItem(at: Shelf.root.appendingPathComponent(job.id.uuidString))
            }
            message = "已删除后台任务"
            publishProgress(immediate:true)
        } catch { message = error.localizedDescription }
    }

    func pause() {
        guard job != nil else { return }
        job?.paused = true
        stopSubmission()
        if planning { preparationCancelled = true; PJCancel() }
        _ = persist()
        message = "正在暂停，已完成页面保留。"
        cancelOwnedTasks()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        // The common progress callback needs no identifier parsing or book lookup.
        guard totalBytesWritten > Self.maxPage || totalBytesExpectedToWrite > Self.maxPage else { return }
        guard let (index,_) = owner(session,downloadTask), job?.sizes[index] == nil else { return }
        if job?.failures[index] != "单页超过 32 MB" {
            job?.failures[index] = "单页超过 32 MB"
            _ = persist()
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let (index,_) = owner(session,downloadTask), let job, job.sizes[index] == nil, !storageFailed else { return }
        guard let response = downloadTask.response as? HTTPURLResponse,
              response.url?.scheme == "https", response.statusCode == 200 else {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            self.job?.failures[index] = "HTTP \(status)"
            if [401,403,429,451].contains(status) {
                pause()
                message = "服务器拒绝或限制请求（HTTP \(status)），已暂停，请确认权限后再继续。"
            } else if status == 408 || (500...599).contains(status) {
                retryable.insert(index)
            }
            persistProgress()
            return
        }
        do {
            let size = Int64(try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard size > 0, size <= Self.maxPage else { throw Issue("单页大小无效") }
            guard storedBytes <= Self.maxTotal - size else {
                pause()
                throw Issue("超过 1 GB，已暂停")
            }
            let destination = Self.raw(job.id, index)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            // The temporary URL expires when this callback returns.
            try FileManager.default.moveItem(at: location, to: destination)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            self.job?.sizes[index] = size
            let invalid = Self.folder(job.id).appendingPathComponent("\(index).invalid")
            if FileManager.default.fileExists(atPath:invalid.path) { try? FileManager.default.removeItem(at:invalid) }
            if !preparedIndices.contains(index) { readyToPrepare.insert(index) }
            storedBytes += size
            self.job?.failures.removeValue(forKey: index)
            let now = Date()
            if self.job?.firstPageAt == nil {
                self.job?.firstPageAt = now
                if let start = job.startedAt {
                    let elapsed = now.timeIntervalSince(start)
                    logger.info("First page received after seconds=\(elapsed)")
                }
            }
            if job.planComplete != false && self.job?.sizes.count == job.pages.count { self.job?.transferFinishedAt = now }
            performance = speed.sample(ProcessInfo.processInfo.systemUptime,storedBytes,self.job?.sizes.count ?? 0)
            if let start = job.startedAt {
                performance += String(format:" · 累计 %.1f 秒",now.timeIntervalSince(start))
            }
        } catch { self.job?.failures[index] = error.localizedDescription }
        persistProgress()
        activate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard !firstMetrics, owner(session,task) != nil, let last = metrics.transactionMetrics.last else { return }
        firstMetrics = true
        let connect = last.connectEndDate.flatMap { end in last.connectStartDate.map { end.timeIntervalSince($0) } } ?? -1
        let ttfb = last.responseStartDate.flatMap { end in last.requestStartDate.map { end.timeIntervalSince($0) } } ?? -1
        logger.info("First transfer connect_s=\(connect) ttfb_s=\(ttfb) reused=\(last.isReusedConnection)")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if sessionStorage === session && connecting { completionsDuringConnect.insert(task.taskIdentifier) }
        guard let (index,lane) = owner(session,task), let job else { return }
        if lane == .foreground { ranking.finished(index,size:job.sizes[index],now:ProcessInfo.processInfo.systemUptime) }
        window.finish(index,task.taskIdentifier,lane,success:job.sizes[index] != nil,now:ProcessInfo.processInfo.systemUptime)
        defer { pumpSubmission(); releaseIfIdle() }
        let candidate = retryable.remove(index) != nil
        let ns = error as NSError?
        let disconnected = ns?.domain == NSURLErrorDomain && ns?.code == NSURLErrorBackgroundSessionWasDisconnected
        if disconnected { recoveryNeeded = true; logger.error("Background transfer disconnected code=\(ns?.code ?? 0)") }
        var diagnosticRetry = false
        // A successful transfer has already atomically persisted its size.
        // Only failed completions need to change the on-disk manifest.
        if job.sizes[index] == nil {
            if disconnected { self.job?.failures[index] = "后台传输服务断开" }
            else if job.failures[index] == nil { self.job?.failures[index] = error?.localizedDescription ?? "未保存图片" }
            if connected, !connecting, !disconnected, Self.shouldRetry(paused:job.paused,storageFailed:storageFailed,attempts:job.attempts[index] ?? 0,
                                httpTransient:candidate,priorFailure:job.failures[index] != nil,error:error as NSError?) {
                diagnosticRetry = true
                self.job?.failures.removeValue(forKey: index)
                persistProgress()
                enqueue(index, delayed: true)
            } else {
                persistProgress()
            }
        }
        DownloadDiagnostics.shared.completed(task, job: job, index: index, lane: lane, error: error, retry: diagnosticRetry)
        if active == 0 && pendingSubmission.isEmpty {
            DownloadDiagnostics.shared.flush()
            _ = persist()
            if recoveryNeeded, automaticRecoveryAttempts < 1, !automaticReconnectAttempted, !connecting, !busy, UIApplication.shared.applicationState == .active {
                automaticReconnectAttempted = true
                message = "后台连接中断，正在核对系统任务…"
                connect(force:true)
                return
            }
            if job.planComplete != false && self.job?.sizes.count == job.pages.count {
                message = "图片传输完成，回到应用后自动还原并保存到书架。"
                activate()
            } else if !job.paused { message = "还有未完成页面，可点击续传。"; activate() }
        } else {
            activate()
        }
        publishProgress()
    }

    func save(completed: @escaping (Book) -> Void) {
        guard !busy, !preparingPage, active == 0, pendingSubmission.isEmpty, !storageFailed, let job, job.planComplete != false, job.sizes.count == job.pages.count else { return }
        busy = true
        pipelineAllowed = false
        message = "正在还原图片并保存书架，请保持前台…"
        Task {
            defer { busy = false }
            do {
                let restoreStarted = ProcessInfo.processInfo.systemUptime
                let book = try await Task.detached(priority: .userInitiated) { try Self.restore(job) }.value
                let restoreSeconds = ProcessInfo.processInfo.systemUptime - restoreStarted
                if let started = job.startedAt {
                    let total = max(0.01,Date().timeIntervalSince(started))
                    let planned = job.plannedAt ?? started
                    let network = max(0,job.transferFinishedAt?.timeIntervalSince(job.firstSubmittedAt ?? started) ?? 0)
                    let first = job.firstPageAt?.timeIntervalSince(started) ?? 0
                    performance = String(format: "%d 页 · 总 %.1f 秒 · 准备 %.1f 秒 · 首张 %.1f 秒 · 传输跨度 %.1f 秒 · 提前还原 %.1f 秒 · 最终还原 %.1f 秒 · %.2f 页/秒",
                                         book.count,total,planned.timeIntervalSince(started),first,network,preparationSeconds,restoreSeconds,Double(book.count)/total)
                    if let album = job.albumSeconds, let chapter = job.firstChapterSeconds {
                        performance += String(format:" · 作品 %.2f 秒 · 首章 %.2f 秒",album,chapter)
                    }
                    UserDefaults.standard.set(performance, forKey: "lastBackgroundSpeed")
                }
                // Publish before cleanup; if interrupted, restore() recognizes the committed book ID.
                completed(book)
                NotificationCenter.default.post(name: .pocketDownloadCommitted, object: nil)
                try removeManifest()
                self.job = nil
                storedBytes = 0
                resetPreparation(allowed: false)
                try? FileManager.default.removeItem(at: Self.folder(job.id))
                message = "已保存到书架"
                publishProgress(immediate:true)
            } catch let failure as RestoreFailure {
                // Only a bad raw image is discarded; other restored/downloaded pages remain.
                if failure.message == "图片还原失败" {
                    markInvalidPage(failure.index,jobID:job.id)
                }
                pipelineAllowed = true
                message = failure.localizedDescription
            } catch { message = error.localizedDescription }
        }
    }

    private nonisolated static func restore(_ job: BackgroundJob) throws -> Book {
        guard job.planComplete != false else { throw Issue("章节准备尚未完成") }
        let fm = FileManager.default
        let metadata = Book(id:job.id,title:job.title,count:0).folder.appendingPathComponent("book.json")
        if let data = try? Data(contentsOf:metadata), let existing = try? JSONDecoder().decode(Book.self,from:data),
           existing.id == job.id, existing.count == job.pages.count {
            // A crash after publication may leave the manifest. Do not trust
            // metadata alone when deciding to discard the remaining raw files.
            for index in 0..<existing.count {
                try autoreleasepool {
                    let data = try Data(contentsOf:existing.page(index),options:.mappedIfSafe)
                    try existing.validate(data,at:index)
                }
            }
            DiscoveryLinkIndex.record(existing,code:job.code)
            return existing
        }
        var book = Book(id: job.id, title: job.title, count: 0)
        try fm.createDirectory(at: book.folder, withIntermediateDirectories: true)
        var restoredBytes: Int64 = 0
        for index in job.pages.indices {
            restoredBytes += try restorePage(job, index: index, book: book, budget: Self.maxTotal - restoredBytes)
            book.count += 1
        }
        try Shelf.commit(book)
        DiscoveryLinkIndex.record(book,code:job.code)
        return book
    }

    private nonisolated static func restorePage(_ job: BackgroundJob, index: Int, book: Book, budget: Int64) throws -> Int64 {
        try autoreleasepool {
            let fm = FileManager.default
            let page = job.pages[index]
            let work = folder(job.id)
            let rawFile = raw(job.id,index)
            let rawSize = Int64((try? rawFile.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)
            let checkpointURL = work.appendingPathComponent("\(index).restored.json")
            let currentRawStamp = try? RestoreCheckpoint.Stamp.read(rawFile)
            if let data = try? Data(contentsOf:checkpointURL),
               let checkpoint = try? JSONDecoder().decode(RestoreCheckpoint.self,from:data),
               (checkpoint.raw == currentRawStamp || !fm.fileExists(atPath:rawFile.path)),
               let saved = try? RestoreCheckpoint.Stamp.read(book.page(index)), saved == checkpoint.decoded,
               saved.size > 0, saved.size <= Self.maxPage,
               let validated = try? Data(contentsOf:book.page(index),options:.mappedIfSafe),
               (try? book.validate(validated,at:index)) != nil {
                guard saved.size <= budget else { throw Issue("还原后文件大小超限") }
                return saved.size
            }
            guard rawSize > 0, rawSize <= Self.maxPage, let rawStamp = currentRawStamp else { throw RestoreFailure(index:index,message:"图片还原失败") }
            let output = work.appendingPathComponent("\(index)" + page.suffix)
            defer { try? fm.removeItem(at: output) }
            let reason = PJDecodeBackground(rawFile.path, output.path, page.url, page.scramble, page.decode)
            guard reason.isEmpty else { throw RestoreFailure(index: index, message: reason) }
            let size = Int64(try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            guard size > 0, size <= Self.maxPage, size <= budget else { throw Issue("还原后文件大小超限") }
            try book.validateAndMove(output, at: index)
            let checkpoint = RestoreCheckpoint(raw:rawStamp,decoded:try RestoreCheckpoint.Stamp.read(book.page(index)))
            // Raw inputs are immutable app-owned files. A replacement changes
            // the stamp; every restored image is checked again before publication.
            try JSONEncoder().encode(checkpoint).write(to:checkpointURL,options:.atomic)
            return size
        }
    }
    #if targetEnvironment(simulator)
    // Synthetic filesystem fixture with the exact counts from the reported
    // incident. This is not a live URLSession or iPhone throughput benchmark.
    nonisolated static func smokeLargeRecovery() throws {
        let fm = FileManager.default
        let id = UUID()
        let directory = folder(id)
        let book = Book(id:id,title:"1964 page fixture",count:0)
        defer { try? fm.removeItem(at:directory); try? fm.removeItem(at:book.folder) }
        try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        try fm.createDirectory(at:book.folder,withIntermediateDirectories:true)
        let pages = (0..<1964).map { i in
            BackgroundPage(url:"https://example.invalid/media/photos/1/\(i).png",headers:[:],scramble:0,
                           suffix:".png",decode:false,identity:"/media/photos/1/\(i).png")
        }
        var job = BackgroundJob(id:id,code:"1",title:book.title,pages:pages)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size:CGSize(width:4,height:4),format:format).pngData { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(x:0,y:0,width:4,height:4))
        }
        for i in 0..<1845 {
            try image.write(to:raw(id,i))
            if i < 1745 {
                try image.write(to:book.page(i))
                let checkpoint = RestoreCheckpoint(raw:try RestoreCheckpoint.Stamp.read(raw(id,i)),
                                                   decoded:try RestoreCheckpoint.Stamp.read(book.page(i)))
                try JSONEncoder().encode(checkpoint).write(to:directory.appendingPathComponent("\(i).restored.json"))
            }
        }
        job.sizes = try scanReceived(job)
        let prepared = try scanPrepared(job)
        guard job.sizes.count == 1845, prepared.0.count == 1745,
              Set(job.sizes.keys).subtracting(prepared.0).count == 100,
              job.pages.indices.filter({job.sizes[$0] == nil}).count == 119,
              !fm.fileExists(atPath:book.folder.appendingPathComponent("book.json").path) else {
            throw Issue("1964 page reconciliation counts")
        }
        // An already validated page without raw input must not be requested again.
        try fm.removeItem(at:raw(id,0))
        job.sizes = try scanReceived(job)
        guard job.sizes.count == 1845 else { throw Issue("1964 page recovered checkpoint") }
        // Invalidated checkpoint must not count as prepared.
        try Data([0]).write(to:book.page(1),options:.atomic)
        let after = try scanPrepared(job)
        guard after.0.count == 1744 else { throw Issue("1964 page stale restored checkpoint") }
    }

    nonisolated static func smokeRestore() throws {
        let fm = FileManager.default
        let timeout = NSError(domain:NSURLErrorDomain,code:NSURLErrorTimedOut,userInfo:nil)
        let otherDomain = NSError(domain:"fixture",code:NSURLErrorTimedOut,userInfo:nil)
        guard shouldRetry(paused:false,storageFailed:false,attempts:1,httpTransient:false,priorFailure:false,error:timeout),
              !shouldRetry(paused:true,storageFailed:false,attempts:1,httpTransient:true,priorFailure:true,error:nil),
              !shouldRetry(paused:false,storageFailed:true,attempts:1,httpTransient:true,priorFailure:true,error:nil),
              !shouldRetry(paused:false,storageFailed:false,attempts:3,httpTransient:true,priorFailure:true,error:nil),
              !shouldRetry(paused:false,storageFailed:false,attempts:1,httpTransient:false,priorFailure:true,error:timeout),
              !shouldRetry(paused:false,storageFailed:false,attempts:1,httpTransient:false,priorFailure:false,error:otherDomain),
              shouldRetry(paused:false,storageFailed:false,attempts:1,httpTransient:true,priorFailure:true,error:nil),
              !canResubmitAfterReconnect(needed:true,connected:false,connecting:false,attempts:0,missing:119),
              !canResubmitAfterReconnect(needed:true,connected:true,connecting:true,attempts:0,missing:119),
              canResubmitAfterReconnect(needed:true,connected:true,connecting:false,attempts:0,missing:119),
              !canResubmitAfterReconnect(needed:true,connected:true,connecting:false,attempts:1,missing:119),
              !canResubmitAfterReconnect(needed:true,connected:true,connecting:false,attempts:0,missing:0),
              !canResubmitAfterReconnect(needed:false,connected:true,connecting:false,attempts:0,missing:119),
              canPrepare(lowPower:false,thermal:.nominal),canPrepare(lowPower:false,thermal:.fair),
              !canPrepare(lowPower:true,thermal:.nominal), !canPrepare(lowPower:false,thermal:.serious),
              !canPrepare(lowPower:false,thermal:.critical) else { throw Issue("Background retry/thermal policy") }
        let id = UUID()
        let jobFolder = folder(id)
        defer {
            try? fm.removeItem(at: jobFolder)
            try? fm.removeItem(at: Shelf.root.appendingPathComponent(id.uuidString))
        }
        try fm.createDirectory(at: jobFolder, withIntermediateDirectories: true)
        let pages = (0..<12).map { index in
            BackgroundPage(url: "https://example.invalid/media/photos/1/\(index).png",
                headers: [:], scramble: 1, suffix: ".png", decode: false, identity: "/media/photos/1/\(index).png")
        }
        let job = BackgroundJob(id: id, code: "1", title: "后台测试（中文）", pages: pages)
        var incomplete = job
        incomplete.planComplete = false
        do {
            _ = try restore(incomplete)
            throw Issue("Incomplete plan published")
        } catch let error as Issue where error.message == "章节准备尚未完成" {}
        guard Self.samePage(pages[0],pages[0]), !Self.samePage(pages[0],pages[1]) else { throw Issue("Page identity mismatch") }
        var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) as! [String:Any]
        for key in ["startedAt","plannedAt","firstPageAt","transferFinishedAt"] { legacy.removeValue(forKey:key) }
        let migrated = try JSONDecoder().decode(BackgroundJob.self,from:JSONSerialization.data(withJSONObject:legacy))
        guard migrated.id == id, migrated.pages.count == pages.count, migrated.startedAt == nil else { throw Issue("Legacy job migration") }
        for index in pages.indices {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let data = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(16 + index), height: 16), format: format).pngData { context in
                UIColor.black.setFill()
                context.fill(CGRect(x: 0, y: 0, width: CGFloat(16 + index), height: 16))
            }
            try data.write(to: raw(id, index))
        }
        // Pre-restore a page out of order, as during parallel network delivery.
        let staged = Book(id:id,title:job.title,count:0)
        try fm.createDirectory(at:staged.folder,withIntermediateDirectories:true)
        let earlySize = try restorePage(job,index:5,book:staged,budget:Self.maxTotal)
        let earlyStamp = try RestoreCheckpoint.Stamp.read(staged.page(5))
        guard earlySize > 0, !Shelf.all().contains(where: {$0.id == id}) else { throw Issue("Premature publication") }
        let last = raw(id, pages.count - 1)
        let correct = try Data(contentsOf: last)
        try Data([0]).write(to: last)
        do {
            _ = try restore(job)
            throw Issue("Background accepted invalid image")
        } catch is RestoreFailure {
            guard !Shelf.all().contains(where: { $0.id == id }) else { throw Issue("Background published incomplete book") }
        }
        let unfinished = Book(id:id,title:job.title,count:0)
        let reused = try RestoreCheckpoint.Stamp.read(unfinished.page(0))
        // Replace a restored image and one raw image after the failed attempt.
        // Valid checkpoint 0 must be reused; pages 1/2 must be revalidated/rebuilt.
        try Data([0]).write(to:unfinished.page(1),options:.atomic)
        let replacement = try Data(contentsOf:raw(id,3))
        try replacement.write(to:raw(id,2),options:.atomic)
        try correct.write(to: last)
        let book = try restore(job)
        guard try RestoreCheckpoint.Stamp.read(book.page(5)) == earlyStamp else { throw Issue("Pre-restored page not reused") }
        guard try RestoreCheckpoint.Stamp.read(book.page(0)) == reused else { throw Issue("Restore repeated validated checkpoint") }
        guard book.count == pages.count else { throw Issue("Background count") }
        for index in pages.indices {
            let original = try Data(contentsOf: raw(id, index))
            guard try Data(contentsOf: book.page(index)) == original else { throw Issue("Background image mismatch") }
        }
        guard try restore(job).id == book.id else { throw Issue("Background duplicate book") }
        try fm.removeItem(at:raw(id,0))
        let recovered = try scanReceived(job)
        guard recovered.count == pages.count,
              try restorePage(job,index:0,book:book,budget:Self.maxTotal) > 0 else { throw Issue("Restored page without raw not recovered") }
        var oversized = book
        oversized.count = Shelf.maxPages + 1
        for format in ["zip","cbz","pdf"] {
            do {
                _ = try (format == "pdf" ? oversized.pdf() : oversized.imageArchive(cbz:format == "cbz"))
                throw Issue("Export limit bypassed")
            } catch let error as Issue where error.message.contains("2000") { }
        }
        let pdf = try book.pdf()
        defer { try? fm.removeItem(at:pdf.deletingLastPathComponent()) }
        guard pdf.deletingPathExtension().lastPathComponent == book.title,
              CGPDFDocument(pdf as CFURL)?.numberOfPages == book.count else { throw Issue("PDF title or page count") }
        let pdfCopy = try Shelf.importFile(pdf)
        defer { try? fm.removeItem(at:pdfCopy.folder) }
        guard pdfCopy.count == book.count, pdfCopy.title == book.title else { throw Issue("PDF import page count/title") }
        // A directory with decimal filenames exercises natural ordering and
        // the same validation path as the Files picker, without touching real books.
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        for index in pages.indices {
            try fm.copyItem(at: book.page(index), to: directory.appendingPathComponent("\(index + 1).png"))
        }
        let folderCopy = try Shelf.importFile(directory,allowDuplicate:true)
        defer { try? fm.removeItem(at: folderCopy.folder) }
        guard folderCopy.count == book.count else { throw Issue("Directory count") }
        for index in pages.indices {
            guard try Data(contentsOf: folderCopy.page(index)) == Data(contentsOf: book.page(index)) else {
                throw Issue("Directory order or bytes")
            }
        }
        let beforeInvalid = Set(Shelf.all().map(\.id))
        try Data([0]).write(to: directory.appendingPathComponent("1.png"))
        do {
            let invalid = try Shelf.importFile(directory)
            try? fm.removeItem(at: invalid.folder)
            throw Issue("Directory accepted corrupt image")
        } catch let error as Issue where error.message != "Directory accepted corrupt image" {
            guard Set(Shelf.all().map(\.id)) == beforeInvalid else { throw Issue("Directory published partial book") }
        }
        for cbz in [true,false] {
            let archive = try book.imageArchive(cbz: cbz)
            defer { try? fm.removeItem(at: archive.deletingLastPathComponent()) }
            guard archive.deletingPathExtension().lastPathComponent == book.title else { throw Issue("Archive Chinese title") }
            let beforeDuplicate = Set(Shelf.all().map(\.id))
            do {
                let unexpected = try Shelf.importFile(archive)
                try? fm.removeItem(at:unexpected.folder)
                throw Issue("Duplicate archive imported")
            } catch let error as Issue where error.message.contains("相同漫画") {
                guard Set(Shelf.all().map(\.id)) == beforeDuplicate else { throw Issue("Duplicate modified shelf") }
            }
            let copy = try Shelf.importFile(archive,allowDuplicate:true)
            defer { try? fm.removeItem(at: copy.folder) }
            guard copy.count == book.count, copy.title == book.title else { throw Issue("Archive 12-page count or title") }
            for index in pages.indices {
                let original = try Data(contentsOf: book.page(index))
                guard try Data(contentsOf: copy.page(index)) == original else { throw Issue("Archive 12-page order or bytes") }
            }
            if !cbz {
                let extracted = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
                try fm.createDirectory(at:extracted,withIntermediateDirectories:false)
                defer { try? fm.removeItem(at:extracted) }
                try fm.unzipItem(at:archive,to:extracted)
                let extractedCopy = try Shelf.importFile(extracted,allowDuplicate:true)
                defer { try? fm.removeItem(at:extractedCopy.folder) }
                guard extractedCopy.title == book.title, extractedCopy.count == book.count else { throw Issue("Extracted manifest title/count") }
                for index in pages.indices {
                    guard try Data(contentsOf:extractedCopy.page(index)) == Data(contentsOf:book.page(index)) else { throw Issue("Extracted manifest order/bytes") }
                }
                let first = extracted.appendingPathComponent("00001.png")
                let second = extracted.appendingPathComponent("00002.png")
                // A syntactically valid ZIP with a valid image replaced by
                // another page must fail the manifest checksum, not publish.
                try Data(contentsOf:second).write(to:first,options:.atomic)
                let badArchive = extracted.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".zip")
                defer { try? fm.removeItem(at:badArchive) }
                try fm.zipItem(at:extracted,to:badArchive,shouldKeepParent:false)
                let beforeBadZip = Set(Shelf.all().map(\.id))
                do {
                    let invalid = try Shelf.importFile(badArchive)
                    try? fm.removeItem(at:invalid.folder)
                    throw Issue("Archive checksum mismatch accepted")
                } catch let error as Issue where error.message != "Archive checksum mismatch accepted" {
                    guard error.message.contains("完整性校验失败"),
                          Set(Shelf.all().map(\.id)) == beforeBadZip else { throw Issue("Archive checksum rejection or cleanup") }
                }
                try fm.removeItem(at:first)
                let before = Set(Shelf.all().map(\.id))
                do {
                    let invalid = try Shelf.importFile(extracted)
                    try? fm.removeItem(at:invalid.folder)
                    throw Issue("Manifest missing page accepted")
                } catch let error as Issue where error.message != "Manifest missing page accepted" {
                    guard Set(Shelf.all().map(\.id)) == before else { throw Issue("Manifest partial book published") }
                }
            }
        }
    }
    #endif

}

final class BackgroundAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundDownloads.shared.connect()
        return true
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundDownloads.identifier else { completionHandler(); return }
        BackgroundDownloads.shared.finishEvents(completionHandler)
    }
}

struct BackgroundJobControls: View {
    @ObservedObject var manager = BackgroundDownloads.shared
    @State private var confirmDiscard = false
    let completed: (Book) -> Void
    var body: some View {
        Section {
            if let job = manager.job {
                Text(job.title).font(.headline)
                ProgressView(value: Double(job.sizes.count), total: Double(job.pages.count))
                Text("已接收 \(job.sizes.count) / \(job.pages.count) 页 · 系统 \(manager.systemCount) 个" + (job.planComplete == false ? " · 章节未全部解析" : ""))
                if job.hybridMode != nil {
                    Text("混合下载 · 前台 \(manager.foregroundCount) / \(manager.foregroundLimit) · 待分配 \(manager.queuedCount) 页").font(.footnote)
                }
                if manager.preparedCount > 0 || manager.preparingPage {
                    Text("已提前还原 \(manager.preparedCount) 页" + (manager.preparingPage ? " · 正在还原" : ""))
                        .font(.footnote)
                }
                if !manager.performance.isEmpty { Text(manager.performance).font(.footnote.monospacedDigit()) }
                if !job.failures.isEmpty {
                    Text("未完成 \(job.pages.count - job.sizes.count) 页 · \(job.failures.sorted(by: {$0.key < $1.key}).first?.value ?? "")")
                        .foregroundStyle(.secondary)
                }
                if !manager.connectionReady && !manager.busy {
                    Button("重新核对系统下载任务") { manager.connect(force:true) }
                }
                if manager.queuedCount > 0 { Text("等待提交 \(manager.queuedCount) 页").font(.footnote) }
                if manager.active > 0 || manager.queuedCount > 0 {
                    Button("暂停并保留进度") { manager.pause() }.disabled(job.paused)
                } else if job.planComplete != false && job.sizes.count == job.pages.count {
                    Button("还原并保存到书架") { manager.save(completed: completed) }.disabled(manager.busy || manager.preparingPage)
                } else {
                    Button("续传 / 重试失败页面") { manager.resume() }.disabled(manager.busy)
                }
                if manager.active == 0 && manager.queuedCount == 0 {
                    Button("删除下载任务", role: .destructive) { confirmDiscard = true }.disabled(manager.busy)
                }
            }
            if manager.busy && (manager.planning || manager.message.contains("正在刷新") || manager.message.contains("核对本地页面")) {
                Button("取消准备") { manager.cancelPreparation() }
            }
            if !manager.message.isEmpty { Text(manager.message).font(.callout).textSelection(.enabled) }
        } footer: {
            Text("任务提交后可锁屏或切换应用。回到前台后自动还原并保存；系统可能中断后台传输；用户强制退出后需重新打开应用续传。")
        }
        .confirmationDialog("删除此下载任务及未入库图片？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("删除任务", role: .destructive) { manager.discard() }
            Button("取消", role: .cancel) {}
        }
    }
}
