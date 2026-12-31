import SwiftUI

struct ReaderTopBar: View {
    let title: String
    let back: () -> Void
    let translate: () -> Void
    let settings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: back) {
                Image(systemName: "chevron.left").frame(width: 44, height: 44)
            }.accessibilityLabel("返回详情").accessibilityIdentifier("reader.back")
            Text(title).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Menu {
                if #available(iOS 18.0, *) {
                    Button(action: translate) { Label("翻译当前页", systemImage: "character.bubble") }
                }
                Button(action: settings) { Label("阅读设置", systemImage: "gearshape") }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
            }.accessibilityLabel("更多").accessibilityIdentifier("reader.more")
        }
        .font(.title3.weight(.medium)).foregroundStyle(.primary)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.regularMaterial)
    }
}

struct ReaderBottomBar: View {
    let current: Int
    let count: Int
    let go: (Int) -> Void
    let directory: () -> Void
    let settings: () -> Void

    private func step(_ delta: Int) -> some View {
        let page = current + delta
        return Button { go(page) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.headline).frame(width: 44, height: 44)
        }
        .accessibilityLabel(delta < 0 ? "上一页" : "下一页")
        .accessibilityIdentifier(delta < 0 ? "reader.previous" : "reader.next")
        .disabled(!(0..<count).contains(page))
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                step(-1)
                if count > 1 {
                    Slider(value: Binding(
                        get: { Double(current) },
                        set: { if current != Int($0) { go(Int($0)) } }
                    ), in: 0...Double(count - 1), step: 1)
                        .accessibilityLabel("阅读进度").accessibilityIdentifier("reader.slider")
                } else { Spacer() }
                Text("\(current + 1) / \(count)").font(.subheadline.monospacedDigit())
                    .fixedSize().accessibilityIdentifier("reader.page")
                step(1)
            }
            Divider().padding(.horizontal, 16)
            HStack(spacing: 0) {
                Button(action: directory) {
                    Label("目录", systemImage: "list.bullet")
                        .frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
                }.accessibilityIdentifier("reader.directory")
                Divider().frame(height: 22)
                Button(action: settings) {
                    Label("设置", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
                }.accessibilityIdentifier("reader.settings")
            }.font(.subheadline.weight(.semibold))
        }
        .tint(ShelfLook.accent).padding(.horizontal, 8).padding(.vertical, 6)
        .background(.regularMaterial)
    }
}

struct ReaderDirectory: View {
    let book: Book
    let current: Int
    let go: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 75, maximum: 112), spacing: 10)], spacing: 16) {
                        ForEach(0..<book.count, id: \.self) { index in
                            PageThumbnail(book: book, index: index, selected: index == current) { target in
                                dismiss()
                                go(target)
                            }.id(index)
                        }
                    }.padding(16)
                }.onAppear { proxy.scrollTo(current, anchor: .center) }
            }
            .background(ShelfLook.paper.ignoresSafeArea())
            .navigationTitle("目录 · 共 \(book.count) 页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

struct ReaderOpening: View {
    let back: () -> Void
    var body: some View {
        ZStack {
            ShelfLook.paper.ignoresSafeArea()
            ProgressView("正在打开漫画").tint(ShelfLook.accent).accessibilityIdentifier("reader.loading")
        }.overlay(alignment: .topLeading) {
            Button(action: back) {
                Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
            }.accessibilityLabel("关闭").accessibilityIdentifier("reader.cancel")
                .padding(.horizontal, 16).padding(.top, 6)
        }
    }
}

// A successful measurement stays available on tap, without covering the page.
// Failures and the stop action never depend on the disclosure being expanded.
struct ProgressGlass: View {
    @ObservedObject var info: RenderProgress
    let page: Int
    let controlsVisible: Bool
    let stop: () -> Void
    @State private var expanded = false

    var body: some View {
        let finished = !info.busy && info.output != nil
        if page == info.page && !info.text.isEmpty && (!finished || controlsVisible) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    if info.busy { ProgressView().tint(.white) }
                    if info.busy || finished {
                        Button { expanded.toggle() } label: {
                            HStack(spacing: 6) {
                                Text(info.busy ? info.text : "第 \(page + 1) 页 · 查看耗时")
                                    .lineLimit(2).multilineTextAlignment(.leading)
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            }.frame(minHeight: 44)
                        }.buttonStyle(.plain).accessibilityIdentifier("reader.timing")
                    } else {
                        Text(info.text).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("reader.processingError")
                    }
                    Spacer(minLength: 0)
                    Button(info.busy ? "停止" : "关闭", action: stop)
                        .buttonStyle(.bordered).fixedSize()
                        .accessibilityIdentifier(info.busy ? "reader.stop" : "reader.dismissTiming")
                }
                if expanded && info.busy {
                    HStack { Text("已用时"); Text(info.began, style: .timer).monospacedDigit() }
                } else if expanded && finished {
                    Text(info.text).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("reader.timingDetails")
                }
                if !info.summary.isEmpty && (expanded || info.busy) {
                    Text(info.summary).foregroundStyle(.mint)
                }
                if info.busy { ProgressView(value: info.value).tint(.mint) }
            }
            .font(.footnote.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(.black.opacity(0.69), in: RoundedRectangle(cornerRadius: 18))
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
            .padding(.horizontal, 14).padding(.bottom, 8)
        }
    }
}
