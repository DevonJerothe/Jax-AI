//
//  ChatMarkdownStreamSource.swift
//  PocketAI
//
//  Created by Codex on 6/23/26.
//

import Foundation
import SwiftStreamingMarkdown

/// Feeds the reply being streamed to the markdown view.
///
/// Every snapshot holds the whole reply so far, so only the newest one matters. Snapshots are
/// sent at most once per `interval`, and one the view has not read yet is replaced.
@MainActor
final class ChatMarkdownStreamSource: StreamedMarkdownSource {
    private let continuation: AsyncStream<String>.Continuation
    private let interval: Duration
    private var pendingSnapshot: String?
    private var cooldown: Task<Void, Never>?

    let text: AsyncStream<String>

    init(interval: Duration = .milliseconds(100)) {
        self.interval = interval
        (text, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func yieldSnapshot(_ markdown: String) {
        guard cooldown == nil else {
            pendingSnapshot = markdown
            return
        }

        continuation.yield(markdown)
        cooldown = Task { [weak self, interval] in
            try? await Task.sleep(for: interval)
            guard Task.isCancelled == false else { return }
            self?.endCooldown()
        }
    }

    func finish() {
        cooldown?.cancel()
        if let pendingSnapshot {
            continuation.yield(pendingSnapshot)
        }
        pendingSnapshot = nil
        continuation.finish()
    }

    private func endCooldown() {
        cooldown = nil
        guard let snapshot = pendingSnapshot else { return }
        pendingSnapshot = nil
        yieldSnapshot(snapshot)
    }
}
