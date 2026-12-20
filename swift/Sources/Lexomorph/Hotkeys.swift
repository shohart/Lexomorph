// Lexomorph — extracted from the monolithic main.swift
// during the refactor/split-main refactor.
//

import AppKit
import AVFoundation
import AudioToolbox
import Foundation
import CoreGraphics
import CryptoKit
import Darwin
import ApplicationServices
import IOKit
import QuartzCore
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Hotkey listener
//
// Global event tap on the keyDown / keyUp / flagsChanged stream.
// Right Option is a modifier so it doesn't fire keyDown — we watch
// flagsChanged and diff the .option flag.

struct HotkeyEventSnapshot: Sendable {
    let typeRawValue: UInt32
    let keycode: CGKeyCode
    let flagsRawValue: UInt64
    let isAutoRepeat: Bool
    /// When the key moved, in seconds since startup. Taken from the event
    /// itself, not from the clock at delivery: starting a recording can hold
    /// the main thread long enough to make a short tap look like a hold.
    var timestamp: TimeInterval = 0

    var flags: CGEventFlags {
        CGEventFlags(rawValue: flagsRawValue)
    }
}

enum HotkeyRecordingDecision: Equatable {
    case accept(HotkeyChoice)
    case reject(String)
    case ignore
}

enum HotkeyPreferenceUpdateResult: Equatable {
    case saved(HotkeyChoice)
    case rejected(String)
    case rolledBack(previous: HotkeyChoice, message: String)
}

func hotkeyPreferenceUpdateResult(
    requested: HotkeyChoice,
    previous: HotkeyChoice,
    persisted: HotkeyChoice
) -> HotkeyPreferenceUpdateResult {
    guard let recordable = recordableHotkeyChoice(forKeycode: requested.keycode,
                                                  modifiers: requested.requiredModifiers) else {
        return .rejected("That key cannot be used for dictation.")
    }

    guard persisted == recordable else {
        return .rolledBack(
            previous: previous,
            message: "Lexomorph could not save that hotkey, so it kept \(previous.name)."
        )
    }

    return .saved(recordable)
}

enum HotkeyRecorderRestartAction: Equatable {
    case none
    case restoredListener
    case recordFailure
}

func hotkeyRecorderRestartAction(
    shouldRestoreHotkeyTap: Bool,
    isTerminating: Bool,
    restartSucceeded: Bool
) -> HotkeyRecorderRestartAction {
    guard shouldRestoreHotkeyTap, !isTerminating else { return .none }
    return restartSucceeded ? .restoredListener : .recordFailure
}

func hotkeyRecordingDecision(for event: HotkeyEventSnapshot) -> HotkeyRecordingDecision {
    if event.isAutoRepeat { return .ignore }

    if event.typeRawValue == CGEventType.flagsChanged.rawValue {
        // Accept modifier chords on KEY RELEASE, not key press. On press
        // the flags only show modifiers held SO FAR, so the very first
        // modifier press would immediately capture a bare single-key
        // choice ("Left Control") and close the recorder — two-modifier
        // chords (Control + Right Command) could never be recorded. On
        // release, event.flags still carries every OTHER modifier the
        // user is holding as part of the chord, so
        // recordableHotkeyChoice(forKeycode:modifiers:) assembles the
        // full combination: releasing Ctrl while Right Command is still
        // held records "Command + Left Control". A bare single-modifier
        // choice still records naturally: press Ctrl, release it with
        // nothing else held → "Left Control".
        guard let baseChoice = MODIFIER_HOTKEY_CHOICES.first(where: { $0.keycode == event.keycode }),
              let mask = baseChoice.modifierFlag,
              !event.flags.contains(mask) else {
            return .ignore
        }
        guard let choice = recordableHotkeyChoice(forKeycode: event.keycode,
                                                  modifiers: event.flags) else {
            return .ignore
        }
        return .accept(choice)
    }

    guard event.typeRawValue == CGEventType.keyDown.rawValue else { return .ignore }
    guard let choice = recordableHotkeyChoice(
        forKeycode: event.keycode,
        modifiers: event.flags.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
    ),
          !choice.isModifier else {
        return .reject("Escape is reserved for canceling dictation. Choose another key or shortcut.")
    }
    return .accept(choice)
}

enum HotkeyRecorderCaptureResult: Equatable {
    case candidate(HotkeyChoice)
    case reject(String)
    case cancel
    case ignore
}

struct HotkeyRecorderCaptureState {
    /// Set once the first candidate has been captured. With
    /// release-accept recording (see hotkeyRecordingDecision), a
    /// two-modifier chord is captured at the FIRST key release, while
    /// the user physically cannot lift both keys simultaneously — the
    /// trailing release of the other chord key would otherwise produce
    /// a second, bare-key candidate and silently overwrite the chord
    /// the user intended. Freezing after the first candidate keeps the
    /// captured chord; the user confirms with Save or discards with
    /// Escape and reopens the recorder for another attempt.
    private var captured = false

    mutating func consume(_ event: HotkeyEventSnapshot) -> HotkeyRecorderCaptureResult {
        if event.typeRawValue == CGEventType.keyDown.rawValue,
           event.keycode == ESCAPE_KEYCODE {
            return .cancel
        }

        guard !captured else { return .ignore }

        switch hotkeyRecordingDecision(for: event) {
        case .accept(let choice):
            captured = true
            return .candidate(choice)
        case .reject(let message):
            return .reject(message)
        case .ignore:
            return .ignore
        }
    }
}

@MainActor
final class HotkeyRecorderController: NSObject, NSWindowDelegate {
    private let language: InterfaceLanguage
    private let panel: NSPanel
    private let status: NSTextField
    private let saveButton: NSButton
    private var captureState = HotkeyRecorderCaptureState()
    private var selected: HotkeyChoice?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fallbackMonitor: Any?
    private var completion: ((HotkeyChoice?) -> Void)?
    private var isFinished = false

    init(language: InterfaceLanguage,
         titleOverride: String? = nil,
         completion: @escaping (HotkeyChoice?) -> Void) {
        self.language = language
        self.completion = completion
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 230),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        status = NSTextField(labelWithString: localizedText(
            "Ничего не выбрано",
            "Nothing selected",
            language: language
        ))
        saveButton = NSButton(title: localizedText("Сохранить", "Save", language: language),
                              target: nil,
                              action: nil)
        super.init()

        panel.title = "Lexomorph"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.delegate = self

        let title = NSTextField(labelWithString: titleOverride ?? localizedText(
            "Новое сочетание для диктовки",
            "Record Dictation Shortcut",
            language: language
        ))
        title.font = .systemFont(ofSize: 19, weight: .semibold)

        let instruction = NSTextField(wrappingLabelWithString: localizedText(
            "Нажмите одну клавишу или любое сочетание. Изменение применится только после «Сохранить». Escape закроет окно без изменений.",
            "Press one key or any shortcut. It changes only after you click Save. Escape closes without changes.",
            language: language
        ))
        instruction.font = .systemFont(ofSize: 13)
        instruction.textColor = .secondaryLabelColor

        status.font = .monospacedSystemFont(ofSize: 14, weight: .semibold)
        status.textColor = .labelColor
        status.lineBreakMode = .byTruncatingMiddle

        let statusContainer = NSBox()
        statusContainer.boxType = .custom
        statusContainer.cornerRadius = 7
        statusContainer.borderWidth = 1
        statusContainer.borderColor = .separatorColor
        statusContainer.fillColor = .controlBackgroundColor
        statusContainer.contentViewMargins = NSSize(width: 14, height: 10)
        statusContainer.contentView = status
        statusContainer.heightAnchor.constraint(equalToConstant: 42).isActive = true

        saveButton.target = self
        saveButton.action = #selector(save(_:))
        saveButton.bezelStyle = .rounded
        saveButton.isEnabled = false
        saveButton.keyEquivalent = ""

        let cancelButton = NSButton(
            title: localizedText("Отмена", "Cancel", language: language),
            target: self,
            action: #selector(cancelClicked(_:))
        )
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = ""

        let buttonSpacer = NSView()
        buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonRow = NSStackView(views: [buttonSpacer, cancelButton, saveButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 10

        let stack = NSStackView(views: [title, instruction, statusContainer, buttonRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        instruction.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        statusContainer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let contentView = NSView()
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 22),
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -18),
        ])
        panel.contentView = contentView
    }

    func present(relativeTo parent: NSWindow? = nil) {
        guard !isFinished else { return }
        if eventTap != nil || fallbackMonitor != nil {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if !startEventTap() {
            log("Hotkey recorder: CGEventTap unavailable; using AppKit fallback")
            fallbackMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.keyDown, .keyUp, .flagsChanged]
            ) { [weak self] event in
                let typeRawValue: UInt32
                switch event.type {
                case .flagsChanged: typeRawValue = CGEventType.flagsChanged.rawValue
                case .keyUp: typeRawValue = CGEventType.keyUp.rawValue
                default: typeRawValue = CGEventType.keyDown.rawValue
                }
                self?.consume(HotkeyEventSnapshot(
                    typeRawValue: typeRawValue,
                    keycode: CGKeyCode(event.keyCode),
                    flagsRawValue: hotkeyFlags(from: event.modifierFlags).rawValue,
                    isAutoRepeat: event.isARepeat
                ))
                return nil
            }
        }

        if let parent, let screen = parent.screen {
            let frame = panel.frame
            let parentFrame = parent.frame
            let visibleFrame = screen.visibleFrame
            let x = min(max(visibleFrame.minX, parentFrame.midX - frame.width / 2),
                        visibleFrame.maxX - frame.width)
            let y = min(max(visibleFrame.minY, parentFrame.midY - frame.height / 2),
                        visibleFrame.maxY - frame.height)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func cancel() {
        finish(with: nil)
    }

    @objc private func save(_ sender: NSButton) {
        guard let selected else { return }
        finish(with: selected)
    }

    @objc private func cancelClicked(_ sender: NSButton) {
        cancel()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancel()
        return false
    }

    private func startEventTap() -> Bool {
        let eventMask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let opaqueSelf = Unmanaged.passUnretained(self).toOpaque()
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let recorder = Unmanaged<HotkeyRecorderController>
                    .fromOpaque(userInfo)
                    .takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    MainActor.assumeIsolated {
                        if let eventTap = recorder.eventTap {
                            CGEvent.tapEnable(tap: eventTap, enable: true)
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }
                let snapshot = HotkeyEventSnapshot(
                    typeRawValue: type.rawValue,
                    keycode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
                    flagsRawValue: event.flags.rawValue,
                    isAutoRepeat: type == .keyDown
                        && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                )
                MainActor.assumeIsolated {
                    recorder.consume(snapshot)
                }
                return nil
            },
            userInfo: opaqueSelf
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0) else {
            CFMachPortInvalidate(eventTap)
            return false
        }
        self.eventTap = eventTap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        log("Hotkey recorder: dedicated CGEventTap active")
        return true
    }

    private func consume(_ snapshot: HotkeyEventSnapshot) {
        guard !isFinished else { return }
        log("Hotkey recorder: event type=\(snapshot.typeRawValue) keycode=\(snapshot.keycode) flags=0x\(String(snapshot.flagsRawValue, radix: 16))")
        switch captureState.consume(snapshot) {
        case .candidate(let choice):
            selected = choice
            saveButton.isEnabled = true
            log("Hotkey recorder: selected \(choice.name)")
            status.stringValue = localizedText(
                "Выбрано: \(localizedHotkeyName(choice, language: language))",
                "Selected: \(localizedHotkeyName(choice, language: language))",
                language: language
            )
        case .reject(let message):
            selected = nil
            saveButton.isEnabled = false
            status.stringValue = localizedText(
                "Эту клавишу нельзя использовать. Выберите другую.",
                message,
                language: language
            )
            NSSound.beep()
        case .cancel:
            cancel()
        case .ignore:
            break
        }
    }

    private func finish(with choice: HotkeyChoice?) {
        guard !isFinished else { return }
        isFinished = true
        if let fallbackMonitor {
            NSEvent.removeMonitor(fallbackMonitor)
            self.fallbackMonitor = nil
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        panel.delegate = nil
        panel.orderOut(nil)
        panel.close()
        let completion = self.completion
        self.completion = nil
        completion?(choice)
    }
}

func hotkeyFlags(from modifiers: NSEvent.ModifierFlags) -> CGEventFlags {
    var result: CGEventFlags = []
    if modifiers.contains(.control) { result.insert(.maskControl) }
    if modifiers.contains(.option) { result.insert(.maskAlternate) }
    if modifiers.contains(.shift) { result.insert(.maskShift) }
    if modifiers.contains(.command) { result.insert(.maskCommand) }
    if modifiers.contains(.function) { result.insert(.maskSecondaryFn) }
    return result
}

enum HotkeyTransitionAction: Equatable, Sendable {
    case press
    /// Finish the recording and insert the text.
    case release
    /// Finish the recording, insert the text and press Enter: the dictation
    /// key was held while speaking and has been let go.
    case releaseAndSend
    case cancel
    case showHistory
    /// The press was suppressed because the app is busy (transcription in
    /// flight). Does NOT start a dictation gesture. Lets the
    /// app play feedback so the user knows the press was received.
    case rejectedBusyPress
    /// Global shortcut to flip LLM text correction on/off without opening
    /// Settings; turning it off unloads the model host right away
    /// (LLMPostprocessingCoordinator.unloadHostsNoLongerNeeded).
    case toggleCorrection
    /// Global shortcut to flip text rewriting on/off — same restart-free
    /// rationale as toggleCorrection.
    case toggleRewrite
    /// Global shortcut to cycle the rewrite style (polish → structured
    /// task → official → polish → customs). Implies rewrite is on; the
    /// app-side handler enables it if needed.
    case cycleRewriteStyle
    /// Per-custom-mode activation hotkey: switches the active rewrite
    /// style to the user-created mode with this id (and enables rewrite
    /// if it is off) — docs/specs/custom-rewrite-styles-spec.md §1.5.
    case activateRewriteStyle(String)
}

/// One user-created rewrite mode's activation hotkey. A small struct
/// (not a tuple) so it flows through the transition parameters cleanly.
struct CustomStyleHotkey: Equatable {
    let id: String
    let choice: HotkeyChoice
}

struct HotkeyTransitionResult: Equatable, Sendable {
    let suppress: Bool
    let actions: [HotkeyTransitionAction]

    static let pass = HotkeyTransitionResult(suppress: false, actions: [])
    static let suppressOnly = HotkeyTransitionResult(suppress: true, actions: [])
}

enum HotkeyShortcutEdge: Equatable {
    case press
    case release
    case suppress
    case pass
}

struct HotkeyShortcutResult: Equatable {
    let edge: HotkeyShortcutEdge
    let suppress: Bool

    static let pass = HotkeyShortcutResult(edge: .pass, suppress: false)
    static let suppressOnly = HotkeyShortcutResult(edge: .suppress, suppress: true)

    static func press(suppress: Bool) -> HotkeyShortcutResult {
        HotkeyShortcutResult(edge: .press, suppress: suppress)
    }

    static func release(suppress: Bool) -> HotkeyShortcutResult {
        HotkeyShortcutResult(edge: .release, suppress: suppress)
    }
}

struct HotkeyShortcutState {
    private var primaryModifierDown = false
    private var shortcutDown = false

    mutating func reset() {
        primaryModifierDown = false
        shortcutDown = false
    }

    mutating func consume(_ event: HotkeyEventSnapshot,
                          shortcut: HotkeyChoice) -> HotkeyShortcutResult {
        if !shortcut.isModifier {
            guard event.keycode == shortcut.keycode else { return .pass }
            if event.typeRawValue == CGEventType.keyDown.rawValue {
                guard !event.isAutoRepeat else { return shortcutDown ? .suppressOnly : .pass }
                let modifiers = event.flags.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
                guard modifiers == shortcut.requiredModifiers else { return .pass }
                shortcutDown = true
                return .press(suppress: true)
            }
            if event.typeRawValue == CGEventType.keyUp.rawValue, shortcutDown {
                shortcutDown = false
                return .release(suppress: true)
            }
            return .pass
        }

        guard event.typeRawValue == CGEventType.flagsChanged.rawValue,
              let primaryMask = shortcut.modifierFlag else {
            return .pass
        }

        let eventModifier = MODIFIER_HOTKEY_CHOICES.first(where: { $0.keycode == event.keycode })
        let isRequiredModifierEvent = eventModifier?.modifierFlag.map {
            shortcut.requiredModifiers.contains($0)
        } ?? false
        let isRelevant = event.keycode == shortcut.keycode || isRequiredModifierEvent
        guard isRelevant else { return .pass }

        if event.keycode == shortcut.keycode {
            if primaryModifierDown {
                // We watched this physical key go down, so the next event for
                // THIS keycode is its release, even when the shared mask stays
                // set by the same modifier on the other side of the keyboard
                // (right Option released while left Option is held).
                primaryModifierDown = false
            } else if event.flags.contains(primaryMask) {
                primaryModifierDown = true
            }
        }

        let expectedModifiers = shortcut.requiredModifiers.union(primaryMask)
        let requirementsMet = event.flags.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
            == expectedModifiers
        let isNowDown = primaryModifierDown && requirementsMet
        if isNowDown, !shortcutDown {
            shortcutDown = true
            // Modifier-only chords are observed rather than consumed so
            // incomplete prefixes such as Shift keep working in the frontmost
            // app. A single-modifier shortcut remains fully intercepted.
            return .press(suppress: shortcut.requiredModifiers.isEmpty)
        }
        if shortcutDown, !isNowDown {
            shortcutDown = false
            return .release(suppress: shortcut.requiredModifiers.isEmpty)
        }
        if shortcutDown, shortcut.requiredModifiers.isEmpty {
            return .suppressOnly
        }
        return .pass
    }
}

/// One key, two gestures:
/// - tap: the recording stays on until the next press, which inserts the text;
/// - hold: the recording lasts while the key is down; letting go inserts the
///   text and presses Enter.
/// The recording starts on the key going down in both cases, so nothing is
/// lost while it is still unknown which gesture it is. Whatever is ambiguous
/// counts as a tap: an extra press fixes that, a sent message cannot be unsent.
enum DictationKeyPhase: Equatable {
    case idle
    /// The key is down since this moment and the recording is on.
    case held(since: TimeInterval)
    /// The key is up and the recording is on until the next press.
    case latched
}

struct HotkeyTransitionState {
    private var standardShortcutState = HotkeyShortcutState()
    private var historyShortcutState = HotkeyShortcutState()
    private var correctionShortcutState = HotkeyShortcutState()
    private var rewriteShortcutState = HotkeyShortcutState()
    private var rewriteStyleShortcutState = HotkeyShortcutState()
    private var customStyleShortcutStates: [String: HotkeyShortcutState] = [:]
    private(set) var phase: DictationKeyPhase = .idle
    private var suppressEscapeKeyUp = false

    var isDictationKeyHeld: Bool {
        if case .held = phase { return true }
        return false
    }

    mutating func resetAll() {
        standardShortcutState.reset()
        historyShortcutState.reset()
        correctionShortcutState.reset()
        rewriteShortcutState.reset()
        rewriteStyleShortcutState.reset()
        phase = .idle
        suppressEscapeKeyUp = false
    }

    /// The recording ended some other way. A key that is still down then
    /// finishes nothing when it comes up.
    mutating func resetDictationGesture() {
        phase = .idle
    }

    /// The release of the held key was missed (the event tap was off for a
    /// moment), so how long it was held is unknown: keep recording until the
    /// next press rather than guess.
    mutating func dictationKeyReleaseMissed() {
        standardShortcutState.reset()
        latchIfHeld()
    }

    private mutating func latchIfHeld() {
        if isDictationKeyHeld { phase = .latched }
    }

    /// `canStartRecording` mirrors the app-side guard on handlePress
    /// (ready, not recording, not busy, not terminating): a press the app
    /// would discard must not start a gesture.
    mutating func transition(
        for event: HotkeyEventSnapshot,
        hotkey: HotkeyChoice,
        historyHotkey: HotkeyChoice = hotkeyChoice(forKeycode: RIGHT_COMMAND_KEYCODE,
                                                   modifiers: .maskShift),
        // Left Command, deliberately NOT built on Right Command (the primary
        // dictation key): a chord sharing that key would collide with the
        // dictation gesture itself.
        correctionHotkey: HotkeyChoice = hotkeyChoice(forKeycode: LEFT_COMMAND_KEYCODE),
        // NB: deliberately NOT built on a modifier base. Left Command is
        // claimed by the correction hotkey (BARE LCmd fires on the
        // LCmd-down event, so any LCmd+X chord would double-fire
        // correction first); Right Command is claimed by dictation (BARE
        // RCmd starts a recording on RCmd-down, and releasing the extra
        // modifier mid-chord would fire a dictation press). F13/F14 are
        // not typed, not system-bound, and the user is expected to rebind
        // them (Settings → Коррекция) to whatever chord they prefer.
        rewriteHotkey: HotkeyChoice = hotkeyChoice(forKeycode: 105),          // F13
        rewriteStyleHotkey: HotkeyChoice = hotkeyChoice(forKeycode: 107),     // F14
        customStyleHotkeys: [CustomStyleHotkey] = [],
        isRecording: Bool,
        canStartRecording: Bool = true
    ) -> HotkeyTransitionResult {
        if event.keycode == ESCAPE_KEYCODE {
            return transitionEscape(for: event, isRecording: isRecording)
        }

        if let history = transitionHistoryShortcut(for: event,
                                                    isRecording: isRecording,
                                                    historyHotkey: historyHotkey) {
            return history
        }

        if let correction = transitionCorrectionShortcut(for: event, correctionHotkey: correctionHotkey) {
            return correction
        }

        if let rewrite = transitionRewriteShortcut(for: event, rewriteHotkey: rewriteHotkey) {
            return rewrite
        }

        if let rewriteStyle = transitionRewriteStyleShortcut(for: event, rewriteStyleHotkey: rewriteStyleHotkey) {
            return rewriteStyle
        }

        if let activation = transitionCustomStyleShortcuts(for: event, customStyleHotkeys: customStyleHotkeys) {
            return activation
        }

        // Another key while a bare modifier is down is a keyboard shortcut
        // (right Command + V), not push-to-talk: never finish it with Enter.
        if hotkey.isModifier, event.typeRawValue == CGEventType.keyDown.rawValue {
            latchIfHeld()
        }

        let shortcutResult = standardShortcutState.consume(event, shortcut: hotkey)
        let action: HotkeyTransitionAction?
        switch shortcutResult.edge {
        case .press:
            action = dictationKeyPressed(at: event.timestamp,
                                         isRecording: isRecording,
                                         canStartRecording: canStartRecording)
        case .release:
            action = dictationKeyReleased(at: event.timestamp)
        case .suppress, .pass:
            action = nil
        }
        return HotkeyTransitionResult(suppress: shortcutResult.suppress,
                                      actions: action.map { [$0] } ?? [])
    }

    private mutating func dictationKeyPressed(at timestamp: TimeInterval,
                                              isRecording: Bool,
                                              canStartRecording: Bool) -> HotkeyTransitionAction {
        if phase != .idle || isRecording {
            phase = .idle
            return .release
        }
        // .rejectedBusyPress lets the app play feedback: handlePress() is
        // never reached for a press that could not start a recording.
        guard canStartRecording else { return .rejectedBusyPress }
        phase = .held(since: timestamp)
        return .press
    }

    private mutating func dictationKeyReleased(at timestamp: TimeInterval) -> HotkeyTransitionAction? {
        guard case .held(let since) = phase else { return nil }
        guard timestamp - since >= DICTATION_KEY_HOLD_SECONDS else {
            phase = .latched
            return nil
        }
        phase = .idle
        return .releaseAndSend
    }

    private mutating func transitionHistoryShortcut(
        for event: HotkeyEventSnapshot,
        isRecording: Bool,
        historyHotkey: HotkeyChoice
    ) -> HotkeyTransitionResult? {
        let shortcutResult = historyShortcutState.consume(event, shortcut: historyHotkey)
        switch shortcutResult.edge {
        case .press:
            standardShortcutState.reset()
            if isDictationKeyHeld {
                // The chord shares the dictation key; the recording it started
                // on the way in goes on until the next press.
                phase = .latched
            } else if !isRecording {
                phase = .idle
            }
            return HotkeyTransitionResult(suppress: shortcutResult.suppress,
                                          actions: [.showHistory])
        case .release, .suppress:
            return shortcutResult.suppress ? .suppressOnly : nil
        case .pass:
            return nil
        }
    }

    /// Unlike transitionHistoryShortcut, this deliberately does NOT reset
    /// standardShortcutState or the dictation phase on press --
    /// toggling correction is unrelated to an in-progress dictation
    /// gesture and must not cancel or interfere with one.
    private mutating func transitionCorrectionShortcut(
        for event: HotkeyEventSnapshot,
        correctionHotkey: HotkeyChoice
    ) -> HotkeyTransitionResult? {
        let shortcutResult = correctionShortcutState.consume(event, shortcut: correctionHotkey)
        switch shortcutResult.edge {
        case .press:
            return HotkeyTransitionResult(suppress: shortcutResult.suppress, actions: [.toggleCorrection])
        case .release, .suppress:
            return shortcutResult.suppress ? .suppressOnly : nil
        case .pass:
            return nil
        }
    }

    /// Same no-reset rationale as transitionCorrectionShortcut: toggling
    /// rewrite or cycling its style is unrelated to an in-progress
    /// dictation gesture and must not cancel or interfere with one.
    private mutating func transitionRewriteShortcut(
        for event: HotkeyEventSnapshot,
        rewriteHotkey: HotkeyChoice
    ) -> HotkeyTransitionResult? {
        let shortcutResult = rewriteShortcutState.consume(event, shortcut: rewriteHotkey)
        switch shortcutResult.edge {
        case .press:
            return HotkeyTransitionResult(suppress: shortcutResult.suppress, actions: [.toggleRewrite])
        case .release, .suppress:
            return shortcutResult.suppress ? .suppressOnly : nil
        case .pass:
            return nil
        }
    }

    private mutating func transitionRewriteStyleShortcut(
        for event: HotkeyEventSnapshot,
        rewriteStyleHotkey: HotkeyChoice
    ) -> HotkeyTransitionResult? {
        let shortcutResult = rewriteStyleShortcutState.consume(event, shortcut: rewriteStyleHotkey)
        switch shortcutResult.edge {
        case .press:
            return HotkeyTransitionResult(suppress: shortcutResult.suppress, actions: [.cycleRewriteStyle])
        case .release, .suppress:
            return shortcutResult.suppress ? .suppressOnly : nil
        case .pass:
            return nil
        }
    }

    /// Per-custom-mode activation hotkeys: each is an independent
    /// single-chord state machine (same shape as
    /// transitionCorrectionShortcut). First matching chord wins.
    private mutating func transitionCustomStyleShortcuts(
        for event: HotkeyEventSnapshot,
        customStyleHotkeys: [CustomStyleHotkey]
    ) -> HotkeyTransitionResult? {
        for entry in customStyleHotkeys {
            var shortcutState = customStyleShortcutStates[entry.id] ?? HotkeyShortcutState()
            let shortcutResult = shortcutState.consume(event, shortcut: entry.choice)
            customStyleShortcutStates[entry.id] = shortcutState
            switch shortcutResult.edge {
            case .press:
                return HotkeyTransitionResult(suppress: shortcutResult.suppress,
                                              actions: [.activateRewriteStyle(entry.id)])
            case .suppress:
                return .suppressOnly
            case .release:
                if shortcutResult.suppress { return .suppressOnly }
            case .pass:
                continue
            }
        }
        return nil
    }

    private mutating func transitionEscape(
        for event: HotkeyEventSnapshot,
        isRecording: Bool
    ) -> HotkeyTransitionResult {
        if event.typeRawValue == CGEventType.keyDown.rawValue {
            if event.isAutoRepeat, suppressEscapeKeyUp {
                return .suppressOnly
            }
            guard isRecording else { return .pass }
            suppressEscapeKeyUp = true
            phase = .idle
            return event.isAutoRepeat
                ? .suppressOnly
                : HotkeyTransitionResult(suppress: true, actions: [.cancel])
        }

        if event.typeRawValue == CGEventType.keyUp.rawValue, suppressEscapeKeyUp {
            suppressEscapeKeyUp = false
            return .suppressOnly
        }

        return .pass
    }
}

@MainActor
final class HotkeyListener {

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var transitionState = HotkeyTransitionState()

    /// User's current hotkey (set via Settings → Hotkey submenu).
    var hotkey: HotkeyChoice = hotkeyChoice(forKeycode: DEFAULT_HOTKEY_KEYCODE)
    var historyHotkey: HotkeyChoice = hotkeyChoice(forKeycode: RIGHT_COMMAND_KEYCODE,
                                                   modifiers: .maskShift)
    var correctionHotkey: HotkeyChoice = hotkeyChoice(forKeycode: LEFT_COMMAND_KEYCODE)
    var rewriteHotkey: HotkeyChoice = hotkeyChoice(forKeycode: 105)          // F13
    var rewriteStyleHotkey: HotkeyChoice = hotkeyChoice(forKeycode: 107)     // F14
    /// Activation hotkeys for user-created rewrite modes; re-set whenever
    /// the user edits their custom modes in Settings.
    var customStyleHotkeys: [CustomStyleHotkey] = []

    /// The dictation key is physically down and its recording is running.
    var isDictationKeyHeld: Bool { transitionState.isDictationKeyHeld }

    /// onPress fires when a recording should start (the key goes down).
    /// onRelease fires when it should stop with the text inserted (the
    /// second press); onReleaseAndSend when the key was held and let go.
    /// onCancel fires for Escape while a recording is active.
    var onPress: (() -> Void)?
    var onRelease: ((TimeInterval) -> Void)?
    var onReleaseAndSend: ((TimeInterval) -> Void)?
    var onCancel: (() -> Void)?
    var onShowHistory: (() -> Void)?
    var onToggleCorrection: (() -> Void)?
    var onToggleRewrite: (() -> Void)?
    var onCycleRewriteStyle: (() -> Void)?
    var onActivateRewriteStyle: ((String) -> Void)?
    /// A press arrived while the app is busy (transcription in flight) and
    /// started nothing. Play feedback so the user
    /// knows the press was received but rejected.
    var onRejectedBusyPress: (() -> Void)?
    var isRecordingActive: (() -> Bool)?
    /// Asks the app whether a new recording would actually start if
    /// onPress fired right now (ready, idle, not transcribing, not
    /// terminating), so that a press the app would silently discard does
    /// not start a gesture. nil (or no callback
    /// installed) is treated as "would start".
    var canStartRecording: (() -> Bool)?

    @discardableResult
    func start() -> Bool {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
                              | (1 << CGEventType.keyUp.rawValue)
                              | (1 << CGEventType.flagsChanged.rawValue)

        let opaqueSelf = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let listener = Unmanaged<HotkeyListener>.fromOpaque(userInfo).takeUnretainedValue()
                let isKeyEvent = type == .keyDown || type == .keyUp || type == .flagsChanged
                let snapshot = HotkeyEventSnapshot(
                    typeRawValue: type.rawValue,
                    keycode: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)),
                    flagsRawValue: event.flags.rawValue,
                    isAutoRepeat: type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                    // NSEvent gives seconds; the raw CGEvent unit depends on the Mac.
                    timestamp: (isKeyEvent ? NSEvent(cgEvent: event)?.timestamp : nil)
                        ?? ProcessInfo.processInfo.systemUptime
                )
                let shouldSuppress = MainActor.assumeIsolated {
                    listener.handleTapCallback(snapshot)
                }
                return shouldSuppress ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: opaqueSelf
        ) else {
            log("CGEvent.tapCreate failed — Input Monitoring permission missing?")
            return false
        }

        self.tap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        log("HotkeyListener: tap active (watching \(hotkey.name))")
        return true
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        transitionState.resetAll()
    }

    /// Replace the current hotkey choice. Safe to call at runtime —
    /// the tap stays bound, only the per-event filter changes.
    func setHotkey(_ choice: HotkeyChoice) {
        self.hotkey = choice
        self.transitionState.resetAll()
        log("HotkeyListener: hotkey changed → \(choice.name)")
    }

    func setHistoryHotkey(_ choice: HotkeyChoice) {
        historyHotkey = choice
        transitionState.resetAll()
        log("HotkeyListener: history hotkey changed → \(choice.name)")
    }

    func setCorrectionHotkey(_ choice: HotkeyChoice) {
        correctionHotkey = choice
        transitionState.resetAll()
        log("HotkeyListener: correction toggle hotkey changed → \(choice.name)")
    }

    func setRewriteHotkey(_ choice: HotkeyChoice) {
        rewriteHotkey = choice
        transitionState.resetAll()
        log("HotkeyListener: rewrite toggle hotkey changed → \(choice.name)")
    }

    func setRewriteStyleHotkey(_ choice: HotkeyChoice) {
        rewriteStyleHotkey = choice
        transitionState.resetAll()
        log("HotkeyListener: rewrite style hotkey changed → \(choice.name)")
    }

    func setCustomStyleHotkeys(_ hotkeys: [CustomStyleHotkey]) {
        customStyleHotkeys = hotkeys
        transitionState.resetAll()
        log("HotkeyListener: custom rewrite style hotkeys changed (\(hotkeys.count))")
    }

    private func handleTapCallback(_ event: HotkeyEventSnapshot) -> Bool {
        if event.typeRawValue == CGEventType.tapDisabledByTimeout.rawValue
            || event.typeRawValue == CGEventType.tapDisabledByUserInput.rawValue {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
                log("HotkeyListener: event tap re-enabled after \(event.typeRawValue)")
            }
            if transitionState.isDictationKeyHeld,
               !CGEventSource.keyState(.combinedSessionState, key: hotkey.keycode) {
                transitionState.dictationKeyReleaseMissed()
            }
            return false
        }

        let result = transitionState.transition(for: event,
                                                hotkey: hotkey,
                                                historyHotkey: historyHotkey,
                                                correctionHotkey: correctionHotkey,
                                                rewriteHotkey: rewriteHotkey,
                                                rewriteStyleHotkey: rewriteStyleHotkey,
                                                customStyleHotkeys: customStyleHotkeys,
                                                isRecording: isRecordingActive?() ?? false,
                                                canStartRecording: canStartRecording?() ?? true)
        dispatchHotkeyActions(result.actions)
        return result.suppress
    }

    private func dispatchHotkeyActions(_ actions: [HotkeyTransitionAction]) {
        guard !actions.isEmpty else { return }
        let detectedAt = ProcessInfo.processInfo.systemUptime

        Task { @MainActor [weak self] in
            self?.performHotkeyActions(actions, detectedAt: detectedAt)
        }
    }

    private func performHotkeyActions(_ actions: [HotkeyTransitionAction], detectedAt: TimeInterval) {
        for action in actions {
            switch action {
            case .press: onPress?()
            case .release: onRelease?(detectedAt)
            case .releaseAndSend: onReleaseAndSend?(detectedAt)
            case .cancel: onCancel?()
            case .showHistory: onShowHistory?()
            case .toggleCorrection: onToggleCorrection?()
            case .toggleRewrite: onToggleRewrite?()
            case .cycleRewriteStyle: onCycleRewriteStyle?()
            case .activateRewriteStyle(let id): onActivateRewriteStyle?(id)
            case .rejectedBusyPress: onRejectedBusyPress?()
            }
        }
    }

    /// Called when the recording stops via a path other than the
    /// hotkey (auto-release at max duration, app quitting, etc.) so
    /// the next press starts a new recording instead of ending this one.
    func resetDictationGesture() {
        transitionState.resetDictationGesture()
    }
}
