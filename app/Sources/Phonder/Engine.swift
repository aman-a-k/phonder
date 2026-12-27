import CPhonder
import Foundation
import os

typealias JSON = [String: Any]

/// A problem the engine reported, in words meant for the person using the app.
struct EngineError: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }
    var isCancel: Bool { code == "cancelled" }
}

/// The Swift side of the USB engine. Requests go out as JSON and are answered by id.
@MainActor
final class Engine {
    static let shared = Engine()

    struct Answer {
        let value: Any?
        let data: Data?
        var json: JSON { value as? JSON ?? [:] }
    }

    private struct Pending {
        let finish: (Result<Answer, Error>) -> Void
        let update: ((JSON) -> Void)?
    }

    var onEvent: ((JSON) -> Void)?
    private var pending: [UInt64: Pending] = [:]
    private var lastID: UInt64 = 0
    /// Things the person is waiting for. The phone does one thing at a time, so icons let these go first.
    private(set) var waitingFor = 0
    private static let urgent: Set<String> = ["relocate", "delete", "list", "rename", "newFolder"]
    private static let log = Logger(subsystem: "com.phonder.app", category: "phone")

    /// Waits while the person is waiting for something else, but never for long.
    func letOthersGoFirst() async {
        for _ in 0..<100 where waitingFor > 0 { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    func start(demo: String?) {
        let callback: phonder_callback = { json, jsonLength, data, dataLength in
            guard let json else { return }
            let text = Data(bytes: json, count: jsonLength)
            let payload = data.map { Data(bytes: $0, count: dataLength) }
            guard let message = (try? JSONSerialization.jsonObject(with: text)) as? JSON else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { Engine.shared.receive(message, payload) }
            }
        }
        if let demo {
            demo.withCString { phonder_start(callback, $0) }
        } else {
            phonder_start(callback, nil)
        }
    }

    /// Sends a request and waits for its answer. Cancelling the task cancels the request.
    @discardableResult
    func call(_ op: String, _ arguments: JSON = [:], update: ((JSON) -> Void)? = nil) async throws -> Answer {
        lastID += 1
        let id = lastID
        var request = arguments
        request["id"] = id
        request["op"] = op
        let body = try JSONSerialization.data(withJSONObject: request)
        let text = String(decoding: body, as: UTF8.self)
        let isUrgent = Self.urgent.contains(op)
        let start = DispatchTime.now().uptimeNanoseconds
        if isUrgent { waitingFor += 1 }
        defer {
            if isUrgent { waitingFor -= 1 }
            let spent = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            if isUrgent || spent > 250 { Self.log.notice("\(op, privacy: .public) took \(spent) ms") }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending[id] = Pending(finish: { continuation.resume(with: $0) }, update: update)
                text.withCString { phonder_send($0) }
                if Task.isCancelled { Engine.cancel(id) }
            }
        } onCancel: {
            Engine.cancel(id)
        }
    }

    private nonisolated static func cancel(_ id: UInt64) {
        "{\"id\":0,\"op\":\"cancel\",\"target\":\(id)}".withCString { phonder_send($0) }
    }

    private func receive(_ message: JSON, _ data: Data?) {
        guard let id = (message["id"] as? NSNumber)?.uint64Value else {
            onEvent?(message)
            return
        }
        guard let waiting = pending[id] else { return }
        if let error = message["error"] as? JSON {
            pending[id] = nil
            waiting.finish(.failure(EngineError(
                code: error["code"] as? String ?? "other",
                message: error["message"] as? String ?? "Something went wrong."
            )))
        } else if let value = message["ok"] {
            pending[id] = nil
            waiting.finish(.success(Answer(value: value is NSNull ? nil : value, data: data)))
        } else {
            waiting.update?(message)
        }
    }
}

extension Dictionary where Key == String, Value == Any {
    func int(_ key: String) -> Int64 { (self[key] as? NSNumber)?.int64Value ?? 0 }
    func id(_ key: String) -> UInt64 { (self[key] as? NSNumber)?.uint64Value ?? 0 }
    func text(_ key: String) -> String { self[key] as? String ?? "" }
    func flag(_ key: String) -> Bool { (self[key] as? NSNumber)?.boolValue ?? false }
    func date(_ key: String) -> Date? {
        (self[key] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
    }
    func list(_ key: String) -> [JSON] { self[key] as? [JSON] ?? [] }
}
