import Foundation
import UIKit

// The podspec and the registration payload use the same release version.
enum SDKRelease {
    static let version = "2.0.4"
}

final class DiagnosticReporter: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = DiagnosticReporter()
    private let queue = DispatchQueue(label: "ru.pushpilot.diagnostics", qos: .utility)
    private var seen = [String: Date]()
    private var metadata = [String: String]()
    private var endpoint: URL?
    private var wrapper: (String, String)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 6
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    func setWrapper(_ platform: String, version: String) {
        queue.async { self.wrapper = (platform, version) }
    }

    func configure(_ app: UUID, server: String) {
        let os = UIDevice.current.systemVersion
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        queue.async {
            guard self.endpoint == nil else { return }
            self.endpoint = URL(string: server)?.appendingPathComponent("v1/sdk/diagnostics")
            self.metadata = ["application_id": app.uuidString, "os_version": os]
            if let version, version.range(of: #"^[0-9]{1,5}(\.[0-9]{1,5}){0,3}$"#, options: .regularExpression) != nil {
                self.metadata["app_version"] = version
            }
        }
    }

    func report(_ code: String) {
        queue.async {
            guard let endpoint = self.endpoint else { return }
            if let last = self.seen[code], Date().timeIntervalSince(last) < 900 { return }
            self.seen[code] = Date()
            var body = self.metadata
            body["platform"] = self.wrapper?.0 ?? "ios"
            body["sdk_version"] = self.wrapper?.1 ?? SDKRelease.version
            body["code"] = code
            guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
            self.send(data, to: endpoint, attempt: 0)
        }
    }

    private func send(_ data: Data, to url: URL, attempt: Int) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        session.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard attempt < 3, error != nil || status == 429 || status >= 500 else { return }
            self.queue.asyncAfter(deadline: .now() + .seconds([15, 60, 300][attempt])) {
                self.send(data, to: url, attempt: attempt + 1)
            }
        }.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
