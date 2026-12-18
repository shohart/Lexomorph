import Foundation

/// Corrections of ONE recording's finished sentences, asked one at a time
/// while it is still running. In memory only, dropped with the recording.
final class Precorrection: @unchecked Sendable {
    typealias Ask = @Sendable (String) async -> Result<String, LLMPostprocessError>

    let id = UUID()
    let model: String
    let system: String
    private let ask: Ask
    private let lock = NSLock()
    private var answers: [String: String] = [:]
    private var waiting: [String] = []
    private var current: (chunk: String, task: Task<String?, Never>)?
    private var stopped = false

    init(model: String, system: String, ask: @escaping Ask) {
        self.model = model
        self.system = system
        self.ask = ask
    }

    /// The chunks of the newest draft, in order. Replaces what was waiting:
    /// an older draft's wording is out of date.
    func want(_ chunks: [String]) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        waiting = chunks.filter { answers[$0] == nil && $0 != current?.chunk }
        startNext()
    }

    /// Nothing new is asked any more; the request already running goes on.
    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        waiting = []
    }

    /// The answer for exactly this text, waiting for it if it is being made.
    func answer(for chunk: String) async -> String? {
        let (done, running) = state(of: chunk)
        if let done { return done }
        return await running?.value
    }

    private func state(of chunk: String) -> (String?, Task<String?, Never>?) {
        lock.lock(); defer { lock.unlock() }
        return (answers[chunk], current?.chunk == chunk ? current?.task : nil)
    }

    /// Call with the lock held.
    private func startNext() {
        guard current == nil, !stopped, !waiting.isEmpty else { return }
        let chunk = waiting.removeFirst()
        let task = Task { [ask] () -> String? in
            let result = await ask(chunk)
            return self.finished(chunk, result)
        }
        current = (chunk, task)
    }

    private func finished(_ chunk: String, _ result: Result<String, LLMPostprocessError>) -> String? {
        lock.lock(); defer { lock.unlock() }
        current = nil
        guard case .success(let answer) = result else {
            // The host is not there or is failing; after release the usual
            // path deals with it.
            stopped = true
            waiting = []
            return nil
        }
        answers[chunk] = answer
        startNext()
        return answer
    }
}
