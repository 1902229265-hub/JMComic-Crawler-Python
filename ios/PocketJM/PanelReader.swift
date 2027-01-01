import SwiftUI
import UIKit

// Synchronous isolation is intentional. No await inside this method or the
// existing paint job, so the two model calls can never overlap.
extension Painter {
    func panelViews(_ engine: PJPanelDetector, request: PJPanelRequest,
                    source: URL, deadline: TimeInterval) -> [CGRect] {
        autoreleasepool {
            guard !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline,
                  let page = PageAI.thumbnail(source, limit: 2950),
                  page.size.width <= page.size.height, !Task.isCancelled else { return [] }
            let start = ProcessInfo.processInfo.systemUptime
            defer {
                request.detectMS = max(0,(ProcessInfo.processInfo.systemUptime-start)*1000-request.layoutMS)
            }
            return engine.windows(image: page, request: request, deadline: deadline).map(\.cgRectValue)
        }
    }
}

private struct OrderedPage {
    var boxes: [CGRect] = []
    var rows: [CGRect]?
    var vote = 0

    func windows(_ verdict: Int) -> [CGRect] {
        guard let rows else { return boxes }
        return verdict == 2 ? boxes : (verdict == 1 ? rows : [])
    }
}

// Five fixed interior positions per edition. Persist only votes, never images.
// A failed, single-image or inconclusive page casts no vote.
private struct PanelSurvey {
    let key: String
    let positions: [Int]
    var votes: [String:Int]

    init(_ book: Book) {
        let key = "reader.panel.vote25.\(book.id.uuidString).\(book.count).\(book.missing?.count ?? 0)"
        self.key = key
        let n = max(0,book.count-2)
        let limit = min(5,n)
        var selected = [Int]()
        for slot in 0..<limit {
            let index = 1 + ((2*slot+1)*n)/(2*limit)
            if book.missing?.contains(index) != true { selected.append(index) }
        }
        positions = selected
        votes = UserDefaults.standard.dictionary(forKey:key) as? [String:Int] ?? [:]
    }

    var verdict: Int {
        guard votes.count == positions.count else { return 0 }
        let columns = votes.values.filter { $0 == 2 }.count
        let ordinary = votes.values.filter { $0 == 1 }.count
        guard columns+ordinary >= 2 else { return 0 }
        return columns == ordinary ? 0 : (columns > ordinary ? 2 : 1)
    }

    mutating func record(_ index: Int, vote: Int) {
        guard positions.contains(index), votes[String(index)] == nil else { return }
        votes[String(index)] = vote
        UserDefaults.standard.set(votes,forKey:key)
    }
}

@MainActor
private final class PanelSession: ObservableObject {
    @Published private var coordinates: [Int:OrderedPage] = [:]
    private var detector: PJPanelDetector?
    private var task: Task<Void, Never>?
    private var surveyTask: Task<Void, Never>?
    private var running: Int?
    private var generation = 0
    private var next: [(Int, URL)] = []
    private var survey: PanelSurvey?
    private var visible = -1
    private var locked = 0
    private var order = 0
    private var left = false

    func windows(on page: Int) -> [CGRect] {
        let verdict = page == visible ? locked : (survey?.verdict ?? 0)
        return coordinates[page]?.windows(verdict) ?? []
    }

    func pause(release: Bool = false) {
        generation += 1
        next.removeAll()
        task?.cancel()
        surveyTask?.cancel()
        task = nil
        surveyTask = nil
        running = nil
        if release { detector = nil }
    }

    func focus(_ book: Book, page: Int, active: Bool, mode: Int, ltr: Bool, queue: Ahead) {
        guard active else { pause(release: true); return }
        if survey == nil { survey = PanelSurvey(book) }
        if visible != page {
            visible = page
            locked = survey?.verdict ?? 0
        }
        if order != mode || left != ltr {
            pause()
            coordinates.removeAll()
            order = mode
            left = ltr
        }
        coordinates = coordinates.filter { abs($0.key - page) <= 1 }
        var plan: [(Int, URL)] = []
        for i in [page, page + 1] where i < book.count && coordinates[i] == nil {
            if book.missing?.contains(i) == true {
                coordinates[i] = OrderedPage()
            } else {
                plan.append((i, book.page(i)))
            }
        }
        if let running, plan.first?.0 == running {
            next = Array(plan.dropFirst())
            return
        }
        pause()
        next = plan
        start(book, queue)
    }

    private func read(_ index: Int, source: URL, queue: Ahead, sample: Bool) async -> OrderedPage? {
        let engine = detector ?? PJPanelDetector()
        detector = engine
        let request = PJPanelRequest()
        request.orderMode = Int32(order)
        request.leftFirst = left
        let begin = ProcessInfo.processInfo.systemUptime
        let deadline = begin + 3
        let result = await withTaskCancellationHandler(operation: {
            await Painter.shared.panelViews(engine, request: request, source: source, deadline: deadline)
        }, onCancel: { request.cancel() })
        let end = ProcessInfo.processInfo.systemUptime
        guard !Task.isCancelled else { return nil }
        let timeout = end >= deadline
        let elapsed = (end-begin)*1000
        let line = "panel p=\(index+1) sample=\(sample) mode=\(order) kind=\(request.layoutKind) book=\(survey?.verdict ?? 0) timeout=\(timeout)" +
            String(format:" detectMs=%.2f layoutMs=%.2f totalMs=%.2f",request.detectMS,request.layoutMS,elapsed)
        await queue.displayLog(line)
        if timeout { return OrderedPage() }
        return OrderedPage(boxes: result, rows: request.rowViews?.map(\.cgRectValue),
                           vote: request.bodyPage ? Int(request.layoutKind) : 0)
    }

    private func start(_ book: Book, _ queue: Ahead) {
        guard !next.isEmpty else { scheduleSurvey(book, queue); return }
        let (index, source) = next.removeFirst()
        let ticket = generation
        running = index
        task = Task { [weak self] in
            guard let self, let result = await self.read(index, source: source, queue: queue, sample: false),
                  !Task.isCancelled, self.generation == ticket else { return }
            self.running = nil
            self.task = nil
            self.coordinates[index] = result
            if self.order == 0 { self.survey?.record(index, vote: result.vote) }
            self.start(book, queue)
        }
    }

    private func scheduleSurvey(_ book: Book, _ queue: Ahead) {
        guard order == 0, let survey, survey.votes.count < survey.positions.count else { return }
        let ticket = generation
        surveyTask = Task(priority: .background) { [weak self] in
            for index in survey.positions where survey.votes[String(index)] == nil {
                // Let a new turn enqueue its painting work. Never cancel Ahead.idle's
                // internal sleep loop. Only this low-priority caller is cancelled.
                do { try await Task.sleep(nanoseconds: 450_000_000) } catch { return }
                await Task(priority: .background) { await queue.idle() }.value
                guard !Task.isCancelled, let self, self.generation == ticket,
                      self.running == nil, self.next.isEmpty else { return }
                guard let value = await self.read(index, source: book.page(index), queue: queue, sample: true),
                      !Task.isCancelled, self.generation == ticket else { return }
                self.survey?.record(index, vote: value.vote)
            }
            await queue.displayLog("panel survey verdict=\(self?.survey?.verdict ?? 0) applies=nextPage")
        }
    }
}


private struct PanelCursor {
    var page = -1
    var position: Int? = 0
    var overview = false

    func index(on current: Int, count: Int) -> Int {
        guard current == page, count > 0 else { return 0 }
        return min(position ?? (count - 1), count - 1)
    }
}

struct PanelPages: View {
    let book: Book
    let page: Int
    let scale: Int
    let paint: Bool
    let fast: Bool
    let coreML: Bool
    let noSAM: Bool
    let active: Bool
    @ObservedObject var info: RenderProgress
    let decoded: (Int) -> Void
    let leave: () -> Void
    let go: (Int) -> Void
    let toggleBars: () -> Void
    @StateObject private var session = PanelSession()
    @State private var cursor = PanelCursor()

    @AppStorage("reader.panel.order") private var mode = 0
    @AppStorage("reader.panel.leftFirst") private var leftFirst = false

    private func focus(_ index: Int) {
        session.focus(book, page: index, active: active, mode: mode, ltr: leftFirst, queue: info.queue)
    }
    private var windows: [CGRect] { session.windows(on: page) }
    private var slot: Int { cursor.index(on: page, count: windows.count) }
    private var overview: Bool { cursor.page == page && cursor.overview }
    private var window: CGRect {
        if !overview && windows.indices.contains(slot) { return windows[slot] }
        return CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    private func step(_ delta: Int) {
        let target = slot + delta
        if windows.indices.contains(target) {
            cursor = PanelCursor(page: page, position: target)
        } else if (0..<book.count).contains(page + delta) {
            // nil lands on the last panel even when the previous page is still loading.
            cursor = PanelCursor(page: page + delta, position: delta > 0 ? 0 : nil)
            go(page + delta)
        }
    }

    private func taps(width: CGFloat) -> some Gesture {
        SpatialTapGesture(count: 2).exclusively(before: SpatialTapGesture(count: 1))
            .onEnded { tap in
                switch tap {
                case .first:
                    cursor = PanelCursor(page: page, position: cursor.page == page ? cursor.position : 0,
                                         overview: !overview)
                case .second(let value):
                    let x = value.location.x / max(1, width)
                    if x < 1.0 / 3.0 { step(-1) }
                    else if x > 2.0 / 3.0 { step(1) }
                    else { toggleBars() }
                }
            }
    }

    var body: some View {
        GeometryReader { geometry in
            PageView(book: book, index: page, scale: scale, paint: paint, active: active,
                     fast: fast, coreML: coreML, noSAM: noSAM, info: info,
                     onDecoded: decoded, leave: leave, panelWindow: window)
                .id(page)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .simultaneousGesture(taps(width: geometry.size.width))
                .accessibilityIdentifier("reader.panels")
        }
        .onAppear { focus(page) }
        .onChange(of: page) { index in
            if cursor.page != index { cursor = PanelCursor(page: index) }
            focus(index)
        }
        .onChange(of: active) { _ in focus(page) }
        .onChange(of: mode) { _ in cursor = PanelCursor(page: page); focus(page) }
        .onChange(of: leftFirst) { _ in cursor = PanelCursor(page: page); focus(page) }
        .onDisappear { session.pause(release: true) }
    }
}
