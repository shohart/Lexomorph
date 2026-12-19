// Lexomorph — the learning profile as a file
// (docs/specs/personal-model-learning-spec.md §8).
//
// The account carries only the finished model, so another device cannot go on
// learning from it. This file carries the learning itself: the kept
// dictations with their audio, the corrector's fixes and the current model.
// A plain tar that the user saves and loads by hand; it never goes anywhere
// by itself.

import Foundation

enum LearningProfile {
    static let fileExtension = "lxprofile"
    private static let magic = "lexomorph-learning-profile"

    struct Header: Codable, Equatable {
        let format: String
        let version: Int
        let createdAt: String
        let recordings: Int
    }

    struct Imported: Equatable, Sendable {
        var added = 0
        var alreadyHere = 0
        var model = ModelResult.absent
        enum ModelResult: Equatable, Sendable { case absent, installed, keptOwn, otherBase }
    }

    enum Failure: Error, Equatable { case notAProfile, newerVersion, tar(String) }

    /// Blocking. Replaces `destination` only when the new file is complete.
    static func export(to destination: URL) throws {
        let files = FileManager.default
        LearningStore.waitForWrites()
        let staging = try workFolder("export")
        defer { try? files.removeItem(at: staging) }
        let recordings = try LearningStore.privateDirectory(staging.appendingPathComponent("Recordings", isDirectory: true))
        var count = 0
        for (id, folder) in try pairs(in: LearningStore.recordingsDirectory()) {
            // Links on the same volume: no second copy, and a recording pruned
            // meanwhile does no harm.
            do {
                for name in [id + ".wav", id + ".json"] {
                    try files.linkItem(at: folder.appendingPathComponent(name), to: recordings.appendingPathComponent(name))
                }
                count += 1
            } catch {
                for name in [id + ".wav", id + ".json"] { try? files.removeItem(at: recordings.appendingPathComponent(name)) }
            }
        }
        let fixes = CorrectorFixes.load(from: try LearningStore.correctorFixesURL())
        if !fixes.isEmpty { try JSONEncoder().encode(fixes).write(to: staging.appendingPathComponent("corrector-fixes.json")) }
        if let model = PersonalModelPackage(directory: PersonalModel.directory) {
            try model.data.write(to: staging.appendingPathComponent("model.lxpm"))
        }
        let header = Header(format: magic, version: 1, createdAt: VocabularyStore.timestamp(), recordings: count)
        try JSONEncoder().encode(header).write(to: staging.appendingPathComponent("profile.json"))

        let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).partial")
        try? files.removeItem(at: partial)
        defer { try? files.removeItem(at: partial) }
        files.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600])
        try tar(["-cf", partial.path, "--no-mac-metadata", "-C", staging.path, "."])
        if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
        try files.moveItem(at: partial, to: destination)
        log("learning: profile saved, \(count) dictation(s)")
    }

    /// Blocking. Adds to what is here and replaces nothing that was learned on
    /// this device. A damaged file changes nothing.
    static func load(from source: URL, base: URL = onnxModelCacheDirectory(modelID: GIGAAM_V3_ONNX_MODEL_ID)) throws -> Imported {
        let files = FileManager.default
        let staging = try workFolder("import")
        defer { try? files.removeItem(at: staging) }
        do { try tar(["-xf", source.path, "-C", staging.path]) } catch { throw Failure.notAProfile }
        guard let data = contents(staging.appendingPathComponent("profile.json")),
              let header = try? JSONDecoder().decode(Header.self, from: data), header.format == magic else { throw Failure.notAProfile }
        guard header.version == 1 else { throw Failure.newerVersion }
        let unpacked = staging.appendingPathComponent("Recordings", isDirectory: true)
        let found = isPlain(unpacked, .typeDirectory) ? try pairs(in: unpacked) : []
        guard found.count == header.recordings else { throw Failure.notAProfile }
        var package: PersonalModelPackage?
        if files.fileExists(atPath: staging.appendingPathComponent("model.lxpm").path) {
            guard let data = contents(staging.appendingPathComponent("model.lxpm")),
                  let model = PersonalModelPackage(data: data) else { throw Failure.notAProfile }
            package = model
        }

        var result = Imported()
        let recordings = try LearningStore.recordingsDirectory()
        for (id, folder) in found {
            if files.fileExists(atPath: recordings.appendingPathComponent(id + ".json").path) {
                result.alreadyHere += 1
                continue
            }
            for name in [id + ".wav", id + ".json"] {  // .json last, as when recording; times are kept
                let target = recordings.appendingPathComponent(name)
                try? files.removeItem(at: target)
                try files.moveItem(at: folder.appendingPathComponent(name), to: target)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            }
            result.added += 1
        }
        LearningStore.prune(recordings)
        if let data = contents(staging.appendingPathComponent("corrector-fixes.json")),
           let fixes = try? JSONDecoder().decode([CorrectorFix].self, from: data) {
            CorrectorFixes.merge(fixes, into: try LearningStore.correctorFixesURL())
        }
        var status = LearningStatus.load()
        if let package {
            let directory = PersonalModel.directory
            if PersonalModel.matches(directory, base: base), !PersonalModel.isReceived(directory) {
                result.model = .keptOwn
            } else if PersonalModel.manifest(base)?["revision"] as? String != package.header.base {
                result.model = .otherBase
            } else {
                try package.install(base: base, to: directory, received: false)
                status.learnedAt = ISO8601DateFormatter().date(from: package.header.createdAt) ?? Date()
                result.model = .installed
            }
        }
        if result.added > 0 {  // the next idle moment learns from all of them
            status.lastRunAt = nil
            status.lastReason = nil
        }
        status.save()
        log("learning: profile loaded, added=\(result.added) already here=\(result.alreadyHere) model=\(result.model)")
        return result
    }

    /// Next to the recordings: on the same volume, and gone with them.
    private static func workFolder(_ name: String) throws -> URL {
        let folder = try LearningStore.directory().appendingPathComponent("profile-\(name)", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)  // left by a crash
        return try LearningStore.privateDirectory(folder)
    }

    /// Complete recordings only; links and foreign names are left out.
    private static func pairs(in folder: URL) throws -> [(id: String, folder: URL)] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") }.sorted().compactMap { name in
            let id = String(name.dropLast(5))
            guard !id.isEmpty, !id.hasPrefix("."), isPlain(folder.appendingPathComponent(name)),
                  isPlain(folder.appendingPathComponent(id + ".wav")) else { return nil }
            return (id, folder)
        }
    }

    private static func isPlain(_ url: URL, _ type: FileAttributeType = .typeRegular) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == type  // does not follow links
    }

    private static func contents(_ url: URL) -> Data? { isPlain(url) ? try? Data(contentsOf: url) : nil }

    private static func tar(_ arguments: [String]) throws {
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try process.run()
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.tar(String(message.prefix(300))) }
    }
}

#if DEBUG
func testLearningProfile() throws {
    func check(_ ok: Bool, _ what: String) throws {
        if !ok { throw VocabularyLearningTestFailure("learning-profile: \(what)") }
    }
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("learning-profile-\(UUID().uuidString)", isDirectory: true)
    let old = root.appendingPathComponent("old"), new = root.appendingPathComponent("new"), base = root.appendingPathComponent("base")
    for folder in [old, new, base] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
    defer { LearningStore.testRoot = nil; try? files.removeItem(at: root) }

    func writeModel(_ folder: URL, revision: String, decoder: String, personal: [String: Any]?) throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var entries: [String: Any] = [:]
        for (role, name, text) in [("encoder", "enc.onnx", "ENCODER"), ("decoder", "decoder.onnx", decoder), ("joiner", "joint.onnx", "J")] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
            entries[role] = ["path": name]
        }
        var manifest: [String: Any] = ["revision": revision, "files": entries]
        manifest["personal"] = personal
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
    }
    func record(_ id: String, _ text: String) {
        LearningStore.record(id: id, samples: [Float](repeating: 0.1, count: Int(SAMPLE_RATE) * 2), asr: text, rules: text,
                             result: PostprocessedText(text: text, corrected: text, corrector: "yandexgpt"), device: nil)
        LearningStore.waitForWrites()
    }
    func decoder() -> String? { try? String(contentsOf: PersonalModel.directory.appendingPathComponent("decoder.onnx"), encoding: .utf8) }
    func recordings() throws -> URL { try LearningStore.recordingsDirectory() }

    // The first device.
    LearningStore.testRoot = old
    try writeModel(base, revision: "r1", decoder: "BASE", personal: nil)
    try writeModel(PersonalModel.directory, revision: "r1", decoder: "LEARNED", personal: ["lessons": 7, "created_at": "2026-12-01T10:00:00Z"])
    record("a", "один"); record("b", "два")
    let spoken = Date(timeIntervalSince1970: 1_796_000_000)
    for name in ["a.wav", "a.json"] { try files.setAttributes([.modificationDate: spoken], ofItemAtPath: recordings().appendingPathComponent(name).path) }
    CorrectorFixes.add(CorrectorFix(heard: "лора", corrector: "лог", wanted: "LoRA"), to: try LearningStore.correctorFixesURL())
    let wav = try Data(contentsOf: recordings().appendingPathComponent("a.wav"))
    let file = root.appendingPathComponent("мой профиль.lxprofile")
    try Data("old".utf8).write(to: file)
    try LearningProfile.export(to: file)
    try check(try files.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600, "only the user can read the file")
    try check(try files.contentsOfDirectory(atPath: LearningStore.directory().path).allSatisfy { !$0.hasPrefix("profile-") }
              && files.contentsOfDirectory(atPath: root.path).allSatisfy { !$0.hasSuffix(".partial") }, "no leftovers")

    // A damaged or foreign file changes nothing.
    LearningStore.testRoot = new
    let bytes = try Data(contentsOf: file), bad = root.appendingPathComponent("bad.lxprofile")
    for (what, data) in [("cut", bytes.prefix(bytes.count / 2)), ("foreign", Data("{}".utf8)), ("empty", Data())] {
        try data.write(to: bad)
        var refused = false
        do { _ = try LearningProfile.load(from: bad, base: base) } catch { refused = true }
        try check(refused && LearningStore.usage().count == 0 && decoder() == nil, "a \(what) file is refused")
    }

    // The second device goes on from it.
    record("b", "свой"); record("c", "три")
    var status = LearningStatus(); status.lastRunAt = Date(); status.save()
    let loaded = try LearningProfile.load(from: file, base: base)
    try check(loaded == .init(added: 1, alreadyHere: 1, model: .installed), "loaded: \(loaded)")
    try check(try Data(contentsOf: recordings().appendingPathComponent("a.wav")) == wav, "the audio")
    try check(try files.attributesOfItem(atPath: recordings().appendingPathComponent("a.wav").path)[.modificationDate] as? Date == spoken, "its time")
    try check(try String(contentsOf: recordings().appendingPathComponent("b.json"), encoding: .utf8).contains("свой"), "own recordings stay")
    try check(decoder() == "LEARNED" && !PersonalModel.isReceived(PersonalModel.directory)
              && PersonalModel.matches(PersonalModel.directory, base: base), "the model counts as learned here")
    try check(LearningStatus.load().lastRunAt == nil && LearningStatus.load().learnedAt != nil, "learning starts soon")
    try check(CorrectorFixes.load(from: try LearningStore.correctorFixesURL()).map(\.wanted) == ["LoRA"], "the corrector's fixes")

    // What was learned here is not replaced, what was only received is.
    try writeModel(PersonalModel.directory, revision: "r1", decoder: "OWN", personal: ["lessons": 1])
    let again = try LearningProfile.load(from: file, base: base)
    try check(again == .init(added: 0, alreadyHere: 2, model: .keptOwn) && decoder() == "OWN", "own model stays")
    try writeModel(PersonalModel.directory, revision: "r1", decoder: "GOT", personal: ["received": true])
    try check(try LearningProfile.load(from: file, base: base).model == .installed && decoder() == "LEARNED", "a received one gives way")
    try files.removeItem(at: PersonalModel.directory)
    try writeModel(base, revision: "r2", decoder: "BASE", personal: nil)
    try check(try LearningProfile.load(from: file, base: base).model == .otherBase && decoder() == nil, "another base: recordings only")

    // Nothing learned yet: still a valid file.
    LearningStore.testRoot = root.appendingPathComponent("blank")
    try LearningProfile.export(to: file)
    try check(try LearningProfile.load(from: file, base: base) == .init(), "an empty profile")
}
#endif
