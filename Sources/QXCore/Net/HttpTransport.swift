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
        session = URLSession(configuration: config)
    }

    public func send(_ request: HttpRequest) async throws -> HttpResponse {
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
