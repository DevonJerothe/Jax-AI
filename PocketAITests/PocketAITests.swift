//
//  PocketAITests.swift
//  PocketAITests
//
//  Created by devon jerothe on 3/11/25.
//

import Foundation
import Testing
import UIKit
@testable import PocketAI

struct PocketAITests {

    @Test func escapedSequencesDecodeToStoredValues() {
        #expect("\\nUser:".decodeEscapedSequence() == "\nUser:")
        #expect("\\tTabbed\\rReturn".decodeEscapedSequence() == "\tTabbed\rReturn")
        #expect("Path\\\\Name".decodeEscapedSequence() == "Path\\Name")
    }

    @Test func unknownAndIncompleteEscapesArePreserved() {
        #expect("literal\\x".decodeEscapedSequence() == "literal\\x")
        #expect("trailing\\".decodeEscapedSequence() == "trailing\\")
    }

    @Test func storedValuesEncodeForTextFields() {
        #expect("\nUser:\t".encodeEscapedSequence() == "\\nUser:\\t")
    }

    @Test func koboldSettingsSavedBeforeCompletionModeDecodeAsTextCompletion() throws {
        let json = #"{"connectionType":"KoboldAPI","koboldCPPSettings":{"host":"127.0.0.1","port":5001}}"#
        let settings = try JSONDecoder().decode(ConnectionSettingsModel.self, from: Data(json.utf8))

        #expect(settings.koboldCompletionMode == .text)
        #expect(settings.usesChatCompletion == false)
    }

    @Test func koboldChatCompletionDisablesForceThinking() {
        var settings = ConnectionSettingsModel(connectionType: .KoboldAPI, forceThinking: true)
        #expect(settings.forceThinkingEnabled)

        settings.updateKoboldCompletionMode(.chat)
        #expect(settings.usesChatCompletion)
        #expect(settings.forceThinkingEnabled == false)

        settings.connectionType = .OpenRouter
        #expect(settings.usesChatCompletion)
        #expect(settings.forceThinkingEnabled == false)
    }

    @Test func requestTimeoutDefaultsForSettingsSavedBeforeTheOptionExisted() throws {
        let json = #"{"connectionType":"KoboldAPI","koboldCPPSettings":{"host":"127.0.0.1","port":5001}}"#
        let settings = try JSONDecoder().decode(ConnectionSettingsModel.self, from: Data(json.utf8))

        #expect(settings.activeRequestTimeout == ConnectionSettingsModel.defaultRequestTimeout)
    }

    @Test func requestTimeoutIsSavedPerConnectionAndClamped() {
        var settings = ConnectionSettingsModel(connectionType: .KoboldAPI)
        settings.updateActiveRequestTimeout(600)
        #expect(settings.activeRequestTimeout == 600)

        settings.connectionType = .OpenRouter
        #expect(settings.activeRequestTimeout == ConnectionSettingsModel.defaultRequestTimeout)
        settings.updateActiveRequestTimeout(5)
        #expect(settings.activeRequestTimeout == ConnectionSettingsModel.requestTimeoutRange.lowerBound)

        settings.connectionType = .OpenAI
        settings.updateActiveRequestTimeout(10_000)
        #expect(settings.activeRequestTimeout == ConnectionSettingsModel.requestTimeoutRange.upperBound)

        settings.connectionType = .KoboldAPI
        #expect(settings.activeRequestTimeout == 600)
    }

    @Test func reasoningParserStripsReasoningOpenedByChatTemplate() {
        var parser = ReasoningStreamParser(stripsUnopenedReasoning: true)

        _ = parser.parse("Planning the reply", isFinal: false)
        let result = parser.parse("Planning the reply</think>\nHello there.", isFinal: true)

        #expect(result.visibleText == "Hello there.")
        #expect(
            ReasoningStreamParser.visibleText(
                from: "Planning</think> Hello there.",
                stripsUnopenedReasoning: true
            ) == "Hello there."
        )
    }

    @Test func reasoningParserKeepsUnopenedCloseTagByDefault() {
        #expect(
            ReasoningStreamParser.visibleText(from: "Hello</think> there.")
                == "Hello</think> there."
        )
    }

}

struct InitialMessageGreetingTests {

    private func makeGreetingMessage() -> MessageModel {
        let card = CharacterCardModel(
            name: "Test Card",
            firstMessage: "First mes",
            altGreetings: ["Alt 1", "Alt 2", "Alt 3", "Alt 4"]
        )

        return MessageModel(
            chatId: UUID().uuidString,
            actor: .bot,
            text: card.firstMessage ?? "",
            textGenerationHistory: card.initialGreetingHistory
        )
    }

    @Test func firstMessageIsSeededBeforeAlternateGreetings() {
        let card = CharacterCardModel(
            name: "Test Card",
            firstMessage: "First mes",
            altGreetings: ["Alt 1", "Alt 2", "Alt 3", "Alt 4"]
        )

        let history = card.initialGreetingHistory

        #expect(history.map(\.text) == ["First mes", "Alt 1", "Alt 2", "Alt 3", "Alt 4"])
    }

    @Test func newChatOpensOnFirstMessageAtInitialPosition() {
        let message = makeGreetingMessage()

        #expect(message.generationPosition == 1)
        #expect(message.generationCount == 5)
        #expect(message.hasMoreGenerations(before: true) == false)
        #expect(message.hasMoreGenerations(before: false) == true)
    }

    @Test func forwardNavigationWalksGreetingsInCardOrder() {
        var message = makeGreetingMessage()

        for (offset, greeting) in ["Alt 1", "Alt 2", "Alt 3", "Alt 4"].enumerated() {
            message.nextGeneration()

            #expect(message.text == greeting)
            #expect(message.generationPosition == offset + 2)
        }

        #expect(message.hasMoreGenerations(before: false) == false)
    }

    @Test func backwardNavigationReturnsToFirstMessage() {
        var message = makeGreetingMessage()

        for _ in 0..<4 {
            message.nextGeneration()
        }
        #expect(message.generationPosition == 5)

        message.previousGeneration()
        #expect(message.text == "Alt 3")
        #expect(message.generationPosition == 4)

        message.previousGeneration()
        #expect(message.text == "Alt 2")
        #expect(message.generationPosition == 3)

        for _ in 0..<2 {
            message.previousGeneration()
        }

        #expect(message.text == "First mes")
        #expect(message.generationPosition == 1)
        #expect(message.hasMoreGenerations(before: true) == false)
    }

    @Test func regeneratingInitialMessageDoesNotDuplicateItInHistory() {
        var message = makeGreetingMessage()

        message.addNewGeneration()

        #expect(message.textGenerationHistory.count == 5)
        #expect(message.textGenerationHistory.filter { $0.text == "First mes" }.count == 1)
    }

    @Test func duplicateAlternateGreetingIsNotDuplicatedInHistory() {
        let card = CharacterCardModel(
            name: "Test Card",
            firstMessage: "First mes",
            altGreetings: ["First mes", "Alt 1"]
        )

        let history = card.initialGreetingHistory

        #expect(history.map(\.text) == ["First mes", "Alt 1"])

        let message = MessageModel(
            chatId: UUID().uuidString,
            actor: .bot,
            text: card.firstMessage ?? "",
            textGenerationHistory: history
        )

        #expect(message.generationPosition == 1)
        #expect(message.generationCount == 2)
    }

    @Test func cardsWithoutAlternateGreetingsHaveNoGreetingHistory() {
        let card = CharacterCardModel(name: "Test Card", firstMessage: "First mes")

        #expect(card.initialGreetingHistory.isEmpty)

        let message = MessageModel(
            chatId: UUID().uuidString,
            actor: .bot,
            text: card.firstMessage ?? "",
            textGenerationHistory: card.initialGreetingHistory
        )

        // No navigator should be shown when there is nothing to navigate.
        #expect(message.generationPosition == nil)
    }

}

struct TextFormattingShortcutTests {

    @Test func insertsEmptyPairAndPlacesCaretBetween() {
        let result = TextFormattingShortcut.dialogue.apply(
            to: "Hello ", selectedRange: NSRange(location: 6, length: 0))
        #expect(result.text == "Hello \"\"")
        #expect(result.selectedRange == NSRange(location: 7, length: 0))
    }

    @Test func insertsAtCaretInMiddleOfText() {
        let result = TextFormattingShortcut.action.apply(
            to: "ab", selectedRange: NSRange(location: 1, length: 0))
        #expect(result.text == "a**b")
        #expect(result.selectedRange == NSRange(location: 2, length: 0))
    }

    @Test func wrapsSelectionAndPlacesCaretAfterClosingDelimiter() {
        let result = TextFormattingShortcut.action.apply(
            to: "She waves hello", selectedRange: NSRange(location: 4, length: 5))
        #expect(result.text == "She *waves* hello")
        #expect(result.selectedRange == NSRange(location: 11, length: 0))
    }

    @Test func handlesEmptyTextAndOutOfBoundsRange() {
        let empty = TextFormattingShortcut.dialogue.apply(
            to: "", selectedRange: NSRange(location: 0, length: 0))
        #expect(empty.text == "\"\"")
        #expect(empty.selectedRange == NSRange(location: 1, length: 0))

        let clamped = TextFormattingShortcut.action.apply(
            to: "hi", selectedRange: NSRange(location: 10, length: 3))
        #expect(clamped.text == "hi**")
        #expect(clamped.selectedRange == NSRange(location: 3, length: 0))
    }

    @Test func usesUTF16OffsetsForEmoji() {
        // "👋" is 2 UTF-16 units, matching UITextView.selectedRange semantics.
        let result = TextFormattingShortcut.dialogue.apply(
            to: "👋hi", selectedRange: NSRange(location: 2, length: 2))
        #expect(result.text == "👋\"hi\"")
        #expect(result.selectedRange == NSRange(location: 6, length: 0))
    }
}

struct ChatMessageWindowTests {
    private func visible(_ window: ChatMessageWindow, _ total: Int) -> [Int] {
        Array(window.visible(in: Array(0..<total)))
    }

    private func openedWindow(_ total: Int) -> ChatMessageWindow {
        var window = ChatMessageWindow()
        window.messageCountChanged(to: total)
        return window
    }

    @Test func opensOnNewestMessages() {
        #expect(visible(openedWindow(400), 400) == Array(370..<400))
        #expect(visible(openedWindow(3), 3) == [0, 1, 2])
        #expect(visible(ChatMessageWindow(), 0).isEmpty)
    }

    @Test func newMessagesExtendTheWindow() {
        var window = openedWindow(400)
        window.messageCountChanged(to: 402)
        #expect(visible(window, 402) == Array(370..<402))
    }

    @Test func olderMessagesLoadInBatchesUntilTheStart() {
        var window = openedWindow(37)
        window.showOlder(in: 37)
        #expect(visible(window, 37) == Array(2..<37))
        window.showOlder(in: 37)
        #expect(visible(window, 37) == Array(0..<37))
        window.showOlder(in: 37)
        #expect(window.hiddenCount(in: 37) == 0)
    }

    @Test func deletingMessagesKeepsTheStartUntilFewAreLeft() {
        var window = openedWindow(400)
        window.messageCountChanged(to: 380)
        #expect(visible(window, 380) == Array(370..<380))
        window.messageCountChanged(to: 379)
        #expect(visible(window, 379) == Array(349..<379))
    }

    @Test func clearedChatStaysVisibleAsItGrowsAgain() {
        var window = openedWindow(400)
        for total in 1...500 {
            #expect(visible(window, total).last == total - 1)
            window.messageCountChanged(to: total)
        }
        #expect(visible(window, 500) == Array(0..<500))
    }

    @Test func waitsForMessagesBeforeFixingTheStart() {
        var window = openedWindow(0)
        window.messageCountChanged(to: 400)
        #expect(visible(window, 400).count == ChatMessageWindow.initialCount)
    }
}

@MainActor
struct ChatMarkdownStreamSourceTests {
    @Test func finishDeliversTheLastSnapshotAndDropsOutdatedOnes() async {
        let source = ChatMarkdownStreamSource(interval: .seconds(60))
        for snapshot in ["a", "ab", "abc"] { source.yieldSnapshot(snapshot) }
        source.finish()

        var received: [String] = []
        for await text in source.text { received.append(text) }
        #expect(received == ["abc"])
    }

    @Test func pendingSnapshotArrivesWithoutAnotherToken() async {
        let source = ChatMarkdownStreamSource(interval: .milliseconds(20))
        var iterator = source.text.makeAsyncIterator()

        source.yieldSnapshot("a")
        #expect(await iterator.next() == "a")
        source.yieldSnapshot("ab")
        source.yieldSnapshot("abc")
        #expect(await iterator.next() == "abc")
    }
}

@MainActor
struct ScrollPositionKeeperTests {
    @Test func onlyRequestedGrowthMovesTheOffset() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 1000)
        scrollView.contentOffset.y = 200
        let keeper = ScrollPositionKeeper()
        keeper.attach(to: scrollView)

        scrollView.contentSize.height = 1100
        #expect(scrollView.contentOffset.y == 200)

        keeper.keepPositionForNextGrowth()
        scrollView.contentSize.height = 1400
        #expect(scrollView.contentOffset.y == 500)
        #expect(keeper.isWaitingForGrowth == false)

        scrollView.contentSize.height = 1500
        #expect(scrollView.contentOffset.y == 500)
    }
}
