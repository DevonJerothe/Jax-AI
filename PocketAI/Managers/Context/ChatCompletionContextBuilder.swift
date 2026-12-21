import Foundation
import SwiftLLMSDK
import SwiftTiktoken

// We should still handle context when using ChatCompletion API's.
// Before this we should determine how to know the context limit of the selected model
struct ChatCompletionContextBuilder {
    private var tokenCache: TokenCountCache = .init()

    private struct RenderedMessage {
        let source: ContextBlock
        let text: String
        let tokenCount: Int
    }

    /// - Parameters:
    ///   - enforceContextBudget: Drops memory and older messages that do not fit the
    ///     context limit, the same way text completion does. Local servers such as
    ///     KoboldCPP otherwise truncate from the start of the prompt, which removes
    ///     the system prompt first.
    ///   - mergeLeadingSystemMessages: Joins the memory system messages into one.
    ///     Many local chat templates reject or mishandle multiple system messages.
    func render(
        memoryBlocks: [ContextBlock],
        promptBlocks: [ContextBlock],
        settings: ConnectionSettingsModel,
        continued: Bool = false,
        enforceContextBudget: Bool = false,
        mergeLeadingSystemMessages: Bool = false,
        tokenizer: CoreBPE
    ) -> ChatCompletionContent {
        var requestMessages: [RequestBodyMessages] = []

        let maxContextTokens = settings.activeContextLength ?? 4096
        let reservedResponseTokens = settings.activeResponseLength ?? 240
        let availableContextTokens = max(0, maxContextTokens - reservedResponseTokens)

        var memoryMessages = memoryBlocks
            .sorted { $0.order < $1.order }
            .map { render($0, text: renderSystemMessage($0), countTokens: enforceContextBudget, tokenizer: tokenizer) }
        var promptMessages = promptBlocks
            .sorted { $0.order < $1.order }
            .map { render($0, text: renderPromptMessage($0), countTokens: enforceContextBudget, tokenizer: tokenizer) }

        if enforceContextBudget {
            memoryMessages = selectMemoryMessages(memoryMessages, tokenBudget: availableContextTokens)
            let remainingBudget = max(
                0, availableContextTokens - memoryMessages.reduce(0) { $0 + $1.tokenCount })
            promptMessages = selectPromptMessages(promptMessages, tokenBudget: remainingBudget)
        }

        if mergeLeadingSystemMessages {
            let systemText = memoryMessages
                .filter { $0.source.actor == .system && $0.text.isEmpty == false }
                .map(\.text)
                .joined(separator: "\n\n")
            if systemText.isEmpty == false {
                requestMessages.append(RequestBodyMessages(role: .system, message: systemText))
            }
            for memoryMessage in memoryMessages where memoryMessage.source.actor != .system {
                requestMessages.append(
                    RequestBodyMessages(role: memoryMessage.source.actor, message: memoryMessage.text)
                )
            }
        } else {
            for memoryMessage in memoryMessages {
                requestMessages.append(
                    RequestBodyMessages(role: memoryMessage.source.actor, message: memoryMessage.text)
                )
            }
        }

        /// map message blocks to `RequestBodyMessages`
        for message in promptMessages {
            requestMessages.append(
                RequestBodyMessages(role: message.source.actor, message: message.text)
            )
        }

        // If we are continueing a message, we need to add special instructions to the system message.
        // If we are not continuing but the message is loading, we can assume we are regenerating the same message.
        // Pulled this instruction from SillyTavern.
        let lastMessage = requestMessages.last { $0.role == .assistant }
        if continued {
            if let lastMessage = lastMessage?.message {
                let continueMessage = TemplateInstructions().continueMessage(lastMessage)
                requestMessages.append(RequestBodyMessages(role: .system, message: continueMessage))
            }
        } else if let lastMessage, lastMessage.message.isEmpty == true {
            requestMessages.removeAll(where: { $0.id == lastMessage.id })
        }

        let selectedMemoryTokens = memoryMessages.reduce(0) { $0 + $1.tokenCount }
        let selectedPromptTokens = promptMessages.reduce(0) { $0 + $1.tokenCount }

        return ChatCompletionContent(
            messages: requestMessages,
            tokenCount: .init(
                maxContextTokens: maxContextTokens,
                reservedResponseTokens: reservedResponseTokens,
                availableContextTokens: availableContextTokens,
                selectedMemoryTokens: selectedMemoryTokens,
                selectedPromptTokens: selectedPromptTokens
            )
        )
    }

    /// Budgeting needs the size of the rendered text (including wrapper tags);
    /// otherwise the block's precomputed count is enough for reporting.
    private func render(
        _ block: ContextBlock,
        text: String,
        countTokens: Bool,
        tokenizer: CoreBPE
    ) -> RenderedMessage {
        RenderedMessage(
            source: block,
            text: text,
            tokenCount: countTokens ? tokenCache.count(text, tokenizer: tokenizer) : block.tokenCount
        )
    }

    /// Mirrors text completion: required blocks always stay, the rest are added by
    /// priority while they fit, and the result keeps its original order.
    private func selectMemoryMessages(
        _ messages: [RenderedMessage],
        tokenBudget: Int
    ) -> [RenderedMessage] {
        var remaining = tokenBudget
        var selected: [RenderedMessage] = []

        let byPriority = messages.sorted {
            if $0.source.priority != $1.source.priority {
                return $0.source.priority.rawValue < $1.source.priority.rawValue
            }
            return $0.source.order < $1.source.order
        }
        for message in byPriority {
            guard message.source.priority == .required || message.tokenCount <= remaining else {
                continue
            }
            selected.append(message)
            remaining -= message.tokenCount
        }

        return selected.sorted { $0.source.order < $1.source.order }
    }

    /// Keeps the newest messages that fit. Falls back to the last two chat messages
    /// when memory alone fills the budget.
    private func selectPromptMessages(
        _ messages: [RenderedMessage],
        tokenBudget: Int
    ) -> [RenderedMessage] {
        var remaining = tokenBudget
        var selected: [RenderedMessage] = []

        for message in messages.reversed() {
            guard message.tokenCount <= remaining else {
                break
            }
            selected.append(message)
            remaining -= message.tokenCount
        }

        if selected.isEmpty {
            return Array(messages.filter { $0.source.kind == .message }.suffix(2))
        }

        return selected.reversed()
    }

    private func renderPromptMessage(_ block: ContextBlock) -> String {
        switch block.kind {
        case .loreBook:
            return "<lore_entry>\n\(block.text)\n</lore_entry>"
        default:
            return block.text
        }
    }

    private func renderSystemMessage(
        _ block: ContextBlock
    ) -> String {
        switch block.kind {
        case .characterDescription:
            return "<character_description>\n\(block.text)\n</character_description>"
        case .characterScenario:
            return "<character_scenario>\n\(block.text)\n</character_scenario>"
        case .characterPersonality:
            return "<character_personality>\n\(block.text)\n</character_personality>"
        case .characterMessageExample:
            return "<character_message_example>\n\(block.text)\n</character_message_example>"
        case .persona:
            return "<user_persona>\n\(block.text)\n</user_persona>"
        case .userNote:
            return "<user_note>\n\(block.text)\n</user_note>"
        case .summary:
            return "<chat_summary>\n\(block.text)\n</chat_summary>"
        case .loreBook:
            return "<lore_entry>\n\(block.text)\n</lore_entry>"
        default:
            return block.text
        }
    }
}
