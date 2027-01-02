import Foundation

/// 骑行侠账号会话（对应 Android AccountSession）。
/// 只持久化 AES-GCM 会话密文与用户名，密码绝不落盘。
@MainActor
final class AccountSession: ObservableObject {

    static let shared = AccountSession()

    static let host = URL(string: "https://37qb0hvwdneg9ajyhsg.traesite.cn")!
    private static let updateHost = "xomsblcknokgnuzbcalb.supabase.co"
    private static let defaultUpdateURL = AccountSession.host.appendingPathComponent("downloads/qixingxia-v6.60-271.apk")

    private static let sessionKey = "account_session"
    private static let usernameKey = "account_username"
    private static let lastCheckKey = "account_last_check"
    private static let expiryKey = "account_expires_at"

    struct Result {
        var ok: Bool
        var error: String = ""
        var status: String = ""
        var latestVersion: Int = 0
        var updateURL: String = ""
        var notes: String = ""
        var versionName: String = ""

        var updateRequired: Bool { error == "CLIENT_UPDATE_REQUIRED" }

        static func success(_ status: String = "") -> Result {
            Result(ok: true, status: status)
        }

        static func failure(_ error: String) -> Result {
            Result(ok: false, error: error)
        }
    }

    struct VersionInfo {
        var latestVersion: Int
        var updateURL: String
        var notes: String
        var versionName: String
    }

    @Published private(set) var username: String = ""
    @Published private(set) var expiresAt: Int64 = 0
    @Published private(set) var onlineValid: Bool = false
    @Published private(set) var latestVersion: Int = 271
    @Published private(set) var lastError: String = ""

    private var session: String = ""
    private var offlineToken: String = ""
    private var offlineClaims: OfflineToken.Claims?
    /// 与 Android validUntilElapsed 一致：用单调时钟（systemUptime）计时，
    /// 改系统时间不会让会话提前失效或续命。
    private var validUntilUptime: TimeInterval = 0
    private var loaded = false
    private var authGeneration = 0
    private var validateTask: Task<Result, Never>?
    private var validateSerial = 0

    // MARK: - 状态

    /// 本机是否有可用的账号（在线会话或设备绑定的离线凭证）
    var hasLocalAccount: Bool { hasValidSession || offlineValid }

    var hasStoredSession: Bool {
        load()
        return !session.isEmpty
    }

    /// 只有本进程完成过登录/在线校验且未到期才为 true
    var hasValidSession: Bool {
        load()
        return !session.isEmpty && validUntilUptime > ProcessInfo.processInfo.systemUptime
    }

    /// 离线凭证是否有效（设备公钥绑定校验）
    var offlineValid: Bool {
        load()
        guard !session.isEmpty, !offlineToken.isEmpty else { return false }
        guard let claims = OfflineToken.verify(offlineToken), claims.username == username else {
            return false
        }
        let deviceHash = DeviceProof.keyHash
        guard !deviceHash.isEmpty, deviceHash == claims.deviceKeyHash else { return false }
        if expiresAt <= 0 && claims.accountExpiresAt > 0 {
            expiresAt = claims.accountExpiresAt
            Settings.setSync(Self.expiryKey, String(expiresAt))
        }
        return true
    }

    var autoLogin: Bool {
        get { Settings.string("account_auto_login", "1") == "1" }
        set { Settings.set("account_auto_login", newValue ? "1" : "0") }
    }

    /// 距离上次在线校验是否已超过 interval
    func needsOnlineCheck(interval: TimeInterval) -> Bool {
        let last = Double(Settings.string(Self.lastCheckKey, "0")) ?? 0
        if last <= 0 { return true }
        let now = Date().timeIntervalSince1970 * 1000
        return now - last >= interval * 1000
    }

    // MARK: - 接口

    func register(user: String, password: String) async -> Result {
        if let error = Self.validateInput(user: user, password: password) {
            return .failure(error)
        }
        do {
            let body = try authBody(user: user, password: password)
            let resp = try await PinnedSession.shared.postJSON(
                url: Self.host.appendingPathComponent("v2/auth/register"), body: body)
            guard resp["ok"] as? Bool == true else { return failure(resp) }
            return .success(resp["status"] as? String ?? "pending")
        } catch {
            return .failure("NETWORK")
        }
    }

    func login(user: String, password: String) async -> Result {
        if let error = Self.validateInput(user: user, password: password) {
            return .failure(error)
        }
        var body: [String: Any]
        do {
            body = try authBody(user: user, password: password)
            try DeviceProof.addTo(&body, action: "login", subject: user.lowercased(),
                                  deviceId: DeviceInfo.deviceId, includePublicKey: true)
        } catch {
            return .failure("LOCAL_ERROR")
        }
        authGeneration += 1
        let generation = authGeneration
        do {
            let resp = try await PinnedSession.shared.postJSON(
                url: Self.host.appendingPathComponent("v2/auth/login"), body: body)
            guard generation == authGeneration else { return .failure("SESSION_INVALID") }
            guard resp["ok"] as? Bool == true else { return failure(resp) }
            return save(session: resp["session"] as? String ?? "", response: resp)
        } catch {
            return .failure(generation == authGeneration ? "NETWORK" : "SESSION_INVALID")
        }
    }

    /// 在线校验；失败时按错误类型决定是否清本地会话。
    /// 同时发起的多个校验共享同一请求，避免后发请求把先发请求判成会话失效。
    func validate() async -> Result {
        load()
        let result: Result
        if let task = validateTask {
            result = await task.value
        } else {
            guard !session.isEmpty else { return .failure("SESSION_INVALID") }
            validateSerial += 1
            let serial = validateSerial
            let requested = session
            let generation = authGeneration
            let task = Task { [weak self] () -> Result in
                guard let self else { return .failure("LOCAL_ERROR") }
                return await self.performValidate(requested: requested, generation: generation)
            }
            validateTask = task
            result = await task.value
            if validateSerial == serial { validateTask = nil }
        }
        // 校验期间账号被重新登录或刷新：当前会话有效就不能把用户当成失效踢出。
        if !result.ok, result.error == "SESSION_INVALID", hasValidSession {
            return .success()
        }
        return result
    }

    private func performValidate(requested: String, generation: Int) async -> Result {
        var body: [String: Any]
        do {
            body = [
                "session": requested,
                "packageName": DeviceInfo.bundleId,
                "cert": DeviceInfo.certSha256,
                "clientVersion": DeviceInfo.clientVersion,
                "deviceId": DeviceInfo.deviceId,
                "deviceName": DeviceInfo.deviceName
            ]
            try DeviceProof.addTo(&body, action: "validate", subject: requested,
                                  deviceId: DeviceInfo.deviceId, includePublicKey: false)
        } catch {
            return .failure("LOCAL_ERROR")
        }
        do {
            let resp = try await PinnedSession.shared.postJSON(
                url: Self.host.appendingPathComponent("v2/auth/validate"), body: body)
            guard requested == session, generation == authGeneration else {
                return .failure("SESSION_INVALID")
            }
            guard resp["ok"] as? Bool == true else {
                let error = Self.errorOf(resp)
                if Self.isDefinitiveFailure(error) { clearLocal() }
                return failure(resp)
            }
            return save(session: requested, response: resp)
        } catch {
            return .failure(generation == authGeneration ? "NETWORK" : "SESSION_INVALID")
        }
    }

    /// 立即清本机账号，再异步通知服务端
    func logout() {
        load()
        let old = session
        clearLocal()
        guard !old.isEmpty else { return }
        Task.detached {
            _ = try? await PinnedSession.shared.postJSON(
                url: AccountSession.host.appendingPathComponent("v2/auth/logout"),
                body: ["session": old])
        }
    }

    func clearLocal() {
        authGeneration += 1
        session = ""
        username = ""
        offlineToken = ""
        offlineClaims = nil
        expiresAt = 0
        validUntilUptime = 0
        onlineValid = false
        Settings.setSync(Self.sessionKey, "")
        Settings.setSync(Self.usernameKey, "")
        Settings.setSync(Self.lastCheckKey, "")
        Settings.setSync(Self.expiryKey, "")
        deleteOfflineToken()
    }

    /// 匿名查询最新版本
    func checkLatestVersion() async -> VersionInfo? {
        do {
            let resp = try await PinnedSession.shared.getJSON(
                url: Self.host.appendingPathComponent("v2/app/latest"))
            guard resp["ok"] as? Bool == true else { return nil }
            let latest = (resp["latestVersion"] as? NSNumber)?.intValue ?? 0
            guard latest > 0 else { return nil }
            latestVersion = latest
            var notes: [String] = []
            for item in (resp["notes"] as? [Any]) ?? [] {
                let line = (item as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                notes.append("• " + line)
                if notes.joined(separator: "\n").count > 1200 { break }
            }
            return VersionInfo(
                latestVersion: latest,
                updateURL: Self.trustedUpdateURL(resp["updateUrl"] as? String ?? ""),
                notes: notes.joined(separator: "\n"),
                versionName: resp["latestVersionName"] as? String ?? ""
            )
        } catch {
            return nil
        }
    }

    /// 上传本机真实扫描到的「编号|MAC」，只有服务端明确确认才算成功。
    @discardableResult
    func uploadBleSeen(_ pairs: [String]) async -> Bool {
        load()
        let requested = session
        let generation = authGeneration
        guard !requested.isEmpty, !pairs.isEmpty else { return false }
        var body = bleBody()
        body["pairs"] = pairs
        do {
            let response = try await PinnedSession.shared.postJSON(
                url: Self.host.appendingPathComponent("v2/ble/seen"), body: body)
            guard requested == session, generation == authGeneration else { return false }
            return response["ok"] as? Bool == true
        } catch {
            return false
        }
    }

    /// 拉取云端合并后的全量蓝牙车辆数据；nil 表示请求失败，空数组才是云端无数据。
    /// 云端蓝牙车辆数据；与 Android fetchBleVehicles 一样区分「服务端 error 码」和「网络异常」，
    /// 调用方据此给出不同提示。
    enum BleVehiclesResult {
        case ok([String])
        case failure(String)
        case network
    }

    func fetchBleVehicles() async -> BleVehiclesResult {
        load()
        let requested = session
        let generation = authGeneration
        guard !requested.isEmpty else { return .failure("SESSION_INVALID") }
        do {
            let resp = try await PinnedSession.shared.postJSON(
                url: Self.host.appendingPathComponent("v2/ble/vehicles"), body: bleBody())
            guard requested == session, generation == authGeneration else { return .network }
            guard resp["ok"] as? Bool == true else {
                return .failure(resp["error"] as? String ?? "")
            }
            let raw = (resp["vehicles"] as? [Any]) ?? (resp["pairs"] as? [Any]) ?? []
            return .ok(raw.compactMap { $0 as? String })
        } catch {
            return .network
        }
    }

    // MARK: - 错误文案

    static func message(for error: String) -> String {
        switch error {
        case "NETWORK": return "网络不可用，账号功能不可用"
        case "INVALID_LOGIN": return "用户名或密码错误"
        case "ACCOUNT_PENDING": return "账号待管理员开通"
        case "ACCOUNT_DISABLED": return "账号已停用，全部功能不可用"
        case "ACCOUNT_EXPIRED": return "账号已到期，全部功能不可用"
        case "SESSION_INVALID": return "登录状态已失效，请重新登录"
        case "USERNAME_TAKEN": return "用户名已被使用"
        case "INVALID_INPUT": return "用户名或密码格式不正确"
        case "APP_MISMATCH": return "当前安装包未通过账号校验"
        case "DEVICE_MISMATCH": return "该账号已绑定其他设备或设备密钥，请联系管理员解绑"
        case "DEVICE_PROOF_INVALID": return "设备安全校验失败，请检查系统时间或联系管理员解绑"
        case "PROOF_REPLAYED": return "安全请求已失效，请重新校验"
        case "ACCOUNT_LOCKED": return "密码连续失败，账号已临时锁定 15 分钟"
        case "CLIENT_UPDATE_REQUIRED": return "请更新到最新版本后再登录"
        case "ACCOUNT_NOT_FOUND": return "账号不存在，请重新注册"
        case "LOCAL_ERROR": return "设备密钥或账号会话不可用，请重试"
        default: return "账号校验失败，请重试"
        }
    }

    // MARK: - 内部

    private func load() {
        guard !loaded else { return }
        loaded = true
        session = TokenVault.decrypt(Settings.string(Self.sessionKey, ""))
        username = Settings.string(Self.usernameKey, "")
        offlineToken = readOfflineToken()
        offlineClaims = offlineToken.isEmpty ? nil : OfflineToken.verify(offlineToken)
        expiresAt = Int64(Settings.string(Self.expiryKey, "0")) ?? 0
        if expiresAt <= 0, let claims = offlineClaims { expiresAt = claims.accountExpiresAt }
    }

    private func save(session value: String, response: [String: Any]) -> Result {
        guard !value.isEmpty, value.count <= 4096 else { return .failure("SESSION_INVALID") }
        let name = response["username"] as? String ?? ""
        let remaining = (response["remainingSeconds"] as? NSNumber)?.int64Value ?? -1
        guard remaining > 0 else { return .failure("ACCOUNT_EXPIRED") }
        guard name.range(of: "^[A-Za-z0-9_]{3,32}$", options: .regularExpression) != nil else {
            return .failure("SESSION_INVALID")
        }
        let encrypted = TokenVault.encrypt(value)
        guard encrypted.hasPrefix("enc1:") else { return .failure("LOCAL_ERROR") }

        Settings.setSync(Self.sessionKey, encrypted)
        Settings.setSync(Self.usernameKey, name)
        session = value
        username = name
        expiresAt = (response["expiresAt"] as? NSNumber)?.int64Value ?? 0
        Settings.setSync(Self.expiryKey, String(expiresAt))
        // 会话剩余秒数只保留在内存。
        validUntilUptime = ProcessInfo.processInfo.systemUptime + Double(remaining)
        onlineValid = validUntilUptime > ProcessInfo.processInfo.systemUptime
        lastError = ""
        loaded = true
        if let offline = response["offlineToken"] as? String, !offline.isEmpty, offline.count <= 4096 {
            writeOfflineToken(offline)
            offlineToken = offline
            offlineClaims = OfflineToken.verify(offline)
        }
        Settings.setSync(Self.lastCheckKey, String(Int64(Date().timeIntervalSince1970 * 1000)))
        return .success()
    }

    private func failure(_ response: [String: Any]) -> Result {
        let error = AccountSession.errorOf(response)
        var body = Result(ok: false, error: error)
        lastError = error
        // 与 Android Result.failure(error, response) 一致：只有停止服务时才回填版本号，
        // 服务端没下发时按 257 兜底，后续登录弹窗和更新入口都用得到。
        guard error == "CLIENT_UPDATE_REQUIRED" else { return body }
        let latest = (response["latestVersion"] as? NSNumber)?.intValue ?? 257
        let url = AccountSession.trustedUpdateURL(response["updateUrl"] as? String ?? "")
        latestVersion = latest
        body.latestVersion = latest
        body.updateURL = url
        return body
    }

    /// 服务端错误码：error 优先，其次 code，都没有按网络错误处理
    private static func errorOf(_ response: [String: Any]) -> String {
        var error = response["error"] as? String ?? ""
        if error.isEmpty { error = response["code"] as? String ?? "" }
        return error.isEmpty ? "NETWORK" : error
    }

    private func authBody(user: String, password: String) throws -> [String: Any] {
        [
            "username": user,
            "password": password,
            "packageName": DeviceInfo.bundleId,
            "cert": DeviceInfo.certSha256,
            "clientVersion": DeviceInfo.clientVersion,
            "deviceId": DeviceInfo.deviceId,
            "deviceName": DeviceInfo.deviceName
        ]
    }

    private func bleBody() -> [String: Any] {
        [
            "session": session,
            "packageName": DeviceInfo.bundleId,
            "cert": DeviceInfo.certSha256,
            "clientVersion": DeviceInfo.clientVersion
        ]
    }

    private static func validateInput(user: String, password: String) -> String? {
        AccountLogic.inputError(user: user, password: password)
    }

    private static func isDefinitiveFailure(_ error: String) -> Bool {
        // 与 Android 一致：只有账号确实失效/待开通/被停用/到期/安装包不符才清本地会话。
        ["SESSION_INVALID", "ACCOUNT_PENDING", "ACCOUNT_DISABLED", "ACCOUNT_EXPIRED", "APP_MISMATCH"]
            .contains(error)
    }

    /// 更新包只允许官方站点 /downloads 或本项目存储桶
    private static func trustedUpdateURL(_ value: String) -> String {
        guard let url = URL(string: value), url.scheme == "https" else {
            return defaultUpdateURL.absoluteString
        }
        if url.host == host.host, url.path.hasPrefix("/downloads/") {
            return url.absoluteString
        }
        if url.host == updateHost,
           url.path.hasPrefix("/storage/v1/object/public/qixingxia-release/apk/") {
            return url.absoluteString
        }
        return defaultUpdateURL.absoluteString
    }

    // MARK: - 离线凭证文件

    private var offlineTokenURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("骑行侠", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("account.token")
    }

    private func writeOfflineToken(_ token: String) {
        let encrypted = TokenVault.encrypt(token)
        guard encrypted.hasPrefix("enc1:") else { return }
        try? encrypted.data(using: .utf8)?.write(to: offlineTokenURL, options: .atomic)
    }

    private func readOfflineToken() -> String {
        guard let data = try? Data(contentsOf: offlineTokenURL),
              data.count > 0, data.count <= 8192,
              let text = String(data: data, encoding: .utf8) else { return "" }
        return TokenVault.decrypt(text)
    }

    private func deleteOfflineToken() {
        try? FileManager.default.removeItem(at: offlineTokenURL)
    }
}
