import Foundation
import SwiftUI
import UIKit

enum DiagnosticBuild {
    static let label: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Pocket JM \(version) (\(build))"
    }()
    @MainActor static var header: String { "\(label) · iOS \(UIDevice.current.systemVersion)" }
}

// Only redacted values enter this journal. All mutable storage is confined to io.
// Neither the download manifest nor book folders are dependencies of the writer.
final class DownloadDiagnostics: @unchecked Sendable {
    static let shared = DownloadDiagnostics()
    private struct Row: Codable {
        let key: String?
        let requested: String?
        let text: String
    }
    private let io = DispatchQueue(label: "app.pocketjm.diagnostics.download", qos: .utility)
    private let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("PocketJM-transfer-events-v1.json")
    private let limit = 2048
    private var rows = [Row]()
    private var prior = [String:String]()
    private var watched = Set<String>()
    private var submitted = [String:String]()
    private var loaded = false
    private var dirty = false
    private var warning = ""
    private let clock = ISO8601DateFormatter()

    private init() {
        // The singleton lives for the lifetime of the app. Keep the observer
        // synchronous so no URL, response or engine context crosses queues.
        _ = NotificationCenter.default.addObserver(forName: Notification.Name("app.pocketjm.http.diagnostic"),
                                                   object: nil, queue: nil) { [weak self] note in
            self?.engine(note)
        }
    }

    private func engine(_ note: Notification) {
        guard let info = note.userInfo, let batch = info["batch"] as? String,
              let chapter = info["chapter"] as? Int, let page = info["page"] as? Int,
              let status = info["status"] as? Int else { return }
        let media = info["media"] as? Bool == true && page > 0
        let key: String? = media ? "\(batch)·章序\(chapter)#\(page)" : nil
        let requested = Self.safeHost(info["requested"] as? String)
        let last = Self.safeHost(info["last"] as? String)
        let detail = [Self.codes(info["error"] as? NSError), Self.codes(info["cause"] as? NSError)]
            .filter { !$0.isEmpty }.joined(separator: " / ")
        io.async {
            self.load()
            let ok = status == 200 && detail.isEmpty
            let previous = key.flatMap { self.prior[$0] }
            guard !ok || previous != nil else { return }
            let name = key.map { "独立前台 \($0)" } ?? "\(batch) 引擎请求"
            let response = status == 0 ? "无 HTTP 响应" : "HTTP \(status)"
            let line = "\(name) · \(response) \(detail) · 请求=\(requested ?? "未知")"
                + " · 最后=\(last ?? "未知") · 上次请求=\(previous ?? "未知")"
                + " · 换线=\(Self.changed(previous, requested))"
            self.append(line, key: key, host: requested)
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            let saved = try JSONDecoder().decode([Row].self, from: Data(contentsOf: file))
            rows = Array(saved.suffix(limit))
            for row in rows {
                if let key = row.key {
                    watched.insert(key)
                    if let host = row.requested { prior[key] = host }
                }
            }
        } catch { warning = "无法读取旧诊断记录，任务数据不受影响。" }
    }

    private func save() {
        guard dirty else { return }
        dirty = false
        guard let file else { warning = "本次诊断记录仅保存在内存中。"; return }
        do {
            let data = try JSONEncoder().encode(rows)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            warning = ""
        } catch { warning = "诊断记录写入失败，请在退出前分享。下载任务不受影响。" }
    }

    private func append(_ text: String, key: String? = nil, host: String? = nil) {
        let stamp = clock.string(from: Date())
        rows.append(Row(key: key, requested: host, text: "[\(stamp)] \(DiagnosticBuild.label) · \(text)"))
        if let key {
            watched.insert(key)
            if let host { prior[key] = host }
        }
        if rows.count > limit {
            let old = rows.removeFirst()
            if let key = old.key, !rows.contains(where: { $0.key == key }) {
                prior[key] = nil
                watched.remove(key)
            }
        }
        if !dirty {
            dirty = true
            io.asyncAfter(deadline: .now() + .milliseconds(500)) { self.save() }
        }
    }

    func flush() { io.async { self.save() } }

    func snapshot(clear: Bool = false) async -> [String] {
        await withCheckedContinuation { continuation in
            io.async {
                self.load()
                if clear {
                    self.rows.removeAll()
                    self.prior.removeAll()
                    self.watched.removeAll()
                    self.submitted.removeAll()
                    self.dirty = true
                }
                self.save()
                let notice = self.warning.isEmpty ? [] : [self.warning]
                continuation.resume(returning: notice + self.rows.reversed().map(\.text))
            }
        }
    }

    // Never persist original URLs, paths, headers, tokens or localized errors.
    private static func host(_ url: URL?) -> String? {
        safeHost(url?.host)
    }

    private static func safeHost(_ host: String?) -> String? {
        guard let name = host?.lowercased(), !name.isEmpty, name.utf8.count <= 253,
              name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
                  || $0 == 45 || $0 == 46 || $0 == 58 }) else { return nil }
        return name
    }

    private static func codes(_ error: NSError?) -> String {
        var result: [String] = []
        var current = error
        for _ in 0..<4 {
            guard let e = current else { break }
            let allowed = [NSURLErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain,
                           NSCocoaErrorDomain, "kCFErrorDomainCFNetwork", "kCFErrorDomainOSStatus",
                           "kCFErrorDomainPOSIX", "NSStreamSocketSSLErrorDomain", "NSMachErrorDomain"]
            let domain = allowed.contains(e.domain) ? e.domain : "其他错误域"
            result.append("\(domain) \(e.code)")
            if let stream = e.userInfo["_kCFStreamErrorCodeKey"] as? NSNumber {
                result.append("stream \(stream.intValue)")
            }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return result.joined(separator: " / ")
    }

    private static func savedReason(_ value: String?) -> String {
        guard let value else { return "无旧错误" }
        if value.hasPrefix("HTTP "), let status = Int(value.dropFirst(5)) { return "HTTP \(status)" }
        if value.localizedCaseInsensitiveContains("TLS") { return "TLS 提示" }
        if value.localizedCaseInsensitiveContains("SSL") { return "SSL 提示" }
        switch value {
        case "图片还原失败", "后台传输服务断开", "单页超过 32 MB", "未保存图片": return value
        default: return "其他旧错误"
        }
    }

    // Capture the last evidence before scheduleMissing resets failures. A saved
    // plan is not proof that this host was actually contacted in the old build.
    func inventory(_ job: BackgroundJob, event: String) {
        let id = String(job.id.uuidString.prefix(8))
        let mode = job.hybridMode.map { $0 == 0 ? "混合自动" : "混合\($0)" } ?? "系统"
        io.async {
            self.load()
            self.append("\(id) \(event) · \(mode) · 已接收 \(job.sizes.count)/\(job.pages.count) · 既有失败记录 \(job.failures.count)")
            for i in job.failures.keys.sorted() where job.pages.indices.contains(i) && job.sizes[i] == nil {
                let key = "\(id)#\(i + 1)"
                if self.watched.contains(key) { continue }
                let host = Self.host(URL(string: job.pages[i].url)) ?? "未知"
                let reason = Self.savedReason(job.failures[i])
                self.append("\(key) 历史摘要 · 计划域名=\(host) · \(reason) · 原请求域名、换线和底层码未知", key: key)
            }
        }
    }

    func resumePlan(_ job: BackgroundJob, refreshed: [Int]) {
        let id = String(job.id.uuidString.prefix(8))
        io.async {
            self.load()
            let changed = Set(refreshed)
            self.append("\(id) 续传核对 · 缺 \(job.pages.count - job.sizes.count) 页 · 要刷新 \(changed.count) 页 · 其余复用计划")
            for i in job.pages.indices where job.sizes[i] == nil {
                let key = "\(id)#\(i + 1)"
                self.watched.insert(key)
                if changed.contains(i) { self.append("\(key) 请求刷新地址", key: key) }
            }
        }
    }

    func refreshed(_ id: UUID, page: Int, old: URL?, new: URL?) {
        let key = "\(id.uuidString.prefix(8))#\(page + 1)"
        let changed = old == new ? "否" : "是"
        let hosts = "\(Self.host(old) ?? "未知") → \(Self.host(new) ?? "未知")"
        io.async {
            self.load()
            self.append("\(key) 已刷新 · 地址改变=\(changed) · \(hosts)", key: key)
        }
    }

    func sessionError(_ error: Error, stage: String) {
        let detail = Self.codes(error as NSError)
        io.async {
            self.load()
            self.append("\(stage) · \(detail)")
        }
    }

    // NSURLSession can omit originalRequest for a reattached task. This cache
    // holds only the hostname submitted by this process, never a URL or request.
    func submitting(_ id: UUID, index: Int, target: URL) {
        let key = "\(id.uuidString.prefix(8))#\(index + 1)"
        let host = Self.host(target)
        io.async {
            if self.submitted.count >= self.limit { self.submitted.removeAll(keepingCapacity: true) }
            self.submitted[key] = host
        }
    }

    func completed(_ task: URLSessionTask, job: BackgroundJob, index: Int,
                   lane: TransferWindow.Lane, error: Error?, retry: Bool) {
        let key = "\(job.id.uuidString.prefix(8))#\(index + 1)"
        let page = job.pages[index]
        let original = Self.host(URL(string: page.url))
        let originalRequestHost = Self.host(task.originalRequest?.url)
        let ns = error as NSError?
        let failing = Self.host(ns?.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
        let last = failing ?? Self.host(task.response?.url) ?? Self.host(task.currentRequest?.url)
        let status = (task.response as? HTTPURLResponse)?.statusCode
        let number = job.attempts[index] ?? 0
        let ok = job.sizes[index] != nil
        let details = Self.codes(ns)
        let reason = Self.savedReason(job.failures[index])
        let channel = lane == .foreground ? "混合前台" : "系统"
        let candidates = page.hosts?.count ?? 0
        io.async {
            self.load()
            let submitted = self.submitted.removeValue(forKey: key)
            let requested = originalRequestHost ?? submitted
            // Avoid logging thousands of uneventful first-pass successes.
            guard !ok || number > 1 || self.watched.contains(key) else { return }
            let previous = self.prior[key]
            let switched = Self.changed(previous, requested)
            let outcome = ok ? "已保存" : (retry ? "失败，安排重试" : "失败")
            let code = details.isEmpty && !ok ? "未保存 · " + reason : details
            let http = status.map { "HTTP \($0)" } ?? "无 HTTP 响应"
            let line = "\(key) \(outcome) · \(channel) · 第 \(number) 次 · \(http) \(code)"
                + " · 计划=\(original ?? "未知") · 候选=\(candidates) · 请求=\(requested ?? "未知")"
                + " · 最后=\(last ?? "未知") · 偏离计划=\(Self.changed(original, requested))"
                + " · 上次请求=\(previous ?? "未知") · 换线=\(switched)"
            self.append(line, key: key, host: requested)
        }
    }

    private static func changed(_ old: String?, _ new: String?) -> String {
        guard let old, let new else { return "未知" }
        return old == new ? "否" : "是"
    }
}

struct DownloadDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var clear = false
    @State private var loading = true

    private func reload(clear: Bool = false) async {
        loading = true
        lines = await DownloadDiagnostics.shared.snapshot(clear: clear)
        loading = false
    }

    var body: some View {
        let visible = lines
        NavigationStack {
            List {
                Section {
                    Text(DiagnosticBuild.header).font(.footnote)
                    Button("刷新记录") { Task { await reload() } }.disabled(loading)
                    if !lines.isEmpty {
                        ShareLink(item: DiagnosticBuild.header + " · 下载诊断 · 新记录在前\n" + lines.joined(separator: "\n")) {
                            Label("分享日志", systemImage: "square.and.arrow.up")
                        }
                        Button("清空诊断记录", role: .destructive) { clear = true }
                    }
                } footer: {
                    Text("仅记录失败和续传等事件，# 后为页码。换线与本页上一次已记录的请求域名比较。旧包未记录的值显示未知。日志仅保存在本机，不含账号、Cookie、文件路径或完整网址。")
                }
                Section("最近 2048 条 · 新记录在前") {
                    if loading { ProgressView() }
                    else if lines.isEmpty { Text("暂无记录。请在原任务中续传后再查看。") }
                    ForEach(visible.indices, id: \.self) { i in
                        Text(visible[i]).font(.caption.monospacedDigit()).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("下载诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .task { await reload() }
            .confirmationDialog("只清空诊断日志？书架和下载进度不会改变。", isPresented: $clear) {
                Button("清空日志", role: .destructive) { Task { await reload(clear: true) } }
            }
        }
    }
}
