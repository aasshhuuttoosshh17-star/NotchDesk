import Foundation

/// The Gemini models Starvii offers. Raw values are the model
/// IDs sent to Google; labels are what Settings shows. The
/// default is the balanced Flash model — Flash-Lite trades
/// quality for speed, Hydrogen is the newest and may not be
/// available to every key yet, so neither is forced on anyone.
enum GeminiModel: String, CaseIterable, Identifiable, Sendable {
    case flash = "gemini-3.8-flash"
    case flashLite = "gemini-3.5-flash-lite"
    case hydrogen = "gemini-4-hydrogen"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .flash: return "Gemini 3.8 Flash"
        case .flashLite: return "Gemini 3.5 Flash-Lite (fast)"
        case .hydrogen: return "Gemini 4 Hydrogen (newest)"
        }
    }

    static let `default`: GeminiModel = .flash
}

/// One piece of a chat turn: typed text, a small attachment
/// sent inline (base64 in the request), or a large file
/// already uploaded through the Files API and referenced by
/// URI. The caller decides which; this client just sends it.
enum GeminiPart: Sendable {
    case text(String)
    case inlineData(mimeType: String, data: Data)
    case fileData(mimeType: String, uri: String)
}

/// One message in the conversation. Role is "user" or
/// "model", exactly as the Gemini API names them.
struct GeminiTurn: Sendable {
    var role: String
    var parts: [GeminiPart]
}

/// A finished streamed reply: the full text (the same text
/// delivered piece by piece through `onToken`) and Google's
/// finish reason when it gave one ("STOP", "MAX_TOKENS", …),
/// so the caller can say honestly when a reply was cut off.
struct GeminiStreamResult: Sendable {
    var text: String
    var finishReason: String?
}

/// Everything that can go wrong talking to Gemini, in terms
/// the user can act on. Associated values are already
/// plain-language sentences, never raw server output and
/// never anything containing the API key.
enum GeminiError: Error, Sendable, Equatable {
    case noKey
    case invalidKey
    case quota(String)
    case offline
    case safetyBlocked
    case modelNotFound
    /// An uploaded file's URI is dead (Google deletes uploads
    /// after ~48h, or the key changed). Distinct from
    /// modelNotFound so the caller can re-upload once instead
    /// of telling the user their model is unavailable.
    case expiredFile
    case tooLarge
    case unsupported(String)
    case server(String)
    case cancelled
    case interrupted(String)

    /// Plain, honest, actionable wording for the chat UI.
    var userMessage: String {
        switch self {
        case .noKey:
            return "Add your Gemini API key in Settings to use "
                + "Starvii. You can get a free key at "
                + "aistudio.google.com/apikey."
        case .invalidKey:
            return "That Gemini API key was not accepted. Check "
                + "the key in Settings, or get a free key at "
                + "aistudio.google.com/apikey."
        case .quota(let detail):
            // Free-tier limits are per day and reset at
            // midnight Pacific time; saying so beats a bare
            // "try again later" the user cannot plan around.
            var message = "Gemini's free limit may have been "
                + "reached for now. The daily free limit resets "
                + "at midnight Pacific time."
            if !detail.isEmpty { message += " " + detail }
            return message
        case .offline:
            return "You appear to be offline, or Gemini took "
                + "too long to respond. Check your connection "
                + "and try again."
        case .safetyBlocked:
            return "Gemini blocked that request or reply for "
                + "safety reasons. Try rephrasing it."
        case .modelNotFound:
            return "That Gemini model is not available for this "
                + "API key. Pick a different model in Settings."
        case .expiredFile:
            return "Google's uploaded copy of an attachment has "
                + "expired. Try sending again — it will be "
                + "re-uploaded."
        case .tooLarge:
            return "That message or attachment is too large for "
                + "Gemini. Try a smaller file or a shorter "
                + "conversation."
        case .unsupported(let detail):
            return detail.isEmpty
                ? "That file or request is not supported by Gemini."
                : detail
        case .server(let detail):
            return detail.isEmpty
                ? "Gemini had a problem on its side. "
                    + "Try again in a moment."
                : detail
        case .cancelled:
            return "Cancelled."
        case .interrupted(let detail):
            return detail.isEmpty
                ? "The connection to Gemini was interrupted "
                    + "before the reply finished. Try again."
                : detail
        }
    }
}

/// Thin REST client for the Gemini API. No retries live here:
/// whether a failure is worth retrying (and telling the user
/// meanwhile) is the chat service's decision, not the
/// transport's. The API key travels only in the
/// `x-goog-api-key` header — never in a URL, where it would
/// end up in logs and error reports.
///
/// `@unchecked Sendable` is honest here: the only stored
/// state is an immutable `URLSession`, which is itself
/// thread-safe, and every call keeps its working state in
/// locals. Callbacks are `@Sendable` and fire on whatever
/// thread the stream is being read on; hopping to the main
/// actor for UI is the caller's job.
final class GeminiClient: @unchecked Sendable {
    private static let baseURL =
        "https://generativelanguage.googleapis.com/v1beta"
    private static let uploadURL =
        "https://generativelanguage.googleapis.com/upload/v1beta/files"
    /// The caller caps attachments at 200 MB; this guard is
    /// the backstop so a caller bug cannot load an unbounded
    /// file into memory.
    private static let maxUploadBytes: Int64 = 200 * 1024 * 1024
    /// Error bodies are small JSON. Cap what is buffered so a
    /// broken or hostile response cannot grow without bound.
    private static let maxErrorBodyBytes = 256 * 1024

    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        // Ephemeral: credentialed chat traffic leaves no cache
        // or cookies behind. The request timeout is an idle
        // gap (60s with nothing arriving), while the resource
        // timeout bounds the whole call — generous, because a
        // long streamed reply or a 200 MB upload on a slow
        // connection legitimately takes minutes.
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 600
        // Fail fast and honestly when offline instead of
        // hanging in "connecting" until a timeout.
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    // MARK: - Key validation

    /// Check a key against a model without spending any
    /// generation quota: fetching the model's metadata needs
    /// a valid key and a model that key can use, and the two
    /// failures stay distinct (invalid key vs model not
    /// found) so Settings can say which one is wrong.
    func validateKey(_ key: String, model: String) async throws {
        let apiKey = try Self.requireKey(key)
        let component = try Self.modelPathComponent(model)
        let url = try Self.endpoint("/models/\(component)")
        let request = Self.makeRequest(
            url: url, apiKey: apiKey, method: "GET", timeout: 30)
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                throw Self.mapHTTPError(
                    statusCode: status, body: data,
                    notFoundMeansModel: true, scrubbing: apiKey)
            }
        } catch let error as GeminiError {
            throw error
        } catch is CancellationError {
            throw GeminiError.cancelled
        } catch let error as URLError {
            throw Self.mapTransport(error, hasPartialText: false)
        } catch {
            throw GeminiError.interrupted(
                "The key could not be checked. Try again.")
        }
    }

    // MARK: - Streaming chat

    /// Stream one reply. Each text piece is handed to
    /// `onToken` as it arrives and also accumulated into the
    /// returned result. No sampling parameters are sent —
    /// Google's defaults are the right behaviour for a chat
    /// assistant, and inventing temperatures here would only
    /// make replies worse in ways nobody asked for.
    func streamChat(apiKey: String, model: String,
                    systemInstruction: String,
                    turns: [GeminiTurn],
                    onToken: @escaping @Sendable (String) -> Void)
        async throws -> GeminiStreamResult {
        let key = try Self.requireKey(apiKey)
        let component = try Self.modelPathComponent(model)
        let url = try Self.endpoint(
            "/models/\(component):streamGenerateContent?alt=sse")

        var body: [String: Any] = [
            "contents": turns.map { turn in
                [
                    "role": turn.role,
                    "parts": turn.parts.map(Self.jsonPart),
                ] as [String: Any]
            },
        ]
        // An empty system instruction is omitted rather than
        // sent as an empty text part, which the API rejects.
        let instruction = systemInstruction.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if !instruction.isEmpty {
            body["systemInstruction"] = [
                "parts": [["text": instruction]],
            ]
        }
        let bodyData: Data
        do {
            bodyData = try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw GeminiError.unsupported(
                "That message could not be prepared to send.")
        }

        var request = Self.makeRequest(
            url: url, apiKey: key, method: "POST", timeout: 60)
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream",
                         forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        var accumulated = ""
        var finishReason: String?
        // A 404 on a request that references uploaded files
        // is far more likely a dead file URI (~48h expiry)
        // than a vanished model; map it so the caller can
        // re-upload instead of blaming the model.
        let hasFileReference = turns.contains { turn in
            turn.parts.contains {
                if case .fileData = $0 { return true }
                return false
            }
        }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // The error body is plain JSON, not SSE; read
                // a bounded amount of it to map the failure.
                var errorBody = Data()
                for try await byte in bytes {
                    if errorBody.count >= Self.maxErrorBodyBytes { break }
                    errorBody.append(byte)
                }
                throw Self.mapHTTPError(
                    statusCode: status, body: errorBody,
                    notFoundMeansModel: true, scrubbing: key,
                    hasFileReference: hasFileReference)
            }

            // Server-sent events: one "data: {json}" line per
            // chunk. Anything else (blank lines, comments,
            // a stray "[DONE]") is not a chunk and is skipped
            // rather than killing a healthy stream.
            for try await line in bytes.lines {
                let trimmed = line.trimmingCharacters(
                    in: .whitespaces)
                guard trimmed.hasPrefix("data:") else { continue }
                let payload = String(trimmed.dropFirst(5))
                    .trimmingCharacters(in: .whitespaces)
                guard !payload.isEmpty, payload != "[DONE]",
                      let object = (try? JSONSerialization.jsonObject(
                          with: Data(payload.utf8))) as? [String: Any]
                else { continue }

                // An error can also arrive mid-stream, after a
                // 200. Map it the same way as an HTTP error.
                if let errorObject = object["error"] as? [String: Any] {
                    let code = (errorObject["code"] as? NSNumber)?
                        .intValue ?? 500
                    throw Self.mapHTTPError(
                        statusCode: code, body: Data(payload.utf8),
                        notFoundMeansModel: true, scrubbing: key,
                        hasFileReference: hasFileReference)
                }

                // The prompt itself was blocked: there will be
                // no candidate, and pretending otherwise would
                // show an empty reply with no explanation.
                if let feedback = object["promptFeedback"]
                        as? [String: Any],
                   let reason = feedback["blockReason"] as? String,
                   !reason.isEmpty,
                   reason != "BLOCK_REASON_UNSPECIFIED" {
                    throw GeminiError.safetyBlocked
                }

                guard let candidates = object["candidates"]
                        as? [[String: Any]],
                      let candidate = candidates.first
                else { continue }
                if let reason = candidate["finishReason"] as? String {
                    finishReason = reason
                }
                let content = candidate["content"] as? [String: Any]
                let parts = content?["parts"] as? [[String: Any]] ?? []
                for part in parts {
                    // Thought summaries are the model's scratch
                    // work, not its answer; never show them as
                    // reply text if they ever arrive.
                    if (part["thought"] as? Bool) == true { continue }
                    guard let text = part["text"] as? String,
                          !text.isEmpty else { continue }
                    accumulated += text
                    onToken(text)
                }
            }
        } catch let error as GeminiError {
            throw error
        } catch is CancellationError {
            throw GeminiError.cancelled
        } catch let error as URLError {
            throw Self.mapTransport(
                error, hasPartialText: !accumulated.isEmpty)
        } catch {
            throw GeminiError.interrupted(
                accumulated.isEmpty
                    ? "The connection to Gemini was interrupted. "
                        + "Try again."
                    : "The connection dropped before Gemini "
                        + "finished replying. The partial reply "
                        + "above is what arrived; try again for "
                        + "a complete answer.")
        }

        // A safety finish with no text is a block, reported as
        // one. With text already delivered, the partial reply
        // stands and the finish reason travels with it so the
        // caller can note it was cut off. MAX_TOKENS likewise
        // returns what arrived instead of throwing it away.
        if let finishReason,
           Self.safetyFinishReasons.contains(finishReason),
           accumulated.isEmpty {
            throw GeminiError.safetyBlocked
        }
        // A stream that ends with no text never actually
        // answered — including an empty "STOP", which Google
        // does send. Calling that a successful empty reply
        // would leave a blank bubble with no explanation and
        // no Retry; interrupted gives both.
        if accumulated.isEmpty {
            throw GeminiError.interrupted(
                "Gemini sent an empty reply. Try again.")
        }
        return GeminiStreamResult(
            text: accumulated, finishReason: finishReason)
    }

    /// Finish reasons that mean Google stopped the reply on
    /// safety grounds, as opposed to finishing or running out
    /// of output room.
    private static let safetyFinishReasons: Set<String> = [
        "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT",
        "SPII", "IMAGE_SAFETY", "IMAGE_PROHIBITED_CONTENT",
        "IMAGE_RECITATION",
    ]

    // MARK: - File upload (Files API, resumable)

    /// Upload a large file through the Files API and return
    /// its URI for use as a `fileData` part. Progress is
    /// approximate by design (0.1 started, 0.5 bytes accepted,
    /// 1.0 processed and usable): the resumable protocol
    /// gives no finer signal worth inventing precision from.
    /// Google keeps uploaded files for about 48 hours, so a
    /// cancelled poll leaves nothing permanent behind.
    func uploadFile(apiKey: String, fileURL: URL, mimeType: String,
                    displayName: String,
                    onProgress: @escaping @Sendable (Double) -> Void)
        async throws -> String {
        let key = try Self.requireKey(apiKey)
        // Size-check before reading so an oversized file is
        // refused without first loading it into memory.
        let attributes = try? FileManager.default.attributesOfItem(
            atPath: fileURL.path)
        if let size = (attributes?[.size] as? NSNumber)?.int64Value,
           size > Self.maxUploadBytes {
            throw GeminiError.tooLarge
        }
        let fileData: Data
        do {
            fileData = try Data(contentsOf: fileURL)
        } catch {
            throw GeminiError.unsupported(
                "That file could not be read. It may have been "
                    + "moved or deleted; try attaching it again.")
        }
        guard !fileData.isEmpty else {
            throw GeminiError.unsupported(
                "That file is empty, so there is nothing to send.")
        }
        guard Int64(fileData.count) <= Self.maxUploadBytes else {
            throw GeminiError.tooLarge
        }

        do {
            try Task.checkCancellation()
            onProgress(0.1)

            // Step 1: open a resumable session. Google answers
            // with the one-off URL the bytes go to.
            guard let startURL = URL(string: Self.uploadURL) else {
                throw GeminiError.server(
                    "Gemini could not be reached. Try again.")
            }
            var startRequest = Self.makeRequest(
                url: startURL, apiKey: key, method: "POST",
                timeout: 60)
            startRequest.setValue(
                "resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
            startRequest.setValue(
                "start", forHTTPHeaderField: "X-Goog-Upload-Command")
            startRequest.setValue(
                String(fileData.count),
                forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
            startRequest.setValue(
                mimeType,
                forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
            startRequest.setValue(
                "application/json", forHTTPHeaderField: "Content-Type")
            startRequest.httpBody = try JSONSerialization.data(
                withJSONObject: ["file": ["display_name": displayName]])
            let (startBody, startResponse) =
                try await session.data(for: startRequest)
            let startHTTP = startResponse as? HTTPURLResponse
            let startStatus = startHTTP?.statusCode ?? 0
            guard startStatus == 200 else {
                throw Self.mapHTTPError(
                    statusCode: startStatus, body: startBody,
                    notFoundMeansModel: false, scrubbing: key)
            }
            guard let uploadURLText = startHTTP?.value(
                      forHTTPHeaderField: "x-goog-upload-url"),
                  let uploadURL = URL(string: uploadURLText)
            else {
                throw GeminiError.interrupted(
                    "Gemini did not accept the upload. Try again.")
            }

            // Step 2: send the bytes and finalize in one go.
            // The session URL is already authorised by Google,
            // so the API key is not sent again.
            try Task.checkCancellation()
            var uploadRequest = URLRequest(url: uploadURL)
            uploadRequest.httpMethod = "POST"
            uploadRequest.timeoutInterval = 60
            uploadRequest.setValue(
                "0", forHTTPHeaderField: "X-Goog-Upload-Offset")
            uploadRequest.setValue(
                "upload, finalize",
                forHTTPHeaderField: "X-Goog-Upload-Command")
            uploadRequest.httpBody = fileData
            let (uploadBody, uploadResponse) =
                try await session.data(for: uploadRequest)
            let uploadStatus =
                (uploadResponse as? HTTPURLResponse)?.statusCode ?? 0
            guard uploadStatus == 200 else {
                throw Self.mapHTTPError(
                    statusCode: uploadStatus, body: uploadBody,
                    notFoundMeansModel: false, scrubbing: key)
            }
            onProgress(0.5)

            guard let uploaded = Self.fileFields(from: uploadBody),
                  let name = uploaded.name,
                  let uri = uploaded.uri
            else {
                throw GeminiError.interrupted(
                    "Gemini accepted the file but did not confirm "
                        + "it. Try attaching it again.")
            }
            if uploaded.state == "ACTIVE" {
                onProgress(1.0)
                return uri
            }
            if uploaded.state == "FAILED" {
                throw Self.fileFailedError
            }

            // Step 3: Google processes the file (a video takes
            // a while); poll until it is usable. Bounded at
            // about three minutes so the UI never waits
            // forever on a file that will not finish.
            let nameAllowed = CharacterSet.alphanumerics.union(
                CharacterSet(charactersIn: "-._/"))
            guard name.rangeOfCharacter(
                      from: nameAllowed.inverted) == nil,
                  !name.contains("..")
            else {
                throw GeminiError.interrupted(
                    "Gemini returned an unexpected file reference. "
                        + "Try attaching the file again.")
            }
            let pollURL = try Self.endpoint("/\(name)")
            let deadline = Date().addingTimeInterval(180)
            while true {
                try Task.checkCancellation()
                if Date() > deadline {
                    throw GeminiError.interrupted(
                        "Gemini is still processing that file "
                            + "after three minutes. Try again, or "
                            + "use a smaller file.")
                }
                try await Task.sleep(for: .seconds(2))
                let pollRequest = Self.makeRequest(
                    url: pollURL, apiKey: key, method: "GET",
                    timeout: 30)
                let (pollBody, pollResponse) =
                    try await session.data(for: pollRequest)
                let pollStatus =
                    (pollResponse as? HTTPURLResponse)?.statusCode ?? 0
                guard pollStatus == 200 else {
                    throw Self.mapHTTPError(
                        statusCode: pollStatus, body: pollBody,
                        notFoundMeansModel: false, scrubbing: key)
                }
                // The poll response is the file object itself,
                // not wrapped in a "file" key like the upload.
                // An unparseable poll response fails fast
                // rather than polling a broken reply for the
                // full three minutes.
                guard let polled = Self.fileFields(from: pollBody)
                else {
                    throw GeminiError.interrupted(
                        "Gemini sent an unexpected response while "
                            + "processing that file. Try again.")
                }
                switch polled.state {
                case "ACTIVE":
                    onProgress(1.0)
                    return polled.uri ?? uri
                case "FAILED":
                    throw Self.fileFailedError
                default:
                    continue
                }
            }
        } catch let error as GeminiError {
            throw error
        } catch is CancellationError {
            throw GeminiError.cancelled
        } catch let error as URLError {
            throw Self.mapTransport(error, hasPartialText: false)
        } catch {
            throw GeminiError.interrupted(
                "The upload was interrupted. Try again.")
        }
    }

    /// Delete an uploaded file from Google before its ~48h
    /// expiry (chat deleted/cleared). `name` is the Files API
    /// resource name ("files/<id>"), derived from the URI the
    /// upload returned. Already-gone (404) counts as deleted:
    /// the end state is the same. Best-effort by design — the
    /// caller reports failures but local deletion never waits
    /// on Google.
    func deleteFile(apiKey: String, name: String) async throws {
        let key = try Self.requireKey(apiKey)
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-._/"))
        guard name.hasPrefix("files/"),
              name.rangeOfCharacter(from: allowed.inverted) == nil,
              !name.contains("..")
        else {
            throw GeminiError.unsupported(
                "That uploaded file reference was not recognised.")
        }
        let url = try Self.endpoint("/\(name)")
        let request = Self.makeRequest(
            url: url, apiKey: key, method: "DELETE", timeout: 30)
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 || status == 204 || status == 404
            else {
                throw Self.mapHTTPError(
                    statusCode: status, body: data,
                    notFoundMeansModel: false, scrubbing: key)
            }
        } catch let error as GeminiError {
            throw error
        } catch is CancellationError {
            throw GeminiError.cancelled
        } catch let error as URLError {
            throw Self.mapTransport(error, hasPartialText: false)
        } catch {
            throw GeminiError.interrupted(
                "The uploaded file could not be deleted from Google.")
        }
    }

    private static var fileFailedError: GeminiError {
        .unsupported(
            "Gemini could not process that file. It may be "
                + "corrupt or in a format Gemini cannot read; "
                + "try a different file.")
    }

    /// Name/URI/state from a Files API response, accepting
    /// both the upload shape (`{"file": {...}}`) and the poll
    /// shape (the file object at the top level).
    private static func fileFields(from data: Data)
        -> (name: String?, uri: String?, state: String?)? {
        guard let object = (try? JSONSerialization.jsonObject(
                  with: data)) as? [String: Any]
        else { return nil }
        let file = (object["file"] as? [String: Any]) ?? object
        return (
            name: file["name"] as? String,
            uri: file["uri"] as? String,
            state: file["state"] as? String)
    }

    // MARK: - Request plumbing

    /// A missing or blank key is its own error, distinct from
    /// a key Google rejects, so the UI can point at Settings
    /// instead of implying the key is wrong.
    private static func requireKey(_ key: String) throws -> String {
        let trimmed = key.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GeminiError.noKey }
        // Shape sanity (permissive about format): a paste
        // mistake is reported as an invalid key here instead
        // of a confusing server round-trip.
        guard trimmed.count >= 20,
              trimmed.allSatisfy({
                  $0.isLetter || $0.isNumber || $0 == "-"
                      || $0 == "_" || $0 == "."
              })
        else { throw GeminiError.invalidKey }
        return trimmed
    }

    /// Model IDs arrive as bare IDs ("gemini-3.8-flash") but
    /// Google also names them "models/gemini-3.8-flash";
    /// accept either, and percent-encode so a stray character
    /// can never reshape the URL path.
    private static func modelPathComponent(_ model: String)
        throws -> String {
        var name = model.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if name.hasPrefix("models/") {
            name = String(name.dropFirst("models/".count))
        }
        guard !name.isEmpty else {
            throw GeminiError.unsupported(
                "No Gemini model is selected. Pick a model in Settings.")
        }
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-._"))
        return name.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? name
    }

    private static func endpoint(_ path: String) throws -> URL {
        guard let url = URL(string: baseURL + path) else {
            throw GeminiError.server(
                "Gemini could not be reached. Try again.")
        }
        return url
    }

    private static func makeRequest(url: URL, apiKey: String,
                                    method: String,
                                    timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        // The one and only place the key is sent.
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    private static func jsonPart(_ part: GeminiPart) -> [String: Any] {
        switch part {
        case .text(let text):
            return ["text": text]
        case .inlineData(let mimeType, let data):
            return ["inlineData": [
                "mimeType": mimeType,
                "data": data.base64EncodedString(),
            ]]
        case .fileData(let mimeType, let uri):
            return ["fileData": [
                "mimeType": mimeType,
                "fileUri": uri,
            ]]
        }
    }

    // MARK: - Error mapping

    /// Map an HTTP failure to an actionable error. Google's
    /// error JSON (`error.message` / `error.status` /
    /// `error.details`) is read for classification and for
    /// the quota retry hint, but raw server text is only ever
    /// surfaced trimmed, collapsed, and with the API key
    /// scrubbed out first — an error message must never
    /// become a place the key leaks.
    private static func mapHTTPError(statusCode: Int, body: Data,
                                     notFoundMeansModel: Bool,
                                     scrubbing apiKey: String,
                                     hasFileReference: Bool = false)
        -> GeminiError {
        let object = (try? JSONSerialization.jsonObject(with: body))
            as? [String: Any]
        let errorObject = object?["error"] as? [String: Any]
        let message = (errorObject?["message"] as? String) ?? ""
        let status = (errorObject?["status"] as? String) ?? ""
        let haystack = (message + " " + status).lowercased()

        if statusCode == 429 || status == "RESOURCE_EXHAUSTED" {
            return .quota(retryHint(
                message: message,
                details: errorObject?["details"] as? [[String: Any]]))
        }
        if statusCode == 401 || statusCode == 403 {
            return .invalidKey
        }
        if statusCode == 404 {
            // A dead uploaded-file URI also 404s; when the
            // request referenced one (or Google's message
            // names a file), that is the honest reading and
            // the caller re-uploads once.
            if hasFileReference || haystack.contains("file") {
                return .expiredFile
            }
            // A 404 while validating or chatting means the
            // model; during an upload it means something else
            // entirely, and blaming the model would mislead.
            return notFoundMeansModel
                ? .modelNotFound
                : .interrupted(
                    "Gemini could not find what was requested "
                        + "(HTTP 404). Try again.")
        }
        if statusCode == 413 {
            return .tooLarge
        }
        if statusCode == 400 {
            if haystack.contains("file"),
               haystack.contains("not found")
                || haystack.contains("expired")
                || haystack.contains("not in an active state") {
                return .expiredFile
            }
            if haystack.contains("api key")
                || haystack.contains("api_key") {
                return .invalidKey
            }
            if haystack.contains("too large")
                || haystack.contains("payload size")
                || haystack.contains("request size")
                || haystack.contains("exceeds the maximum")
                || haystack.contains("maximum number of tokens")
                || haystack.contains("input token count")
                || haystack.contains("too many tokens") {
                return .tooLarge
            }
            if haystack.contains("safety")
                || haystack.contains("blocked") {
                return .safetyBlocked
            }
            // Any other 400 is Google refusing the request as
            // shaped — an unsupported file type, a malformed
            // turn. Its message, trimmed, is the most useful
            // explanation available.
            let detail = cleaned(message, scrubbing: apiKey)
            return .unsupported(
                detail.isEmpty
                    ? "Gemini could not accept that request."
                    : "Gemini could not accept that request: \(detail)")
        }
        if (500..<600).contains(statusCode) {
            return .server(
                "Gemini had a problem on its side "
                    + "(HTTP \(statusCode)). Try again in a moment.")
        }
        return .server(
            "Gemini returned an unexpected response "
                + "(HTTP \(statusCode)). Try again in a moment.")
    }

    /// Transport failures. A timeout or dropped connection
    /// with no reply yet reads as offline; the same failure
    /// mid-reply is an interruption, because the partial text
    /// already shown deserves an honest explanation.
    private static func mapTransport(_ error: URLError,
                                     hasPartialText: Bool)
        -> GeminiError {
        switch error.code {
        case .cancelled:
            return .cancelled
        case .notConnectedToInternet, .dataNotAllowed,
             .internationalRoamingOff, .callIsActive:
            return .offline
        case .timedOut, .cannotConnectToHost, .cannotFindHost,
             .dnsLookupFailed, .networkConnectionLost,
             .secureConnectionFailed:
            return hasPartialText
                ? .interrupted(
                    "The connection dropped before Gemini "
                        + "finished replying. The partial reply "
                        + "above is what arrived; try again for "
                        + "a complete answer.")
                : .offline
        default:
            return .interrupted(
                "The connection to Gemini was interrupted. Try again.")
        }
    }

    /// "Gemini suggested waiting about 42 seconds before
    /// trying again." — from the structured RetryInfo detail
    /// when present, else from the message's "retry in Ns".
    /// Empty when Google gave no hint.
    private static func retryHint(message: String,
                                  details: [[String: Any]]?) -> String {
        var seconds: Double?
        if let details {
            for detail in details {
                if let delay = detail["retryDelay"] as? String {
                    seconds = parseSeconds(delay)
                    if seconds != nil { break }
                }
            }
        }
        // Parse from the lowercased copy itself: indices from
        // one string are not valid in another, and lowercasing
        // can change a string's length.
        let lowered = message.lowercased()
        if seconds == nil,
           let range = lowered.range(of: "retry in ") {
            seconds = parseSeconds(
                String(lowered[range.upperBound...]))
        }
        guard let seconds, seconds > 0 else { return "" }
        let rounded = Int(seconds.rounded(.up))
        if rounded >= 120 {
            let minutes = Int((Double(rounded) / 60).rounded(.up))
            return "Gemini suggested waiting about \(minutes) "
                + "minutes before trying again."
        }
        return "Gemini suggested waiting about \(rounded) "
            + "second\(rounded == 1 ? "" : "s") before trying again."
    }

    /// Leading number of strings like "42s", "1.5s" or
    /// "42.123s. Please…". Nil when there is no number.
    private static func parseSeconds(_ text: String) -> Double? {
        var number = ""
        for character in text {
            if character.isNumber || character == "." {
                number.append(character)
            } else {
                break
            }
        }
        return Double(number)
    }

    /// Server text made safe to show: key scrubbed,
    /// whitespace collapsed, length bounded.
    private static func cleaned(_ text: String,
                                scrubbing apiKey: String) -> String {
        var result = text
        if !apiKey.isEmpty {
            result = result.replacingOccurrences(
                of: apiKey, with: "••••")
        }
        result = result
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if result.count > 200 {
            result = String(result.prefix(200)) + "…"
        }
        return result
    }
}
