//
//  TextFormattingShortcut.swift
//  PocketAI
//

import Foundation
import UIKit

/// Roleplay formatting shortcuts that wrap the cursor/selection in a pair of delimiters.
enum TextFormattingShortcut: CaseIterable {
    /// `"..."` spoken dialogue.
    case dialogue
    /// `*...*` action / narration.
    case action

    var delimiter: String {
        switch self {
        case .dialogue: return "\""
        case .action: return "*"
        }
    }

    var title: String {
        switch self {
        case .dialogue: return "Dialogue \"\""
        case .action: return "Action **"
        }
    }

    var systemImage: String {
        switch self {
        case .dialogue: return "quote.opening"
        case .action: return "asterisk"
        }
    }

    struct Result: Equatable {
        /// The full text after the edit.
        let text: String
        /// The range (UTF-16, matching `UITextView.selectedRange`) that was replaced.
        let replacedRange: NSRange
        /// The text that was inserted in place of `replacedRange`.
        let replacement: String
        /// Where the caret/selection should be after the edit (UTF-16).
        let selectedRange: NSRange
    }

    /// Wraps `selectedRange` of `text` in this shortcut's delimiter pair.
    ///
    /// - With no selection, inserts an empty pair and places the caret between them.
    /// - With a selection, wraps it and places the caret after the closing delimiter
    ///   so the user can keep typing.
    ///
    /// Ranges are UTF-16 based (as used by `UITextView`). Out-of-bounds ranges are clamped.
    func apply(to text: String, selectedRange: NSRange) -> Result {
        let nsText = text as NSString
        let location = max(0, min(selectedRange.location, nsText.length))
        let length = max(0, min(selectedRange.length, nsText.length - location))
        let range = NSRange(location: location, length: length)

        let selectedText = nsText.substring(with: range)
        let replacement = delimiter + selectedText + delimiter
        let newText = nsText.replacingCharacters(in: range, with: replacement)

        let delimiterLength = (delimiter as NSString).length
        let caret: Int
        if length == 0 {
            caret = location + delimiterLength
        } else {
            caret = location + (replacement as NSString).length
        }

        return Result(
            text: newText,
            replacedRange: range,
            replacement: replacement,
            selectedRange: NSRange(location: caret, length: 0)
        )
    }
}

/// Handle that lets SwiftUI views perform cursor-aware edits on an `EnhancedTextEditor`.
///
/// Hold one in `@State` and pass it to `EnhancedTextEditor(controller:)`.
@MainActor
final class EnhancedTextEditorController {
    fileprivate(set) weak var textView: UITextView?
    fileprivate var syncText: ((UITextView) -> Void)?

    /// Whether an editor using this controller is currently on screen.
    var isAttached: Bool { textView != nil }

    init() {}

    /// Wraps the current selection (or inserts an empty pair at the caret), then
    /// restores focus to the editor so the user can keep typing.
    func apply(_ shortcut: TextFormattingShortcut) {
        guard let textView else { return }

        let result = shortcut.apply(
            to: textView.text ?? "",
            selectedRange: textView.selectedRange
        )

        // Use the UITextInput replace path so the edit participates in undo.
        if let start = textView.position(
            from: textView.beginningOfDocument, offset: result.replacedRange.location),
            let end = textView.position(from: start, offset: result.replacedRange.length),
            let textRange = textView.textRange(from: start, to: end)
        {
            textView.replace(textRange, withText: result.replacement)
        } else {
            textView.text = result.text
        }

        // Push the new text into the SwiftUI binding *before* moving the caret, so the
        // binding round-trip in `updateUIView` sees matching text and leaves the caret alone.
        syncText?(textView)
        textView.selectedRange = result.selectedRange

        // Tapping a Menu item can steal first responder; re-focus after the menu dismisses.
        if !textView.isFirstResponder {
            textView.becomeFirstResponder()
        }
        DispatchQueue.main.async { [weak textView] in
            guard let textView else { return }
            if !textView.isFirstResponder {
                textView.becomeFirstResponder()
            }
            textView.selectedRange = result.selectedRange
        }
    }
}

extension EnhancedTextEditorController {
    func attach(_ textView: UITextView, sync: @escaping (UITextView) -> Void) {
        self.textView = textView
        self.syncText = sync
    }

    /// Releases `textView` when its editor goes away. Ignored if another editor has since attached.
    func detach(_ textView: UITextView) {
        guard self.textView === textView else { return }
        self.textView = nil
        syncText = nil
    }
}
