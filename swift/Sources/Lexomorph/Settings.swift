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

// MARK: - Settings
//
// Thin wrapper around the app's standard NSUserDefaults domain, so
// settings persist at `~/Library/Preferences/com.local.lexomorph.plist`.
// One property per user-visible setting; defaults are returned inline
// by each getter when the key is missing, rather than via a central
// `register()` call.

final class Settings: @unchecked Sendable {
    private static let keyHotkeyKeycode = "hotkey_keycode"
    private static let keyHotkeyModifiers = "hotkey_modifiers"
    private static let keyEnterHotkeyKeycode = "enter_hotkey_keycode"
    private static let keyEnterHotkeyModifiers = "enter_hotkey_modifiers"
    private static let keyHistoryHotkeyKeycode = "history_hotkey_keycode"
    private static let keyHistoryHotkeyModifiers = "history_hotkey_modifiers"
    private static let keyCorrectionHotkeyKeycode = "correction_hotkey_keycode"
    private static let keyCorrectionHotkeyModifiers = "correction_hotkey_modifiers"
    private static let keyRewriteToggleHotkeyKeycode = "rewrite_toggle_hotkey_keycode"
    private static let keyRewriteToggleHotkeyModifiers = "rewrite_toggle_hotkey_modifiers"
    private static let keyRewriteStyleHotkeyKeycode = "rewrite_style_hotkey_keycode"
    private static let keyRewriteStyleHotkeyModifiers = "rewrite_style_hotkey_modifiers"
    private static let keyPrimaryCompletionBehavior = "primary_completion_behavior_v1"
    private static let keyAlternateCompletionEnabled = "alternate_completion_enabled_v1"
    private static let keyInterfaceLanguage = "interface_language"
    private static let keyTriggerMode = "trigger_mode"
    private static let keyPasteSuffix = "paste_suffix"
    private static let keyRecentTranscripts = "recent_transcripts"
    private static let keyRecentTranscriptHistory = "recent_transcript_history"
    private static let keyRecentTranscriptEntries = "recent_transcript_entries_v1"
    private static let keyDailyDictationUsage = "daily_dictation_usage_v1"
    private static let keyDidImportDictationUsageLog = "did_import_dictation_usage_log_v1"
    private static let keyShowRecordingWaveform = "show_recording_waveform"
    private static let keyRecordingHUDRecordingColor = "recording_hud_recording_color"
    private static let keyRecordingHUDTranscribingColor = "recording_hud_transcribing_color"
    private static let keyRecordingHUDCorrectingColor = "recording_hud_correcting_color"
    private static let keyRecordingHUDBackgroundStyle = "recording_hud_background_style"
    private static let keyRecordingHUDSize = "recording_hud_size"
    private static let keyRecordingHUDDisplayMode = "recording_hud_display_mode"
    private static let legacyKeyShowRecordingIndicator = "show_recording_indicator"
    private static let keyMuteWhileRecording = "mute_while_recording"
    private static let keyAutoStopOnSilenceEnabled = "auto_stop_on_silence_enabled"
    private static let keyAutoStopSilenceSeconds = "auto_stop_silence_seconds"
    private static let keyPlayFeedbackSounds = "play_feedback_sounds"
    private static let keyShowInDock = "show_in_dock"
    private static let keyInputDevice = "input_device"
    private static let keyCheckForUpdates = "check_for_updates"
    private static let keyLastUpdateCheckAt = "last_update_check_at"
    private static let keyLastUpdateCheckSource = "last_update_check_source"
    private static let keyLastUpdateCheckResult = "last_update_check_result"
    private static let keyLastUpdateCheckVersion = "last_update_check_version"
    private static let keyUpdateReminderPausedVersion = "update_reminder_paused_version"
    private static let keyUpdateReminderPausedUntil = "update_reminder_paused_until"
    private static let keyLastSeenVersion = "last_seen_version"
    private static let keySkippedVersions = "skipped_versions"
    private static let keyTranscriptCorrections = "transcript_corrections"
    private static let keyTranscriptCorrectionsSyncFile = "transcript_corrections_sync_file"
    private static let keyDidMigrateTranscriptCorrectionsToSQLite = "did_migrate_transcript_corrections_to_sqlite_v1"
    private static let keyAutoLearnVocabularyEnabled = "auto_learn_vocabulary_enabled_v1"
    private static let keyPersonalLearningEnabled = "personal_learning_enabled_v1"
    private static let keyPersonalModelReceive = "personal_model_receive_v1"
    private static let keyPersonalModelShared = "personal_model_shared_v1"
    private static let keyPersonalModelClaimPending = "personal_model_claim_pending_v1"
    private static let keyPersonalModelWithdrawPending = "personal_model_withdraw_pending_v1"
    private static let keyPersonalModelLearnerName = "personal_model_learner_name_v1"
    private static let keyLearningTeacherIsServer = "learning_teacher_is_server_v1"
    private static let keyLearningTeacherBaseURL = "learning_teacher_base_url_v1"
    private static let keyLearningTeacherAPIKey = "learning_teacher_api_key_v1"
    private static let keyLearningTeacherModelName = "learning_teacher_model_name_v1"
    private static let keyAsrHotwordsEnabled = "asr_hotwords_enabled_v1"
    private static let keyAsrHotwordsStrength = "asr_hotwords_strength_v1"
    // Account sync of the vocabulary (spec vocabulary-hygiene-and-sync §4.1).
    private static let keyVocabularySyncEnabled = "vocabulary_sync_enabled_v1"
    private static let keyVocabularySyncServerURL = "vocabulary_sync_server_url_v1"
    private static let keyVocabularySyncEmail = "vocabulary_sync_email_v1"
    private static let keyVocabularySyncLastServerRevision = "vocabulary_sync_last_server_revision_v1"
    private static let keyVocabularySyncLastPushedLocalStamp = "vocabulary_sync_last_pushed_local_stamp_v1"
    private static let keyVocabularySyncLastSyncAt = "vocabulary_sync_last_sync_at_v1"
    private static let keyVocabularySyncLastError = "vocabulary_sync_last_error_v1"
    private static let keyDictationLanguage = "dictation_language"
    private static let keySpeechModelProfile = "speech_model_profile"
    private static let keyInitialSpeechModelChoiceRequired = "initial_speech_model_choice_required"
    private static let keyRemoveFinalPeriod = "remove_final_period_v1"
    private static let keyRemoveFillerWords = "remove_filler_words"
    private static let keyEnabledFillerPresetKeys = "enabled_filler_preset_keys"
    private static let keyCustomFillerWords = "custom_filler_words"
    private static let keyDisabledCustomFillerWords = "disabled_custom_filler_words"
    private static let keyNormalizeNumbersToDigits = "normalize_numbers_to_digits"
    // The retired ASR "Use GPU (Vulkan)" toggle. Speech recognition is CPU
    // only now; the key is read once more, as the inherited default of
    // `llmUseGPU` (see there), and never written.
    private static let keyLegacyASRUseGPU = "parakeet_use_gpu"
    // Independent GPU toggle for the bundled LLM postprocessing host
    // (correction + rewrite). Deliberately separate from `parakeet_use_gpu`:
    // the ASR benchmark showed Vulkan degrades ASR accuracy on this
    // RX 6600/MoltenVK, while the LLM host is exactly where Vulkan pays off
    // (~35 tok/s). A user may therefore run ASR on CPU and the LLM on GPU
    // independently. Unset, it inherits `parakeet_use_gpu` (see `llmUseGPU`)
    // — never forced on by default.
    private static let keyLLMUseGPU = "llm_use_gpu_v1"
    private static let keyEnterDelayMilliseconds = "enter_delay_milliseconds_v1"
    private static let keyActiveRunMarker = "active_run_marker"
    private static let keyAgentEnabled = "agent_enabled"
    private static let keyTextPostprocessingMode = "text_postprocessing_mode_v1"
    private static let keyLLMEngineBackend = "llm_engine_backend_v1"
    private static let keyLLMCustomBaseURL = "llm_custom_base_url_v1"
    private static let keyLLMCustomAPIKey = "llm_custom_api_key_v1"
    private static let keyLLMCustomModelName = "llm_custom_model_name_v1"
    /// Shared by the correction and rewrite endpoints. On by default:
    /// remote providers are commonly reachable only through the proxy.
    /// Local-network addresses bypass it unconditionally.
    private static let keyLLMUseSystemProxy = "llm_use_system_proxy_v1"
    // Tiered correction + rewrite (docs/specs/rewrite-tiered-correction-
    // spec.md §4). Rewrite keys are fully independent from the
    // llm_* correction keys above on purpose: correction and rewrite are
    // two separately-toggleable functions, each able to point at its own
    // OpenAI-compatible endpoint.
    private static let keyCorrectionModelTier = "correction_model_tier_v1"
    private static let keyCorrectionBundledModel = "correction_bundled_model_v2"
    private static let keyRewriteEnabled = "rewrite_enabled_v1"
    /// Punctuation restoration: the last text stage, after correction and
    /// rewrite (PunctuationRestoration.swift). Off by default.
    private static let keyPunctuationRestorationEnabled = "punctuation_restoration_enabled_v1"
    private static let keyPunctuationModel = "punctuation_model_v1"
    private static let keyRewriteStyle = "rewrite_style_v1"
    private static let keyCustomRewriteStyles = "rewrite_custom_styles_v1"
    private static let keyCustomRewriteStyleTombstones = "rewrite_custom_style_tombstones_v1"
    private static let keyRewritePromptStamps = "rewrite_system_prompt_stamps_v1"
    private static let keySystemPromptStamps = "system_prompt_stamps_v1"
    private static let keyFillerSyncStamps = "filler_sync_stamps_v1"
    private static let keyFillerSyncTombstones = "filler_sync_tombstones_v1"
    private static let keySyncedPrefStamps = "synced_pref_stamps_v1"
    private static let keyUsageDeviceID = "usage_sync_device_id_v1"
    private static let keyUsageSyncLastSent = "usage_sync_last_sent_v1"
    private static let keyRemoteDailyUsage = "remote_daily_usage_v1"
    private static let keyRewriteBundledModel = "rewrite_bundled_model_v1"
    private static let keyRewriteBundledModelV2 = "rewrite_bundled_model_v2"
    private static let keyCorrectionSystemPrompt = "correction_system_prompt_v1"
    private static func keyRewriteSystemPrompt(_ style: RewriteStyle) -> String {
        "rewrite_system_prompt_\(style.rawValue)_v1"
    }
    private static let keyRewriteEngineBackend = "rewrite_engine_backend_v1"
    private static let keyRewriteCustomBaseURL = "rewrite_custom_base_url_v1"
    private static let keyRewriteCustomAPIKey = "rewrite_custom_api_key_v1"
    private static let keyRewriteCustomModelName = "rewrite_custom_model_name_v1"

    private let defaults: UserDefaults
    private var styleChangeHandler: (@Sendable () -> Void)?
    private let styleChangeLock = NSLock()
    let vocabularyStore: VocabularyStore

    static let shared = Settings()

    init(defaults: UserDefaults = .standard, vocabularyStore: VocabularyStore? = nil) {
        self.defaults = defaults
        self.vocabularyStore = vocabularyStore ?? Self.openDefaultVocabularyStore()
        migrateLegacyTranscriptCorrectionsIfNeeded()
    }

    /// A writable Application Support directory is a basic launch
    /// precondition this app already relies on elsewhere (model files,
    /// logs) — not a scenario worth chained fallbacks for. The one
    /// fallback kept here is an in-memory store so a single bad launch
    /// degrades to "corrections don't persist this run" instead of a
    /// crash, since corrections are a convenience feature, not core
    /// dictation functionality.
    private static func openDefaultVocabularyStore() -> VocabularyStore {
        do {
            let dbURL = try lexomorphApplicationSupportDirectory()
                .appendingPathComponent("corrections.sqlite", isDirectory: false)
            return try VocabularyStore(fileURL: dbURL)
        } catch {
            log("settings: failed to open vocabulary store at the app support path, falling back to an in-memory store for this run: \(error)")
            return VocabularyStore.inMemoryFallback()
        }
    }

    private func migrateLegacyTranscriptCorrectionsIfNeeded() {
        // If openDefaultVocabularyStore() had to fall back to an
        // in-memory store (e.g. the on-disk DB is corrupted or locked),
        // never let migration "complete" against it: upserts would only
        // ever live in memory, and marking migration done + deleting the
        // UserDefaults copy here would destroy the user's entire
        // correction history the moment the process exits, with no
        // retry. Skip so a future launch where the real store opens can
        // retry migration correctly. See C2 in the final-review fix report.
        guard !vocabularyStore.isEphemeral else {
            log("settings: vocabulary store is ephemeral (in-memory fallback); skipping legacy migration so the UserDefaults copy survives for a future real attempt")
            return
        }
        guard !defaults.bool(forKey: Self.keyDidMigrateTranscriptCorrectionsToSQLite) else { return }

        guard let data = defaults.data(forKey: Self.keyTranscriptCorrections) else {
            defaults.set(true, forKey: Self.keyDidMigrateTranscriptCorrectionsToSQLite)
            return
        }
        do {
            let legacy = try TranscriptCorrectionsTransfer.decode(data)
            var migratedCount = 0
            for correction in normalizedTranscriptCorrections(legacy) {
                do {
                    _ = try vocabularyStore.upsert(source: correction.source, replacement: correction.replacement, origin: .manual)
                    migratedCount += 1
                } catch {
                    log("settings: failed to migrate one legacy correction (source: \(correction.source)): \(error)")
                }
            }
            defaults.removeObject(forKey: Self.keyTranscriptCorrections)
            defaults.set(true, forKey: Self.keyDidMigrateTranscriptCorrectionsToSQLite)
            log("settings: migrated \(migratedCount) of \(legacy.count) legacy transcript corrections into SQLite")
        } catch {
            log("settings: legacy transcript correction migration failed, leaving UserDefaults copy in place: \(error)")
        }
    }

    @discardableResult
    func refreshFromDisk() -> Bool {
        defaults.synchronize()
    }

    var hotkeyKeycode: CGKeyCode {
        get {
            normalizedHotkeyKeycode(storedValue: defaults.object(forKey: Self.keyHotkeyKeycode))
                ?? DEFAULT_HOTKEY_KEYCODE
        }
        set {
            let normalized = normalizedHotkeyKeycode(storedValue: NSNumber(value: Int(newValue)))
                ?? DEFAULT_HOTKEY_KEYCODE
            defaults.set(Int(normalized), forKey: Self.keyHotkeyKeycode)
        }
    }

    var hotkeyModifiers: CGEventFlags {
        get {
            let raw = defaults.object(forKey: Self.keyHotkeyModifiers) as? NSNumber
            return CGEventFlags(rawValue: raw?.uint64Value ?? 0)
                .intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
        }
        set {
            defaults.set(NSNumber(value: newValue.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK).rawValue),
                         forKey: Self.keyHotkeyModifiers)
        }
    }

    var configuredHotkey: HotkeyChoice {
        hotkeyChoice(forKeycode: hotkeyKeycode, modifiers: hotkeyModifiers)
    }

    func setConfiguredHotkey(_ choice: HotkeyChoice) {
        hotkeyKeycode = choice.keycode
        hotkeyModifiers = choice.requiredModifiers
    }

    var enterHotkeyKeycode: CGKeyCode {
        get {
            normalizedHotkeyKeycode(storedValue: defaults.object(forKey: Self.keyEnterHotkeyKeycode))
                ?? RIGHT_COMMAND_KEYCODE
        }
        set {
            let normalized = normalizedHotkeyKeycode(storedValue: NSNumber(value: Int(newValue)))
                ?? RIGHT_COMMAND_KEYCODE
            defaults.set(Int(normalized), forKey: Self.keyEnterHotkeyKeycode)
        }
    }

    var enterHotkeyModifiers: CGEventFlags {
        get {
            let raw = defaults.object(forKey: Self.keyEnterHotkeyModifiers) as? NSNumber
            if raw == nil { return .maskAlternate }
            return CGEventFlags(rawValue: raw?.uint64Value ?? 0)
                .intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
        }
        set {
            defaults.set(NSNumber(value: newValue.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK).rawValue),
                         forKey: Self.keyEnterHotkeyModifiers)
        }
    }

    var configuredEnterHotkey: HotkeyChoice {
        hotkeyChoice(forKeycode: enterHotkeyKeycode, modifiers: enterHotkeyModifiers)
    }

    func setConfiguredEnterHotkey(_ choice: HotkeyChoice) {
        enterHotkeyKeycode = choice.keycode
        enterHotkeyModifiers = choice.requiredModifiers
    }

    var primaryCompletionBehavior: DictationCompletionBehavior {
        get {
            guard let raw = defaults.string(forKey: Self.keyPrimaryCompletionBehavior),
                  let behavior = DictationCompletionBehavior(rawValue: raw) else {
                // Preserve the behavior of releases before v0.2.35.
                return .insert
            }
            return behavior
        }
        set { defaults.set(newValue.rawValue, forKey: Self.keyPrimaryCompletionBehavior) }
    }

    var alternateCompletionEnabled: Bool {
        get {
            guard defaults.object(forKey: Self.keyAlternateCompletionEnabled) != nil else {
                // The alternate finish shortcut was always enabled before v0.2.35.
                return true
            }
            return defaults.bool(forKey: Self.keyAlternateCompletionEnabled)
        }
        set { defaults.set(newValue, forKey: Self.keyAlternateCompletionEnabled) }
    }

    /// Delay between pasting the transcribed text and posting the
    /// Return key when the completion behavior includes "+ Enter".
    /// Some apps (Electron, VMs) need a beat to process the paste
    /// before they can handle a keystroke. Stored in milliseconds;
    /// the default (120) matches the original hardcoded constant.
    var enterDelayMilliseconds: Int {
        get {
            guard defaults.object(forKey: Self.keyEnterDelayMilliseconds) != nil else {
                return 120
            }
            return max(0, min(500, defaults.integer(forKey: Self.keyEnterDelayMilliseconds)))
        }
        set { defaults.set(max(0, min(500, newValue)), forKey: Self.keyEnterDelayMilliseconds) }
    }

    var historyHotkeyKeycode: CGKeyCode {
        get {
            normalizedHotkeyKeycode(storedValue: defaults.object(forKey: Self.keyHistoryHotkeyKeycode))
                ?? RIGHT_COMMAND_KEYCODE
        }
        set {
            let normalized = normalizedHotkeyKeycode(storedValue: NSNumber(value: Int(newValue)))
                ?? RIGHT_COMMAND_KEYCODE
            defaults.set(Int(normalized), forKey: Self.keyHistoryHotkeyKeycode)
        }
    }

    var historyHotkeyModifiers: CGEventFlags {
        get {
            let raw = defaults.object(forKey: Self.keyHistoryHotkeyModifiers) as? NSNumber
            if raw == nil { return .maskShift }
            return CGEventFlags(rawValue: raw?.uint64Value ?? 0)
                .intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
        }
        set {
            defaults.set(NSNumber(value: newValue.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK).rawValue),
                         forKey: Self.keyHistoryHotkeyModifiers)
        }
    }

    var configuredHistoryHotkey: HotkeyChoice {
        hotkeyChoice(forKeycode: historyHotkeyKeycode, modifiers: historyHotkeyModifiers)
    }

    func setConfiguredHistoryHotkey(_ choice: HotkeyChoice) {
        historyHotkeyKeycode = choice.keycode
        historyHotkeyModifiers = choice.requiredModifiers
    }

    var correctionHotkeyKeycode: CGKeyCode {
        get {
            normalizedHotkeyKeycode(storedValue: defaults.object(forKey: Self.keyCorrectionHotkeyKeycode))
                ?? LEFT_COMMAND_KEYCODE
        }
        set {
            let normalized = normalizedHotkeyKeycode(storedValue: NSNumber(value: Int(newValue)))
                ?? LEFT_COMMAND_KEYCODE
            defaults.set(Int(normalized), forKey: Self.keyCorrectionHotkeyKeycode)
        }
    }

    var correctionHotkeyModifiers: CGEventFlags {
        get {
            let raw = defaults.object(forKey: Self.keyCorrectionHotkeyModifiers) as? NSNumber
            if raw == nil { return [] }
            return CGEventFlags(rawValue: raw?.uint64Value ?? 0)
                .intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
        }
        set {
            defaults.set(NSNumber(value: newValue.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK).rawValue),
                         forKey: Self.keyCorrectionHotkeyModifiers)
        }
    }

    var configuredCorrectionHotkey: HotkeyChoice {
        hotkeyChoice(forKeycode: correctionHotkeyKeycode, modifiers: correctionHotkeyModifiers)
    }

    func setConfiguredCorrectionHotkey(_ choice: HotkeyChoice) {
        correctionHotkeyKeycode = choice.keycode
        correctionHotkeyModifiers = choice.requiredModifiers
    }

    var rewriteToggleHotkeyKeycode: CGKeyCode {
        get {
            normalizedHotkeyKeycode(storedValue: defaults.object(forKey: Self.keyRewriteToggleHotkeyKeycode))
                ?? 105 // F13
        }
        set {
            let normalized = normalizedHotkeyKeycode(storedValue: NSNumber(value: Int(newValue)))
                ?? 105 // F13
            defaults.set(Int(normalized), forKey: Self.keyRewriteToggleHotkeyKeycode)
        }
    }

    var rewriteToggleHotkeyModifiers: CGEventFlags {
        get {
            let raw = defaults.object(forKey: Self.keyRewriteToggleHotkeyModifiers) as? NSNumber
            if raw == nil { return [] }
            return CGEventFlags(rawValue: raw?.uint64Value ?? 0)
                .intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
        }
        set {
            defaults.set(NSNumber(value: newValue.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK).rawValue),
                         forKey: Self.keyRewriteToggleHotkeyModifiers)
        }
    }

    var rewriteStyleHotkeyKeycode: CGKeyCode {
        get {
            normalizedHotkeyKeycode(storedValue: defaults.object(forKey: Self.keyRewriteStyleHotkeyKeycode))
                ?? 107 // F14
        }
        set {
            let normalized = normalizedHotkeyKeycode(storedValue: NSNumber(value: Int(newValue)))
                ?? 107 // F14
            defaults.set(Int(normalized), forKey: Self.keyRewriteStyleHotkeyKeycode)
        }
    }

    var rewriteStyleHotkeyModifiers: CGEventFlags {
        get {
            let raw = defaults.object(forKey: Self.keyRewriteStyleHotkeyModifiers) as? NSNumber
            if raw == nil { return [] }
            return CGEventFlags(rawValue: raw?.uint64Value ?? 0)
                .intersection(HOTKEY_SHORTCUT_MODIFIER_MASK)
        }
        set {
            defaults.set(NSNumber(value: newValue.intersection(HOTKEY_SHORTCUT_MODIFIER_MASK).rawValue),
                         forKey: Self.keyRewriteStyleHotkeyModifiers)
        }
    }

    var configuredRewriteToggleHotkey: HotkeyChoice {
        hotkeyChoice(forKeycode: rewriteToggleHotkeyKeycode, modifiers: rewriteToggleHotkeyModifiers)
    }

    func setConfiguredRewriteToggleHotkey(_ choice: HotkeyChoice) {
        rewriteToggleHotkeyKeycode = choice.keycode
        rewriteToggleHotkeyModifiers = choice.requiredModifiers
    }

    var configuredRewriteStyleHotkey: HotkeyChoice {
        hotkeyChoice(forKeycode: rewriteStyleHotkeyKeycode, modifiers: rewriteStyleHotkeyModifiers)
    }

    func setConfiguredRewriteStyleHotkey(_ choice: HotkeyChoice) {
        rewriteStyleHotkeyKeycode = choice.keycode
        rewriteStyleHotkeyModifiers = choice.requiredModifiers
    }

    var interfaceLanguage: InterfaceLanguage {
        get {
            guard let raw = defaults.string(forKey: Self.keyInterfaceLanguage),
                  let language = InterfaceLanguage(rawValue: raw) else {
                return .resolvedSystemDefault
            }
            return language
        }
        set {
            let previous = defaults.string(forKey: Self.keyInterfaceLanguage)
            defaults.set(newValue.rawValue, forKey: Self.keyInterfaceLanguage)
            if previous != newValue.rawValue { recordSyncedPrefLocalChange("interface_language") }
        }
    }

    var triggerMode: TriggerMode {
        get {
            if let v = defaults.string(forKey: Self.keyTriggerMode), let m = TriggerMode(rawValue: v) {
                return m
            }
            return .toggle
        }
        set { defaults.set(newValue.rawValue, forKey: Self.keyTriggerMode) }
    }

    var agentEnabled: Bool {
        get {
            if defaults.object(forKey: Self.keyAgentEnabled) == nil { return true }
            return defaults.bool(forKey: Self.keyAgentEnabled)
        }
        set { defaults.set(newValue, forKey: Self.keyAgentEnabled) }
    }

    var pasteSuffix: PasteSuffix {
        get {
            if let v = defaults.string(forKey: Self.keyPasteSuffix), let s = PasteSuffix(rawValue: v) {
                return s
            }
            return .appendSpace
        }
        set {
            let previous = pasteSuffix
            defaults.set(newValue.rawValue, forKey: Self.keyPasteSuffix)
            if previous != newValue { recordSyncedPrefLocalChange("paste_suffix") }
        }
    }

    var recentTranscriptLimit: RecentTranscriptLimit {
        get {
            parseRecentTranscriptLimit(storedValue: defaults.object(forKey: Self.keyRecentTranscripts))
                ?? DEFAULT_RECENT_TRANSCRIPT_LIMIT
        }
        set { defaults.set(newValue.rawValue, forKey: Self.keyRecentTranscripts) }
    }

    var recentTranscriptHistory: [String] {
        get {
            let stored = defaults.stringArray(forKey: Self.keyRecentTranscriptHistory) ?? []
            return Array(
                stored.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(TRANSCRIPT_HISTORY_ARCHIVE_MAX_ENTRIES)
            )
        }
        set {
            let cleaned = Array(
                newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(TRANSCRIPT_HISTORY_ARCHIVE_MAX_ENTRIES)
            )
            if cleaned.isEmpty {
                defaults.removeObject(forKey: Self.keyRecentTranscriptHistory)
            } else {
                defaults.set(cleaned, forKey: Self.keyRecentTranscriptHistory)
            }
            defaults.removeObject(forKey: Self.keyRecentTranscriptEntries)
        }
    }

    var recentTranscriptEntries: [TranscriptHistoryEntry] {
        get {
            if let data = defaults.data(forKey: Self.keyRecentTranscriptEntries),
               let decoded = try? JSONDecoder().decode([TranscriptHistoryEntry].self, from: data) {
                let cleaned = decoded.compactMap { entry -> TranscriptHistoryEntry? in
                    let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return TranscriptHistoryEntry(
                        text: text,
                        transcriptionDurationSeconds: entry.transcriptionDurationSeconds,
                        asrTiming: entry.asrTiming
                    )
                }
                return limitedTranscriptHistoryArchive(cleaned)
            }

            return recentTranscriptHistory.map { TranscriptHistoryEntry(text: $0) }
        }
        set {
            let cleaned = limitedTranscriptHistoryArchive(
                newValue.compactMap { entry -> TranscriptHistoryEntry? in
                    let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    return TranscriptHistoryEntry(
                        text: text,
                        transcriptionDurationSeconds: entry.transcriptionDurationSeconds,
                        asrTiming: entry.asrTiming
                    )
                }
            )

            guard !cleaned.isEmpty else {
                defaults.removeObject(forKey: Self.keyRecentTranscriptEntries)
                defaults.removeObject(forKey: Self.keyRecentTranscriptHistory)
                return
            }

            if let data = try? JSONEncoder().encode(cleaned) {
                defaults.set(data, forKey: Self.keyRecentTranscriptEntries)
            }
            defaults.set(cleaned.map(\.text), forKey: Self.keyRecentTranscriptHistory)
        }
    }

    var dailyDictationUsage: [DailyDictationUsage] {
        get {
            guard let data = defaults.data(forKey: Self.keyDailyDictationUsage),
                  let decoded = try? JSONDecoder().decode([DailyDictationUsage].self, from: data) else {
                return []
            }
            return mergedDailyDictationUsage(decoded)
        }
        set {
            let cleaned = mergedDailyDictationUsage(newValue)
            guard !cleaned.isEmpty else {
                defaults.removeObject(forKey: Self.keyDailyDictationUsage)
                return
            }
            if let data = try? JSONEncoder().encode(cleaned) {
                defaults.set(data, forKey: Self.keyDailyDictationUsage)
            }
        }
    }

    var didImportDictationUsageLog: Bool {
        get { defaults.bool(forKey: Self.keyDidImportDictationUsageLog) }
        set { defaults.set(newValue, forKey: Self.keyDidImportDictationUsageLog) }
    }

    var showRecordingWaveform: Bool {
        get {
            if defaults.object(forKey: Self.keyShowRecordingWaveform) != nil {
                return defaults.bool(forKey: Self.keyShowRecordingWaveform)
            }
            if defaults.object(forKey: Self.legacyKeyShowRecordingIndicator) != nil {
                return defaults.bool(forKey: Self.legacyKeyShowRecordingIndicator)
            }
            return true
        }
        set { defaults.set(newValue, forKey: Self.keyShowRecordingWaveform) }
    }

    var recordingHUDRecordingColor: RecordingHUDAccentColor {
        get {
            guard let raw = defaults.string(forKey: Self.keyRecordingHUDRecordingColor),
                  let color = RecordingHUDAccentColor(rawValue: raw) else {
                return .red
            }
            return color
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.keyRecordingHUDRecordingColor)
            defaults.synchronize()
        }
    }

    var recordingHUDTranscribingColor: RecordingHUDAccentColor {
        get {
            guard let raw = defaults.string(forKey: Self.keyRecordingHUDTranscribingColor),
                  let color = RecordingHUDAccentColor(rawValue: raw) else {
                return .blue
            }
            return color
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.keyRecordingHUDTranscribingColor)
            defaults.synchronize()
        }
    }

    /// Second accent of the `.correcting` (LLM improvement) HUD animation: the
    /// bars form a left->right gradient from `recordingHUDTranscribingColor`
    /// to this color, so the AI pass reads as the transcription wave being
    /// "re-written" into a new color.
    var recordingHUDCorrectingColor: RecordingHUDAccentColor {
        get {
            guard let raw = defaults.string(forKey: Self.keyRecordingHUDCorrectingColor),
                  let color = RecordingHUDAccentColor(rawValue: raw) else {
                return .purple
            }
            return color
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.keyRecordingHUDCorrectingColor)
            defaults.synchronize()
        }
    }

    var recordingHUDBackgroundStyle: RecordingHUDBackgroundStyle {
        get {
            guard let raw = defaults.string(forKey: Self.keyRecordingHUDBackgroundStyle),
                  let style = RecordingHUDBackgroundStyle(rawValue: raw) else {
                return .system
            }
            return style
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.keyRecordingHUDBackgroundStyle)
            defaults.synchronize()
        }
    }

    var recordingHUDSize: RecordingHUDSize {
        get {
            guard let raw = defaults.string(forKey: Self.keyRecordingHUDSize),
                  let size = RecordingHUDSize(rawValue: raw) else {
                return .standard
            }
            return size
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.keyRecordingHUDSize)
            defaults.synchronize()
        }
    }

    var recordingHUDDisplayMode: RecordingHUDDisplayMode {
        get {
            guard let raw = defaults.string(forKey: Self.keyRecordingHUDDisplayMode),
                  let mode = RecordingHUDDisplayMode(rawValue: raw) else {
                return .levelBars
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Self.keyRecordingHUDDisplayMode)
            defaults.synchronize()
        }
    }

    var muteWhileRecording: Bool {
        get {
            if defaults.object(forKey: Self.keyMuteWhileRecording) == nil { return true }
            return defaults.bool(forKey: Self.keyMuteWhileRecording)
        }
        set { defaults.set(newValue, forKey: Self.keyMuteWhileRecording) }
    }

    var autoStopOnSilenceEnabled: Bool {
        get { defaults.bool(forKey: Self.keyAutoStopOnSilenceEnabled) }
        set { defaults.set(newValue, forKey: Self.keyAutoStopOnSilenceEnabled) }
    }

    var autoStopSilenceSeconds: Int {
        get {
            guard defaults.object(forKey: Self.keyAutoStopSilenceSeconds) != nil else { return 5 }
            return max(1, min(10, defaults.integer(forKey: Self.keyAutoStopSilenceSeconds)))
        }
        set { defaults.set(max(1, min(10, newValue)), forKey: Self.keyAutoStopSilenceSeconds) }
    }

    var playFeedbackSounds: Bool {
        get {
            if defaults.object(forKey: Self.keyPlayFeedbackSounds) == nil { return true }
            return defaults.bool(forKey: Self.keyPlayFeedbackSounds)
        }
        set { defaults.set(newValue, forKey: Self.keyPlayFeedbackSounds) }
    }

    var showInDock: Bool {
        get {
            if defaults.object(forKey: Self.keyShowInDock) == nil { return false }
            return defaults.bool(forKey: Self.keyShowInDock)
        }
        set { defaults.set(newValue, forKey: Self.keyShowInDock) }
    }

    var inputDevice: String {
        get {
            guard let raw = defaults.string(forKey: Self.keyInputDevice),
                  let normalized = normalizedInputDevicePreference(raw) else {
                return ""
            }
            return normalized
        }
        set {
            if let normalized = normalizedInputDevicePreference(newValue) {
                defaults.set(normalized, forKey: Self.keyInputDevice)
            } else {
                defaults.removeObject(forKey: Self.keyInputDevice)
            }
        }
    }

    var checkForUpdates: Bool {
        get {
            if defaults.object(forKey: Self.keyCheckForUpdates) == nil { return false }
            return defaults.bool(forKey: Self.keyCheckForUpdates)
        }
        set { defaults.set(newValue, forKey: Self.keyCheckForUpdates) }
    }

    var lastUpdateCheckAt: Date? {
        get { defaults.object(forKey: Self.keyLastUpdateCheckAt) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.keyLastUpdateCheckAt)
            } else {
                defaults.removeObject(forKey: Self.keyLastUpdateCheckAt)
            }
        }
    }

    var lastUpdateCheckSource: UpdateCheckSource? {
        get {
            guard let raw = defaults.string(forKey: Self.keyLastUpdateCheckSource) else {
                return nil
            }
            return UpdateCheckSource(rawValue: raw)
        }
        set {
            if let newValue {
                defaults.set(newValue.rawValue, forKey: Self.keyLastUpdateCheckSource)
            } else {
                defaults.removeObject(forKey: Self.keyLastUpdateCheckSource)
            }
        }
    }

    var lastUpdateCheckResult: UpdateCheckResult? {
        get {
            guard let raw = defaults.string(forKey: Self.keyLastUpdateCheckResult) else {
                return nil
            }
            return UpdateCheckResult(rawValue: raw)
        }
        set {
            if let newValue {
                defaults.set(newValue.rawValue, forKey: Self.keyLastUpdateCheckResult)
            } else {
                defaults.removeObject(forKey: Self.keyLastUpdateCheckResult)
            }
        }
    }

    var lastUpdateCheckVersion: String {
        get {
            guard let raw = defaults.string(forKey: Self.keyLastUpdateCheckVersion),
                  let normalized = normalizedStoredAppVersion(raw) else {
                return ""
            }
            return normalized
        }
        set {
            if let normalized = normalizedStoredAppVersion(newValue) {
                defaults.set(normalized, forKey: Self.keyLastUpdateCheckVersion)
            } else {
                defaults.removeObject(forKey: Self.keyLastUpdateCheckVersion)
            }
        }
    }

    /// "Remind me later" pause state, persisted so a relaunch inside
    /// the 24 h window does not re-prompt ~30 s after launch. Both
    /// halves are validated independently and corrupt stored values
    /// degrade to nil; LexomorphApp treats a missing half as "no pause"
    /// and clears the leftover at startup.
    var updateReminderPausedVersion: String? {
        get {
            guard let raw = defaults.string(forKey: Self.keyUpdateReminderPausedVersion),
                  let normalized = normalizedStoredAppVersion(raw) else {
                return nil
            }
            return normalized
        }
        set {
            if let newValue, let normalized = normalizedStoredAppVersion(newValue) {
                defaults.set(normalized, forKey: Self.keyUpdateReminderPausedVersion)
            } else {
                defaults.removeObject(forKey: Self.keyUpdateReminderPausedVersion)
            }
        }
    }

    var updateReminderPausedUntil: Date? {
        get {
            normalizedUpdateReminderPauseExpiry(
                storedValue: defaults.object(forKey: Self.keyUpdateReminderPausedUntil)
            )
        }
        set {
            if let newValue,
               normalizedUpdateReminderPauseExpiry(storedValue: newValue) != nil {
                defaults.set(newValue, forKey: Self.keyUpdateReminderPausedUntil)
            } else {
                defaults.removeObject(forKey: Self.keyUpdateReminderPausedUntil)
            }
        }
    }

    var lastSeenVersion: String {
        get {
            guard let raw = defaults.string(forKey: Self.keyLastSeenVersion),
                  let normalized = normalizedStoredAppVersion(raw) else {
                return ""
            }
            return normalized
        }
        set {
            if let normalized = normalizedStoredAppVersion(newValue) {
                defaults.set(normalized, forKey: Self.keyLastSeenVersion)
            } else {
                defaults.removeObject(forKey: Self.keyLastSeenVersion)
            }
        }
    }

    var skippedVersions: [String] {
        get {
            normalizedSkippedUpdateVersions(
                (defaults.array(forKey: Self.keySkippedVersions) as? [String]) ?? []
            )
        }
        set {
            let versions = normalizedSkippedUpdateVersions(newValue)
            if versions.isEmpty {
                defaults.removeObject(forKey: Self.keySkippedVersions)
            } else {
                defaults.set(versions, forKey: Self.keySkippedVersions)
            }
        }
    }

    var autoLearnVocabularyEnabled: Bool {
        get {
            defaults.object(forKey: Self.keyAutoLearnVocabularyEnabled) as? Bool ?? true
        }
        set {
            let previous = autoLearnVocabularyEnabled
            defaults.set(newValue, forKey: Self.keyAutoLearnVocabularyEnabled)
            if previous != newValue { recordSyncedPrefLocalChange("auto_learn_vocabulary") }
        }
    }

    /// Keep dictations on this Mac and let the speech model learn from their
    /// corrections (PersonalLearning.swift). Off until the user turns it on;
    /// off also means the original model is used, unless a personal one comes
    /// from another device. The choice is per machine and never synced.
    var personalLearningEnabled: Bool {
        get { defaults.object(forKey: Self.keyPersonalLearningEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Self.keyPersonalLearningEnabled) }
    }

    /// Learn here, use what another device of the account learned, or neither.
    var personalModelMode: PersonalModelMode {
        get { personalLearningEnabled ? .learn : defaults.bool(forKey: Self.keyPersonalModelReceive) ? .receive : .off }
        set {
            if newValue == .learn, personalModelMode != .learn, personalModelShared { personalModelClaimPending = true }
            personalLearningEnabled = newValue == .learn
            defaults.set(newValue == .receive, forKey: Self.keyPersonalModelReceive)
        }
    }

    /// The learning device sends its model to the account. Off by default;
    /// turning it off also removes the model from the server.
    var personalModelShared: Bool {
        get { defaults.bool(forKey: Self.keyPersonalModelShared) }
        set {
            guard newValue != personalModelShared else { return }
            defaults.set(newValue, forKey: Self.keyPersonalModelShared)
            personalModelClaimPending = newValue
            if !newValue { personalModelWithdrawPending = true }
        }
    }

    /// The user chose this device to learn; the server has not been told yet.
    var personalModelClaimPending: Bool {
        get { defaults.bool(forKey: Self.keyPersonalModelClaimPending) }
        set { defaults.set(newValue, forKey: Self.keyPersonalModelClaimPending) }
    }

    /// The model must go from the server; kept until the server confirms.
    var personalModelWithdrawPending: Bool {
        get { defaults.bool(forKey: Self.keyPersonalModelWithdrawPending) }
        set { defaults.set(newValue, forKey: Self.keyPersonalModelWithdrawPending) }
    }

    /// The device the received model comes from, for display.
    var personalModelLearnerName: String {
        get { defaults.string(forKey: Self.keyPersonalModelLearnerName) ?? "" }
        set { defaults.set(newValue, forKey: Self.keyPersonalModelLearnerName) }
    }

    /// Who checks the kept dictations before learning: the corrector that
    /// worked on them anyway, or a server of the user's choice.
    var learningTeacherIsServer: Bool {
        get { defaults.bool(forKey: Self.keyLearningTeacherIsServer) }
        set { defaults.set(newValue, forKey: Self.keyLearningTeacherIsServer) }
    }

    var learningTeacherBaseURL: String {
        get { defaults.string(forKey: Self.keyLearningTeacherBaseURL) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyLearningTeacherBaseURL) }
    }

    /// Stored like llmCustomAPIKey, see there.
    var learningTeacherAPIKey: String {
        get { defaults.string(forKey: Self.keyLearningTeacherAPIKey) ?? "" }
        set { defaults.set(newValue, forKey: Self.keyLearningTeacherAPIKey) }
    }

    var learningTeacherModelName: String {
        get { defaults.string(forKey: Self.keyLearningTeacherModelName) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyLearningTeacherModelName) }
    }

    /// Bias the speech model toward vocabulary terms (spec asr-hotwords §8).
    var asrHotwordsEnabled: Bool {
        get {
            defaults.object(forKey: Self.keyAsrHotwordsEnabled) as? Bool ?? true
        }
        set {
            let previous = asrHotwordsEnabled
            defaults.set(newValue, forKey: Self.keyAsrHotwordsEnabled)
            if previous != newValue { recordSyncedPrefLocalChange("asr_hotwords_enabled") }
        }
    }

    var asrHotwordsStrength: AsrHotwordsStrength {
        get {
            defaults.string(forKey: Self.keyAsrHotwordsStrength).flatMap(AsrHotwordsStrength.init(rawValue:)) ?? .normal
        }
        set {
            let previous = asrHotwordsStrength
            defaults.set(newValue.rawValue, forKey: Self.keyAsrHotwordsStrength)
            if previous != newValue { recordSyncedPrefLocalChange("asr_hotwords_strength") }
        }
    }

    /// The list and weight for the next dictation: the store read is a
    /// single small SELECT, cheap enough to repeat per dictation. Disabled
    /// → the empty (unbiased) configuration.
    var asrHotwordsConfiguration: AsrHotwordsConfiguration {
        guard asrHotwordsEnabled else { return .disabled }
        return AsrHotwordsConfiguration(phrases: vocabularyStore.asrHotwordPhrases(),
                                        score: asrHotwordsStrength.score)
    }

    /// On while signed in to the vocabulary sync account (the token itself
    /// lives in the Keychain, never here).
    var vocabularySyncEnabled: Bool {
        get { defaults.object(forKey: Self.keyVocabularySyncEnabled) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Self.keyVocabularySyncEnabled) }
    }

    /// Hidden: overridable only through the defaults key.
    var vocabularySyncServerURL: URL {
        if let raw = defaults.string(forKey: Self.keyVocabularySyncServerURL)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http", url.host != nil {
            return url
        }
        return URL(string: VOCABULARY_SYNC_DEFAULT_SERVER_URL)!
    }

    func setVocabularySyncServerURLOverride(_ value: String?) {
        if let value, !value.isEmpty {
            defaults.set(value, forKey: Self.keyVocabularySyncServerURL)
        } else {
            defaults.removeObject(forKey: Self.keyVocabularySyncServerURL)
        }
    }

    var vocabularySyncEmail: String {
        get { defaults.string(forKey: Self.keyVocabularySyncEmail) ?? "" }
        set { defaults.set(newValue, forKey: Self.keyVocabularySyncEmail) }
    }

    var vocabularySyncLastServerRevision: Int {
        get { defaults.integer(forKey: Self.keyVocabularySyncLastServerRevision) }
        set { defaults.set(newValue, forKey: Self.keyVocabularySyncLastServerRevision) }
    }

    /// The newest local `updated_at`/`deleted_at` already pushed; empty =
    /// nothing pushed yet (the next pass pushes everything).
    var vocabularySyncLastPushedLocalStamp: String {
        get { defaults.string(forKey: Self.keyVocabularySyncLastPushedLocalStamp) ?? "" }
        set { defaults.set(newValue, forKey: Self.keyVocabularySyncLastPushedLocalStamp) }
    }

    var vocabularySyncLastSyncAt: Date? {
        get { defaults.object(forKey: Self.keyVocabularySyncLastSyncAt) as? Date }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.keyVocabularySyncLastSyncAt)
            } else {
                defaults.removeObject(forKey: Self.keyVocabularySyncLastSyncAt)
            }
        }
    }

    /// Raw value of the last pass's VocabularySyncFailure, nil after a
    /// successful pass.
    var vocabularySyncLastError: String? {
        get { defaults.string(forKey: Self.keyVocabularySyncLastError) }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Self.keyVocabularySyncLastError)
            } else {
                defaults.removeObject(forKey: Self.keyVocabularySyncLastError)
            }
        }
    }

    var transcriptCorrections: [TranscriptCorrection] {
        get {
            vocabularyStore.all().map { TranscriptCorrection(source: $0.source, replacement: $0.replacement) }
        }
        set { storeTranscriptCorrections(newValue) }
    }

    /// Persists corrections and reports failure to the caller instead
    /// of swallowing it, matching the pre-SQLite contract this replaces.
    /// With SQLite there is no encode/size-limit failure mode left (each
    /// row is capped and validated by `normalizedTranscriptCorrections`
    /// before it reaches here), so this always returns nil today; the
    /// `Error?` return type is kept because call sites throughout
    /// LexomorphApp.swift already branch on it.
    @discardableResult
    func storeTranscriptCorrections(_ newValue: [TranscriptCorrection]) -> Error? {
        let corrections = normalizedTranscriptCorrections(newValue)
        vocabularyStore.replaceAllPreservingOrigin(corrections)
        return nil
    }

    var transcriptCorrectionsSyncFile: String {
        get {
            guard let raw = defaults.string(forKey: Self.keyTranscriptCorrectionsSyncFile),
                  let normalized = normalizedCorrectionSyncFilePath(raw) else {
                return ""
            }
            return normalized
        }
        set {
            if let normalized = normalizedCorrectionSyncFilePath(newValue) {
                defaults.set(normalized, forKey: Self.keyTranscriptCorrectionsSyncFile)
            } else {
                defaults.removeObject(forKey: Self.keyTranscriptCorrectionsSyncFile)
            }
        }
    }

    var dictationLanguage: DictationLanguage {
        get {
            if let v = defaults.string(forKey: Self.keyDictationLanguage),
               let lang = DictationLanguage(rawValue: v) {
                return lang
            }
            return .auto
        }
        set {
            let previous = dictationLanguage
            defaults.set(newValue.rawValue, forKey: Self.keyDictationLanguage)
            if previous != newValue { recordSyncedPrefLocalChange("dictation_language") }
        }
    }

    var speechModelProfile: SpeechModelProfile {
        get {
            productionSpeechModelProfile(rawValue: defaults.string(forKey: Self.keySpeechModelProfile))
        }
        set { defaults.set(newValue.productionProfile.rawValue, forKey: Self.keySpeechModelProfile) }
    }

    @discardableResult
    func normalizeSpeechModelProfileForCurrentBuild() -> Bool {
        var changed = false
        if let raw = defaults.string(forKey: Self.keySpeechModelProfile) {
            let normalized = productionSpeechModelProfile(rawValue: raw)
            if normalized.rawValue != raw {
                defaults.set(SpeechModelProfile.productionDefault.rawValue,
                             forKey: Self.keySpeechModelProfile)
                changed = true
            }
        }
        if defaults.object(forKey: Self.keyInitialSpeechModelChoiceRequired) != nil {
            defaults.removeObject(forKey: Self.keyInitialSpeechModelChoiceRequired)
            changed = true
        }
        return changed
    }

    var removeFinalPeriod: Bool {
        get { defaults.bool(forKey: Self.keyRemoveFinalPeriod) }
        set {
            let previous = removeFinalPeriod
            defaults.set(newValue, forKey: Self.keyRemoveFinalPeriod)
            if previous != newValue { recordSyncedPrefLocalChange("remove_final_period") }
        }
    }

    var removeFillerWords: Bool {
        get { defaults.bool(forKey: Self.keyRemoveFillerWords) }
        set {
            let previous = removeFillerWords
            defaults.set(newValue, forKey: Self.keyRemoveFillerWords)
            if previous != newValue { recordSyncedPrefLocalChange("remove_filler_words") }
        }
    }

    var enabledFillerPresetKeys: Set<String> {
        get {
            guard let stored = defaults.array(forKey: Self.keyEnabledFillerPresetKeys) as? [String] else {
                return FillerWordRemover.defaultEnabledPresetKeys
            }
            return Set(stored)
        }
        set {
            let previous = enabledFillerPresetKeys
            defaults.set(Array(newValue), forKey: Self.keyEnabledFillerPresetKeys)
            let toggled = previous.symmetricDifference(newValue)
            guard !toggled.isEmpty else { return }
            let now = VocabularyStore.timestamp()
            var stamps = fillerSyncStamps
            var tombstones = fillerSyncTombstones
            for key in toggled {
                if let preset = FillerWordRemover.presets.first(where: { $0.key == key }) {
                    let norm = Self.normalizedFillerKey(preset.displayText)
                    stamps[norm] = now
                    tombstones.removeAll { Self.normalizedFillerKey($0.word) == norm }
                }
            }
            fillerSyncStamps = stamps
            fillerSyncTombstones = tombstones
            onCustomStylesLocalChange?()
        }
    }

    var customFillerWords: [String] {
        get { (defaults.array(forKey: Self.keyCustomFillerWords) as? [String]) ?? [] }
        set {
            let previous = customFillerWords
            defaults.set(newValue, forKey: Self.keyCustomFillerWords)
            let oldByKey = Dictionary(previous.map { (Self.normalizedFillerKey($0), $0) }, uniquingKeysWith: { first, _ in first })
            let newByKey = Dictionary(newValue.map { (Self.normalizedFillerKey($0), $0) }, uniquingKeysWith: { first, _ in first })
            guard Set(oldByKey.keys) != Set(newByKey.keys) else { return }
            let now = VocabularyStore.timestamp()
            var stamps = fillerSyncStamps
            var tombstones = fillerSyncTombstones
            for (norm, _) in newByKey where oldByKey[norm] == nil {
                stamps[norm] = now
                tombstones.removeAll { Self.normalizedFillerKey($0.word) == norm }
            }
            for (norm, word) in oldByKey where newByKey[norm] == nil {
                stamps.removeValue(forKey: norm)
                tombstones.removeAll { Self.normalizedFillerKey($0.word) == norm }
                tombstones.append(FillerWordTombstone(word: word, deletedAt: now))
            }
            fillerSyncStamps = stamps
            fillerSyncTombstones = tombstones
            onCustomStylesLocalChange?()
        }
    }

    /// Custom words the user switched off in the checklist but kept on the
    /// list (mirrors the Windows port: a custom word can stay visible but
    /// unticked, instead of forcing delete-or-always-on).
    var disabledCustomFillerWords: Set<String> {
        get { Set((defaults.array(forKey: Self.keyDisabledCustomFillerWords) as? [String]) ?? []) }
        set {
            let previous = disabledCustomFillerWords
            defaults.set(Array(newValue), forKey: Self.keyDisabledCustomFillerWords)
            let toggled = previous.symmetricDifference(newValue)
            let liveKeys = Set(customFillerWords.map { Self.normalizedFillerKey($0) })
            let affected = toggled.filter { liveKeys.contains(Self.normalizedFillerKey($0)) }
            guard !affected.isEmpty else { return }
            let now = VocabularyStore.timestamp()
            var stamps = fillerSyncStamps
            for word in affected {
                stamps[Self.normalizedFillerKey(word)] = now
            }
            fillerSyncStamps = stamps
            onCustomStylesLocalChange?()
        }
    }

    /// The custom-word list the transcription pipeline should actually
    /// apply: every custom word except the ones unticked in Settings.
    var enabledCustomFillerWords: [String] {
        let disabled = disabledCustomFillerWords
        return customFillerWords.filter { !disabled.contains($0) }
    }

    var normalizeNumbersToDigits: Bool {
        get { defaults.bool(forKey: Self.keyNormalizeNumbersToDigits) }
        set {
            let previous = normalizeNumbersToDigits
            defaults.set(newValue, forKey: Self.keyNormalizeNumbersToDigits)
            if previous != newValue { recordSyncedPrefLocalChange("normalize_numbers") }
        }
    }

    // Opt-in Vulkan GPU backend for Parakeet (parakeet.cpp). Not implemented
    /// Opt-in Vulkan GPU backend for the bundled LLM postprocessing host
    /// (correction + rewrite) — the only GPU path in the app (speech
    /// recognition is CPU only). Until the user flips it once it inherits
    /// the retired ASR "Use GPU" value, which governed the LLM host before
    /// the split — an upgrade never silently moves a GPU user's correction
    /// model to CPU. Clean installs still start on CPU (both keys unset read
    /// as `false`).
    var llmUseGPU: Bool {
        get {
            guard defaults.object(forKey: Self.keyLLMUseGPU) != nil else { return defaults.bool(forKey: Self.keyLegacyASRUseGPU) }
            return defaults.bool(forKey: Self.keyLLMUseGPU)
        }
        set { defaults.set(newValue, forKey: Self.keyLLMUseGPU) }
    }

    /// Off / correction (see TextPostprocessingMode's own doc comment for
    /// why there is no rewrite case yet).
    var textPostprocessingMode: TextPostprocessingMode {
        get { normalizedTextPostprocessingMode(rawValue: defaults.string(forKey: Self.keyTextPostprocessingMode)) }
        set { defaults.set(newValue.rawValue, forKey: Self.keyTextPostprocessingMode) }
    }

    var llmEngineBackend: LLMEngineBackend {
        get { normalizedLLMEngineBackend(rawValue: defaults.string(forKey: Self.keyLLMEngineBackend)) }
        set { defaults.set(newValue.rawValue, forKey: Self.keyLLMEngineBackend) }
    }

    /// Base URL for `.customEndpoint`. Stored verbatim (trimmed); validity
    /// is checked at the point of use (OpenAICompatibleClient rejects a
    /// malformed URL per-request) rather than here, so a user can save a
    /// draft value before finishing it.
    var llmCustomBaseURL: String {
        get { defaults.string(forKey: Self.keyLLMCustomBaseURL)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyLLMCustomBaseURL) }
    }

    /// API key for `.customEndpoint`. NOT stored in the Keychain — this
    /// mirrors how this app already stores no other secret today (there is
    /// no existing Keychain integration to extend), and the key only ever
    /// leaves this Mac in an Authorization header the user's own configured
    /// endpoint receives. Revisit if a future custom-endpoint feature needs
    /// stronger at-rest protection than the standard `~/Library/Preferences`
    /// plist already gets from full-disk encryption.
    var llmCustomAPIKey: String {
        get { defaults.string(forKey: Self.keyLLMCustomAPIKey) ?? "" }
        set { defaults.set(newValue, forKey: Self.keyLLMCustomAPIKey) }
    }

    var llmCustomModelName: String {
        get { defaults.string(forKey: Self.keyLLMCustomModelName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyLLMCustomModelName) }
    }

    /// Whether internet endpoints use the system proxy (macOS network
    /// settings, including PAC and exceptions). LAN endpoints -- loopback,
    /// private ranges, `.local` names -- always connect directly. Defaults
    /// to `true`, so an existing install with a proxy keeps working; an
    /// explicit `false` turns the proxy off for custom endpoints only.
    var llmUseSystemProxy: Bool {
        get {
            guard defaults.object(forKey: Self.keyLLMUseSystemProxy) != nil else { return true }
            return defaults.bool(forKey: Self.keyLLMUseSystemProxy)
        }
        set { defaults.set(newValue, forKey: Self.keyLLMUseSystemProxy) }
    }

    /// Which bundled model the correction pass loads when its backend is
    /// `.bundledLocal` — one of BundledLLMModel.correctionModels (the
    /// benchmark's small-model class; benchmark/REPORT.md). Defaults to
    /// VoiceScribe. Reads migrate the retired tier key
    /// (`correction_model_tier_v1`: "fast" → VoiceScribe, "quality" →
    /// Qwen3.5-4B, the best small model by EM).
    var correctionBundledModel: BundledLLMModel {
        get {
            normalizedCorrectionBundledModel(
                rawValue: defaults.string(forKey: Self.keyCorrectionBundledModel),
                legacyTier: defaults.string(forKey: Self.keyCorrectionModelTier))
        }
        set { defaults.set(newValue.rawValue, forKey: Self.keyCorrectionBundledModel) }
    }

    /// Rewrite on/off — deliberately a SEPARATE toggle from
    /// textPostprocessingMode (correction): the user may enable both at
    /// once (docs/specs/rewrite-tiered-correction-spec.md §1.4), in which
    /// case the pipeline runs correction first, then rewrite.
    var rewriteEnabled: Bool {
        get { defaults.bool(forKey: Self.keyRewriteEnabled) }
        set { defaults.set(newValue, forKey: Self.keyRewriteEnabled) }
    }

    var punctuationRestorationEnabled: Bool {
        get { defaults.bool(forKey: Self.keyPunctuationRestorationEnabled) }
        set { defaults.set(newValue, forKey: Self.keyPunctuationRestorationEnabled) }
    }

    /// Which punctuation model runs; Base unless the user picked Small.
    var punctuationModel: PunctuationModel {
        get {
            defaults.string(forKey: Self.keyPunctuationModel).flatMap(PunctuationModel.init(rawValue:)) ?? .base
        }
        set { defaults.set(newValue.rawValue, forKey: Self.keyPunctuationModel) }
    }

    /// User-edited SYSTEM prompt for the correction pass. Empty string =
    /// use the built-in benchmark default for the selected model (the
    /// Settings UI pre-fills the editor with that default, so an override
    /// is stored only after an actual edit). NEVER applied for models with
    /// a mandatory system prompt (BundledLLMModel.allowsCustomSystemPrompt
    /// == false, i.e. Loqira) — the pipeline enforces that, not the store.
    var correctionSystemPromptOverride: String {
        get { defaults.string(forKey: Self.keyCorrectionSystemPrompt) ?? "" }
        set {
            let previous = defaults.string(forKey: Self.keyCorrectionSystemPrompt) ?? ""
            defaults.set(newValue, forKey: Self.keyCorrectionSystemPrompt)
            guard previous != newValue else { return }
            var stamps = systemPromptStamps
            stamps["correction"] = VocabularyStore.timestamp()
            systemPromptStamps = stamps
            onCustomStylesLocalChange?()
        }
    }

    /// User-edited SYSTEM prompt for ONE rewrite style. Empty string = use
    /// the built-in benchmark default for that style. Three independent
    /// prompts — polish / structured task / official — per the product
    /// decision that each rewrite mode keeps its own editable prompt.
    func rewriteSystemPromptOverride(for style: RewriteStyle) -> String {
        rewriteSystemPromptOverride(forStyleID: style.rawValue)
    }

    func setRewriteSystemPromptOverride(_ value: String, for style: RewriteStyle) {
        setRewriteSystemPromptOverride(value, forStyleID: style.rawValue)
    }

    /// Called after a LOCAL edit of the custom styles (never after
    /// `applyRemoteCustomStyles`), to start an account sync.
    var onCustomStylesLocalChange: (@Sendable () -> Void)? {
        get { styleChangeLock.withLock { styleChangeHandler } }
        set { styleChangeLock.withLock { styleChangeHandler = newValue } }
    }

    static let epochStamp = "1970-01-01T00:00:00Z"

    private func storedCustomRewriteStyles() -> [CustomRewriteStyle] {
        guard let data = defaults.data(forKey: Self.keyCustomRewriteStyles) else { return [] }
        return (try? JSONDecoder().decode([CustomRewriteStyle].self, from: data)) ?? []
    }

    private func writeCustomRewriteStyles(_ styles: [CustomRewriteStyle]) {
        defaults.set(try? JSONEncoder().encode(styles), forKey: Self.keyCustomRewriteStyles)
    }

    /// Locally deleted custom styles, newest last (docs/specs/modes-and-usage-sync-spec.md §4).
    var customRewriteStyleTombstones: [CustomRewriteStyleTombstone] {
        get {
            guard let data = defaults.data(forKey: Self.keyCustomRewriteStyleTombstones) else { return [] }
            return (try? JSONDecoder().decode([CustomRewriteStyleTombstone].self, from: data)) ?? []
        }
        set {
            let capped = Array(newValue.sorted { $0.deletedAt < $1.deletedAt }.suffix(1000))
            defaults.set(try? JSONEncoder().encode(capped), forKey: Self.keyCustomRewriteStyleTombstones)
        }
    }

    /// User-created rewrite modes (docs/specs/custom-rewrite-styles-spec.md).
    /// The setter is the LOCAL edit path: it stamps `updatedAt` on every new
    /// or content-changed style, writes a tombstone for every removed one
    /// and starts a sync. A hotkey-only change stays local (no stamp).
    var customRewriteStyles: [CustomRewriteStyle] {
        get { storedCustomRewriteStyles() }
        set {
            let old = storedCustomRewriteStyles()
            let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let now = VocabularyStore.timestamp()
            var changed = false
            var tombstones = customRewriteStyleTombstones
            var next = newValue
            for index in next.indices {
                let id = next[index].id
                if let previous = oldByID[id] {
                    if previous.name != next[index].name || previous.colorHex != next[index].colorHex
                        || previous.instruction != next[index].instruction {
                        next[index].updatedAt = now
                        changed = true
                    } else {
                        next[index].updatedAt = previous.updatedAt
                    }
                } else {
                    next[index].updatedAt = now
                    changed = true
                }
                tombstones.removeAll { $0.id == id }
            }
            let keptIDs = Set(next.map(\.id))
            for removed in old where !keptIDs.contains(removed.id) {
                tombstones.removeAll { $0.id == removed.id }
                tombstones.append(CustomRewriteStyleTombstone(id: removed.id, deletedAt: now))
                changed = true
            }
            writeCustomRewriteStyles(next)
            customRewriteStyleTombstones = tombstones
            if changed { onCustomStylesLocalChange?() }
        }
    }

    /// Saves the user's edits made against `baseline` (the list the editor
    /// was opened with) into the CURRENT store: only styles the user added,
    /// changed field by field, or explicitly removed are touched, so a
    /// stale editor never overwrites or deletes what a sync applied meanwhile.
    func mergeCustomRewriteStyles(draft: [CustomRewriteStyle], baseline: [CustomRewriteStyle]) {
        let base = Dictionary(baseline.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let draftIDs = Set(draft.map(\.id))
        var current = storedCustomRewriteStyles()
        for edited in draft {
            guard let original = base[edited.id] else {
                if let index = current.firstIndex(where: { $0.id == edited.id }) { current[index] = edited } else { current.append(edited) }
                continue
            }
            if edited == original { continue }
            guard let index = current.firstIndex(where: { $0.id == edited.id }) else {
                current.append(edited)
                continue
            }
            if edited.name != original.name { current[index].name = edited.name }
            if edited.colorHex != original.colorHex { current[index].colorHex = edited.colorHex }
            if edited.instruction != original.instruction { current[index].instruction = edited.instruction }
            if edited.hotkeyKeycode != original.hotkeyKeycode || edited.hotkeyModifiers != original.hotkeyModifiers {
                current[index].hotkeyKeycode = edited.hotkeyKeycode
                current[index].hotkeyModifiers = edited.hotkeyModifiers
            }
        }
        let removed = Set(baseline.map(\.id)).subtracting(draftIDs)
        current.removeAll { removed.contains($0.id) }
        customRewriteStyles = current
    }

    /// Styles and tombstones edited at or after `stamp` (empty = all); styles
    /// that predate sync carry the epoch stamp, so they go out on a full push.
    func customStyleSyncChanges(since stamp: String) -> (styles: [CustomRewriteStyle], tombstones: [CustomRewriteStyleTombstone]) {
        let styles = storedCustomRewriteStyles().filter { ($0.updatedAt ?? Self.epochStamp) >= stamp }
        let tombstones = customRewriteStyleTombstones.filter { $0.deletedAt >= stamp }
        return (styles, tombstones)
    }

    /// Applies server styles by last-writer-wins on `updated_at` (a tie keeps
    /// the local copy). Hotkeys and the active mode stay local; a style
    /// deleted elsewhere while active drops the selection to polish. Does
    /// not call `onCustomStylesLocalChange`. Returns how many styles changed.
    @discardableResult
    func applyRemoteCustomStyles(_ entries: [CustomStyleRemoteEntry]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var styles = storedCustomRewriteStyles()
        var tombstones = customRewriteStyleTombstones
        var changed = 0
        for entry in entries where !entry.id.isEmpty && entry.id.count <= 64 && !entry.updatedAt.isEmpty {
            let index = styles.firstIndex { $0.id == entry.id }
            let tombstoneAt = tombstones.first { $0.id == entry.id }?.deletedAt
            if entry.deleted {
                if let index {
                    guard entry.updatedAt > (styles[index].updatedAt ?? Self.epochStamp) else { continue }
                    styles.remove(at: index)
                    changed += 1
                    if rewriteStyleID == entry.id { rewriteStyleID = RewriteStyle.polish.rawValue }
                }
                // An older stamp never replaces a newer tombstone.
                if (tombstoneAt ?? "") < entry.updatedAt {
                    tombstones.removeAll { $0.id == entry.id }
                    tombstones.append(CustomRewriteStyleTombstone(id: entry.id, deletedAt: entry.updatedAt))
                }
                continue
            }
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let color = Self.isValidStyleColor(entry.color) ? entry.color : "#0A84FF"
            if let index {
                guard entry.updatedAt > (styles[index].updatedAt ?? Self.epochStamp) else { continue }
                styles[index].name = String(name.prefix(40))
                styles[index].colorHex = color
                styles[index].instruction = entry.instruction
                styles[index].updatedAt = entry.updatedAt
            } else {
                if let tombstoneAt, tombstoneAt >= entry.updatedAt { continue }
                styles.append(CustomRewriteStyle(id: entry.id, name: String(name.prefix(40)), colorHex: color,
                                                 instruction: entry.instruction, hotkeyKeycode: 0,
                                                 hotkeyModifiers: 0, updatedAt: entry.updatedAt))
                tombstones.removeAll { $0.id == entry.id }
            }
            changed += 1
        }
        guard changed > 0 || tombstones != customRewriteStyleTombstones else { return 0 }
        writeCustomRewriteStyles(styles)
        customRewriteStyleTombstones = tombstones
        return changed
    }

    private static func isValidStyleColor(_ value: String) -> Bool {
        guard value.count == 7, value.hasPrefix("#") else { return false }
        return value.dropFirst().allSatisfy { $0.isHexDigit }
    }

    // MARK: Usage sync (docs/specs/modes-and-usage-sync-spec.md §3.2)

    /// Random id of this device in the account's usage rows; created on first use.
    var usageSyncDeviceID: String {
        if let existing = defaults.string(forKey: Self.keyUsageDeviceID), !existing.isEmpty { return existing }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: Self.keyUsageDeviceID)
        return created
    }

    /// What the server confirmed from this device's own counter.
    var usageSyncLastSent: [DailyDictationUsage] {
        get {
            guard let data = defaults.data(forKey: Self.keyUsageSyncLastSent) else { return [] }
            return (try? JSONDecoder().decode([DailyDictationUsage].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.keyUsageSyncLastSent)
            } else {
                defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.keyUsageSyncLastSent)
            }
        }
    }

    /// Rows of OTHER devices of the account, kept apart from the local
    /// counter so the sum never counts a day twice.
    var remoteDailyUsage: [DeviceDictationUsage] {
        get {
            guard let data = defaults.data(forKey: Self.keyRemoteDailyUsage) else { return [] }
            return (try? JSONDecoder().decode([DeviceDictationUsage].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.keyRemoteDailyUsage)
            } else {
                defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.keyRemoteDailyUsage)
            }
        }
    }

    /// Stores other devices' rows by last-writer-wins on `updated_at` (a tie
    /// takes the server's row); this device's own rows are ignored — the
    /// local counter is authoritative for them. Returns how many changed.
    @discardableResult
    func applyRemoteUsage(_ rows: [DeviceDictationUsage]) -> Int {
        guard !rows.isEmpty else { return 0 }
        let own = usageSyncDeviceID
        var byKey: [String: DeviceDictationUsage] = [:]
        for row in remoteDailyUsage { byKey["\(row.device)|\(row.day)"] = row }
        var changed = 0
        for row in rows where row.device != own && !row.device.isEmpty && !row.day.isEmpty {
            let key = "\(row.device)|\(row.day)"
            if let existing = byKey[key] {
                guard row.updatedAt >= existing.updatedAt, row != existing else { continue }
            }
            byKey[key] = row
            changed += 1
        }
        guard changed > 0 else { return 0 }
        remoteDailyUsage = Array(byKey.values.sorted { ($0.day, $0.device) < ($1.day, $1.device) })
        return changed
    }

    /// The statistics shown in the UI: this device's counter plus the other
    /// devices' rows while account sync is on.
    var combinedDailyDictationUsage: [DailyDictationUsage] {
        let local = dailyDictationUsage
        guard vocabularySyncEnabled else { return local }
        return combinedDictationUsage(local: local, remote: remoteDailyUsage)
    }

    /// Forgets everything that belongs to the previous account.
    func resetUsageSyncState() {
        usageSyncLastSent = []
        remoteDailyUsage = []
    }

    /// Active rewrite style as a unified string id: built-in raw values
    /// (`polish`/`structured_task`/`official`) and custom ids (`c-<uuid>`)
    /// share the EXISTING `rewrite_style_v1` key — no migration needed.
    var rewriteStyleID: String {
        get { defaults.string(forKey: Self.keyRewriteStyle) ?? RewriteStyle.polish.rawValue }
        set { defaults.set(newValue, forKey: Self.keyRewriteStyle) }
    }

    /// Resolves the stored id against built-ins and the user's custom
    /// styles; unknown ids fall back to `.builtin(.polish)`.
    func rewriteStyleSelection() -> RewriteStyleSelection {
        let id = rewriteStyleID
        if let builtin = RewriteStyle(rawValue: id) { return .builtin(builtin) }
        if let custom = customRewriteStyles.first(where: { $0.id == id }) { return .custom(custom) }
        return .builtin(.polish)
    }

    func setRewriteStyleSelection(_ selection: RewriteStyleSelection) {
        rewriteStyleID = selection.id
    }

    /// Per-style FULL system prompt override, keyed by style id (built-in
    /// raw values and custom ids share the key pattern).
    func rewriteSystemPromptOverride(forStyleID id: String) -> String {
        defaults.string(forKey: "rewrite_system_prompt_\(id)_v1") ?? ""
    }

    /// LOCAL edit path. For a built-in style a changed value is stamped
    /// (an emptied override becomes a tombstone) and starts an account sync
    /// through `onCustomStylesLocalChange`; custom-style prompts stay local
    /// (they travel with the style's own row). Writing the same value again
    /// is not a change.
    func setRewriteSystemPromptOverride(_ value: String, forStyleID id: String) {
        let key = "rewrite_system_prompt_\(id)_v1"
        let previous = defaults.string(forKey: key) ?? ""
        defaults.set(value, forKey: key)
        guard RewriteStyle(rawValue: id) != nil, previous != value else { return }
        var stamps = rewritePromptStamps
        stamps[id] = VocabularyStore.timestamp()
        rewritePromptStamps = stamps
        onCustomStylesLocalChange?()
    }

    /// `updated_at` of the last local or remote change of each built-in
    /// style's prompt override. An empty override with a stamp is a tombstone
    /// (the override was reset to the built-in default).
    private var rewritePromptStamps: [String: String] {
        get {
            guard let data = defaults.data(forKey: Self.keyRewritePromptStamps) else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.keyRewritePromptStamps) }
    }

    /// Built-in prompt overrides (and reset tombstones) edited at or after
    /// `stamp` (empty = all). A non-empty override that never had a stamp
    /// (edited before sync existed) is stamped now, so it uploads once.
    func rewritePromptSyncChanges(since stamp: String) -> [RewritePromptSyncRecord] {
        var stamps = rewritePromptStamps
        var result: [RewritePromptSyncRecord] = []
        var stampsChanged = false
        for style in RewriteStyle.allCases {
            let id = style.rawValue
            let prompt = rewriteSystemPromptOverride(forStyleID: id)
            var at = stamps[id]
            if at == nil {
                guard !prompt.isEmpty else { continue }
                at = VocabularyStore.timestamp()
                stamps[id] = at
                stampsChanged = true
            }
            guard let at, at >= stamp else { continue }
            result.append(RewritePromptSyncRecord(style: id, prompt: prompt, deleted: prompt.isEmpty, updatedAt: at))
        }
        if stampsChanged { rewritePromptStamps = stamps }
        return result
    }

    /// Applies server prompt rows by last-writer-wins on `updated_at` (a tie
    /// goes to the server). A tombstone clears the override. Writes the
    /// stored value directly, so it never calls `onCustomStylesLocalChange`
    /// (no sync loop). Returns how many overrides actually changed.
    @discardableResult
    func applyRemoteRewritePrompts(_ entries: [RewritePromptRemoteEntry]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var stamps = rewritePromptStamps
        var changed = 0
        for entry in entries where !entry.updatedAt.isEmpty {
            guard RewriteStyle(rawValue: entry.style) != nil else { continue }
            let current = rewriteSystemPromptOverride(forStyleID: entry.style)
            let localStamp = stamps[entry.style] ?? (current.isEmpty ? "" : Self.epochStamp)
            guard entry.updatedAt >= localStamp else { continue }
            let next: String
            if entry.deleted {
                next = ""
            } else {
                guard !entry.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      entry.prompt.unicodeScalars.count <= Self.maxRewritePromptLength else { continue }
                next = entry.prompt
            }
            if next != current {
                defaults.set(next, forKey: "rewrite_system_prompt_\(entry.style)_v1")
                changed += 1
            }
            stamps[entry.style] = entry.updatedAt
        }
        rewritePromptStamps = stamps
        return changed
    }

    static let maxRewritePromptLength = 16000

    // MARK: System Prompts Sync (`correction`)

    static let syncedSystemPromptKeys: [String] = ["correction"]

    private var systemPromptStamps: [String: String] {
        get {
            guard let data = defaults.data(forKey: Self.keySystemPromptStamps) else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.keySystemPromptStamps) }
    }

    /// Non-rewrite system prompt overrides (and reset tombstones) edited at or
    /// after `stamp` (empty = all). Legacy unstamped non-empty overrides are
    /// stamped once so they upload on first sync.
    func systemPromptSyncChanges(since stamp: String) -> [SystemPromptSyncRecord] {
        var stamps = systemPromptStamps
        var result: [SystemPromptSyncRecord] = []
        var stampsChanged = false
        for key in Self.syncedSystemPromptKeys {
            let prompt: String = (key == "correction") ? correctionSystemPromptOverride : ""
            var at = stamps[key]
            if at == nil {
                guard !prompt.isEmpty else { continue }
                at = VocabularyStore.timestamp()
                stamps[key] = at
                stampsChanged = true
            }
            guard let at, at >= stamp else { continue }
            result.append(SystemPromptSyncRecord(key: key, prompt: prompt, deleted: prompt.isEmpty, updatedAt: at))
        }
        if stampsChanged { systemPromptStamps = stamps }
        return result
    }

    @discardableResult
    func applyRemoteSystemPrompts(_ entries: [SystemPromptRemoteEntry]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var stamps = systemPromptStamps
        var changed = 0
        for entry in entries where !entry.updatedAt.isEmpty {
            guard entry.key == "correction" else { continue }
            let current = defaults.string(forKey: Self.keyCorrectionSystemPrompt) ?? ""
            let localStamp = stamps[entry.key] ?? (current.isEmpty ? "" : Self.epochStamp)
            guard entry.updatedAt >= localStamp else { continue }
            let next: String
            if entry.deleted {
                next = ""
            } else {
                guard !entry.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      entry.prompt.unicodeScalars.count <= Self.maxRewritePromptLength else { continue }
                next = entry.prompt
            }
            if next != current {
                defaults.set(next, forKey: Self.keyCorrectionSystemPrompt)
                changed += 1
            }
            stamps[entry.key] = entry.updatedAt
        }
        systemPromptStamps = stamps
        return changed
    }

    // MARK: Fillers Sync (presets + custom words)

    static func normalizedFillerKey(_ word: String) -> String {
        word.precomposedStringWithCanonicalMapping
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
    }

    private var fillerSyncStamps: [String: String] {
        get {
            guard let data = defaults.data(forKey: Self.keyFillerSyncStamps) else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.keyFillerSyncStamps) }
    }

    private var fillerSyncTombstones: [FillerWordTombstone] {
        get {
            guard let data = defaults.data(forKey: Self.keyFillerSyncTombstones) else { return [] }
            return (try? JSONDecoder().decode([FillerWordTombstone].self, from: data)) ?? []
        }
        set {
            let capped = Array(newValue.sorted { $0.deletedAt < $1.deletedAt }.suffix(1000))
            defaults.set(try? JSONEncoder().encode(capped), forKey: Self.keyFillerSyncTombstones)
        }
    }

    func fillerSyncChanges(since stamp: String) -> [FillerSyncRecord] {
        var stamps = fillerSyncStamps
        var stampsChanged = false
        let enabledPresets = enabledFillerPresetKeys
        let customWords = customFillerWords
        let disabledCustom = disabledCustomFillerWords

        // Stamp legacy custom filler words created before sync existed so they upload once.
        for word in customWords {
            let norm = Self.normalizedFillerKey(word)
            guard !norm.isEmpty else { continue }
            if stamps[norm] == nil {
                stamps[norm] = VocabularyStore.timestamp()
                stampsChanged = true
            }
        }
        if stampsChanged { fillerSyncStamps = stamps }

        let presetsByNorm = Dictionary(
            FillerWordRemover.presets.map { (Self.normalizedFillerKey($0.displayText), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let customByNorm = Dictionary(
            customWords.map { (Self.normalizedFillerKey($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var result: [FillerSyncRecord] = []
        for (norm, at) in stamps where at >= stamp {
            if let preset = presetsByNorm[norm] {
                result.append(FillerSyncRecord(
                    word: preset.displayText,
                    enabled: enabledPresets.contains(preset.key),
                    deleted: false,
                    updatedAt: at
                ))
            } else if let word = customByNorm[norm] {
                result.append(FillerSyncRecord(
                    word: word,
                    enabled: !disabledCustom.contains(word),
                    deleted: false,
                    updatedAt: at
                ))
            }
        }
        for tomb in fillerSyncTombstones where tomb.deletedAt >= stamp {
            result.append(FillerSyncRecord(word: tomb.word, enabled: false, deleted: true, updatedAt: tomb.deletedAt))
        }
        return result
    }

    @discardableResult
    func applyRemoteFillers(_ entries: [FillerRemoteEntry]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var stamps = fillerSyncStamps
        var tombstones = fillerSyncTombstones
        var enabledPresets = enabledFillerPresetKeys
        var customWords = customFillerWords
        var disabledCustom = disabledCustomFillerWords
        var presetsChanged = false
        var customChanged = false
        var disabledChanged = false
        var changed = 0

        let presetsByNorm = Dictionary(
            FillerWordRemover.presets.map { (Self.normalizedFillerKey($0.displayText), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for entry in entries where !entry.updatedAt.isEmpty {
            let cleaned = entry.word.precomposedStringWithCanonicalMapping
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            let norm = Self.normalizedFillerKey(cleaned)
            guard !norm.isEmpty else { continue }

            let liveStamp = stamps[norm] ?? ""
            let tombStamp = tombstones.first(where: { Self.normalizedFillerKey($0.word) == norm })?.deletedAt ?? ""
            let localStamp = max(liveStamp, tombStamp)
            guard entry.updatedAt >= localStamp else { continue }

            if let preset = presetsByNorm[norm] {
                let wantOn = !entry.deleted && entry.enabled
                let wasOn = enabledPresets.contains(preset.key)
                if wantOn != wasOn {
                    if wantOn { enabledPresets.insert(preset.key) } else { enabledPresets.remove(preset.key) }
                    presetsChanged = true
                    changed += 1
                }
                stamps[norm] = entry.updatedAt
                tombstones.removeAll { Self.normalizedFillerKey($0.word) == norm }
            } else if entry.deleted {
                if let idx = customWords.firstIndex(where: { Self.normalizedFillerKey($0) == norm }) {
                    let existing = customWords.remove(at: idx)
                    customChanged = true
                    if disabledCustom.remove(existing) != nil { disabledChanged = true }
                    changed += 1
                }
                stamps.removeValue(forKey: norm)
                tombstones.removeAll { Self.normalizedFillerKey($0.word) == norm }
                tombstones.append(FillerWordTombstone(word: cleaned, deletedAt: entry.updatedAt))
            } else {
                let targetWord: String
                if let existing = customWords.first(where: { Self.normalizedFillerKey($0) == norm }) {
                    targetWord = existing
                } else {
                    targetWord = cleaned
                    customWords.append(cleaned)
                    customChanged = true
                    changed += 1
                }
                let wasDisabled = disabledCustom.contains(targetWord)
                let wantDisabled = !entry.enabled
                if wasDisabled != wantDisabled {
                    if wantDisabled { disabledCustom.insert(targetWord) } else { disabledCustom.remove(targetWord) }
                    disabledChanged = true
                    changed += 1
                }
                stamps[norm] = entry.updatedAt
                tombstones.removeAll { Self.normalizedFillerKey($0.word) == norm }
            }
        }

        if presetsChanged { defaults.set(Array(enabledPresets), forKey: Self.keyEnabledFillerPresetKeys) }
        if customChanged { defaults.set(customWords, forKey: Self.keyCustomFillerWords) }
        if disabledChanged { defaults.set(Array(disabledCustom), forKey: Self.keyDisabledCustomFillerWords) }
        fillerSyncStamps = stamps
        fillerSyncTombstones = tombstones
        return changed
    }

    // MARK: Cross-Platform Preferences Sync

    private var syncedPrefStamps: [String: String] {
        get {
            guard let data = defaults.data(forKey: Self.keySyncedPrefStamps) else { return [:] }
            return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: Self.keySyncedPrefStamps) }
    }

    private func recordSyncedPrefLocalChange(_ key: String) {
        var stamps = syncedPrefStamps
        stamps[key] = VocabularyStore.timestamp()
        syncedPrefStamps = stamps
        onCustomStylesLocalChange?()
    }

    private func currentSyncedPrefValue(for key: String) -> String? {
        switch key {
        case "remove_filler_words": return removeFillerWords ? "true" : "false"
        case "normalize_numbers": return normalizeNumbersToDigits ? "true" : "false"
        case "remove_final_period": return removeFinalPeriod ? "true" : "false"
        case "paste_suffix": return pasteSuffix.rawValue
        case "dictation_language": return dictationLanguage.rawValue
        case "auto_learn_vocabulary": return autoLearnVocabularyEnabled ? "true" : "false"
        case "asr_hotwords_enabled": return asrHotwordsEnabled ? "true" : "false"
        case "asr_hotwords_strength": return asrHotwordsStrength.rawValue
        case "interface_language": return defaults.string(forKey: Self.keyInterfaceLanguage) ?? interfaceLanguage.rawValue
        default: return nil
        }
    }

    /// Only preferences explicitly touched locally (stamped) are pushed, so a
    /// freshly installed device signing into an existing account never clobbers
    /// saved server preferences with factory defaults.
    func prefSyncChanges(since stamp: String) -> [PrefSyncRecord] {
        var result: [PrefSyncRecord] = []
        for (key, at) in syncedPrefStamps where at >= stamp {
            guard let value = currentSyncedPrefValue(for: key) else { continue }
            result.append(PrefSyncRecord(key: key, value: value, deleted: false, updatedAt: at))
        }
        return result
    }

    @discardableResult
    func applyRemotePrefs(_ entries: [PrefRemoteEntry]) -> Int {
        guard !entries.isEmpty else { return 0 }
        var stamps = syncedPrefStamps
        var changed = 0
        for entry in entries where !entry.updatedAt.isEmpty {
            let localStamp = stamps[entry.key] ?? ""
            guard entry.updatedAt >= localStamp else { continue }

            func parseBool(_ s: String) -> Bool? {
                if s == "true" { return true }
                if s == "false" { return false }
                return nil
            }

            switch entry.key {
            case "remove_filler_words":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyRemoveFillerWords) != nil {
                        defaults.removeObject(forKey: Self.keyRemoveFillerWords); changed += 1
                    }
                } else if let b = parseBool(entry.value) {
                    if removeFillerWords != b { defaults.set(b, forKey: Self.keyRemoveFillerWords); changed += 1 }
                } else { continue }
            case "normalize_numbers":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyNormalizeNumbersToDigits) != nil {
                        defaults.removeObject(forKey: Self.keyNormalizeNumbersToDigits); changed += 1
                    }
                } else if let b = parseBool(entry.value) {
                    if normalizeNumbersToDigits != b { defaults.set(b, forKey: Self.keyNormalizeNumbersToDigits); changed += 1 }
                } else { continue }
            case "remove_final_period":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyRemoveFinalPeriod) != nil {
                        defaults.removeObject(forKey: Self.keyRemoveFinalPeriod); changed += 1
                    }
                } else if let b = parseBool(entry.value) {
                    if removeFinalPeriod != b { defaults.set(b, forKey: Self.keyRemoveFinalPeriod); changed += 1 }
                } else { continue }
            case "paste_suffix":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyPasteSuffix) != nil {
                        defaults.removeObject(forKey: Self.keyPasteSuffix); changed += 1
                    }
                } else if let s = PasteSuffix(rawValue: entry.value) {
                    if pasteSuffix != s { defaults.set(s.rawValue, forKey: Self.keyPasteSuffix); changed += 1 }
                } else { continue }
            case "dictation_language":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyDictationLanguage) != nil {
                        defaults.removeObject(forKey: Self.keyDictationLanguage); changed += 1
                    }
                } else if let lang = DictationLanguage(rawValue: entry.value) {
                    if dictationLanguage != lang { defaults.set(lang.rawValue, forKey: Self.keyDictationLanguage); changed += 1 }
                } else { continue }
            case "auto_learn_vocabulary":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyAutoLearnVocabularyEnabled) != nil {
                        defaults.removeObject(forKey: Self.keyAutoLearnVocabularyEnabled); changed += 1
                    }
                } else if let b = parseBool(entry.value) {
                    if autoLearnVocabularyEnabled != b { defaults.set(b, forKey: Self.keyAutoLearnVocabularyEnabled); changed += 1 }
                } else { continue }
            case "asr_hotwords_enabled":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyAsrHotwordsEnabled) != nil {
                        defaults.removeObject(forKey: Self.keyAsrHotwordsEnabled); changed += 1
                    }
                } else if let b = parseBool(entry.value) {
                    if asrHotwordsEnabled != b { defaults.set(b, forKey: Self.keyAsrHotwordsEnabled); changed += 1 }
                } else { continue }
            case "asr_hotwords_strength":
                if entry.deleted {
                    if defaults.object(forKey: Self.keyAsrHotwordsStrength) != nil {
                        defaults.removeObject(forKey: Self.keyAsrHotwordsStrength); changed += 1
                    }
                } else if let strength = AsrHotwordsStrength(rawValue: entry.value) {
                    if asrHotwordsStrength != strength { defaults.set(strength.rawValue, forKey: Self.keyAsrHotwordsStrength); changed += 1 }
                } else { continue }
            case "interface_language":
                if entry.deleted || entry.value == "auto" {
                    if defaults.object(forKey: Self.keyInterfaceLanguage) != nil {
                        defaults.removeObject(forKey: Self.keyInterfaceLanguage); changed += 1
                    }
                } else if let lang = InterfaceLanguage(rawValue: entry.value) {
                    if defaults.string(forKey: Self.keyInterfaceLanguage) != lang.rawValue {
                        defaults.set(lang.rawValue, forKey: Self.keyInterfaceLanguage); changed += 1
                    }
                } else { continue }
            default:
                continue
            }
            stamps[entry.key] = entry.updatedAt
        }
        syncedPrefStamps = stamps
        return changed
    }

    /// Which bundled model the rewrite pass loads when
    /// rewriteEngineBackend is `.bundledLocal` — one of
    /// BundledLLMModel.rewriteModels (the benchmark's big-model class;
    /// benchmark/REPORT.md). Defaults to YandexGPT (benchmark winner).
    /// Reads migrate the retired v1 picker (`voicescribe` → YandexGPT:
    /// the report shows VoiceScribe compresses rewrite output to 0.6×, so
    /// it is no longer offered for this pass).
    var rewriteBundledModel: BundledLLMModel {
        get {
            normalizedRewriteBundledModel(
                rawValue: defaults.string(forKey: Self.keyRewriteBundledModelV2),
                legacyModel: defaults.string(forKey: Self.keyRewriteBundledModel))
        }
        set { defaults.set(newValue.rawValue, forKey: Self.keyRewriteBundledModelV2) }
    }

    /// Backend for the rewrite pass — its own selector, independent from
    /// the correction pass's llmEngineBackend, so correction and rewrite
    /// can each point at a different OpenAI-compatible endpoint.
    var rewriteEngineBackend: LLMEngineBackend {
        get { normalizedLLMEngineBackend(rawValue: defaults.string(forKey: Self.keyRewriteEngineBackend)) }
        set { defaults.set(newValue.rawValue, forKey: Self.keyRewriteEngineBackend) }
    }

    /// Base URL for the rewrite `.customEndpoint` — independent from the
    /// correction llmCustomBaseURL. Same verbatim-store, validate-at-use
    /// policy as that key.
    var rewriteCustomBaseURL: String {
        get { defaults.string(forKey: Self.keyRewriteCustomBaseURL)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyRewriteCustomBaseURL) }
    }

    var rewriteCustomAPIKey: String {
        get { defaults.string(forKey: Self.keyRewriteCustomAPIKey) ?? "" }
        set { defaults.set(newValue, forKey: Self.keyRewriteCustomAPIKey) }
    }

    var rewriteCustomModelName: String {
        get { defaults.string(forKey: Self.keyRewriteCustomModelName)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.keyRewriteCustomModelName) }
    }

    var hasActiveRunMarker: Bool {
        get { defaults.bool(forKey: Self.keyActiveRunMarker) }
        set {
            if newValue {
                defaults.set(true, forKey: Self.keyActiveRunMarker)
            } else {
                defaults.removeObject(forKey: Self.keyActiveRunMarker)
            }
        }
    }
}

