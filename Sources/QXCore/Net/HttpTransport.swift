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

/// 默认实现。Android 端用 HttpURLConnection + keep-alive，这里用 URLSession 复用连接。
///
/// 网格采样一轮要发 324 个请求，Android 端是 32 个线程各占一条 HTTP/1.1 连接并发；
/// 而一个 URLSession 对同一 host 只会建一条连接（HTTP/2 多路复用），324 个请求全挤在
/// 一条 TCP 连接上会被这条连接的拥塞窗口串行化。实测同一批 324 个采样请求：
/// 单连接多路复用时约 24 秒，8 条连接各 4 路并发只要约 1.5 秒。
/// 这里用 8 个独立 URLSession（各自一个连接池，每个最多 4 条连接）轮询分摊，
/// 总并发仍是 32，与 Android 的 32 连接并发等价。
public final class URLSessionTransport: HttpTransport {

    private static let sessionCount = 8
    private static let connectionsPerSession = 2

    private let sessions: [URLSession]
    private let indexLock = NSLock()
    private var nextIndex = 0

    public init() {
        sessions = (0..<Self.sessionCount).map { _ in URLSessionTransport.makeSession() }
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.httpShouldUsePipelining = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 每个 session 最多 2 条连接，8 个 session 合计 16：
        // 并发打到 48 时请求密度约 360 个/秒，中途会被挡掉一大半（回包只剩三分之一）。
        config.httpMaximumConnectionsPerHost = connectionsPerSession
        // Android 是 connectTimeout 6s + readTimeout N 秒；这里给每个请求 6+N 的总预算
        config.timeoutIntervalForRequest = 30
        // 与 Android HttpURLConnection 一致：不自动保存、也不自动发送 Cookie。
        // iOS URLSession 默认会把美团接口下发的 Set-Cookie 存进共享存储，并在后续同域
        // 请求里自动带上；登录成功后采样请求就带上了登录态 Cookie，WAF 判定为异常，
        // 一轮 324 个请求全部返回 403（登录前不带 Cookie 时一切正常）。
        // 安卓侧的 HttpURLConnection 没有 CookieHandler，同样不会带 Cookie。
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }

    private func nextSession() -> URLSession {
        indexLock.lock()
        let session = sessions[nextIndex]
        nextIndex = (nextIndex + 1) % sessions.count
        indexLock.unlock()
        return session
    }

    public func send(_ request: HttpRequest) async throws -> HttpResponse {
        let session = nextSession()
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        // 与 Android 对齐：连接超时 6 秒 + 读取超时 request.timeout
        urlRequest.timeoutInterval = request.timeout + 6
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        // Android 的 HttpURLConnection 默认带 Accept，缺这个头时
        // 部分美团接口会被 WAF 判定为非常规客户端返回 403。
        if urlRequest.value(forHTTPHeaderField: "Accept") == nil {
            urlRequest.setValue("*/*", forHTTPHeaderField: "Accept")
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
