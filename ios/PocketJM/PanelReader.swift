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
            return engine.windows(image: page, request: request, deadline: deadline).map(\.cgRectValue)
        }
    }
}

// Owned only by the enabled reader. No image cache or on-disk state.
// An empty array denotes a completed whole-page decision, nil denotes pending.
@MainActor
private final class PanelSession: ObservableObject {
    @Published private(set) var coordinates: [Int: [CGRect]] = [:]
    private var detector: PJPanelDetector?
    private var task: Task<Void, Never>?
    private var running: Int?
    private var generation = 0
    private var next: [(Int, URL)] = []

    func pause(release: Bool = false) {
        generation += 1
        next.removeAll()
        task?.cancel()
        task = nil
        running = nil
        if release { detector = nil }
    }

    func focus(_ book: Book, page: Int, active: Bool) {
        guard active else { pause(release: true); return }
        coordinates = coordinates.filter { abs($0.key - page) <= 1 }
        var plan: [(Int, URL)] = []
        for i in [page, page + 1] where i < book.count && coordinates[i] == nil {
            if book.missing?.contains(i) == true {
                coordinates[i] = []
            } else {
                plan.append((i, book.page(i)))
            }
        }
        // Promote an in-flight lookahead instead of cancelling it at the turn.
        if let running, plan.first?.0 == running {
            next = Array(plan.dropFirst())
            return
        }
        pause()
        next = plan
        start()
    }

    private func start() {
        guard !next.isEmpty else { return }
        let (index, source) = next.removeFirst()
        let engine = detector ?? PJPanelDetector()
        detector = engine
        let ticket = generation
        let request = PJPanelRequest()
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        running = index
        task = Task { [weak self] in
            let result = await withTaskCancellationHandler(operation: {
                await Painter.shared.panelViews(engine, request: request, source: source, deadline: deadline)
            }, onCancel: {
                request.cancel()
            })
            guard let self, !Task.isCancelled, self.generation == ticket else { return }
            self.running = nil
            self.task = nil
            // The page was visible throughout. Never zoom in late.
            self.coordinates[index] = ProcessInfo.processInfo.systemUptime < deadline ? result : []
            self.start()
        }
    }
}

// Use the same relative window on the source and on a later enhanced image.
// Clip the view, without making or persisting a second cropped bitmap.
struct PanelArtwork: View {
    let image: UIImage
    let window: CGRect
    var body: some View {
        GeometryReader { geometry in
            let size = image.size
            let fit = min(geometry.size.width / max(1, size.width * window.width),
                          geometry.size.height / max(1, size.height * window.height))
            let w = size.width * fit
            let h = size.height * fit
            Image(uiImage: image).resizable()
                .frame(width: w, height: h)
                .offset(x: -window.minX * w, y: -window.minY * h)
                .frame(width: w * window.width, height: h * window.height, alignment: .topLeading)
                .clipped()
                .frame(width: geometry.size.width, height: geometry.size.height)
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

    private var windows: [CGRect] { session.coordinates[page] ?? [] }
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
        .onAppear { session.focus(book, page: page, active: active) }
        .onChange(of: page) { index in
            if cursor.page != index { cursor = PanelCursor(page: index) }
            session.focus(book, page: index, active: active)
        }
        .onChange(of: active) { session.focus(book, page: page, active: $0) }
        .onDisappear { session.pause(release: true) }
    }
}
