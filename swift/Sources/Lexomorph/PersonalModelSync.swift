// Lexomorph — the personal speech model on the user's other devices
// (docs/specs/personal-model-learning-spec.md §8).
//
// One device of the account learns; the others fetch what it learned and
// record nothing. Only the two trained graphs travel (about 7 MB): the
// receiving device puts them next to its own copy of the encoder. The server
// keeps the name of the learning device, and the one that claimed the role
// last has it, so an older one steps back at its next pass.

import CryptoKit
import Foundation

enum PersonalModelMode: String {
    case off, learn, receive
}

/// What `PUT /v1/speech-model/file` carries: a magic line, a JSON line, the
/// decoder and the joiner.
struct PersonalModelPackage: Equatable {
    struct Header: Codable, Equatable {
        struct File: Codable, Equatable { let size: Int; let sha256: String }
        let base: String  // revision of the model it was trained from
        let createdAt: String
        let decoder: File
        let joiner: File
        let lessons: Int
    }

    static let magic = Data("LXPM1\n".utf8)
    static let maxBytes = 16 << 20

    let header: Header
    let decoder: Data
    let joiner: Data

    init?(header: Header, decoder: Data, joiner: Data) {
        guard header.decoder.size == decoder.count, header.decoder.sha256 == Self.sha256(decoder),
              header.joiner.size == joiner.count, header.joiner.sha256 == Self.sha256(joiner) else { return nil }
        self.header = header
        self.decoder = decoder
        self.joiner = joiner
    }

    /// From an installed personal model.
    init?(directory: URL) {
        guard let manifest = PersonalModel.manifest(directory), let base = manifest["revision"] as? String,
              let personal = manifest["personal"] as? [String: Any], let files = manifest["files"] as? [String: [String: Any]],
              let decoderName = files["decoder"]?["path"] as? String, let joinerName = files["joiner"]?["path"] as? String,
              let decoder = try? Data(contentsOf: directory.appendingPathComponent(decoderName)),
              let joiner = try? Data(contentsOf: directory.appendingPathComponent(joinerName)) else { return nil }
        self.init(header: Header(base: base, createdAt: personal["created_at"] as? String ?? "",
                                 decoder: .init(size: decoder.count, sha256: Self.sha256(decoder)),
                                 joiner: .init(size: joiner.count, sha256: Self.sha256(joiner)),
                                 lessons: personal["lessons"] as? Int ?? 0),
                  decoder: decoder, joiner: joiner)
    }

    init?(data: Data) {
        let data = Data(data)  // indices from zero
        guard data.count <= Self.maxBytes, data.starts(with: Self.magic),
              let end = data[Self.magic.count...].firstIndex(of: 0x0A),
              let header = try? JSONDecoder().decode(Header.self, from: data[Self.magic.count..<end]),
              header.decoder.size >= 0, header.joiner.size >= 0, header.decoder.size <= data.count else { return nil }
        let body = data[(end + 1)...]
        guard body.count - header.decoder.size == header.joiner.size else { return nil }
        self.init(header: header, decoder: Data(body.prefix(header.decoder.size)), joiner: Data(body.dropFirst(header.decoder.size)))
    }

    var data: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys  // the same model always gives the same bytes
        return Self.magic + ((try? encoder.encode(header)) ?? Data()) + Data([0x0A]) + decoder + joiner
    }

    /// Builds a complete model folder around this device's own encoder.
    func install(base: URL, to target: URL, received: Bool = true) throws {
        let files = FileManager.default
        guard var manifest = PersonalModel.manifest(base), manifest["revision"] as? String == header.base,
              var entries = manifest["files"] as? [String: [String: Any]] else {
            throw VocabularySyncFailure.server
        }
        let incoming = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + "-incoming", isDirectory: true)
        try? files.removeItem(at: incoming)
        try files.createDirectory(at: incoming, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: incoming) }
        for (role, entry) in entries where role != "decoder" && role != "joiner" {
            guard let name = entry["path"] as? String else { continue }  // bundled with the app
            let source = base.appendingPathComponent(name), copy = incoming.appendingPathComponent(name)
            do { try files.linkItem(at: source, to: copy) } catch { try files.copyItem(at: source, to: copy) }
        }
        for (role, name, content, file) in [("decoder", "decoder.onnx", decoder, header.decoder),
                                            ("joiner", "joint.onnx", joiner, header.joiner)] {
            try content.write(to: incoming.appendingPathComponent(name))
            entries[role] = ["path": name, "size": file.size, "sha256": file.sha256]
        }
        manifest["files"] = entries
        var personal: [String: Any] = ["lessons": header.lessons, "created_at": header.createdAt]
        if received { personal["received"] = true }
        manifest["personal"] = personal
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: incoming.appendingPathComponent("manifest.json"))
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        try files.moveItem(at: incoming, to: target)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - The HTTP API

struct SpeechModelServerState: Codable, Equatable {
    struct Learner: Codable, Equatable { let device: String; let name: String }
    struct Model: Codable, Equatable { let base: String; let sha256: String; let size: Int }
    let learner: Learner?
    let model: Model?
}

extension VocabularySyncClient {
    /// nil: the server is older than this feature.
    func speechModelState(token: String) async throws -> SpeechModelServerState? {
        let (data, status) = try await send(jsonRequest("v1/speech-model", method: "GET", token: token, body: nil))
        return status == 404 ? nil : try decodeState(data, status)
    }

    func claimSpeechLearner(token: String, device: String, name: String) async throws -> SpeechModelServerState {
        let body = try JSONEncoder().encode(SpeechModelServerState.Learner(device: device, name: name))
        let (data, status) = try await send(jsonRequest("v1/speech-model/learner", method: "PUT", token: token, body: body))
        return try decodeState(data, status)
    }

    /// false: another device has become the learning one.
    func uploadSpeechModel(token: String, device: String, base: String, sha256: String, file: Data) async throws -> Bool {
        var request = jsonRequest("v1/speech-model/file", method: "PUT", token: token, body: file)
        request.url = url("v1/speech-model/file", ["device": device, "base": base, "sha256": sha256])
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, status) = try await send(request)
        if status == 409 { return false }
        _ = try decodeState(data, status)
        return true
    }

    func downloadSpeechModel(token: String) async throws -> Data {
        let (data, status) = try await send(jsonRequest("v1/speech-model/file", method: "GET", token: token, body: nil))
        try check(status)
        return data
    }

    func deleteSpeechModel(token: String, device: String) async throws {
        var request = jsonRequest("v1/speech-model", method: "DELETE", token: token, body: nil)
        request.url = url("v1/speech-model", ["device": device])
        let (_, status) = try await send(request)
        // 409: the stored model belongs to another device by now.
        if status != 409, status != 404 { try check(status) }
    }

    private func url(_ path: String, _ query: [String: String]) -> URL? {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        components?.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return components?.url
    }

    private func check(_ status: Int) throws {
        if status == 401 { throw VocabularySyncFailure.unauthorized }
        guard 200..<300 ~= status else { throw VocabularySyncFailure.server }
    }

    private func decodeState(_ data: Data, _ status: Int) throws -> SpeechModelServerState {
        try check(status)
        guard let state = try? JSONDecoder().decode(SpeechModelServerState.self, from: data) else { throw VocabularySyncFailure.server }
        return state
    }
}

// MARK: - One pass

struct PersonalModelSyncOutcome: Equatable {
    /// The files in PersonalModel.directory changed.
    var modelChanged = false
    /// Another device learns now; this one switched to receiving.
    var steppedBack = false
}

extension VocabularySyncEngine {
    func syncPersonalModel(baseDirectory: URL = onnxModelCacheDirectory(modelID: GIGAAM_V3_ONNX_MODEL_ID),
                           personalDirectory: URL = PersonalModel.directory) async throws -> PersonalModelSyncOutcome {
        try await exclusively {
            var outcome = PersonalModelSyncOutcome()
            let shares = settings.personalModelMode == .learn && settings.personalModelShared
            guard isSignedIn, settings.personalModelWithdrawPending || shares || settings.personalModelMode == .receive,
                  let token = tokenStore.token(for: settings.vocabularySyncEmail) else { return outcome }
            let client = VocabularySyncClient(baseURL: settings.vocabularySyncServerURL, timeout: 180)
            let device = settings.usageSyncDeviceID

            if settings.personalModelWithdrawPending {
                try await client.deleteSpeechModel(token: token, device: device)
                settings.personalModelWithdrawPending = false
                log("personal model: removed from the server")
            }
            guard shares || settings.personalModelMode == .receive,
                  var state = try await client.speechModelState(token: token) else { return outcome }

            if shares {
                if settings.personalModelClaimPending || state.learner == nil {
                    state = try await client.claimSpeechLearner(token: token, device: device, name: Self.deviceName())
                    settings.personalModelClaimPending = false
                }
                if state.learner?.device == device {
                    settings.personalModelLearnerName = ""
                    guard let package = PersonalModelPackage(directory: personalDirectory) else { return outcome }
                    let file = package.data, sha256 = PersonalModelPackage.sha256(file)
                    if sha256 != state.model?.sha256,
                       try await client.uploadSpeechModel(token: token, device: device, base: package.header.base,
                                                          sha256: sha256, file: file) {
                        log("personal model: sent to the server (\(file.count) bytes)")
                    }
                    return outcome
                }
                // Turned off or reclaimed meanwhile: leave the user's choice alone.
                guard settings.personalModelMode == .learn, !settings.personalModelClaimPending else { return outcome }
                settings.personalModelMode = .receive
                outcome.steppedBack = true
                log("personal model: another device learns now; this one only receives")
            }

            settings.personalModelLearnerName = state.learner?.name ?? ""
            let installed = PersonalModelPackage(directory: personalDirectory)
            guard let model = state.model else {
                if PersonalModel.isReceived(personalDirectory) {
                    try? FileManager.default.removeItem(at: personalDirectory)
                    outcome.modelChanged = true
                    log("personal model: withdrawn by the learning device")
                }
                return outcome
            }
            guard model.sha256 != installed.map({ PersonalModelPackage.sha256($0.data) }),
                  PersonalModel.manifest(baseDirectory)?["revision"] as? String == model.base else { return outcome }
            let file = try await client.downloadSpeechModel(token: token)
            guard PersonalModelPackage.sha256(file) == model.sha256, let package = PersonalModelPackage(data: file) else {
                log("personal model: the downloaded file is damaged; keeping what is there")
                throw VocabularySyncFailure.server
            }
            guard settings.personalModelMode == .receive else { return outcome }
            try package.install(base: baseDirectory, to: personalDirectory)
            outcome.modelChanged = true
            log("personal model: received (\(file.count) bytes, learned \(package.header.createdAt))")
            return outcome
        }
    }

    /// What learning with sharing turned on here would take over: the name of
    /// the other device that learns now, nil when there is none.
    func otherSpeechLearner() async throws -> String? {
        guard let token = tokenStore.token(for: settings.vocabularySyncEmail) else { return nil }
        let client = VocabularySyncClient(baseURL: settings.vocabularySyncServerURL, timeout: 5)
        guard let learner = try await client.speechModelState(token: token)?.learner,
              learner.device != settings.usageSyncDeviceID else { return nil }
        return learner.name
    }

    private static func deviceName() -> String {
        String((Host.current().localizedName ?? "Mac").unicodeScalars.filter { $0.properties.generalCategory != .control }.prefix(100).map(Character.init))
    }
}

// MARK: - Self-test

#if DEBUG
func testPersonalModelSync() throws {
    func check(_ ok: Bool, _ what: String) throws {
        if !ok { throw VocabularyLearningTestFailure("personal-model-sync: \(what)") }
    }
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent("personal-model-sync-\(UUID().uuidString)", isDirectory: true)
    defer { try? files.removeItem(at: root) }

    func writeModel(_ folder: URL, revision: String, decoder: String, personal: Bool) throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var entries: [String: Any] = [:]
        for (role, name, text) in [("encoder", "enc.onnx", "ENCODER"), ("tokens", "vocab.txt", "TOKENS"),
                                   ("decoder", "decoder.onnx", decoder), ("joiner", "joint.onnx", "JOINT " + decoder)] {
            let data = Data(text.utf8)
            try data.write(to: folder.appendingPathComponent(name))
            entries[role] = ["path": name, "size": data.count, "sha256": PersonalModelPackage.sha256(data)]
        }
        entries["preprocessor"] = ["bundled": "gigaam_v3.onnx", "sha256": "0"]
        var manifest: [String: Any] = ["schema": 1, "revision": revision, "files": entries]
        if personal { manifest["personal"] = ["lessons": 7, "created_at": "2026-12-19T10:00:00Z"] as [String: Any] }
        try JSONSerialization.data(withJSONObject: manifest).write(to: folder.appendingPathComponent("manifest.json"))
    }

    // The package itself.
    let source = root.appendingPathComponent("source")
    try writeModel(source, revision: "r1", decoder: "ONE", personal: true)
    guard let package = PersonalModelPackage(directory: source) else { throw VocabularyLearningTestFailure("personal-model-sync: cannot pack") }
    let bytes = package.data
    try check(PersonalModelPackage(data: bytes) == package && package.data == bytes, "round trip")
    try check(PersonalModelPackage(data: bytes.dropLast()) == nil, "a cut file is refused")
    var damaged = bytes
    damaged[damaged.count - 1] ^= 1
    try check(PersonalModelPackage(data: damaged) == nil, "a damaged file is refused")
    try check(PersonalModelPackage(data: Data("{}".utf8)) == nil, "a foreign file is refused")

    guard let rawURL = ProcessInfo.processInfo.environment["SD_VOCAB_SYNC_TEST_URL"] else {
        print("SKIP personal-model-sync server part: SD_VOCAB_SYNC_TEST_URL is not set (start server/vocab-sync locally)")
        return
    }

    final class Device {
        let settings: Settings, engine: VocabularySyncEngine, base: URL, personal: URL, suite: String
        init(_ name: String, root: URL, serverURL: String) {
            suite = "com.local.lexomorph.selftest.personal-model-sync-\(name)-\(UUID().uuidString)"
            settings = Settings(defaults: UserDefaults(suiteName: suite)!, vocabularyStore: .inMemoryFallback())
            settings.setVocabularySyncServerURLOverride(serverURL)
            engine = VocabularySyncEngine(settings: settings, tokenStore: InMemoryVocabularySyncTokenStore(), lockFileURL: nil)
            base = root.appendingPathComponent(name + "/base")
            personal = root.appendingPathComponent(name + "/personal")
        }
        func signIn(_ email: String) throws {
            let engine = engine
            _ = try LexomorphSelfTest.runParakeetEngineSynchronously { try await engine.signIn(email: email, password: "correct horse battery") }
        }
        func sync() throws -> PersonalModelSyncOutcome {
            let engine = engine, base = base, personal = personal
            return try LexomorphSelfTest.runParakeetEngineSynchronously { try await engine.syncPersonalModel(baseDirectory: base, personalDirectory: personal) }
        }
        var decoder: String? { try? String(contentsOf: personal.appendingPathComponent("decoder.onnx"), encoding: .utf8) }
    }
    let strong = Device("strong", root: root, serverURL: rawURL), laptop = Device("laptop", root: root, serverURL: rawURL)
    defer { for device in [strong, laptop] { UserDefaults(suiteName: device.suite)?.removePersistentDomain(forName: device.suite) } }
    let email = "selftest-\(UUID().uuidString.prefix(8).lowercased())@example.com"
    let nothing = PersonalModelSyncOutcome()
    for device in [strong, laptop] {
        try writeModel(device.base, revision: "r1", decoder: "BASE", personal: false)
        try device.signIn(email)
    }
    try writeModel(strong.personal, revision: "r1", decoder: "ONE", personal: true)

    // Nothing leaves before the user shares.
    strong.settings.personalModelMode = .learn
    laptop.settings.personalModelMode = .receive
    try check(try strong.sync() == nothing && laptop.sync() == nothing && laptop.decoder == nil, "not shared: nothing arrives")

    strong.settings.personalModelShared = true
    try check(try strong.sync() == nothing, "the learning device keeps its model")
    try check(try laptop.sync() == PersonalModelSyncOutcome(modelChanged: true) && laptop.decoder == "ONE", "the laptop receives")
    try check(PersonalModel.matches(laptop.personal, base: laptop.base) && PersonalModel.isReceived(laptop.personal), "installed over its own base")
    try check((try? String(contentsOf: laptop.personal.appendingPathComponent("enc.onnx"), encoding: .utf8)) == "ENCODER", "with its own encoder")
    try check(!laptop.settings.personalModelLearnerName.isEmpty, "knows who learns")
    try check(try laptop.sync() == nothing, "the same model is not fetched twice")

    try writeModel(strong.personal, revision: "r1", decoder: "TWO", personal: true)
    _ = try strong.sync()
    try check(try laptop.sync().modelChanged && laptop.decoder == "TWO", "an update arrives")

    // Another base revision: the model does not fit and is left alone.
    try writeModel(laptop.base, revision: "r2", decoder: "BASE", personal: false)
    try writeModel(strong.personal, revision: "r1", decoder: "THREE", personal: true)
    _ = try strong.sync()
    try check(try laptop.sync() == nothing && laptop.decoder == "TWO", "a model for another base is not installed")
    try writeModel(laptop.base, revision: "r1", decoder: "BASE", personal: false)
    try check(try laptop.sync().modelChanged && laptop.decoder == "THREE", "and is once the base fits")

    // The role moves to the laptop, and the first device steps back by itself.
    func otherLearner(_ device: Device) throws -> String? {
        let engine = device.engine
        return try LexomorphSelfTest.runParakeetEngineSynchronously { try await engine.otherSpeechLearner() }
    }
    try check(try otherLearner(laptop) != nil && otherLearner(strong) == nil, "only the other device is warned")
    laptop.settings.personalModelMode = .learn
    laptop.settings.personalModelShared = true
    _ = try laptop.sync()
    try check(try strong.sync() == PersonalModelSyncOutcome(modelChanged: false, steppedBack: true), "the first device steps back")
    try check(strong.settings.personalModelMode == .receive && strong.decoder == "THREE", "and keeps the model in use")
    try writeModel(laptop.personal, revision: "r1", decoder: "FOUR", personal: true)
    _ = try laptop.sync()
    try check(try strong.sync().modelChanged && strong.decoder == "FOUR", "and receives from the laptop")

    // Withdrawn: gone from the server and from the receiving device only.
    laptop.settings.personalModelShared = false
    _ = try laptop.sync()
    try check(!laptop.settings.personalModelWithdrawPending && laptop.decoder == "FOUR", "the learning device keeps its own")
    try check(try strong.sync().modelChanged && strong.decoder == nil, "withdrawn from the other device")

    // Another account: the consent does not carry over.
    laptop.settings.personalModelShared = true
    try laptop.signIn("other-" + email)
    try check(!laptop.settings.personalModelShared, "sharing is asked again for another account")
}
#endif
