import SwiftUI

enum ShelfLook {
    static let teal = Color(red: 0.01, green: 0.38, blue: 0.34)
    static let paper = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.065, green: 0.081, blue: 0.08, alpha: 1)
            : UIColor(red: 0.986, green: 0.977, blue: 0.958, alpha: 1)
    })
    static let accent = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.41, green: 0.88, blue: 0.79, alpha: 1)
            : UIColor(red: 0.01, green: 0.38, blue: 0.34, alpha: 1)
    })
}

extension Book {
    var readingPage: Int? {
        guard count > 0, let value = UserDefaults.standard.object(forKey: key) as? Int else { return nil }
        return max(0, min(value, count - 1))
    }
    var hasGaps: Bool { pendingCode != nil || missing?.isEmpty == false }
    var pageLabel: String {
        if let page = readingPage { return "\(page + 1)/\(count)" }
        return "\(count) 页"
    }
}

enum ShelfFilter: String, CaseIterable {
    case all = "全部", reading = "有阅读记录", incomplete = "待补页"
    func includes(_ book: Book) -> Bool {
        switch self {
        case .all: return true
        case .reading: return book.readingPage != nil
        case .incomplete: return book.hasGaps
        }
    }
}

// Give the image an exact viewport. Neither landscape covers nor tall strips
// can change column width or distort the aspect ratio of the source.
struct ShelfCover: View {
    let book: Book
    var index = 0
    var radius: CGFloat = 12
    var body: some View {
        Color.secondary.opacity(0.09)
            .aspectRatio(0.72, contentMode: .fit)
            .overlay(alignment: .center) {
                PageView(book: book, index: index, cover: true)
            }
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.07))
            }
            .accessibilityHidden(true)
    }
}

private struct ShelfTile: View {
    let book: Book
    let covers: Namespace.ID
    let progress: String
    let open: () -> Void

    private var badge: String {
        guard book.hasGaps else { return progress }
        if let n = book.missing?.count, n > 0 { return "缺 \(n) 页" }
        return "待补页"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button(action: open) {
                ShelfCover(book: book)
                    .overlay(alignment: .topTrailing) {
                        Text(badge).font(.caption.weight(.semibold)).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .padding(.horizontal, 9).padding(.vertical, 5)
                            .foregroundStyle(.white)
                            .background(book.hasGaps ? Color(red: 0.66, green: 0.26, blue: 0.02) : .black.opacity(0.64), in: Capsule())
                            .padding(8)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .modifier(CoverSource(id: book.id, namespace: covers))
            .accessibilityLabel(book.title + "，" + badge)
            .accessibilityIdentifier("cover." + book.title)
            // Keep the title as a separate static text for VoiceOver and picker tests.
            Text(book.title)
                .font(.headline).lineLimit(2).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle()).onTapGesture(perform: open)
                .accessibilityIdentifier("book." + book.title)
                .accessibilityAction { open() }
            if book.hasGaps {
                Label("待补页 · " + progress, systemImage: "exclamationmark.circle")
                    .font(.caption.weight(.medium)).foregroundStyle(.orange)
            }
        }
    }
}

struct ShelfGrid: View {
    let books: [Book]
    let loaded: Bool
    // Refresh progress on return without assigning a new grid ID (which would reset scroll).
    let revision: Int
    let covers: Namespace.ID
    let filter: ShelfFilter
    let showAll: () -> Void
    let showMore: () -> Void
    let open: (Book) -> Void
    private let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 15, alignment: .top), count: 2)

    var body: some View {
        let visible = filter == .all ? books : books.filter(filter.includes)
        ScrollView {
            if !loaded {
                ProgressView("正在读取书架").padding(.top, 80)
            } else if visible.isEmpty {
                VStack(spacing: 14) {
                    Image(systemName: "books.vertical")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(ShelfLook.accent)
                        .frame(width: 92, height: 92)
                        .background(ShelfLook.accent.opacity(0.09), in: Circle())
                    if books.isEmpty {
                        Text("书架还是空的").font(.title2.bold())
                        Text("从文件导入 CBZ、ZIP、PDF 或图片文件夹，\n也可以在下方打开下载。")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Button("选择导入方式", action: showMore)
                            .buttonStyle(.borderedProminent).tint(ShelfLook.teal)
                    } else {
                        Text("这个分类还没有漫画").font(.headline)
                        Button("查看全部", action: showAll).buttonStyle(.bordered)
                    }
                }.multilineTextAlignment(.center).padding(.top, 72)
                    .frame(maxWidth: .infinity).accessibilityIdentifier("shelf.empty")
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                    ForEach(visible) { book in
                        ShelfTile(book: book, covers: covers, progress: book.pageLabel) { open(book) }
                    }
                }.padding(.top, 6)
            }
        }
        .safeAreaInset(edge: .bottom) { Color.clear.frame(height: 8) }
        .padding(.horizontal, 18)
        .accessibilityIdentifier("shelf.grid")
    }
}

struct ShelfDock: View {
    @ObservedObject var transfers = BackgroundDownloads.shared
    let shelf: () -> Void
    let search: () -> Void
    let download: () -> Void

    private func tab(_ title: String, _ symbol: String, _ id: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.title3.weight(.medium))
                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
            }
            .foregroundStyle(selected ? ShelfLook.accent : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 51)
            .background(selected ? ShelfLook.accent.opacity(0.12) : Color.clear, in: Capsule())
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func status(_ job: BackgroundJob) -> String {
        if job.paused { return "已暂停" }
        if transfers.planning { return "准备中" }
        if transfers.active > 0 { return "下载中" }
        if job.planComplete != false && job.sizes.count == job.pages.count { return "已接收" }
        if !job.failures.isEmpty { return "待重试" }
        return "下载任务"
    }

    @ViewBuilder private var progress: some View {
        if let job = transfers.job {
            Button(action: download) {
                VStack(spacing: 6) {
                    HStack {
                        Image(systemName: "arrow.down.circle")
                        Text(status(job)).fontWeight(.semibold)
                        Text(job.title).foregroundStyle(.secondary).lineLimit(2)
                        Spacer(minLength: 4)
                        Text(job.planComplete == false ? "已收 \(job.sizes.count) 页" : "\(job.sizes.count)/\(job.pages.count) 页")
                            .monospacedDigit().fixedSize()
                    }.font(.caption)
                    if job.planComplete != false && !job.pages.isEmpty {
                        ProgressView(value: Double(job.sizes.count), total: Double(job.pages.count))
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }.buttonStyle(.plain).accessibilityIdentifier("shelf.transfer")
        } else if transfers.busy {
            Button(action: download) {
                HStack { ProgressView(); Text("查看下载任务"); Spacer(); Image(systemName: "chevron.right") }
                    .font(.subheadline).padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }.buttonStyle(.plain)
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            progress
            HStack(spacing: 6) {
                tab("书架", "books.vertical.fill", "shelf.home", selected: true, action: shelf)
                tab("搜索", "magnifyingglass", "shelf.search", action: search)
                tab("下载", "arrow.down.circle", "shelf.download", action: download)
            }.padding(6)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.35)))
                .shadow(color: .black.opacity(0.13), radius: 14, y: 6)
        }.padding(.horizontal, 16).padding(.bottom, 6).tint(ShelfLook.accent)
    }
}

struct ShelfMore: View {
    let canExport: Bool
    @Binding var night: Bool
    let close: () -> Void
    let file: () -> Void
    let folder: () -> Void
    let catalog: () -> Void
    let export: () -> Void
    let imports: () -> Void
    let downloads: () -> Void

    private func action(_ title: String, _ icon: String, _ id: String, perform: @escaping () -> Void) -> some View {
        Button { close(); perform() } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 24)
                Text(title).font(.body.weight(.medium))
                Spacer(minLength: 0)
            }.padding(.horizontal, 16).frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier(id)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.2).ignoresSafeArea().onTapGesture(perform: close)
                .accessibilityHidden(true)
            ScrollView {
                VStack(spacing: 0) {
                    action("导入文件", "doc.badge.plus", "import.file", perform: file)
                    action("导入图片文件夹", "folder.badge.plus", "import.folder", perform: folder)
                    action("从链接导入", "link", "shelf.link", perform: catalog)
                    Divider()
                    action("导出漫画", "square.and.arrow.up", "shelf.export", perform: export)
                        .disabled(!canExport).opacity(canExport ? 1 : 0.42)
                    Divider()
                    action("导入诊断", "doc.text.magnifyingglass", "import.diagnostics", perform: imports)
                    action("下载诊断", "arrow.down.doc", "download.diagnostics", perform: downloads)
                    Divider()
                    action(night ? "关闭夜间模式" : "夜间模式", night ? "sun.max" : "moon", "shelf.night") { night.toggle() }
                }.padding(.vertical, 6)
            }
            .frame(maxWidth: 264, maxHeight: 355)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.13), radius: 20, y: 5)
            .padding(.top, 56).padding(.horizontal, 14).padding(.bottom, 8)
            .accessibilityAction(.escape) { close() }
        }
    }
}

struct ExportOptions: View {
    let book: Book
    let export: (Book, Home.ExportFormat) -> Void
    var body: some View {
        Button("导出漫画 CBZ") { export(book, .cbz) }
        Button("导出原图 ZIP") { export(book, .zip) }
        Button("导出 PDF") { export(book, .pdf) }
    }
}

struct ExportBookList: View {
    let books: [Book]
    let export: (Book, Home.ExportFormat) -> Void
    @State private var selected: Book?
    var body: some View {
        List(books) { book in
            Button { selected = book } label: {
                HStack(spacing: 14) {
                    ShelfCover(book: book, radius: 5).frame(width: 44)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(book.title).font(.headline).lineLimit(2)
                        Text(book.pageLabel).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("export." + book.title)
        }
        .toolbar(.visible, for: .navigationBar)
        .navigationTitle("选择要导出的漫画").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("选择导出格式", isPresented: Binding(
            get: { selected != nil }, set: { if !$0 { selected = nil } }
        ), titleVisibility: .visible, presenting: selected) { book in
            ExportOptions(book: book, export: export)
        } message: { book in Text(book.title).lineLimit(2) }
    }
}
