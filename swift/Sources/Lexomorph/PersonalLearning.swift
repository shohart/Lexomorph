// Lexomorph — personal learning of the speech model
// (docs/specs/personal-model-learning-spec.md).
//
// Every dictation is kept on this Mac as <id>.wav + <id>.json: what the
// model heard, what the corrector and the user made of it. From time to
// time, when the Mac is idle, the LexomorphLearner helper turns corrections
// that match the sound into a personal copy of the model's two small
// layers, and only a copy that proves better on held-out dictations is used.
// Recordings never leave this Mac. The result can go to the user's other
// devices (PersonalModelSync.swift), and the text of dictations to a server the
// user picked to check them, both only when turned on. Off by default.

import AppKit
import Carbon.HIToolbox
import Foundation
import IOKit.ps

let LEARNING_RUN_NOW_NOTIFICATION = Notification.Name("com.local.lexomorph.learning-run-now")
let LEARNING_DATA_CHANGED_NOTIFICATION = Notification.Name("com.local.lexomorph.learning-data-changed")

/// What each stage made of a dictation.
struct PostprocessedText: Sendable {
    let text: String
    /// The corrector's own output, before rewrite and punctuation; nil when
    /// it did not run or failed.
    var corrected: String?
    var corrector: String?
    var rewritten = false
}

/// A password field has the focus somewhere: nothing is recorded then.
func isSecureInputActive() -> Bool { IsSecureEventInputEnabled() }

// MARK: - Recordings

enum LearningStore {
    static let maxBytes: Int64 = 3 << 30
    static let maxAgeSeconds: TimeInterval = 180 * 24 * 3600
    static let acceptedSeconds: ClosedRange<Double> = 1...300
    private static let queue = DispatchQueue(label: "com.local.lexomorph.learning", qos: .utility)

    #if DEBUG
    /// Everything a self-test writes goes here instead of the real folders.
    nonisolated(unsafe) static var testRoot: URL?
    #endif

    static func directory() throws -> URL {
        #if DEBUG
        if let testRoot { return try privateDirectory(testRoot.appendingPathComponent("Learning", isDirectory: true)) }
        #endif
        return try privateDirectory(lexomorphApplicationSupportDirectory().appendingPathComponent("Learning", isDirectory: true))
    }

    static func recordingsDirectory() throws -> URL {
        try privateDirectory(directory().appendingPathComponent("Recordings", isDirectory: true))
    }

    static func correctorFixesURL() throws -> URL {
        #if DEBUG
        if let testRoot { return testRoot.appendingPathComponent("corrector-fixes.json") }
        #endif
        return try CorrectorFixes.fileURL()
    }

    static func privateDirectory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    /// Saves one dictation off the main thread. The .json goes last, so a
    /// half-written pair is never picked up.
    static func record(id: String, samples: [Float], asr: String, rules: String, result: PostprocessedText,
                       device: String?, in folder: URL? = nil) {
        guard acceptedSeconds.contains(Double(samples.count) / SAMPLE_RATE) else { return }
        var entry: [String: Any] = ["at": VocabularyStore.timestamp(), "asr": asr, "rules": rules,
                                    "final": result.text, "rewritten": result.rewritten]
        entry["corrected"] = result.corrected
        entry["corrector"] = result.corrector
        entry["device"] = device
        guard let json = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        queue.async {
            do {
                let folder = try folder ?? recordingsDirectory()
                try write(wavData(samples), to: folder.appendingPathComponent("\(id).wav"))
                try write(json, to: folder.appendingPathComponent("\(id).json"))
                prune(folder)
            } catch {
                log("learning: the dictation was not saved (\(error.localizedDescription))")
            }
        }
    }

    /// The text the user left in the field after editing it.
    static func attachEdit(id: String, edited: String, in folder: URL? = nil) {
        queue.async {
            guard let url = try? (folder ?? recordingsDirectory()).appendingPathComponent("\(id).json"),
                  let data = try? Data(contentsOf: url),
                  var entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  // A rewritten text has no word-for-word relation to the speech.
                  entry["rewritten"] as? Bool != true else { return }
            entry["edited"] = edited
            guard let json = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
            try? write(json, to: url)
            log("learning: saved the user's edit of a dictation")
        }
    }

    /// Recordings the server `teacher` has not checked yet, newest first. One
    /// the user edited needs no teacher.
    static func untaught(by teacher: String, in folder: URL? = nil) -> [(id: String, text: String)] {
        listing(folder ?? (try? recordingsDirectory()))
            .filter { $0.url.pathExtension == "json" }
            .sorted { $0.modified > $1.modified }
            .compactMap { file in
                guard let data = try? Data(contentsOf: file.url),
                      let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      entry["edited"] == nil, entry["taught_by"] as? String != teacher,
                      let text = entry["rules"] as? String, !text.isEmpty else { return nil }
                return (file.url.deletingPathExtension().lastPathComponent, text)
            }
    }

    static func attachTeacher(id: String, taught: String, by teacher: String, in folder: URL? = nil) {
        queue.async {
            guard let url = try? (folder ?? recordingsDirectory()).appendingPathComponent("\(id).json"),
                  let data = try? Data(contentsOf: url),
                  var entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            entry["taught"] = taught
            entry["taught_by"] = teacher
            guard let json = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
            try? write(json, to: url)
        }
    }

    static func waitForWrites() { queue.sync {} }

    static func usage(in folder: URL? = nil) -> (count: Int, bytes: Int64) {
        let files = listing(folder ?? (try? recordingsDirectory()))
        return (files.filter { $0.url.pathExtension == "json" }.count, files.reduce(0) { $0 + $1.bytes })
    }

    static func countSaved(after date: Date) -> Int {
        listing(try? recordingsDirectory()).filter { $0.url.pathExtension == "wav" && $0.modified > date }.count
    }

    /// Recordings, reports and the personal model. `keepReceived`: a model that
    /// came from another device stays, this one only receives.
    static func deleteEverything(keepReceived: Bool = false) throws {
        try queue.sync {
            try FileManager.default.removeItem(at: directory())
            if keepReceived, PersonalModel.isReceived(PersonalModel.directory) { return }
            for url in [PersonalModel.directory, PersonalModel.candidateDirectory]
            where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    static func wavData(_ samples: [Float]) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let bytes = UInt32(samples.count * 2), rate = UInt32(SAMPLE_RATE)
        data.append(contentsOf: Array("RIFF".utf8)); append(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16))
        append(UInt16(1)); append(UInt16(1)); append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(bytes)
        for sample in samples { append(Int16((max(-1, min(1, sample)) * 32767).rounded())) }
        return data
    }

    /// Oldest first, until both limits hold.
    static func prune(_ folder: URL, maxBytes: Int64 = maxBytes, now: Date = Date()) {
        let files = listing(folder)
        var total = files.reduce(0) { $0 + $1.bytes }
        for audio in files.filter({ $0.url.pathExtension == "wav" }).sorted(by: { $0.modified < $1.modified }) {
            guard total > maxBytes || now.timeIntervalSince(audio.modified) > maxAgeSeconds else { break }
            try? FileManager.default.removeItem(at: audio.url)
            try? FileManager.default.removeItem(at: audio.url.deletingPathExtension().appendingPathExtension("json"))
            total -= audio.bytes
        }
    }

    private static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func listing(_ folder: URL?) -> [(url: URL, bytes: Int64, modified: Date)] {
        guard let folder, let urls = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return [] }
        return urls.map { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, Int64(values?.fileSize ?? 0), values?.contentModificationDate ?? .distantPast)
        }
    }
}

// MARK: - The corrector's own mistakes

/// The corrector heard `heard`, wrote `corrector`, and the user changed that
/// to `wanted`. An ordinary vocabulary rule runs BEFORE the corrector and
/// could never fix this, so these run after it.
struct CorrectorFix: Codable, Equatable {
    let heard: String
    let corrector: String
    let wanted: String
}

enum CorrectorFixes {
    static let limit = 500
    static let maxWords = 3

    static func fileURL() throws -> URL {
        try lexomorphApplicationSupportDirectory().appendingPathComponent("corrector-fixes.json")
    }

    static func load(from url: URL? = nil) -> [CorrectorFix] {
        guard let url = url ?? (try? fileURL()), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([CorrectorFix].self, from: data)) ?? []
    }

    static func add(_ fix: CorrectorFix, to url: URL? = nil) {
        guard let url = url ?? (try? fileURL()) else { return }
        var all = load(from: url)
        // Editing back removes the earlier fix instead of adding a loop.
        let undone = all.contains { key($0.corrector) == key(fix.wanted) && key($0.wanted) == key(fix.corrector) }
        all.removeAll { key($0.heard) == key(fix.heard) || (undone && key($0.wanted) == key(fix.corrector)) }
        if !undone { all.append(fix) }
        guard let data = try? JSONEncoder().encode(Array(all.suffix(limit))) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Fixes from a learning profile. A fix made here wins.
    static func merge(_ fixes: [CorrectorFix], into url: URL) {
        let own = load(from: url), known = Set(own.map { key($0.heard) })
        let new = fixes.filter { !known.contains(key($0.heard)) }
        guard !new.isEmpty, let data = try? JSONEncoder().encode(Array((new + own).suffix(limit))) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// What the speech model wrote where the corrector put `phrase`: nil when
    /// the phrase was not the corrector's doing, "" when it was added out of
    /// nowhere or replaces too much to make a rule of.
    static func heard(behind phrase: String, input: String, output: String) -> String? {
        let phrase = words(phrase), input = words(input), output = words(output)
        guard let place = position(of: phrase, in: output), position(of: phrase, in: input) == nil else { return nil }
        // The words around the phrase that both texts share frame the answer.
        var gone = Set<Int>(), added = Set<Int>()
        for change in output.difference(from: input) {
            switch change {
            case .remove(let offset, _, _): gone.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        let keptInput: [Int] = input.indices.filter { !gone.contains($0) }
        let keptOutput: [Int] = output.indices.filter { !added.contains($0) }
        var from = 0, to = input.count
        for (i, o) in zip(keptInput, keptOutput) {
            if o < place.lowerBound {
                from = i + 1
            } else if o >= place.upperBound {
                to = i
                break
            }
        }
        guard from < to, to - from <= maxWords else { return "" }
        return input[from..<to].joined(separator: " ")
    }

    static func apply(_ fixes: [CorrectorFix], input: String, output: String) -> String {
        var result = output
        for fix in fixes where position(of: words(fix.heard), in: words(input)) != nil
            && position(of: words(fix.corrector), in: words(input)) == nil {
            var tokens = result.components(separatedBy: " ")
            while let found = position(of: words(fix.corrector), in: tokens.map(key)) {
                let first = tokens[found.lowerBound], last = tokens[found.upperBound - 1]
                let head = first.prefix { !$0.isLetter && !$0.isNumber }
                let tail = String(last.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
                // Broken up so the loop cannot find its own replacement.
                tokens.replaceSubrange(found, with: ["\u{1}" + head + fix.wanted + tail])
            }
            result = tokens.joined(separator: " ").replacingOccurrences(of: "\u{1}", with: "")
        }
        return result
    }

    private static func key(_ word: String) -> String {
        guard !word.hasPrefix("\u{1}") else { return word }
        return word.lowercased().replacingOccurrences(of: "ё", with: "е")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }

    private static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { key(String($0)) }.filter { !$0.isEmpty }
    }

    private static func position(of needle: [String], in words: [String]) -> Range<Int>? {
        guard !needle.isEmpty, words.count >= needle.count else { return nil }
        for start in 0...(words.count - needle.count) where Array(words[start..<(start + needle.count)]) == needle {
            return start..<(start + needle.count)
        }
        return nil
    }
}

// MARK: - The personal model

enum PersonalModel {
    static var directory: URL { modelDirectory("-personal") }
    static var candidateDirectory: URL { modelDirectory("-candidate") }

    private static func modelDirectory(_ suffix: String) -> URL {
        #if DEBUG
        if let root = LearningStore.testRoot { return root.appendingPathComponent("model" + suffix, isDirectory: true) }
        #endif
        return onnxModelCacheDirectory(modelID: GIGAAM_V3_ONNX_MODEL_ID + suffix)
    }

    static func manifest(_ directory: URL) -> [String: Any]? {
        (try? Data(contentsOf: directory.appendingPathComponent("manifest.json")))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Learned on another device.
    static func isReceived(_ directory: URL) -> Bool {
        (manifest(directory)?["personal"] as? [String: Any])?["received"] as? Bool == true
    }

    /// Usable only on top of the same base revision it was trained from.
    static func matches(_ personal: URL, base: URL) -> Bool {
        guard let mine = manifest(personal), let original = manifest(base), mine["personal"] != nil,
              let revision = original["revision"] as? String else { return false }
        return mine["revision"] as? String == revision
    }

    /// Float graphs of the two trained layers: same pinned revision as the
    /// int8 model in the catalog, fetched once, on the first run.
    static let baseFiles: [OnnxCatalogFile] = [
        ("base_decoder", "v3_e2e_rnnt_decoder.onnx", 4_599_910, "7b0a16d67fd2cb37061decc93c69e364a9ab27afee3c57495d55b1c974cf7231"),
        ("base_joint", "v3_e2e_rnnt_joint.onnx", 2_712_896, "602ff7017a93311aad34df1437c8d7f49911353c13d6eae7a6ee7b041339465c"),
    ].map { role, path, size, sha in
        OnnxCatalogFile(role: role, path: path,
                        url: URL(string: "https://huggingface.co/istupakov/gigaam-v3-onnx/resolve/322c3b29492673eb7d0b434bfa9dfb8653e34d02/\(path)")!,
                        size: size, sha256: sha)
    }
}

struct LearningStatus: Codable {
    var running = false
    var stage = ""
    var fraction = 0.0
    var lastRunAt: Date?
    var lastReason: String?     // nil = the last run produced a model
    var lessons = 0
    var recovered = 0
    var fixes = 0
    var learnedAt: Date?

    static func load() -> LearningStatus {
        guard let url = try? LearningStore.directory().appendingPathComponent("status.json"),
              let data = try? Data(contentsOf: url) else { return LearningStatus() }
        return (try? JSONDecoder().decode(LearningStatus.self, from: data)) ?? LearningStatus()
    }

    func save() {
        guard let url = try? LearningStore.directory().appendingPathComponent("status.json") else { return }
        try? JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

/// Starts a run when the Mac is idle and hands an accepted model over.
@MainActor
final class PersonalLearningCoordinator {
    static let minNewDictations = 20
    static let minHoursBetweenRuns = 20.0
    static let idleSeconds = 300.0
    /// Only correctors that fix recognition errors reliably may teach.
    /// VoiceScribe is left out: it invents spellings («докере» → «doce»).
    static let trustedCorrectors = [BundledLLMModel.yandexGPT.rawValue]

    private let settings: Settings
    private let isDictating: () -> Bool
    private let onNewModel: () -> Void
    private var timer: Timer?
    private var process: Process?
    private var input: Pipe?
    private var starting = false
    private var jobURL: URL?
    private var runNumber = 0

    init(settings: Settings, isDictating: @escaping () -> Bool, onNewModel: @escaping () -> Void) {
        self.settings = settings
        self.isDictating = isDictating
        self.onNewModel = onNewModel
    }

    func start() {
        var status = LearningStatus.load()
        if status.running {  // the agent was restarted mid-run
            status.running = false
            status.save()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.runIfDue() }
        }
    }

    /// The switch was turned off, or everything learned was deleted.
    func settingsChanged() {
        guard let process, !settings.personalLearningEnabled || !FileManager.default.fileExists(atPath: jobURL?.path ?? "") else { return }
        self.process = nil
        try? input?.fileHandleForWriting.close()
        input = nil
        process.terminate()
        var status = LearningStatus.load()
        status.running = false
        status.save()
        log("learning: stopped by the user")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        try? input?.fileHandleForWriting.close()  // the helper exits on EOF
    }

    private func runIfDue() {
        guard settings.personalLearningEnabled, !isDictating(), !ProcessInfo.processInfo.isLowPowerModeEnabled,
              Self.isOnMainsPower(), Self.secondsSinceInput() > Self.idleSeconds else { return }
        let last = LearningStatus.load().lastRunAt ?? .distantPast
        guard Date().timeIntervalSince(last) > Self.minHoursBetweenRuns * 3600,
              LearningStore.countSaved(after: last) >= Self.minNewDictations else { return }
        run()
    }

    func run() {
        guard settings.personalLearningEnabled, process == nil, !starting else { return }
        guard settings.speechModelProfile.productionProfile.onnxModelID == GIGAAM_V3_ONNX_MODEL_ID else {
            log("learning: only the GigaAM v3 speech model can learn")
            return
        }
        starting = true
        Task {
            defer { starting = false }
            do {
                try await launch()
            } catch is CancellationError {
                finish(report: ["reason": "cancelled"])
            } catch is TeacherUnavailable {
                finish(report: ["reason": "teacher_unavailable"])
            } catch {
                log("learning: cannot start (\(error.localizedDescription))")
                finish(report: ["reason": "failed"])
            }
        }
    }

    private func launch() async throws {
        let profile = settings.speechModelProfile.productionProfile
        guard let resources = resolvedOnnxAsrResources(),
              let helper = Self.helperURL() else {
            throw OnnxAsrEngineError.helperUnavailable
        }
        var status = LearningStatus.load()
        status.running = true
        status.stage = "listening"
        status.fraction = 0
        status.save()

        let folder = try LearningStore.directory()
        let base = try LearningStore.privateDirectory(folder.appendingPathComponent("Base", isDirectory: true))
        for file in PersonalModel.baseFiles where (try? sha256Hex(ofFileAt: base.appendingPathComponent(file.path))) != file.sha256 {
            try await downloadOnnxFile(file, into: base) { _ in }
        }
        let model = try await downloadOnnxModelIfNeeded(profile: profile)
        let teacher = try await askTeacher()
        LearningStore.waitForWrites()
        var job: [String: Any] = [
            "model_directory": model.path, "assets_directory": resources.assetsDirectory.path,
            "recordings_directory": try LearningStore.recordingsDirectory().path,
            "output_directory": PersonalModel.candidateDirectory.path,
            "trusted_correctors": Self.trustedCorrectors,
            "protected_phrases": settings.vocabularyStore.asrHotwordPhrases(),
            "threads": max(2, TranscriptionWorker.physicalCPUCoreCount() / 2),
            "now": VocabularyStore.timestamp(),
        ]
        job["teacher"] = teacher
        for file in PersonalModel.baseFiles { job[file.role] = base.appendingPathComponent(file.path).path }
        let jobURL = folder.appendingPathComponent("job.json")
        try JSONSerialization.data(withJSONObject: job).write(to: jobURL, options: .atomic)
        self.jobURL = jobURL
        guard settings.personalLearningEnabled else { throw CancellationError() }

        runNumber += 1
        let run = runNumber
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = helper
        process.arguments = [jobURL.path]
        process.standardInput = input
        process.standardOutput = output
        process.qualityOfService = .background  // dictation always comes first
        let reader = LineReader { [weak self] line in
            Task { @MainActor in self?.received(line, run: run) }
        }
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { reader.feed(data) }
        }
        process.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                // Lines still queued behind this are handled first.
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self, self.process != nil, self.runNumber == run else { return }
                self.finish(report: ["reason": "failed"])
            }
        }
        try process.run()
        self.process = process
        self.input = input
        log("learning: started on \(LearningStore.usage().count) dictation(s)")
    }

    private struct TeacherUnavailable: Error {}

    /// Has the user's server correct the dictations it has not seen. Returns
    /// its model name, nil when the everyday corrector teaches.
    private func askTeacher() async throws -> String? {
        guard settings.learningTeacherIsServer else { return nil }
        let model = settings.learningTeacherModelName
        guard let url = URL(string: settings.learningTeacherBaseURL), url.host != nil, !model.isEmpty else {
            log("learning: the checking server has no address or model name")
            throw TeacherUnavailable()
        }
        LearningStore.waitForWrites()
        let waiting = LearningStore.untaught(by: model)
        for (index, dictation) in waiting.enumerated() {
            guard settings.personalLearningEnabled else { throw CancellationError() }
            switch await LLMPostprocessingCoordinator.taughtText(dictation.text, baseURL: url, model: model, settings: settings) {
            case .success(let text): LearningStore.attachTeacher(id: dictation.id, taught: text, by: model)
            case .failure(let error):
                log("learning: the checking server does not answer (\(error)); trying again later")
                throw TeacherUnavailable()
            }
            var status = LearningStatus.load()
            status.running = true
            status.stage = "teaching"
            status.fraction = Double(index + 1) / Double(waiting.count)
            status.save()
        }
        log("learning: \(model) checked \(waiting.count) dictation(s)")
        return model
    }

    /// In the bundle, or next to a `swift build` binary.
    private static func helperURL() -> URL? {
        [Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LexomorphLearner"),
         Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("LexomorphLearner")]
            .compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func received(_ line: Data, run: Int) {
        guard process != nil, run == runNumber, let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if let report = object["report"] as? [String: Any] {
            if let folder = try? LearningStore.directory() {
                try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: folder.appendingPathComponent("last-report.json"), options: .atomic)
            }
            finish(report: report)
        } else if let error = object["error"] as? String {
            log("learning: failed (\(error))")
            finish(report: ["reason": "failed"])
        } else if let stage = object["stage"] as? String, let done = object["done"] as? Double,
                  let total = object["total"] as? Double, total > 0 {
            var status = LearningStatus.load()
            guard status.stage != stage || abs(done / total - status.fraction) >= 0.01 else { return }
            status.stage = stage
            status.fraction = done / total
            status.save()
        }
    }

    private func finish(report: [String: Any]) {
        process = nil
        input = nil
        var status = LearningStatus.load()
        status.running = false
        let reason = report["reason"] as? String
        // Neither counts as a run: the next idle moment tries again.
        if reason != "cancelled", reason != "teacher_unavailable" { status.lastRunAt = Date() }
        let heldOut = report["held_out"] as? [String: Any]
        status.lessons = report["lessons"] as? Int ?? 0
        status.recovered = heldOut?["recovered"] as? Int ?? 0
        status.fixes = heldOut?["fixes"] as? Int ?? 0
        status.lastReason = reason
        // "Delete everything" may have come while the helper was finishing.
        if report["accepted"] as? Bool == true, let jobURL, FileManager.default.fileExists(atPath: jobURL.path) {
            do {
                try? FileManager.default.removeItem(at: PersonalModel.directory)
                try FileManager.default.moveItem(at: PersonalModel.candidateDirectory, to: PersonalModel.directory)
                status.learnedAt = Date()
                status.lastReason = nil
                onNewModel()
            } catch {
                log("learning: cannot install the personal model (\(error.localizedDescription))")
                status.lastReason = "failed"
            }
        }
        status.save()
        log("learning: finished, lessons=\(status.lessons) recovered=\(status.recovered)/\(status.fixes) result=\(status.lastReason ?? "new model")")
    }

    private static func secondsSinceInput() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private static func isOnMainsPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else { return true }
        return type as String != kIOPSBatteryPowerValue
    }
}

private final class LineReader: @unchecked Sendable {
    private var buffer = Data()
    private let onLine: @Sendable (Data) -> Void
    init(onLine: @escaping @Sendable (Data) -> Void) { self.onLine = onLine }

    func feed(_ data: Data) {  // one pipe, one serial queue
        buffer.append(data)
        while let end = buffer.firstIndex(of: 0x0A) {
            onLine(Data(buffer[buffer.startIndex..<end]))
            buffer.removeSubrange(buffer.startIndex...end)
        }
    }
}

// MARK: - Self-test

func testPersonalLearning() throws {
    func check(_ ok: Bool, _ what: String) throws {
        if !ok { throw VocabularyLearningTestFailure("personal-learning: \(what)") }
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lexomorph-learning-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }

    let samples = [Float](repeating: 0.5, count: Int(SAMPLE_RATE) * 2)
    let result = PostprocessedText(text: "Ставь коммит.", corrected: "Ставь коммит", corrector: "yandexgpt")
    LearningStore.record(id: "a", samples: samples, asr: "ставь комит", rules: "ставь комит", result: result, device: nil, in: folder)
    LearningStore.record(id: "short", samples: [0.1], asr: "", rules: "", result: result, device: nil, in: folder)
    LearningStore.attachEdit(id: "a", edited: "Ставь коммиты.", in: folder)
    LearningStore.waitForWrites()
    try check(LearningStore.usage(in: folder).count == 1, "one recording, the too-short one is skipped")
    let wav = try Data(contentsOf: folder.appendingPathComponent("a.wav"))
    try check(wav.count == 44 + samples.count * 2, "16-bit WAV size")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("a.json"))) as? [String: Any]
    try check(json?["edited"] as? String == "Ставь коммиты." && json?["corrector"] as? String == "yandexgpt", "fields")
    LearningStore.prune(folder, maxBytes: 10)
    try check(LearningStore.usage(in: folder).count == 0, "pruned over the size limit")

    let input = "подключим лора-слой, потом лора", output = "Подключим лог-слой, потом лора"
    try check(CorrectorFixes.heard(behind: "лог-слой", input: input, output: output) == "лора-слой", "what the corrector replaced")
    try check(CorrectorFixes.heard(behind: "лора", input: input, output: output) == nil, "a word from the speech")
    let file = folder.appendingPathComponent("fixes.json")
    let fix = CorrectorFix(heard: "лора-слой", corrector: "лог-слой", wanted: "LoRA-слой")
    CorrectorFixes.add(fix, to: file)
    try check(CorrectorFixes.apply(CorrectorFixes.load(from: file), input: input, output: output)
              == "Подключим LoRA-слой, потом лора", "fix applied with its punctuation")
    try check(CorrectorFixes.apply([fix], input: "вот лог-слой", output: "Вот лог-слой.") == "Вот лог-слой.", "a spoken word is left alone")
    try check(CorrectorFixes.apply([fix], input: "вот блок", output: "Вот лог-слой.") == "Вот лог-слой.", "another misheard word is left alone")
    CorrectorFixes.add(CorrectorFix(heard: "лора-слой", corrector: "LoRA-слой", wanted: "лог-слой"), to: file)
    try check(CorrectorFixes.load(from: file).isEmpty, "editing back removes the fix")

    try check(PostInsertionEditWatcher.isStillTheSameText("Ставь коммит и пуш", "Ставь коммит и push, спасибо"), "small edit")
    try check(!PostInsertionEditWatcher.isStillTheSameText("Ставь коммит и пуш", "Совсем другое сообщение"), "a new message")
    try check(!PostInsertionEditWatcher.isStillTheSameText("Ставь коммит и пуш", ""), "a sent message")
}

#if DEBUG
/// The server as a teacher, against a local OpenAI-compatible stub.
func testLearningTeacher() throws {
    func check(_ ok: Bool, _ what: String) throws {
        if !ok { throw VocabularyLearningTestFailure("learning-teacher: \(what)") }
    }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("learning-teacher-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for (id, extra) in [("a", "\"corrected\": \"x\", \"corrector\": \"y\""), ("b", "\"edited\": \"правка\""), ("c", "\"taught\": \"t\", \"taught_by\": \"big\"")] {
        try Data("{\"rules\": \"запусти докер\", \(extra)}".utf8).write(to: folder.appendingPathComponent(id + ".json"))
    }
    try check(LearningStore.untaught(by: "big", in: folder).map(\.id) == ["a"], "only what it has not seen and the user did not edit")
    try check(Set(LearningStore.untaught(by: "other", in: folder).map(\.id)) == ["a", "c"], "another model checks again")
    LearningStore.attachTeacher(id: "a", taught: "запусти Docker", by: "big", in: folder)
    LearningStore.waitForWrites()
    try check(LearningStore.untaught(by: "big", in: folder).isEmpty, "asked once")
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("a.json"))) as? [String: Any]
    try check(saved?["taught"] as? String == "запусти Docker" && saved?["corrected"] as? String == "x", "kept apart from the everyday corrector")

    let suite = "com.local.lexomorph.selftest.learning-teacher"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = Settings(defaults: defaults, vocabularyStore: .inMemoryFallback())
    let dead = URL(string: "http://127.0.0.1:9")!
    let failed = try LexomorphSelfTest.runParakeetEngineSynchronously { await LLMPostprocessingCoordinator.taughtText("запусти докер", baseURL: dead, model: "big", settings: settings) }
    if case .success = failed { try check(false, "an unreachable server must not pass for an answer") }
    guard let raw = ProcessInfo.processInfo.environment["SD_TEACHER_TEST_URL"], let url = URL(string: raw) else {
        print("SKIP learning-teacher server part: SD_TEACHER_TEST_URL is not set")
        return
    }
    let answer = try LexomorphSelfTest.runParakeetEngineSynchronously { await LLMPostprocessingCoordinator.taughtText("запусти докер", baseURL: url, model: "big", settings: settings) }
    guard case .success(let text) = answer else { throw VocabularyLearningTestFailure("learning-teacher: no answer: \(answer)") }
    try check(text == "Запусти Docker.", "the answer is used: \(text)")
}

/// The whole run as the app does it: helper, progress, report, installed
/// model. Needs LEXOMORPH_LEARNING_TEST_ROOT, a throwaway folder with
/// Learning/Recordings and Learning/Base filled, and the installed model.
@MainActor
func testPersonalLearningRun() throws {
    guard let path = ProcessInfo.processInfo.environment["LEXOMORPH_LEARNING_TEST_ROOT"] else {
        print("SKIP personal-learning-run: needs LEXOMORPH_LEARNING_TEST_ROOT")
        return
    }
    LearningStore.testRoot = URL(fileURLWithPath: path, isDirectory: true)
    defer { LearningStore.testRoot = nil }
    let suite = "com.local.lexomorph.selftest.personal-learning"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = Settings(defaults: defaults, vocabularyStore: .inMemoryFallback())
    settings.speechModelProfile = .gigaamV3Onnx
    var installed = 0
    let coordinator = PersonalLearningCoordinator(settings: settings, isDictating: { false }, onNewModel: { installed += 1 })
    func wait(_ seconds: TimeInterval, until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    }
    func check(_ ok: Bool, _ what: String) throws {
        if !ok { throw VocabularyLearningTestFailure("personal-learning-run: \(what); status \(LearningStatus.load())") }
    }

    coordinator.run()
    wait(2) { false }
    try check(!LearningStatus.load().running && LearningStatus.load().lastRunAt == nil, "off: nothing runs")

    settings.personalLearningEnabled = true
    coordinator.run()
    wait(60) { LearningStatus.load().fraction > 0 }
    try check(LearningStatus.load().running, "started")
    settings.personalLearningEnabled = false
    coordinator.settingsChanged()
    try check(!LearningStatus.load().running, "stopped by the switch")
    wait(3) { false }
    try check(installed == 0 && LearningStatus.load().lastRunAt == nil, "a stopped run leaves nothing")

    settings.personalLearningEnabled = true
    coordinator.run()
    wait(900) { LearningStatus.load().lastRunAt != nil }
    let status = LearningStatus.load()
    try check(installed == 1 && status.lastReason == nil && status.learnedAt != nil, "a new model is installed")
    let base = onnxModelCacheDirectory(modelID: GIGAAM_V3_ONNX_MODEL_ID)
    try check(PersonalModel.matches(PersonalModel.directory, base: base), "the app accepts it")
    try check(!FileManager.default.fileExists(atPath: PersonalModel.candidateDirectory.path), "no leftovers")
    print("personal-learning-run: \(status)")
    try LearningStore.deleteEverything()
    try check(!FileManager.default.fileExists(atPath: PersonalModel.directory.path) && LearningStore.usage().count == 0, "deleted")
}
#endif
