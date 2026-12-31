import SwiftUI
import UIKit

// Only retain a short, shareable event history. Never persist a URL, file name,
// book title, error userInfo or a provider's localized error description.
@MainActor
final class PickerDiagnostics: ObservableObject {
    private static let key = "import.diagnostics.events.v1"
    private static let limit = 120
    @Published private(set) var lines: [String]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        lines = Array((defaults.stringArray(forKey: Self.key) ?? []).suffix(Self.limit))
    }

    func record(_ id: UUID, _ event: String) {
        let time = Date().formatted(date: .abbreviated, time: .standard)
        let line = "[\(time)] \(id.uuidString.prefix(8))  \(event)"
        lines = Array((lines + [line]).suffix(Self.limit))
        defaults.set(lines, forKey: Self.key)
    }

    func clear() {
        lines = []
        defaults.removeObject(forKey: Self.key)
    }

    var report: String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "Pocket JM \(version) (\(build)) · iOS \(UIDevice.current.systemVersion) · 导入诊断\n"
            + lines.joined(separator: "\n")
    }

    // The importer appends provider errors after a colon. Keep its own reason,
    // but never the potentially identifying provider suffix.
    static func reason(_ error: Error) -> String {
        if let issue = error as? Issue {
            return String(issue.message.prefix { !"：:\n\r".contains($0) })
        }
        let ns = error as NSError
        switch ns.domain {
        case NSCocoaErrorDomain:
            switch ns.code {
            case NSFileReadNoPermissionError: return "没有文件读取权限 (Cocoa \(ns.code))"
            case NSFileReadNoSuchFileError: return "文件不存在 (Cocoa \(ns.code))"
            case NSFileWriteOutOfSpaceError: return "存储空间不足 (Cocoa \(ns.code))"
            default: return "文件访问或数据校验失败 (Cocoa \(ns.code))"
            }
        case NSURLErrorDomain: return "文件传输失败 (URL \(ns.code))"
        case NSPOSIXErrorDomain: return "文件系统错误 (POSIX \(ns.code))"
        default: return "读取或解析失败 (\(String(describing: type(of: error))) \(ns.code))"
        }
    }
}

struct PickerDiagnosticsView: View {
    @ObservedObject var diagnostics: PickerDiagnostics
    @Binding var copyFiles: Bool
    @Binding var compatibility: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let lines = diagnostics.lines
        NavigationStack {
            List {
                Section {
                    Toggle("复制后导入", isOn: $copyFiles)
                        .accessibilityIdentifier("import.copy")
                    Toggle("兼容其他文件类型", isOn: $compatibility)
                        .accessibilityIdentifier("import.compatibility")
                } header: {
                    Text("下次选择文件时生效")
                } footer: {
                    Text("默认由系统复制，需额外临时空间。关闭后原地读取。ZIP 或 CBZ 显示为灰色时可开启兼容选项，导入时仍会校验文件。图片文件夹始终原地读取。")
                }
                Section {
                    if diagnostics.lines.isEmpty {
                        Text("暂无记录。请尝试导入后再查看。").foregroundStyle(.secondary)
                    } else {
                        ShareLink(item: diagnostics.report) {
                            Label("分享日志", systemImage: "square.and.arrow.up")
                        }.accessibilityIdentifier("import.shareLog")
                        Button("清空日志", role: .destructive) { diagnostics.clear() }
                        ForEach(Array(lines.indices.reversed()), id: \.self) { index in
                            Text(lines[index]).font(.caption.monospacedDigit()).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("最近 120 条 · 新记录在前")
                } footer: {
                    Text("同一操作使用相同编号。仅在本机记录，不保存文件名或路径。系统未将文件交给本应用时，无法记录外部分享。")
                }
            }
            .navigationTitle("导入诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("import.closeLog")
                }
            }
        }
    }
}
