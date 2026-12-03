import Foundation

public enum HARImporter {
    public struct ImportError: Error, Equatable, LocalizedError {
        public var message: String
        public var errorDescription: String? { message }
    }

    public struct Entry: Equatable, Sendable {
        public var startedAt: Date
        public var duration: TimeInterval?
        public var method, scheme, host, path: String
        public var port: Int
        public var requestHeaders, responseHeaders: [HeaderField]
        public var requestBody, responseBody: Data?
        public var statusCode: Int?
        public var statusReason, comment: String?
    }

    public static func parse(_ data: Data) throws -> [Entry] {
        let file: File
        do { file = try JSONDecoder().decode(File.self, from: data) } catch {
            throw ImportError(message: "not a HAR file (\(error.localizedDescription))")
        }
        return file.log.entries.compactMap(entry)
    }

    @discardableResult
    public static func add(_ entries: [Entry], to store: FlowStore) -> Int {
        for entry in entries {
            let reqBody = entry.requestBody.map(store.makeManagedBody), respBody = entry.responseBody.map(store.makeManagedBody)
            store.begin { id in
                var flow = Flow(
                    id: id, startedAt: entry.startedAt, scheme: entry.scheme, method: entry.method,
                    host: entry.host, port: entry.port, path: entry.path, requestHeaders: entry.requestHeaders)
                flow.requestBody = reqBody
                flow.bytesSent = entry.requestBody?.count ?? 0
                flow.statusCode = entry.statusCode
                flow.statusReason = entry.statusReason
                flow.responseHeaders = entry.responseHeaders
                flow.responseBody = respBody
                flow.bytesReceived = entry.responseBody?.count ?? 0
                flow.completedAt = entry.duration.map { entry.startedAt.addingTimeInterval($0) } ?? entry.startedAt
                flow.state = entry.statusCode == nil ? .failed("no response in HAR") : .completed
                flow.comment = entry.comment
                return flow
            }
        }
        return entries.count
    }

    private static func entry(_ raw: RawEntry) -> Entry? {
        guard let components = URLComponents(string: raw.request.url),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty else { return nil }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { path += "?" + query }
        let status = raw.response?.status ?? 0, content = raw.response?.content
        return Entry(
            startedAt: (try? utcISOStyle.parse(raw.startedDateTime)) ?? (try? Date.ISO8601FormatStyle().parse(raw.startedDateTime)) ?? Date(),
            duration: raw.time.flatMap { $0 >= 0 ? $0 / 1000 : nil },
            method: raw.request.method.uppercased(), scheme: scheme, host: host, path: path, port: port,
            requestHeaders: filteredHeaders(raw.request.headers), responseHeaders: filteredHeaders(raw.response?.headers ?? []),
            requestBody: decodeBody(raw.request.postData?.text, encoding: raw.request.postData?.encoding),
            responseBody: decodeBody(content?.text, encoding: content?.encoding),
            statusCode: status > 0 ? status : nil,
            statusReason: raw.response?.statusText.flatMap { $0.isEmpty ? nil : $0 },
            comment: raw.comment.flatMap { $0.isEmpty ? nil : $0 })
    }

    private static func filteredHeaders(_ fields: [HeaderField]) -> [HeaderField] {
        fields.filter {
            let lower = $0.name.lowercased()
            return !lower.hasPrefix(":") && lower != "content-encoding" && lower != "transfer-encoding"
        }
    }

    private static func decodeBody(_ text: String?, encoding: String?) -> Data? {
        guard let text, !text.isEmpty else { return nil }
        return encoding?.lowercased() == "base64" ? Data(base64Encoded: text) : Data(text.utf8)
    }

    private struct File: Decodable { var log: Log }
    private struct Log: Decodable { var entries: [RawEntry] }
    private struct RawEntry: Decodable {
        var startedDateTime: String
        var time: Double?
        var request: RawRequest
        var response: RawResponse?
        var comment: String?
    }
    private struct RawRequest: Decodable {
        var method, url: String
        var headers: [HeaderField]
        var postData: Content?
    }
    private struct RawResponse: Decodable {
        var status: Int
        var statusText: String?
        var headers: [HeaderField]
        var content: Content?
    }
    private struct Content: Decodable { var text, encoding: String? }
}

public struct CurlOptions: Sendable {
    public var proxy: String?
    public var preserveOriginalHeaders: Bool
    public init(proxy: String? = nil, preserveOriginalHeaders: Bool = false) {
        self.proxy = proxy
        self.preserveOriginalHeaders = preserveOriginalHeaders
    }
}

public enum CurlExporter {
    public static func command(for flow: Flow, options: CurlOptions = CurlOptions()) -> String {
        render(
            method: flow.method, url: flow.url, host: flow.host, port: flow.port,
            headers: flow.requestHeaders, body: bodyLine(for: flow), options: options)
    }

    public static func command(for flow: Flow, options: CurlOptions = CurlOptions(), boundary: HTTPMessageBoundary) -> String? {
        guard let snapshot = flow.messages[boundary], let target = snapshot.target else { return nil }
        return render(
            method: target.method, url: target.url, host: target.host, port: target.port,
            headers: snapshot.headers, body: bodyLine(for: snapshot), options: options)
    }

    private static func render(
        method rawMethod: String, url: String, host: String, port: Int, headers: [HeaderField],
        body: (text: String, sendsData: Bool)?, options: CurlOptions
    ) -> String {
        var command = "curl"
        switch rawMethod.uppercased() {
        case "GET": if body?.sendsData == true { command += " -X GET" }
        case "HEAD": command += " -I"
        default: command += " -X \(rawMethod)"
        }
        command += " \(quoted(url))"
        let authorities = [host, "\(host):\(port)"].map { $0.lowercased() }
        for header in headers {
            let name = header.name.lowercased()
            if name == "content-length", !options.preserveOriginalHeaders { continue }
            if name == "host", authorities.contains(header.value.lowercased()) { continue }
            command += " \\\n  -H \(quoted("\(header.name): \(header.value)"))"
        }
        if let body, body.sendsData { command += body.text }
        if let proxy = options.proxy { command += " \\\n  --proxy \(quoted(proxy))" }
        if let body, !body.sendsData { command += body.text }
        return command
    }

    private static func bodyLine(for flow: Flow) -> (text: String, sendsData: Bool)? {
        guard let ref = flow.requestBody, ref.size > 0 else { return nil }
        return bodyLine { try ref.load() }
    }

    private static func bodyLine(for snapshot: HTTPMessageSnapshot) -> (text: String, sendsData: Bool)? {
        guard snapshot.bodyState == .complete else {
            return (" \\\n  # request body omitted: incomplete (\(snapshot.bodyState.rawValue), recorded \(snapshot.body?.count ?? 0) of \(snapshot.observedBytes) bytes)", false)
        }
        guard let slice = snapshot.body, slice.count > 0 else { return nil }
        return bodyLine { try slice.load() }
    }

    private static func bodyLine(_ load: () throws -> Data) -> (text: String, sendsData: Bool)? {
        guard let data = try? load() else { return (" \\\n  # request body omitted: unreadable (the recording may have been cleared)", false) }
        guard !data.isEmpty else { return nil }
        if let text = String(data: data, encoding: .utf8) { return (" \\\n  --data-binary \(quoted(text))", true) }
        return (" \\\n  # request body omitted: binary (\(data.count) bytes)", false)
    }

    private static func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
