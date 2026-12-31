#if os(iOS)
import CBloodletter
import Foundation

/// The queue exclusively owns the Blood handle. A separate lock lets close cancel queued
/// requests immediately, without blocking the main actor on a typeset already in progress.
final class NativeSession: @unchecked Sendable {
    typealias Failure = DocumentRenderer.Failure

    private let queue = DispatchQueue(label: "ichor.reader.native", qos: .userInitiated)
    private let lock = NSLock()
    private var handle: UInt64
    private var ended: Failure?
    private var pending = 0
    private var queuedBytes = 0
    private static let byteLimit = 64 << 20

    init() throws {
        guard blood_thread_enter() == 0 else { throw Failure.failed("Could not initialize Bloodletter.") }
        defer { blood_thread_leave() }
        handle = ichor_reader_create()
        guard blood_last_trap_code() == 0, handle != 0 else { throw Failure.failed("Could not open a reader session.") }
    }

    // Every enqueued closure holds self until it finishes. No worker can race deinit.
    deinit { destroy() }

    private func destroy() {
        guard handle != 0, blood_thread_enter() == 0 else { return }
        defer { blood_thread_leave() }
        let destroyed = ichor_reader_destroy(handle)
        if blood_last_trap_code() == 0, destroyed == 1 { handle = 0 }
    }

    private func stop(_ failure: Failure) {
        let first = lock.withLock {
            guard ended == nil else { return false }
            ended = failure
            return true
        }
        if first { queue.async { [self] in destroy() } }
    }

    func end(_ reason: String) { stop(.failed(reason)) }

    func reject(_ reason: String) -> Failure {
        end(reason)
        return .failed(reason)
    }

    func send(_ kind: Character, _ payload: Data, expecting: Character, limit: Int,
              then finish: @escaping @Sendable (Result<Data, Failure>) -> Void) {
        let failure: Failure? = lock.withLock {
            if let ended { return ended }
            guard pending < 64, payload.count <= Self.byteLimit - queuedBytes else {
                return .unsupported("The reader has reached its memory limit.")
            }
            pending += 1
            queuedBytes += payload.count
            return nil
        }
        if let failure {
            if kind == "F" { stop(failure) }
            finish(.failure(failure))
            return
        }

        queue.async { [self] in
            let result = exchange(kind, payload, expecting: expecting, limit: limit)
            // The renderer pipelines F requests at startup. Surface a failed font load on the
            // next operation even when no caller was waiting for its acknowledgement.
            if kind == "F", case .failure(let reason) = result { stop(reason) }
            let failure = lock.withLock {
                pending -= 1
                queuedBytes -= payload.count
                return ended
            }
            finish(failure.map(Result.failure) ?? result)
        }
    }

    private func exchange(_ kind: Character, _ payload: Data, expecting: Character, limit: Int) -> Result<Data, Failure> {
        if let failure = lock.withLock({ ended }) { return .failure(failure) }
        guard let code = kind.asciiValue, blood_thread_enter() == 0 else {
            return .failure(reject("Could not send a reader request."))
        }
        defer { blood_thread_leave() }

        var size: UInt32 = 0
        let reply = payload.withUnsafeBytes { buffer in
            ichor_reader_request(handle, code, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count, &size)
        }
        guard blood_last_trap_code() == 0, reply != 0 else { return .failure(reject("Bloodletter stopped processing the page.")) }
        let refused = reply == UInt8(ascii: "E")
        guard refused || reply == expecting.asciiValue, Int(size) <= (refused ? 1 << 16 : limit) else {
            return .failure(reject("It broke the reply format."))
        }
        guard size <= Self.byteLimit else {
            let failure = Failure.unsupported("The reader reply exceeds 64 MiB.")
            stop(failure)
            return .failure(failure)
        }
        // A closed session may still have a large pending reply. Destroy releases it directly.
        if let failure = lock.withLock({ ended }) { return .failure(failure) }
        var data = Data(count: Int(size))
        let copied = data.withUnsafeMutableBytes { buffer in
            ichor_reader_copy(handle, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
        }
        guard blood_last_trap_code() == 0, copied == 1 else { return .failure(reject("Could not read the reply.")) }
        if refused { return .failure(DocumentRenderer.refusal(data, reject: reject)) }
        return .success(data)
    }
}
#endif
