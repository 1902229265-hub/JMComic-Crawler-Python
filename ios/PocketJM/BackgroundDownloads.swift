import SwiftUI
import UIKit
import ZIPFoundation
import Foundation
import os

extension Notification.Name {
    static let pocketDownloadCommitted = Notification.Name("app.pocketjm.download.committed")
}

// One persistent background job. Network transfers run in the system process;
// image restoration and bookshelf publication happen in the foreground.
struct BackgroundPage: Codable, Sendable {
    let url: String
    let headers: [String: String]
    let scramble: Int32
    let suffix: String
    let decode: Bool
    let identity: String
}
private struct BackgroundPlan: Decodable, Sendable {
    var title: String?
    var pages: [BackgroundPage]?
    var error: String?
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
    @Published private(set) var job: BackgroundJob?
    @Published private(set) var busy = false
    @Published private(set) var active = 0
    @Published private(set) var message = ""
    @Published private(set) var performance = ""
    @Published private(set) var preparedCount = 0
    @Published private(set) var preparingPage = false
    private var pipelineAllowed = false
    private var preparedIndices = Set<Int>()
    private var deferredIndices = Set<Int>()
    private var preparedBytes: Int64 = 0
    private var preparationSeconds: Double = 0
    private var storedBytes: Int64 = 0
    private var taskIDs: [Int: Int] = [:]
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
    private lazy var session: URLSession = {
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
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private init(_ ignored: Void) {
        super.init()
        do {
            try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var root = Self.root
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
            if FileManager.default.fileExists(atPath: manifest.path) {
                var saved = try JSONDecoder().decode(BackgroundJob.self, from: Data(contentsOf: manifest))
                guard Routes.validNumber(saved.code) == saved.code, Self.valid(saved.pages) else { throw Issue("后台任务记录无效") }
                saved.sizes = [:]
                for index in saved.pages.indices {
                    let url = Self.raw(saved.id, index)
                    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                       size > 0, Int64(size) <= Self.maxPage {
                        saved.sizes[index] = Int64(size)
                    }
                }
                guard saved.sizes.values.reduce(0,+) <= Self.maxTotal else { throw Issue("后台任务超过 1 GB") }
                storedBytes = saved.sizes.values.reduce(0,+)
                job = saved
            }
        } catch {
            message = "无法读取后台任务记录，原始数据已保留：\(error.localizedDescription)"
            storageFailed = true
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

    private func persist() -> Bool {
        guard let job else { return false }
        do {
            try JSONEncoder().encode(job).write(to: manifest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            storageFailed = true
            message = "无法保存任务进度，已停止新增请求：\(error.localizedDescription)"
            self.job?.paused = true
            session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
            return false
        }
    }

    func connect() {
        guard !connected else { return }
        connected = true
        connecting = true
        if !storageFailed { busy = true }
        session.getAllTasks { tasks in
            DispatchQueue.main.async {
                for task in tasks {
                    guard task.state != .completed, !self.completionsDuringConnect.contains(task.taskIdentifier) else { continue }
                    if let index = self.index(task), self.job?.sizes[index] == nil,
                       self.taskIDs[index] == nil || self.taskIDs[index] == task.taskIdentifier {
                        self.taskIDs[index] = task.taskIdentifier
                        if self.job?.paused == true || self.storageFailed { task.cancel() }
                    } else { task.cancel() }
                }
                self.connecting = false
                self.completionsDuringConnect.removeAll()
                self.active = self.taskIDs.count
                if let job = self.job, !self.storageFailed {
                    if self.active == 0 && job.sizes.count < job.pages.count {
                        self.message = "已恢复任务记录，可续传未完成的页面。"
                    }
                    _ = self.persist()
                }
                self.busy = false
                self.activate()
            }
        }
    }

    // Background URLSession transfers can finish while the UI is suspended.
    // Only restore/commit while active, and do not repeatedly auto-retry a corrupt page.
    func activate() {
        guard UIApplication.shared.applicationState == .active, !busy, !preparingPage,
              !storageFailed, let job, !job.paused else { return }
        if active == 0 && job.sizes.count == job.pages.count {
            guard automaticSaveAttempted != job.id else { return }
            automaticSaveAttempted = job.id
            save { _ in }
        } else if active > 0 {
            prepareAvailablePage()
        }
    }

    // Keep only one decoder in flight. The system owns network transfers, and
    // we never start a new decode while inactive, throttled or on low power.
    // After a process restart, final restoration safely reuses disk checkpoints.
    private func prepareAvailablePage() {
        guard pipelineAllowed, !preparingPage, !busy, active > 0, !storageFailed,
              UIApplication.shared.applicationState == .active,
              Self.canPrepare(lowPower:ProcessInfo.processInfo.isLowPowerModeEnabled,
                              thermal:ProcessInfo.processInfo.thermalState),
              let job, !job.paused,
              let index = job.sizes.keys.sorted().first(where: {
                  !preparedIndices.contains($0) && !deferredIndices.contains($0)
              }) else { return }
        preparingPage = true
        let remaining = Self.maxTotal - preparedBytes
        let started = ProcessInfo.processInfo.systemUptime
        Task {
            defer {
                preparationSeconds += ProcessInfo.processInfo.systemUptime - started
                preparingPage = false
                activate()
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
            } catch {
                // A single failure must not block other in-flight downloads.
                // Final restore provides the authoritative error and retry path.
                deferredIndices.insert(index)
                logger.notice("Pre-restore page \(index + 1) deferred: \(error.localizedDescription, privacy: .private)")
            }
        }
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
        preparedBytes = 0
        preparedCount = 0
        preparationSeconds = 0
    }

    func finishEvents(_ callback: @escaping () -> Void) {
        completion = callback
        connect()
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // The app delegate supplies a handler for a background wake; an
        // ordinary foreground completion has no handler and must not be
        // carried forward into a later, unrelated wake.
        let callback = completion
        completion = nil
        callback?()
    }

    private func index(_ task: URLSessionTask) -> Int? {
        guard let job, let tag = task.taskDescription else { return nil }
        let parts = tag.split(separator: ":")
        guard parts.count == 2, String(parts[0]) == job.id.uuidString,
              let index = Int(parts[1]), job.pages.indices.contains(index) else { return nil }
        return index
    }

    func start(_ code: String) {
        guard !busy, !storageFailed, job == nil, Routes.validNumber(code) == code else { return }
        busy = true
        message = "准备全部章节，请先保持前台…"
        let startedAt = Date()
        let id = UUID()
        let folder = Self.folder(id)
        Task {
            defer { busy = false; activate() }
            do {
                let plan = try await Task.detached(priority: .userInitiated) {
                    let raw = PJRun(code, folder.path, -1)
                    let plan = try JSONDecoder().decode(BackgroundPlan.self, from: Data(raw.utf8))
                    if let error = plan.error { throw Issue(error) }
                    return plan
                }.value
                guard let pages = plan.pages, Self.valid(pages) else { throw Issue("后台图片计划无效") }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
                job = BackgroundJob(id: id, code: code, title: plan.title ?? "JM " + code, pages: pages, startedAt: startedAt, plannedAt: Date())
                storedBytes = 0
                performance = ""
                resetPreparation(allowed: true)
                automaticSaveAttempted = nil
                guard persist() else { return }
                message = "已提交给系统，可切后台或锁屏。"
                scheduleMissing(reset: false)
            } catch { message = error.localizedDescription }
        }
    }

    func resume() {
        guard !busy, !preparingPage, active == 0, !storageFailed, job != nil else { return }
        guard let current = job else { return }
        busy = true
        message = "刷新章节和图片地址，请保持前台…"
        Task {
            defer { busy = false; activate() }
            do {
                let plan = try await Task.detached(priority: .userInitiated) {
                    let raw = PJRun(current.code, Self.folder(current.id).path, -1)
                    let plan = try JSONDecoder().decode(BackgroundPlan.self, from: Data(raw.utf8))
                    if let error = plan.error { throw Issue(error) }
                    return plan
                }.value
                guard let pages = plan.pages, Self.valid(pages), pages.count == current.pages.count,
                      zip(pages,current.pages).allSatisfy({ pair in
                          pair.0.identity == pair.1.identity && pair.0.scramble == pair.1.scramble &&
                          pair.0.suffix == pair.1.suffix && pair.0.decode == pair.1.decode
                      }) else { throw Issue("作品页序或还原参数已变化，已保留原任务，不能安全续传") }
                job?.pages = pages
                job?.paused = false
                automaticSaveAttempted = nil
                message = "正在续传未完成的页面…"
                scheduleMissing(reset: true)
            } catch { message = error.localizedDescription }
        }
    }

    private func scheduleMissing(reset: Bool) {
        guard let job, !job.paused else { return }
        let missing = job.pages.indices.filter { job.sizes[$0] == nil && taskIDs[$0] == nil }
        if reset {
            for index in missing {
                self.job?.attempts[index] = 0
                self.job?.failures.removeValue(forKey: index)
            }
        }
        // Persist attempts once before starting the batch, including all task identities.
        let indices = missing.filter { (self.job?.attempts[$0] ?? 0) < 3 }
        for index in indices { self.job?.attempts[index, default: 0] += 1 }
        guard persist() else { return }
        for index in indices { enqueue(index) }
    }

    private func enqueue(_ index: Int, delayed: Bool = false) {
        guard let job, !job.paused, !storageFailed, job.sizes[index] == nil, taskIDs[index] == nil,
              let url = URL(string: job.pages[index].url) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (key,value) in job.pages[index].headers { request.setValue(value, forHTTPHeaderField: key) }
        let task = session.downloadTask(with: request)
        task.taskDescription = "\(job.id.uuidString):\(index)"
        if delayed { task.earliestBeginDate = Date().addingTimeInterval(3 * Double(job.attempts[index] ?? 1)) }
        taskIDs[index] = task.taskIdentifier
        active = taskIDs.count
        task.resume()
    }

    func discard() {
        guard !busy, !preparingPage, active == 0, let job else { return }
        do {
            try FileManager.default.removeItem(at: manifest)
            self.job = nil
            storedBytes = 0
            resetPreparation(allowed: false)
            performance = ""
            try? FileManager.default.removeItem(at: Self.folder(job.id))
            if !Shelf.all().contains(where: { $0.id == job.id }) {
                try? FileManager.default.removeItem(at: Shelf.root.appendingPathComponent(job.id.uuidString))
            }
            message = "已删除后台任务"
        } catch { message = error.localizedDescription }
    }

    func pause() {
        guard job != nil else { return }
        job?.paused = true
        _ = persist()
        message = "正在暂停，已完成页面保留。"
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let index = index(downloadTask), job?.sizes[index] == nil,
              taskIDs[index] == nil || taskIDs[index] == downloadTask.taskIdentifier else { return }
        if totalBytesWritten > Self.maxPage || totalBytesExpectedToWrite > Self.maxPage {
            if job?.failures[index] != "单页超过 32 MB" {
                job?.failures[index] = "单页超过 32 MB"
                _ = persist()
                downloadTask.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let index = index(downloadTask), let job, job.sizes[index] == nil, !storageFailed,
              taskIDs[index] == nil || taskIDs[index] == downloadTask.taskIdentifier else { return }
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
            _ = persist()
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
            storedBytes += size
            self.job?.failures.removeValue(forKey: index)
            let now = Date()
            if self.job?.firstPageAt == nil { self.job?.firstPageAt = now }
            if self.job?.sizes.count == job.pages.count { self.job?.transferFinishedAt = now }
            if let started = job.startedAt {
                let seconds = max(0.01,now.timeIntervalSince(started))
                performance = String(format: "%.2f MB/s · %.2f 页/秒 · %.1f 秒", Double(storedBytes)/seconds/1_000_000,
                                     Double(self.job?.sizes.count ?? 0)/seconds,seconds)
            }
        } catch { self.job?.failures[index] = error.localizedDescription }
        if persist() { activate() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if connecting { completionsDuringConnect.insert(task.taskIdentifier) }
        guard let index = index(task), let job else { return }
        // Ignore a stale completion if a newer retry already owns this page.
        if let current = taskIDs[index], current != task.taskIdentifier { return }
        taskIDs.removeValue(forKey: index)
        active = taskIDs.count
        let candidate = retryable.remove(index) != nil
        // A successful transfer has already atomically persisted its size.
        // Only failed completions need to change the on-disk manifest.
        if job.sizes[index] == nil {
            if job.failures[index] == nil { self.job?.failures[index] = error?.localizedDescription ?? "未保存图片" }
            if Self.shouldRetry(paused:job.paused,storageFailed:storageFailed,attempts:job.attempts[index] ?? 0,
                                httpTransient:candidate,priorFailure:job.failures[index] != nil,error:error as NSError?) {
                self.job?.attempts[index, default: 0] += 1
                self.job?.failures.removeValue(forKey: index)
                if persist() { enqueue(index, delayed: true) }
            } else {
                _ = persist()
            }
        }
        if active == 0 {
            if self.job?.sizes.count == job.pages.count {
                message = "图片传输完成，回到应用后自动还原并保存到书架。"
                activate()
            } else if !job.paused { message = "还有未完成页面，可点击续传。" }
        } else {
            activate()
        }
    }

    func save(completed: @escaping (Book) -> Void) {
        guard !busy, !preparingPage, active == 0, !storageFailed, let job, job.sizes.count == job.pages.count else { return }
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
                    let network = job.transferFinishedAt?.timeIntervalSince(planned) ?? 0
                    let first = job.firstPageAt?.timeIntervalSince(started) ?? 0
                    performance = String(format: "%d 页 · 总 %.1f 秒 · 准备 %.1f 秒 · 首张 %.1f 秒 · 传输 %.1f 秒 · 提前还原 %.1f 秒 · 最终还原 %.1f 秒 · %.2f 页/秒",
                                         book.count,total,planned.timeIntervalSince(started),first,network,preparationSeconds,restoreSeconds,Double(book.count)/total)
                    UserDefaults.standard.set(performance, forKey: "lastBackgroundSpeed")
                }
                // Publish before cleanup; if interrupted, restore() recognizes the committed book ID.
                completed(book)
                NotificationCenter.default.post(name: .pocketDownloadCommitted, object: nil)
                try FileManager.default.removeItem(at: manifest)
                self.job = nil
                storedBytes = 0
                resetPreparation(allowed: false)
                try? FileManager.default.removeItem(at: Self.folder(job.id))
                message = "已保存到书架"
            } catch let failure as RestoreFailure {
                // Only a bad raw image is discarded; other restored/downloaded pages remain.
                if failure.message == "图片还原失败" {
                    do {
                        let raw = Self.raw(job.id, failure.index)
                        if FileManager.default.fileExists(atPath:raw.path) { try FileManager.default.removeItem(at:raw) }
                        storedBytes -= self.job?.sizes.removeValue(forKey: failure.index) ?? 0
                        self.job?.transferFinishedAt = nil
                        self.job?.failures[failure.index] = failure.message
                        _ = persist()
                    } catch { message = error.localizedDescription; return }
                }
                message = failure.localizedDescription
            } catch { message = error.localizedDescription }
        }
    }

    private nonisolated static func restore(_ job: BackgroundJob) throws -> Book {
        let fm = FileManager.default
        if let existing = Shelf.all().first(where: { $0.id == job.id }) { return existing }
        var book = Book(id: job.id, title: job.title, count: 0)
        try fm.createDirectory(at: book.folder, withIntermediateDirectories: true)
        var restoredBytes: Int64 = 0
        for index in job.pages.indices {
            restoredBytes += try restorePage(job, index: index, book: book, budget: Self.maxTotal - restoredBytes)
            book.count += 1
        }
        try Shelf.commit(book)
        return book
    }

    private nonisolated static func restorePage(_ job: BackgroundJob, index: Int, book: Book, budget: Int64) throws -> Int64 {
        try autoreleasepool {
            let fm = FileManager.default
            let page = job.pages[index]
            let work = folder(job.id)
            let rawFile = raw(job.id,index)
            let rawSize = Int64((try? rawFile.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0)
            guard rawSize > 0, rawSize <= Self.maxPage else { throw RestoreFailure(index:index,message:"图片还原失败") }
            let checkpointURL = work.appendingPathComponent("\(index).restored.json")
            let rawStamp = try RestoreCheckpoint.Stamp.read(rawFile)
            if let data = try? Data(contentsOf:checkpointURL),
               let checkpoint = try? JSONDecoder().decode(RestoreCheckpoint.self,from:data),
               checkpoint.raw == rawStamp,
               let saved = try? RestoreCheckpoint.Stamp.read(book.page(index)), saved == checkpoint.decoded,
               saved.size > 0, saved.size <= Self.maxPage,
               let validated = try? Data(contentsOf:book.page(index),options:.mappedIfSafe),
               (try? book.validate(validated,at:index)) != nil {
                guard saved.size <= budget else { throw Issue("还原后文件大小超限") }
                return saved.size
            }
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
        let pdf = try book.pdf()
        defer { try? fm.removeItem(at:pdf.deletingLastPathComponent()) }
        guard pdf.deletingPathExtension().lastPathComponent == book.title,
              CGPDFDocument(pdf as CFURL)?.numberOfPages == book.count else { throw Issue("PDF title or page count") }
        // A directory with decimal filenames exercises natural ordering and
        // the same validation path as the Files picker, without touching real books.
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        for index in pages.indices {
            try fm.copyItem(at: book.page(index), to: directory.appendingPathComponent("\(index + 1).png"))
        }
        let folderCopy = try Shelf.importFile(directory)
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
            let copy = try Shelf.importFile(archive)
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
                let extractedCopy = try Shelf.importFile(extracted)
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
                Text("已接收 \(job.sizes.count) / \(job.pages.count) 页 · \(manager.active) 个系统任务")
                if manager.preparedCount > 0 || manager.preparingPage {
                    Text("已提前还原 \(manager.preparedCount) 页" + (manager.preparingPage ? " · 正在还原" : ""))
                        .font(.footnote)
                }
                if !manager.performance.isEmpty { Text(manager.performance).font(.footnote.monospacedDigit()) }
                if !job.failures.isEmpty {
                    Text("未完成 \(job.failures.count) 页 · \(job.failures.sorted(by: {$0.key < $1.key}).first?.value ?? "")")
                        .foregroundStyle(.secondary)
                }
                if manager.active > 0 {
                    Button("暂停并保留进度") { manager.pause() }.disabled(job.paused)
                } else if job.sizes.count == job.pages.count {
                    Button("还原并保存到书架") { manager.save(completed: completed) }.disabled(manager.busy || manager.preparingPage)
                } else {
                    Button("续传 / 重试失败页面") { manager.resume() }.disabled(manager.busy || manager.preparingPage)
                }
                if manager.active == 0 {
                    Button("删除下载任务", role: .destructive) { confirmDiscard = true }.disabled(manager.busy || manager.preparingPage)
                }
            }
            if !manager.message.isEmpty { Text(manager.message).font(.callout).textSelection(.enabled) }
        } footer: {
            Text("任务提交后可锁屏或切换应用。回到前台后自动还原并保存；系统强制退出后可恢复未完成页。")
        }
        .confirmationDialog("删除此下载任务及未入库图片？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("删除任务", role: .destructive) { manager.discard() }
            Button("取消", role: .cancel) {}
        }
    }
}
