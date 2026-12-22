//
//  ScrollPositionKeeper.swift
//  PocketAI
//

import UIKit

/// Keeps the reader's place when content is added above it.
///
/// `defaultScrollAnchor(_:for:)` lets the text jump by the height of the new content, so this
/// moves the scroll view by that height as soon as its content size changes.
@MainActor
final class ScrollPositionKeeper {
    private weak var scrollView: UIScrollView?
    private var contentSizeObservation: NSKeyValueObservation?

    /// True from `keepPositionForNextGrowth()` until the new content has been laid out.
    private(set) var isWaitingForGrowth = false

    func attach(to scrollView: UIScrollView) {
        guard self.scrollView !== scrollView else { return }

        self.scrollView = scrollView
        isWaitingForGrowth = false
        contentSizeObservation = scrollView.observe(\.contentSize, options: [.old, .new]) {
            [weak self] scrollView, change in
            // UIKit only changes contentSize on the main thread.
            MainActor.assumeIsolated {
                guard let old = change.oldValue, let new = change.newValue else { return }
                self?.contentHeightChanged(by: new.height - old.height, in: scrollView)
            }
        }
    }

    /// Call right before adding content above the visible area.
    func keepPositionForNextGrowth() {
        isWaitingForGrowth = scrollView != nil
    }

    private func contentHeightChanged(by growth: CGFloat, in scrollView: UIScrollView) {
        guard isWaitingForGrowth, growth > 1 else { return }
        isWaitingForGrowth = false
        // Setting contentOffset directly keeps a drag or fling going.
        scrollView.contentOffset.y += growth
    }
}
