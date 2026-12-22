//
//  ContentView.swift
//  PocketAI
//
//  Created by devon jerothe on 3/11/25.
//

import SwiftLLMSDK
import SwiftUI
import UIKit

struct ChatView: View {
    @Environment(NavigationManager.self) var navManager
    @Environment(\.appTheme) private var appTheme

    @State var viewModel: ChatViewModel
    @State var textPrompt: String = ""
    @State private var isScrollViewAtBottom = true
    @State private var autoScrollGeneration = 0
    @State private var editScrollRequest = 0
    @State private var editScrollMessageID: UUID?
    @FocusState private var isInputFocused: Bool
    @State private var inputEditorController = EnhancedTextEditorController()
    /// Attached only while a message is being edited.
    @State private var messageEditorController = EnhancedTextEditorController()

    @State private var scrollViewHelper: UIScrollView?
    @State private var viewportHeight: CGFloat = 0

    @State private var messageWindow = ChatMessageWindow()
    @State private var scrollPositionKeeper = ScrollPositionKeeper()
    @State private var isUserScrolling = false
    /// The transcript's height while the oldest shown message is close, otherwise nil.
    @State private var heightNearTop: CGFloat?

    init(chatID: UUID) {
        _viewModel = State(initialValue: ChatViewModel(chatID: chatID))
    }

    var body: some View {
        Group {
            if viewModel.shouldHidePrivateContent {
                ContentUnavailableView(
                    "Private Chat Locked",
                    systemImage: "lock.fill",
                    description: Text("Unlock the app in Settings to view this chat.")
                )
            } else {
                chatContent
            }
        }
    }

    private var chatContent: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    Color.clear
                        .frame(height: 8)
                        .id("topAnchor")

                    if let chat = viewModel.model {
                        let cardName = chat.characterCards.first?.name ?? ""
                        let personaName = ServiceContainer.shared.getPersonaName
                        let chatIsIdle = chat.status == .idle
                        let lastMessageID = chat.messages.last?.id
                        let messageCount = chat.messages.count
                        let isOnlyMessage = messageCount == 1
                        let botMarkdownConfig = ChatMarkdownRenderConfig.renderConfig(
                            appTheme: appTheme,
                            actor: .bot
                        )
                        let userMarkdownConfig = ChatMarkdownRenderConfig.renderConfig(
                            appTheme: appTheme,
                            actor: .user
                        )
                        let _ = ChatPerformanceInstrumentation.chatViewBody(
                            chatID: chat.id,
                            messageCount: messageCount,
                            streamingMessageID: viewModel.streamingMessageID,
                            chatStatus: chat.status
                        )

                        VStack {
                            ForEach(messageWindow.visible(in: chat.messages), id: \.id) { message in
                                let showToolbar =
                                    chatIsIdle && messageCount > 1 && message.id == lastMessageID
                                    && message.status == .done
                                let isStreaming = message.id == viewModel.streamingMessageID
                                ChatBubbleView(
                                    message: message,
                                    isStreaming: isStreaming,
                                    markdownStreamSource: isStreaming
                                        ? viewModel.markdownStreamSource : nil,
                                    markdownConfig: message.actor == .bot
                                        ? botMarkdownConfig : userMarkdownConfig,
                                    cardName: cardName,
                                    personaName: personaName,
                                    showToolbar: showToolbar,
                                    isOnlyMessage: isOnlyMessage,
                                    editorController: messageEditorController,
                                    onDelete: { Task { await viewModel.deleteMessage(message) } },
                                    onRegenerate: {
                                        Task { await viewModel.regenerateMessage(message) }
                                    },
                                    onContinue: {
                                        Task {
                                            await viewModel.regenerateMessage(
                                                message, continueResponse: true)
                                        }
                                    },
                                    onSaveEdit: { newText in
                                        Task {
                                            await viewModel.updateMessage(message, newText: newText)
                                        }
                                    },
                                    onNavigateGeneration: { forward in
                                        Task {
                                            await viewModel.navigateGeneration(
                                                message, forward: forward)
                                        }
                                    },
                                    onScrollToMessage: { requestEditScroll(to: message.id) },
                                    onSetEditing: { enabled in
                                        viewModel.disableWhileEditing = enabled
                                    },
                                    onScrollViewUpdate: {
                                        // While streaming this runs for every new line, so an
                                        // animation would be restarted before it could finish.
                                        scrollToBottom(
                                            proxy: proxy, anchor: "bottomAnchor", delay: 0,
                                            animated: isStreaming == false)
                                    }
                                )
                                .equatable()
                                .padding(.top, 4)
                                .padding(.bottom, 4)
                                .padding(.horizontal, 12)
                                .id(message.id)
                            }
                        }
                        .onChange(of: messageCount, initial: true) { _, newCount in
                            messageWindow.messageCountChanged(to: newCount)
                        }
                    }

                    Color.clear
                        .frame(height: 8)
                        .id("bottomAnchor")
                        .onGeometryChange(for: CGFloat.self) { geo in
                            geo.frame(in: .named("chatScroll")).maxY
                        } action: { newPosition in
                            guard viewModel.isViewActive else { return }
                            updateScrollBottomState(bottomPosition: newPosition)
                        }
                        .background {
                            ScrollViewHelper { scrollView in
                                scrollViewHelper = scrollView
                                scrollPositionKeeper.attach(to: scrollView)
                            }
                        }
                }
                .coordinateSpace(name: "chatScroll")
                .onScrollPhaseChange { _, newPhase in
                    isUserScrolling = newPhase.isScrolling && newPhase != .animating
                    if isUserScrolling { showOlderMessagesIfNeeded() }
                }
                .onScrollGeometryChange(for: CGFloat?.self) { geo in
                    // The content height makes this change again after each batch is added.
                    let distanceFromTop = geo.contentOffset.y + geo.contentInsets.top
                    return distanceFromTop < geo.containerSize.height * 1.5
                        ? geo.contentSize.height : nil
                } action: { _, newHeight in
                    heightNearTop = newHeight
                    if isUserScrolling { showOlderMessagesIfNeeded() }
                }
                .task(id: heightNearTop) {
                    // Scrolls the user isn't driving, such as tapping the status bar, have to
                    // settle first. They would otherwise chase the top as each batch moves it
                    // further away, loading most of the chat.
                    try? await Task.sleep(for: .seconds(1))
                    guard Task.isCancelled == false else { return }
                    showOlderMessagesIfNeeded()
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { _ in
                            disableAutoScroll()
                        }
                )
                .onChange(of: viewModel.updateScrollView) {
                    guard viewModel.isAutoScrollEnabled else { return }
                    scrollToBottom(proxy: proxy, anchor: "bottomAnchor", delay: 0)
                }
                .onChange(of: viewModel.scrollAfterLayout) {
                    guard viewModel.isAutoScrollEnabled else { return }
                    scrollToBottom(proxy: proxy, anchor: "bottomAnchor", delay: 0)
                }
                .onChange(of: editScrollRequest) {
                    guard let messageID = editScrollMessageID else { return }
                    if isInputFocused { return }
                    scrollToMessage(proxy: proxy, messageID: messageID)
                }
                .onChange(of: isInputFocused) { _, isFocused in
                    if isFocused && viewModel.isAutoScrollEnabled {
                        scrollToBottom(proxy: proxy, anchor: "bottomAnchor", delay: 0.1)
                    }
                }

                if viewModel.isAutoScrollEnabled == false && isScrollViewAtBottom == false {
                    Button {
                        if viewModel.autoScrollSetting {
                            setAutoScrollEnabled(true)
                        }
                        scrollViewHelper?.stopScrolling()
                        scrollToBottom(
                            proxy: proxy, anchor: "bottomAnchor", delay: 0.0,
                            requiresAutoScroll: false)
                    } label: {
                        Image(systemName: "arrow.down")
                            .foregroundColor(appTheme.secondaryText.color)
                            .glassCapsule()
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 18)
                    .padding(.bottom, 14)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
            .onAppear {
                scrollToBottom(proxy: proxy, anchor: "bottomAnchor", delay: 0.0, animated: false)
            }
            .onChange(of: viewModel.autoScrollSetting) { _, newValue in
                setAutoScrollEnabled(newValue)
            }
            .onGeometryChange(for: CGFloat.self) { geo in
                geo.size.height
            } action: { newHeight in
                guard viewModel.isViewActive else { return }
                viewportHeight = newHeight
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if viewModel.isConnected == false {
                APIStatusBanner(
                    stayOnPath: true
                )
                .padding(.horizontal, 16)
                .padding(.top, 10)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                VStack {
                    EnhancedTextEditor(
                        text: $textPrompt,
                        placeholder: "Send a Message",
                        maxHeight: 120,
                        minHeight: 44,
                        controller: inputEditorController
                    )
                    .focused($isInputFocused)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .background(appTheme.secondaryBackgroundColor.color)
                .clipShape(
                    UnevenRoundedRectangle(
                        topLeadingRadius: 20,
                        bottomLeadingRadius: 0,
                        bottomTrailingRadius: 0,
                        topTrailingRadius: 20
                    )
                )
                .shadow(radius: 12)

                HStack {
                    Menu {
                        Button {
                            navManager.showChatNoteView(chatID: viewModel.chatID)
                        } label: {
                            Label("Add Note", systemImage: "note.text.badge.plus")
                        }

                        Section("Formatting") {
                            ForEach(TextFormattingShortcut.allCases, id: \.self) { shortcut in
                                Button {
                                    applyFormatting(shortcut)
                                } label: {
                                    Label(shortcut.title, systemImage: shortcut.systemImage)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 26))
                            .foregroundColor(appTheme.secondaryText.color)
                    }
                    .padding(.bottom, 8)
                    .padding(.leading, 16)
                    
                    Spacer()
                    
                    Group {
                        if viewModel.isStreaming {
                            Button {
                                viewModel.stopGenerating()
                            } label: {
                                Image(systemName: "stop.circle.fill")
                                    .font(.system(size: 26))
                                    .foregroundColor(appTheme.tintColor.color)
                            }
                            .accessibilityLabel("Stop generating")
                        } else {
                            Button {
                                let promptText = self.textPrompt
                                self.textPrompt = ""
                                setAutoScrollEnabled(true)
                                Task {
                                    await self.viewModel.sendMessage(prompt: promptText)
                                }
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 26))
                                    .foregroundColor(
                                        viewModel.isConnected
                                            ? appTheme.tintColor.color : appTheme.secondaryText.color)
                            }
                            .disabled(
                                viewModel.shouldDisableSendMessage(textPrompt: self.textPrompt)
                            )
                            .accessibilityLabel("Send message")
                        }
                    }
                    .padding(.bottom, 8)
                    .padding(.trailing, 16)
                }
                .background(
                    appTheme.secondaryBackgroundColor.color
                        .ignoresSafeArea(edges: .bottom)
                )
            }
        }
        .navigationTitle(viewModel.model?.chatTitle ?? "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    isInputFocused = false
                    UIApplication.shared.endEditing()
                    navManager.navigateToChatSettings(chatID: viewModel.chatID)
                } label: {
                    Image(systemName: "gearshape")
                        .foregroundColor(appTheme.primaryText.color)
                }
            }
        }
        .background(appTheme.backgroundColor.color)
        .onAppear {
            setAutoScrollEnabled(true)
            viewModel.isViewActive = true
        }
        .onDisappear {
            isInputFocused = false
            UIApplication.shared.endEditing()
            viewModel.isViewActive = false
        }
    }

    /// Formats the message being edited, or the new message input when none is.
    private func applyFormatting(_ shortcut: TextFormattingShortcut) {
        let controller =
            messageEditorController.isAttached ? messageEditorController : inputEditorController
        controller.apply(shortcut)
    }

    /// Adds a batch of older messages once the reader has scrolled close to the oldest one shown.
    private func showOlderMessagesIfNeeded() {
        guard heightNearTop != nil, scrollPositionKeeper.isWaitingForGrowth == false,
            let total = viewModel.model?.messages.count,
            messageWindow.hiddenCount(in: total) > 0
        else { return }

        scrollPositionKeeper.keepPositionForNextGrowth()
        messageWindow.showOlder(in: total)
    }

    private func requestEditScroll(to messageID: UUID) {
        viewModel.editingMessageID = messageID
        editScrollMessageID = messageID
        editScrollRequest += 1
    }

    private func scrollToMessage(proxy: ScrollViewProxy, messageID: UUID) {
        autoScrollGeneration += 1
        scrollViewHelper?.stopScrolling()

        for delay in [0.0, 0.05, 0.16] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                proxy.scrollTo(messageID, anchor: .bottom)
            }
        }
    }

    private func scrollToBottom(
        proxy: ScrollViewProxy,
        anchor: any Hashable,
        delay: Double = 0.0,
        requiresAutoScroll: Bool = true,
        animated: Bool = true
    ) {
        let generation = autoScrollGeneration

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard generation == autoScrollGeneration else {
                return
            }

            guard requiresAutoScroll == false || viewModel.isAutoScrollEnabled else {
                return
            }

            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(anchor, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(anchor, anchor: .bottom)
            }
        }
    }

    private func disableAutoScroll() {
        guard viewModel.isAutoScrollEnabled else {
            return
        }

        setAutoScrollEnabled(false)
        autoScrollGeneration += 1
    }

    private func updateScrollBottomState(bottomPosition: CGFloat) {
        let newIsAtBottom = bottomPosition <= viewportHeight + 24
        guard newIsAtBottom != isScrollViewAtBottom else { return }

        isScrollViewAtBottom = newIsAtBottom

        if newIsAtBottom && viewModel.isAutoScrollEnabled == false {
            setAutoScrollEnabled(true)
        }
    }

    private func setAutoScrollEnabled(_ enabled: Bool) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            viewModel.isAutoScrollEnabled = enabled && viewModel.autoScrollSetting
        }
    }
}

extension UIScrollView {
    fileprivate func stopScrolling() {
        layer.removeAllAnimations()
        setContentOffset(contentOffset, animated: false)
        panGestureRecognizer.isEnabled = false
        panGestureRecognizer.isEnabled = true
    }
}
