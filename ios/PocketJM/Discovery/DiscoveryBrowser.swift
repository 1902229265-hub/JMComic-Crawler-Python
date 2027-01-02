#if canImport(UIKit)
  import SwiftUI
  import UIKit

  struct DiscoveryGate: View {
    let select: (DiscoveryAction) -> Void
    @State private var address = ""
    @State private var media = ""
    @State private var adult = false
    @State private var authorized = false
    @State private var message = ""
    @State private var context: DiscoveryContext?
    @Environment(\.scenePhase) private var phase

    var body: some View {
      Group {
        if let context {
          DiscoveryBrowser(context: context)
            .environmentObject(context)
        } else {
          Form {
            #if targetEnvironment(simulator)
              if ProcessInfo.processInfo.arguments.contains("--discovery-control") {
                Button("模拟器离线样例") {
                  do {
                    context = DiscoveryContext(try DiscoverySimulator.service(), select: select)
                  } catch { message = error.localizedDescription }
                }.accessibilityIdentifier("discovery.control")
              }
            #endif
            Section("仅限有权访问的成年人") {
              Text("仅用于站方明确许可第三方客户端列出作品、预览封面和查询详情的目录。开源库的许可不等同于站方授权。未获许可请勿连接。")
              Toggle("已满 18 岁并达到当地规定年龄", isOn: $adult)
              Toggle("已获得站方对上述用途的明确许可", isOn: $authorized)
            }
            Section("JM 网页端 · 仅本次会话") {
              TextField("授权目录 HTTPS 根地址", text: $address)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
              TextField("已授权的封面 HTTPS 根地址（默认同站）", text: $media)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
              Text("不登录、不保存搜索词。封面默认隐藏。仅访问指定域名，不自动换站。")
                .font(.footnote)
              Button("进入发现") {
                do {
                  let source = try JMWeb(
                    address: address, covers: media, adult: adult, authorized: authorized)
                  context = DiscoveryContext(DiscoveryService(source: source), select: select)
                } catch { message = error.localizedDescription }
              }.accessibilityIdentifier("discovery.enter").disabled(
                !adult || !authorized || address.isEmpty)
            }
            Section {
              Button("清除发现缓存") {
                Task {
                  do {
                    try await DiscoveryStore(stats: DiscoveryStats()).clear()
                    message = "发现缓存已清除，书架不受影响。"
                  } catch { message = "未能清除发现缓存。" }
                }
              }
              if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            }
          }
        }
      }
      .navigationTitle("JM 发现 · 实验")
      .navigationBarTitleDisplayMode(.inline)
      .privacySensitive()
      .onChange(of: phase) {
        if $0 == .background {
          context = nil
          adult = false
          authorized = false
        }
      }
    }
  }

  private struct DiscoveryBrowser: View {
    @ObservedObject var context: DiscoveryContext
    @ObservedObject private var manager = BackgroundDownloads.shared
    @State private var query = ""
    @State private var log = ""
    @State private var reload = 0
    @Environment(\.scenePhase) private var phase
    private var busy: Bool { manager.busy || manager.job != nil }
    var body: some View {
      List {
        Section {
          TextField("搜索作品（不记录历史）", text: $query)
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .accessibilityIdentifier("discovery.search")
          Toggle("本次显示成人封面", isOn: $context.reveal)
          if busy { Text("下载任务优先，发现网络并发已限制为 1。").font(.footnote) }
        }
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          DiscoveryRows(feed: .latest, compact: true)
          Section("浏览") {
            NavigationLink("分类、标签与专题") { DiscoveryCategories().environmentObject(context) }
          }
          ForEach([DiscoveryFeed.popular(.all), .popular(.week), .popular(.month)], id: \.self) {
            feed in
            DiscoveryRows(feed: feed, compact: true)
          }
        } else {
          DiscoveryRows(feed: .search(query, tag: false)).id(query)
        }
        Section("本次发现诊断") {
          Button("查看性能记录") { log = context.service.stats.report() }
          if !log.isEmpty {
            Text(log).font(.caption.monospacedDigit())
            ShareLink(item: log) { Text("分享性能记录") }
          }
        }
      }
      .task(id: reload) { await context.reload() }
      .onReceive(NotificationCenter.default.publisher(for: .pocketDownloadCommitted)) { _ in
        reload += 1
      }
      .task(id: busy) { await context.observe(manager) }
      .onReceive(
        NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)
      ) { _ in
        Task { await context.service.pressure() }
      }
      .task(id: phase) {
        guard phase == .active else { return }
        while !Task.isCancelled {
          let t = DiscoveryStats.now
          do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
          context.service.stats.time("main.wakeDelay", since: min(DiscoveryStats.now, t + 0.1))
        }
      }
    }
  }

  private struct DiscoveryCategories: View {
    @EnvironmentObject private var context: DiscoveryContext
    var body: some View {
      List {
        Section("常用分类 · 固定筛选") {
          ForEach(["doujin", "single", "short", "hanman", "meiman", "another"], id: \.self) {
            code in
            let title =
              [
                "doujin": "同人", "single": "单本", "short": "短篇", "hanman": "韩漫", "meiman": "美漫",
                "another": "其他",
              ][code] ?? code
            NavigationLink(title) {
              DiscoveryList(feed: .category(code, nil)).environmentObject(context)
            }
          }
        }
        Section("连载更新") {
          ForEach(0...7, id: \.self) { day in
            NavigationLink(["已完结", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日"][day]) {
              DiscoveryList(feed: .series(day)).environmentObject(context)
            }
          }
        }
        DiscoveryRows(feed: .hotTags)
        DiscoveryRows(feed: .issues)
      }.navigationTitle("分类与专题")
    }
  }

  private struct DiscoveryList: View {
    let feed: DiscoveryFeed
    var body: some View { List { DiscoveryRows(feed: feed) }.navigationTitle(feed.title) }
  }

  private struct DiscoveryRows: View {
    let feed: DiscoveryFeed
    var compact = false
    @EnvironmentObject private var context: DiscoveryContext
    @State private var cursor = DiscoveryCursor()
    @State private var error = ""
    @State private var request = 0
    @State private var target = 1
    @State private var loading = false
    @State private var done = false
    @State private var ticket = UUID()
    private var rows: [DiscoveryItem] {
      compact ? Array(cursor.value.items.prefix(4)) : cursor.value.items
    }
    private func start(_ n: Int) {
      guard !loading else { return }
      target = n
      request += 1
      done = false
    }
    private func load() async {
      guard !done else { return }
      let token = UUID()
      let page = target
      let service = context.service
      ticket = token
      loading = true
      error = ""
      defer { if ticket == token { loading = false } }
      do {
        if feed.isSearch { try await DiscoveryService.debounceSearch() }
        if let cached = await service.cached(feed, page: page) {
          try Task.checkCancellation()
          guard ticket == token else { return }
          var preview = cursor
          try preview.apply(cached, number: page)
          if page == 1 {
            cursor = preview
            if !cached.items.isEmpty { context.mark("first.cached") }
          }
        }
        if compact && feed != .latest { try await Task.sleep(nanoseconds: 550_000_000) }
        try Task.checkCancellation()
        let received = try await service.refresh(
          feed, page: page, rank: compact && feed != .latest ? 1 : 4)
        try Task.checkCancellation()
        guard ticket == token else { return }
        try cursor.apply(received, number: page)
        if !received.items.isEmpty { context.mark("first.network") }
        done = true
      } catch {
        guard !Task.isCancelled, ticket == token else { return }
        if let e = error as? DiscoveryError, !e.canUseStale && page == 1 {
          cursor = DiscoveryCursor()
        }
        if page > 1, (error as? DiscoveryError)?.canUseStale == true,
          let cached = await service.cached(feed, page: page), ticket == token, !Task.isCancelled,
          (try? cursor.apply(cached, number: page)) != nil
        {
          self.error = "离线，已使用缓存页。"
          done = true
        } else {
          self.error = error.localizedDescription + (page == 1 && !rows.isEmpty ? " 正显示缓存。" : "")
        }
      }
    }
    var body: some View {
      Section {
        ForEach(rows) { item in
          NavigationLink {
            DiscoveryDetail(item: item).environmentObject(context)
          } label: {
            HStack {
              DiscoveryArt(item: item).frame(width: 62, height: 82)
              VStack(alignment: .leading, spacing: 5) {
                Text(item.title).lineLimit(2)
                Text(item.authors.isEmpty ? "JM \(item.id)" : item.authors.joined(separator: "、"))
                  .font(.caption).foregroundStyle(.secondary)
                if context.books[item.id] != nil {
                  Text("已在书架").font(.caption)
                } else if context.downloadCode == item.id {
                  Text("下载任务中").font(.caption)
                }
              }
            }
          }.accessibilityIdentifier("discovery.result")
        }
        ForEach(cursor.value.choices, id: \.self) { choice in
          if feed == .hotTags {
            NavigationLink(choice.title) {
              DiscoveryList(feed: .search(choice.title, tag: true)).environmentObject(context)
            }
          } else {
            DisclosureGroup(choice.title + " " + (choice.date ?? "")) {
              ForEach(cursor.value.types, id: \.self) { kind in
                NavigationLink(kind.title) {
                  DiscoveryList(feed: .weekly(choice.id, kind.id)).environmentObject(context)
                }
              }
            }
          }
        }
        if loading { ProgressView("加载中") }
        if !error.isEmpty {
          Text(error).foregroundStyle(.secondary)
          if !done { Button("重试") { start(target) }.disabled(loading) }
        }
        if done && rows.isEmpty && cursor.value.choices.isEmpty { Text("没有结果") }
        if compact && !rows.isEmpty {
          NavigationLink("查看全部") { DiscoveryList(feed: feed).environmentObject(context) }
        } else if let next = cursor.value.next, !loading, done {
          Button("下一页") { start(next) }
        }
      } header: {
        Text(feed.title).task { if request == 0 { await load() } }
      } footer: {
        if request > 0 { Color.clear.frame(height: 1).task(id: request) { await load() } }
      }
    }
  }

  private struct DiscoveryArt: View {
    let item: DiscoveryItem
    var large = false
    @EnvironmentObject private var context: DiscoveryContext
    @State private var image: DiscoveryBitmap?
    @State private var failure = false
    @State private var attempt = 0
    var body: some View {
      ZStack {
        Color.secondary.opacity(0.08)
        if !context.reveal {
          Image(systemName: "eye.slash")
        } else if let image {
          Image(decorative: image.image, scale: 1).resizable().scaledToFit()
        } else if failure {
          Button("重试封面") { attempt += 1 }.buttonStyle(.borderless).font(.caption)
        } else {
          ProgressView()
        }
      }.clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: "\(item.id)-\(attempt)-\(context.reveal)-\(large)") {
          image = nil
          failure = false
          guard context.reveal else { return }
          guard let url = large ? item.preview : item.thumbnail else {
            failure = true
            return
          }
          do {
            let service = context.service
            let loaded = try await service.pixels.load(url, large: large, service: service)
            try Task.checkCancellation()
            image = loaded
            context.mark(large ? "first.preview" : "first.cover")
          } catch {
            if !Task.isCancelled {
              failure = true
              context.service.stats.add("cover.failure")
            }
          }
        }.onDisappear { image = nil }
    }
  }

  private struct DiscoveryDetail: View {
    let item: DiscoveryItem
    @EnvironmentObject private var context: DiscoveryContext
    @State private var detail: DiscoveryItem?
    @State private var message = ""
    @State private var preview = false
    @Environment(\.scenePhase) private var phase
    @State private var attempt = 0
    @State private var busy = true
    private var record: DiscoveryItem { detail ?? item }
    var body: some View {
      List {
        Section {
          if context.reveal {
            Button {
              preview = true
            } label: {
              DiscoveryArt(item: item).frame(height: 200)
            }
          } else {
            Toggle("本次显示成人封面", isOn: $context.reveal)
          }
          Text(record.title).font(.headline)
          Text("JM \(item.id)").foregroundStyle(.secondary)
          if !record.authors.isEmpty { Text(record.authors.joined(separator: "、")) }
          if let pages = record.pages { Text("\(pages) 页") }
          if let d = record.published { Text("上架日期 \(d)") }
          if let d = record.updated { Text("更新日期 \(d)") }
          if let c = item.category { Text(c) }
          if let episode = item.episode { Text(episode) }
          if busy { ProgressView() }
          if !message.isEmpty {
            Text(message)
            Button("重试详情") { attempt += 1 }
          }
        }
        Section {
          if let book = context.books[item.id] {
            Button("继续阅读") { context.select(.read(book.id)) }
            if let code = book.pendingCode {
              Button("补下载") { context.select(.repair(code)) }.disabled(context.blocked)
            }
          } else if context.blocked {
            Button(context.downloadCode == item.id ? "查看已有下载任务" : "下载器忙，查看任务") {
              context.select(.progress)
            }
          } else {
            Button("前往编号下载") { context.select(.download(item.id)) }
              .accessibilityIdentifier("discovery.download")
              .disabled(!context.known || detail == nil || !message.isEmpty)
            Text("只在编号下载中确认后获取正文。旧版未记录来源编号的本地书无法自动匹配。").font(.footnote)
          }
        }
        ForEach(record.tags.isEmpty ? item.tags : record.tags, id: \.self) { tag in
          NavigationLink(tag) {
            DiscoveryList(feed: .search(tag, tag: true)).environmentObject(context)
          }
        }
      }.navigationTitle("作品详情")
        .sheet(isPresented: $preview) {
          DiscoveryArt(item: item, large: true).environmentObject(context)
            .padding().presentationDragIndicator(.visible).privacySensitive()
            .overlay { if phase != .active { Color.black.ignoresSafeArea() } }
        }
        .task(id: attempt) {
          busy = true
          message = ""
          let feed = DiscoveryFeed.detail(item.id)
          if let cached = await context.service.cached(feed), !Task.isCancelled {
            detail = cached.items.first
          }
          do {
            let page = try await context.service.refresh(feed, rank: 5)
            try Task.checkCancellation()
            detail = page.items.first
          } catch {
            if !Task.isCancelled {
              if (error as? DiscoveryError)?.canUseStale != true { detail = nil }
              message = error.localizedDescription
            }
          }
          if !Task.isCancelled { busy = false }
        }
    }
  }
#endif
