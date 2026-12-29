import Foundation

public struct HttpRequest {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data
    public var timeout: TimeInterval

    public init(method: String, url: URL, headers: [String: String], body: Data, timeout: TimeInterval) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }
}

public struct HttpResponse {
    public var statusCode: Int
    public var body: String
    public var headers: [String: String]
    /// 与 Android 端 Api 的返回格式保持一致：`HTTP200 {json}`
    public var raw: String { "HTTP\(statusCode) \(body)" }

    public init(statusCode: Int, body: String, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.body = body
        self.headers = headers
    }
}

public protocol HttpTransport: AnyObject {
    func send(_ request: HttpRequest) async throws -> HttpResponse
}

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 默认实现。Android 端用 HttpURLConnection + keep-alive，这里用 URLSession 单例复用连接。
public final class URLSessionTransport: HttpTransport {

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.default
        config.httpShouldUsePipelining = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 网格采样一轮最多 324 个点，与 Android 端 32 线程池对齐；
        // 若限制成 4 条连接，请求会被串行化，采样要几十秒，表现就是卡顿且车辆加载不全。
        config.httpMaximumConnectionsPerHost = 32
        config.timeoutIntervalForRequest = 8
        session = URLSession(configuration: config)
    }

    public func send(_ request: HttpRequest) async throws -> HttpResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeout
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if !request.body.isEmpty {
            urlRequest.httpBody = request.body
        }

        let (data, response) = try await session.data(for: urlRequest)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] {
            if let name = key as? String, let text = value as? String {
                headers[name] = text
            }
        }
        return HttpResponse(
            statusCode: http?.statusCode ?? 0,
            body: String(data: data, encoding: .utf8) ?? "",
            headers: headers
        )
    }
}

/// 每次请求新建一条连接（ephemeral session、单 host 连接上限 1）。
///
/// Android 的 32 线程池每条线程独立持有一条 keep-alive 连接；URLSession 默认会把同一 host
/// 的请求复用到一条 HTTP/2 连接上，附近采样一轮 300 多个请求压在一条连接里，会被 WAF
/// 按连接限速直接返回 403（日志里的 `HTTP403 <html>`）。附近车辆采样走这里，
/// 把请求分散到多条独立连接，行为与 Android 的 HttpURLConnection 一致。
public final class FreshSessionTransport: HttpTransport {

    public init() {}

    public func send(_ request: HttpRequest) async throws -> HttpResponse {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 1
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = request.timeout
        config.timeoutIntervalForResource = request.timeout
        // 与 Android HttpURLConnection 一致：不携带/写入 cookie，避免带入过期的风控 cookie
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = request.timeout
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        if !request.body.isEmpty {
            urlRequest.httpBody = request.body
        }

        let (data, response) = try await session.data(for: urlRequest)
        let http = response as? HTTPURLResponse
        var headers: [String: String] = [:]
        for (key, value) in http?.allHeaderFields ?? [:] {
            if let name = key as? String, let text = value as? String {
                headers[name] = text
            }
        }
        return HttpResponse(
            statusCode: http?.statusCode ?? 0,
            body: String(data: data, encoding: .utf8) ?? "",
            headers: headers
        )
    }
}
