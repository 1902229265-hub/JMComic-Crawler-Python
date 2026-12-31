import SwiftUI

enum ShelfRoute: Hashable {
    case export
    case detail(UUID)
    case read(UUID, Int?)
}

struct PageThumbnail: View {
    let book: Book
    let index: Int
    let selected: Bool
    let jump: (Int) -> Void

    var body: some View {
        let missing = book.missing?.contains(index) == true
        Button { jump(index) } label: {
            VStack(spacing: 6) {
                ShelfCover(book: book, index: index, radius: 6)
                    .padding(3)
                    .overlay {
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(selected ? ShelfLook.accent : Color.clear, lineWidth: 2)
                    }
                Text(missing ? "\(index + 1) · 缺" : "\(index + 1)")
                    .font(.caption.weight(selected ? .bold : .medium)).monospacedDigit()
                    .foregroundStyle(missing ? Color.orange : (selected ? ShelfLook.accent : Color.primary))
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("第 \(index + 1) 页" + (missing ? "，待补页" : ""))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("page.select.\(index + 1)")
    }
}

struct BookDetail: View {
    let book: Book
    let read: (Int?) -> Void
    let export: (Book, Home.ExportFormat) -> Void
    let remove: () -> Void
    let resume: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var transfers = BackgroundDownloads.shared
    @State private var lastPage: Int?

    private var page: Int { lastPage ?? 0 }
    private var header: some View {
        HStack {
            Button { ReadingMotion.navigate(reduced: reduceMotion) { dismiss() } } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }
            .accessibilityLabel("返回书架").accessibilityIdentifier("detail.back")
            Spacer()
            Menu {
                Button(role: .destructive, action: remove) {
                    Label("删除本机副本", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }.accessibilityLabel("更多").accessibilityIdentifier("detail.more")
        }
        .foregroundStyle(.primary).font(.headline).padding(.horizontal, 16).padding(.top, 6)
    }

    private var hero: some View {
        Color.secondary.opacity(0.09)
            .overlay {
                PageView(book: book, index: 0, cover: true)
            }.clipped()
            .overlay {
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.60),
                    .init(color: ShelfLook.paper.opacity(0.32), location: 0.80),
                    .init(color: ShelfLook.paper, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(book.title).font(.largeTitle.bold()).lineLimit(2)
                .truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("detail.title")
            HStack(spacing: 16) {
                if book.hasGaps {
                    Label("待补页", systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                } else if lastPage != nil {
                    Text("阅读中").foregroundStyle(ShelfLook.accent)
                }
                Text("共 \(book.count) 页").foregroundStyle(.secondary)
            }.font(.subheadline.weight(.medium))
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var actions: some View {
        VStack(spacing: 12) {
            Button { read(nil) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "book")
                    Text(lastPage == nil ? "开始阅读" : "继续阅读")
                    Spacer()
                    if lastPage != nil {
                        Text("第 \(page + 1) 页").font(.subheadline.weight(.medium)).monospacedDigit()
                    }
                }
                .font(.title3.bold()).foregroundStyle(.white)
                .padding(.horizontal, 18).frame(minHeight: 60)
                .background(ShelfLook.teal, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain).disabled(book.count == 0).accessibilityIdentifier("detail.read")
            HStack(spacing: 0) {
                Button {
                    UserDefaults.standard.removeObject(forKey: book.key)
                    read(nil)
                } label: {
                    Label("从头阅读", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }.disabled(book.count == 0).accessibilityIdentifier("detail.restart")
                Divider().frame(height: 22)
                Menu {
                    ExportOptions(book: book, export: export)
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity, minHeight: 48)
                }.accessibilityIdentifier("detail.export")
            }.foregroundStyle(.primary).font(.subheadline.weight(.medium))
        }
    }

    private var gaps: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(book.warning ?? "有页面尚未下载", systemImage: "exclamationmark.circle")
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
            if let code = book.pendingCode {
                Button("补下载 · " + code) { resume(code) }
                    .buttonStyle(.bordered)
                    .disabled(transfers.job != nil || transfers.busy)
                    .accessibilityIdentifier("detail.repair")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
        .accessibilityIdentifier("detail.gaps")
    }

    private var pages: some View {
        VStack(spacing: 14) {
            HStack {
                Text("选页").font(.title2.bold())
                Spacer()
                Text("\(page + 1) / \(book.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(0..<book.count, id: \.self) { index in
                            PageThumbnail(book: book, index: index, selected: page == index) { read($0) }
                                .frame(width: 82).id(index)
                        }
                    }
                }
                .onAppear { proxy.scrollTo(page, anchor: .center) }
                .onChange(of: page) { proxy.scrollTo($0, anchor: .center) }
            }
        }
    }

    var body: some View {
        GeometryReader { bounds in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    hero.frame(height: max(210, min(bounds.size.width * 1.18, bounds.size.height * 0.56)))
                    VStack(alignment: .leading, spacing: 20) {
                        summary
                        actions
                        if book.hasGaps { gaps }
                        Divider()
                        if book.count > 0 { pages }
                    }.padding(.horizontal, 20).padding(.bottom, 32)
                }
            }.ignoresSafeArea(edges: .top)
        }
        .background(ShelfLook.paper.ignoresSafeArea())
        .overlay(alignment: .top) { header }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear { lastPage = book.readingPage }
    }
}
