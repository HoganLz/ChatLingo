import Foundation
import CoreFoundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared low-level HTTP timeout and status-code helper for independent online provider adapters.
/// Never logs request payloads, chat text, or API keys.
public enum ProviderHTTPHelper {
    /// Executes an HTTP request with an enforced hard timeout that immediately cancels the URLSessionDataTask
    /// and resumes without waiting for a stalled socket.
    public static func performRequest(
        _ request: URLRequest,
        session: URLSession,
        timeoutSeconds: TimeInterval
    ) async throws -> (Data, HTTPURLResponse, Int) {
        let clampedTimeout = min(max(timeoutSeconds, 0.2), 60.0)
        var timedRequest = request
        timedRequest.timeoutInterval = clampedTimeout

        let start = CFAbsoluteTimeGetCurrent()
        let (data, response): (Data, URLResponse) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let lock = NSLock()
                var finished = false
                var dataTask: URLSessionDataTask?
                var timeoutWork: DispatchWorkItem?

                let resumeOnce: (Result<(Data, URLResponse), Error>) -> Void = { result in
                    let shouldResume = lock.withLock { () -> Bool in
                        if finished { return false }
                        finished = true
                        timeoutWork?.cancel()
                        timeoutWork = nil
                        return true
                    }
                    guard shouldResume else { return }
                    switch result {
                    case .success(let pair):
                        continuation.resume(returning: pair)
                    case .failure(let err):
                        continuation.resume(throwing: err)
                    }
                }

                let task = session.dataTask(with: timedRequest) { data, response, error in
                    if let error = error {
                        resumeOnce(.failure(error))
                    } else if let response = response {
                        resumeOnce(.success((data ?? Data(), response)))
                    } else {
                        resumeOnce(.failure(TranslationError.invalidResponse("收到空响应")))
                    }
                }
                lock.withLock { dataTask = task }

                let timer = DispatchWorkItem {
                    let taskToCancel = lock.withLock { dataTask }
                    taskToCancel?.cancel()
                    resumeOnce(.failure(TranslationError.timeout(clampedTimeout)))
                }
                lock.withLock { timeoutWork = timer }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + clampedTimeout, execute: timer)

                task.resume()
            }
        } onCancel: {
            // Task cancellation handled naturally by caller checking Task.isCancelled
        }
        let latencyMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0)

        guard let http = response as? HTTPURLResponse else {
            throw TranslationError.invalidResponse("收到非 HTTP 响应")
        }
        return (data, http, latencyMs)
    }

    /// Maps non-2xx HTTP status codes into structured, user-safe TranslationError values.
    public static func mapHTTPError(
        providerName: String,
        statusCode: Int,
        bodyData: Data
    ) -> TranslationError {
        let snippet = extractSafeErrorMessage(from: bodyData) ?? "HTTP \(statusCode)"
        switch statusCode {
        case 401, 403:
            return .authenticationFailed("\(providerName) 鉴权失败 (HTTP \(statusCode))：\(snippet)")
        case 429:
            return .rateLimited("\(providerName) 请求过于频繁或额度不足 (HTTP 429)：\(snippet)")
        case 408, 504:
            return .timeout(0)
        case 500...599:
            return .providerUnavailable("\(providerName) 服务端异常 (HTTP \(statusCode))：\(snippet)")
        default:
            return .networkError("\(providerName) 请求失败 (HTTP \(statusCode))：\(snippet)")
        }
    }

    /// Maps URLSession / Swift cancellation errors into TranslationError.
    public static func mapTransportError(
        _ error: Error,
        providerName: String,
        timeoutSeconds: TimeInterval
    ) -> TranslationError {
        if let tErr = error as? TranslationError {
            return tErr
        }
        if error is CancellationError {
            return .providerUnavailable("\(providerName) 请求已取消")
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
            return .timeout(timeoutSeconds)
        }
        return .networkError("\(providerName) 网络错误：\(nsErr.localizedDescription)")
    }

    /// Extracts only structured API error status & message fields without echoing sensitive content.
    private static func extractSafeErrorMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errObj = json["error"] as? [String: Any] {
                let status = (errObj["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = (errObj["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let status = status, !status.isEmpty, let msg = msg, !msg.isEmpty {
                    return String("\(status): \(msg)".prefix(220))
                }
                if let msg = msg, !msg.isEmpty {
                    return String(msg.prefix(220))
                }
                if let status = status, !status.isEmpty {
                    return String(status.prefix(160))
                }
            }
            if let msg = json["message"] as? String {
                return String(msg.prefix(220))
            }
            if let detail = json["detail"] as? String {
                return String(detail.prefix(220))
            }
        }
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return String(raw.prefix(220))
        }
        return nil
    }
}
