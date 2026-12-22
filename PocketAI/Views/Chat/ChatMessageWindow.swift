//
//  ChatMessageWindow.swift
//  PocketAI
//

import Foundation

/// Limits the transcript to the newest messages so long chats open quickly.
///
/// Hidden messages are counted from the start of the chat, so new messages extend the window
/// instead of pushing older ones out of view.
struct ChatMessageWindow {
    /// How many messages show when a chat opens.
    static let initialCount = 30
    /// How many are added at a time. Each batch is laid out in one go, so larger ones pause scrolling.
    static let batchSize = 5
    /// Falling below this, after clearing or deleting messages, shows the newest messages again.
    static let minimumCount = 10

    private var storedHiddenCount: Int?

    func hiddenCount(in total: Int) -> Int {
        guard let storedHiddenCount,
            total - storedHiddenCount >= min(Self.minimumCount, total)
        else {
            return max(0, total - Self.initialCount)
        }
        return storedHiddenCount
    }

    func visible<Message>(in messages: [Message]) -> ArraySlice<Message> {
        messages.dropFirst(hiddenCount(in: messages.count))
    }

    /// Fixes the start of the window. Call when the chat appears and whenever its count changes.
    mutating func messageCountChanged(to total: Int) {
        guard total > 0 else {
            storedHiddenCount = nil
            return
        }
        storedHiddenCount = hiddenCount(in: total)
    }

    mutating func showOlder(in total: Int) {
        storedHiddenCount = max(0, hiddenCount(in: total) - Self.batchSize)
    }
}
