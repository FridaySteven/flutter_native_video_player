import Foundation

/// Only short progressive HTTP files are eligible for speculative download.
/// Large, non-cacheable, partial and streaming responses stay with AVPlayer.
/// The working set is the current feed window, with one low-priority transfer.
final class ClipCache: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit = 6 * 1024 * 1024
    private var files: [URL: URL] = [:]
    private var pending: URLSessionDataTask?
    private var probe: URLSessionDataTask?
    private var onStatus: ((Int?) -> Void)?
    private var buffer = Data()
    private var expected = 0
    private var completion: ((URL?) -> Void)?
    private var source: URL?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    func contains(_ url: URL) -> URL? { files[url] }

    func restrict(to urls: Set<URL>) {
        cancel()
        for key in Array(files.keys) where !urls.contains(key) {
            discard(key)
        }
    }

    func discard(_ url: URL) {
        guard let file = files.removeValue(forKey: url) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    func cancel() {
        probe?.cancel()
        probe = nil
        onStatus = nil
        pending?.cancel()
        pending = nil
        source = nil
        completion = nil
        buffer = Data()
    }

    /// AVFoundation sometimes reports an HTTP denial as an unreadable asset.
    /// Only probe on failure and cancel at the headers even if Range is ignored.
    func checkStatus(_ url: URL, then: @escaping (Int?) -> Void) {
        cancel()
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        onStatus = then
        probe = session.dataTask(with: request)
        probe?.resume()
    }

    private func finishProbe(_ status: Int?) {
        let callback = onStatus
        onStatus = nil
        probe = nil
        callback?(status)
    }

    func prefetch(_ url: URL, then: @escaping (URL?) -> Void) {
        guard ["http", "https"].contains(url.scheme),
              ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()) else {
            then(nil)
            return
        }
        if let hit = files[url] { then(hit); return }
        cancel()
        var request = URLRequest(url: url)
        request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: request)
        source = url
        completion = then
        pending = task
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if dataTask === probe {
            completionHandler(.cancel)
            finishProbe((response as? HTTPURLResponse)?.statusCode)
            return
        }
        guard dataTask === pending, let http = response as? HTTPURLResponse,
              http.expectedContentLength > 0, http.expectedContentLength <= limit,
              http.value(forHTTPHeaderField: "Cache-Control")?.lowercased().contains("no-store") != true
        else { completionHandler(.cancel); return }
        let length = Int(http.expectedContentLength)
        let range = http.value(forHTTPHeaderField: "Content-Range")
        guard http.statusCode == 200 ||
                (http.statusCode == 206 && range == "bytes 0-\(length - 1)/\(length)") else {
            completionHandler(.cancel)
            return
        }
        expected = length
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard dataTask === pending else { return }
        if buffer.count + data.count > expected { dataTask.cancel(); return }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if task === probe { finishProbe(nil); return }
        guard task === pending, let url = source else { return }
        guard error == nil, expected > 0, buffer.count == expected else {
            finish(nil)
            return
        }
        let data = buffer
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("nvp-" + UUID().uuidString)
            .appendingPathExtension(url.pathExtension)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let wrote = (try? data.write(to: file, options: .atomic)) != nil
            DispatchQueue.main.async {
                guard let self, self.pending === task else {
                    if wrote { try? FileManager.default.removeItem(at: file) }
                    return
                }
                if wrote { self.files[url] = file }
                self.finish(wrote ? file : nil)
            }
        }
    }

    private func finish(_ file: URL?) {
        let callback = completion
        cancel()
        callback?(file)
    }

    func close() {
        restrict(to: [])
        session.invalidateAndCancel()
    }
}
