import SwiftUI

// UUIDs are stable across shelf refreshes and identical book titles.
struct CoverSource: ViewModifier {
    let id: UUID
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *), !reduceMotion {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
    }
}

struct DetailTransition: ViewModifier {
    let route: ShelfRoute
    let namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *), !reduceMotion, case .detail(let id) = route {
            content.navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            // Keep the standard navigation push for reading, export and older iOS.
            content
        }
    }
}

enum ReadingMotion {
    static func navigate(reduced: Bool, _ update: () -> Void) {
        guard reduced else { update(); return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { update() }
    }

    static func bar(_ edge: Edge, reduced: Bool) -> AnyTransition {
        reduced ? .opacity : .move(edge: edge).combined(with: .opacity)
    }
}
