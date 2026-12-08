import AVFoundation

/// Why a persistable FairPlay key could not be had: the licence server's HTTP status (0 when the
/// network failed or the phone refused), for the download's error.
struct OfflineKeyError: Error {
    let status: Int
    let detail: String
    /// The request never reached Wolvy, or no answer came back.
    let network: Bool
}

/// Fetches one persistable FairPlay key for a download or a renewal, as the spike proved on an
/// iPhone (SDK plan phase 5, item 2): a key session of its own, a persistable key request, the
/// SPC posted to `process_videos/fairplay?token=…` with a proven app's licence signature, and the
/// CKC turned into a key iOS can store (`persistableContentKey(fromKeyVendorResponse:)`).
/// `fairplay.php` answers a key that lives `offs` seconds from now. One licence at Redge.
///
/// The session is expired when done, so nothing outlives the fetch.
final class OfflineKeyFetch: NSObject, AVContentKeySessionDelegate {
    private let queue = DispatchQueue(label: "net.wolvy.player.offline.fetch")
    private let session: AVContentKeySession
    private let certificate: Data
    private let licenceUrl: URL
    private let userAgent: String
    private let headers: () -> [String: String]
    private var continuation: CheckedContinuation<Data, Error>?

    private init(certificate: Data, licenceUrl: URL, userAgent: String, headers: @escaping () -> [String: String]) {
        self.certificate = certificate
        self.licenceUrl = licenceUrl
        self.userAgent = userAgent
        self.headers = headers
        session = AVContentKeySession(keySystem: .fairPlayStreaming)
        super.init()
        session.setDelegate(self, queue: queue)
    }

    /// The persistable key of `identifier` (`skd://<video>`), to write to disk.
    static func fetch(identifier: String, certificate: Data, licenceUrl: URL, userAgent: String,
                      headers: @escaping () -> [String: String]) async throws -> Data {
        let fetch = OfflineKeyFetch(certificate: certificate, licenceUrl: licenceUrl, userAgent: userAgent, headers: headers)
        defer { fetch.session.expire() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            fetch.queue.async {
                fetch.continuation = continuation
                fetch.session.processContentKeyRequest(withIdentifier: identifier, initializationData: nil, options: nil)
                // The phone never answering is a failure too, not a download that hangs.
                fetch.queue.asyncAfter(deadline: .now() + 45) {
                    fetch.finish(.failure(OfflineKeyError(status: 0, detail: "No answer from the key session.", network: true)))
                }
            }
        }
    }

    /// Queue only.
    private func finish(_ result: Result<Data, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVContentKeyRequest) {
        do {
            try keyRequest.respondByRequestingPersistableContentKeyRequestAndReturnError()
        } catch {
            keyRequest.processContentKeyResponseError(error)
            finish(.failure(OfflineKeyError(status: 0, detail: "iOS refused a persistable key request: " + Scrub.summary(error), network: false)))
        }
    }

    func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVPersistableContentKeyRequest) {
        let assetId = FairPlayKeys.assetId(fromKeyIdentifier: keyRequest.identifier as? String ?? "")
        keyRequest.makeStreamingContentKeyRequestData(forApp: certificate, contentIdentifier: Data(assetId.utf8),
                                                      options: [AVContentKeyRequestProtocolVersionsKey: [1]]) { [self] spc, error in
            guard let spc else {
                let failure = OfflineKeyError(status: 0, detail: "The key request could not be made: " + (error.map(Scrub.summary) ?? "unknown"), network: false)
                keyRequest.processContentKeyResponseError(failure)
                queue.async { self.finish(.failure(failure)) }
                return
            }
            var request = URLRequest(url: licenceUrl, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            headers().forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
            request.httpBody = spc
            URLSession.shared.dataTask(with: request) { [self] data, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                queue.async {
                    guard status == 200, let ckc = data, !ckc.isEmpty else {
                        let text = data.flatMap { String(data: $0, encoding: .utf8) }?.prefix(120) ?? ""
                        let failure = OfflineKeyError(status: status, detail: error.map(Scrub.summary) ?? "HTTP \(status) \(text)",
                                                      network: error != nil || status == 0)
                        keyRequest.processContentKeyResponseError(failure)
                        self.finish(.failure(failure))
                        return
                    }
                    do {
                        let key = try keyRequest.persistableContentKey(fromKeyVendorResponse: ckc, options: nil)
                        keyRequest.processContentKeyResponse(AVContentKeyResponse(fairPlayStreamingKeyResponseData: key))
                        self.finish(.success(key))
                    } catch {
                        keyRequest.processContentKeyResponseError(error)
                        self.finish(.failure(OfflineKeyError(status: status, detail: "Not a persistable key: " + Scrub.summary(error), network: false)))
                    }
                }
            }.resume()
        }
    }

    func contentKeySession(_ session: AVContentKeySession, contentKeyRequest keyRequest: AVContentKeyRequest, didFailWithError err: Error) {
        finish(.failure(OfflineKeyError(status: 0, detail: Scrub.summary(err), network: false)))
    }
}

/// Answers the key requests of one play of a downloaded video from the stored key, with no
/// network. **A new one for every play, expired when the play stops:** a key session serves later
/// plays from the keys it holds in memory, without reading the stored key, so its end date would
/// never be checked again (spike, section 0.1 of the plan).
final class OfflinePlayKeys: NSObject, AVContentKeySessionDelegate {
    private let queue = DispatchQueue(label: "net.wolvy.player.offline.play")
    private let session: AVContentKeySession
    private let keyFile: URL

    init(keyFile: URL) {
        self.keyFile = keyFile
        session = AVContentKeySession(keySystem: .fairPlayStreaming)
        super.init()
        session.setDelegate(self, queue: queue)
    }

    func attach(_ asset: AVURLAsset) { session.addContentKeyRecipient(asset) }

    /// Drops the keys the session holds, so nothing outlives the play.
    func expire() { session.expire() }

    func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVContentKeyRequest) {
        do {
            try keyRequest.respondByRequestingPersistableContentKeyRequestAndReturnError()
        } catch {
            keyRequest.processContentKeyResponseError(error)
        }
    }

    func contentKeySession(_ session: AVContentKeySession, didProvide keyRequest: AVPersistableContentKeyRequest) {
        guard let key = try? Data(contentsOf: keyFile), !key.isEmpty else {
            keyRequest.processContentKeyResponseError(NSError(domain: "net.wolvy.player.offline", code: 1,
                                                              userInfo: [NSLocalizedDescriptionKey: "The download's key is missing."]))
            return
        }
        keyRequest.processContentKeyResponse(AVContentKeyResponse(fairPlayStreamingKeyResponseData: key))
    }

    /// iOS replaces a stored key when its terms change: keep the new one.
    func contentKeySession(_ session: AVContentKeySession, didUpdatePersistableContentKey persistableContentKey: Data,
                           forContentKeyIdentifier keyIdentifier: Any) {
        try? persistableContentKey.write(to: keyFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
