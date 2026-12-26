import Foundation

enum ApiError: LocalizedError {
    case unauthorized
    case server(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "Phiên đăng nhập hết hạn"
        case .server(_, let msg):
            return msg
        case .invalidResponse:
            return "Phản hồi máy chủ không hợp lệ"
        }
    }
}

struct LoginResult {
    let accessToken: String
    let refreshToken: String
    let userId: String
    let roleName: String
}

struct PersonalSyncResult {
    let name: String
    let cfUrl: String
    let lanUrl: String
    let lanIp: String
    let token: String
}

final class ApiClient {
    static let shared = ApiClient()

    private let bestmoonBase = "https://cloud-api.bestmoon.vn/"
    private let session: URLSession

    static var syncEndpoint: String {
        let saved = UserDefaults.standard.string(forKey: "cp_sync_endpoint_v1")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !saved.isEmpty { return saved }
        let plistVal = (Bundle.main.object(forInfoDictionaryKey: "CP_SYNC_URL") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return plistVal
    }

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 25
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
    }

    private func executeJson(
        urlStr: String,
        method: String = "GET",
        headers: [String: String] = [:],
        body: [String: Any]? = nil
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlStr) else {
            throw ApiError.invalidResponse
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
            forHTTPHeaderField: "User-Agent"
        )
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let body = body {
            req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ApiError.invalidResponse
        }
        let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        if http.statusCode == 401 {
            throw ApiError.unauthorized
        }
        if !(200...299).contains(http.statusCode) {
            let msg = (parsed?["message"] as? String) ?? "Lỗi máy chủ (\(http.statusCode))"
            throw ApiError.server(http.statusCode, msg)
        }
        guard let json = parsed else {
            throw ApiError.invalidResponse
        }
        if let ok = json["success"] as? Bool, !ok {
            throw ApiError.server(http.statusCode, (json["message"] as? String) ?? "Yêu cầu thất bại")
        }
        if let st = json["status"] as? Bool, !st {
            throw ApiError.server(http.statusCode, (json["message"] as? String) ?? "Yêu cầu thất bại")
        }
        return json
    }

    func loginAccount(username: String, password: String) async throws -> LoginResult {
        let root = try await executeJson(
            urlStr: bestmoonBase + "authen/login",
            method: "POST",
            body: ["username": username.trimmingCharacters(in: .whitespacesAndNewlines), "password": password]
        )
        let d = (root["data"] as? [String: Any]) ?? [:]
        guard let access = d["accessToken"] as? String, !access.isEmpty else {
            throw ApiError.server(200, "Không nhận được accessToken")
        }
        return LoginResult(
            accessToken: access,
            refreshToken: (d["refreshToken"] as? String) ?? "",
            userId: (d["userId"] as? String) ?? "",
            roleName: (d["roleName"] as? String) ?? ""
        )
    }

    private func refreshAccessToken(userId: String, refreshToken: String) async throws -> String {
        let root = try await executeJson(
            urlStr: bestmoonBase + "authen/refresh-token",
            method: "POST",
            body: ["userId": userId, "refreshToken": refreshToken]
        )
        if let str = root["data"] as? String, !str.isEmpty {
            return str
        }
        if let d = root["data"] as? [String: Any], let tok = d["accessToken"] as? String, !tok.isEmpty {
            return tok
        }
        throw ApiError.unauthorized
    }

    static func buildBestmoonWsUrl(domain: String?, uid: String?, token: String?, deviceId: String?) -> String {
        guard let dom = domain?.trimmingCharacters(in: .whitespacesAndNewlines), !dom.isEmpty,
              let tok = token?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty else {
            return ""
        }
        let udid: String
        if let devId = deviceId?.trimmingCharacters(in: .whitespacesAndNewlines), !devId.isEmpty {
            udid = devId
        } else if let u = uid?.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty {
            udid = u.contains(":") ? u : "\(u):5555"
        } else {
            return ""
        }

        let host: String
        if let parsedHost = URL(string: dom)?.host, !parsedHost.isEmpty {
            host = parsedHost
        } else {
            host = dom
                .replacingOccurrences(of: "https://", with: "", options: .caseInsensitive)
                .replacingOccurrences(of: "http://", with: "", options: .caseInsensitive)
                .components(separatedBy: "/").first ?? ""
        }
        guard !host.isEmpty else { return "" }

        var comps = URLComponents()
        comps.scheme = "wss"
        comps.host = host
        comps.port = 8888
        comps.path = "/websocket/"
        comps.queryItems = [
            URLQueryItem(name: "action", value: "proxy-adb"),
            URLQueryItem(name: "udid", value: udid),
            URLQueryItem(name: "token", value: tok)
        ]
        return comps.string ?? ""
    }

    static func buildCustomWsUrl(rawUrl: String, token: String) -> String {
        var u = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return "" }
        if u.hasPrefix("https://") {
            u = "wss://" + u.dropFirst(8)
        } else if u.hasPrefix("http://") {
            u = "ws://" + u.dropFirst(7)
        } else if !u.hasPrefix("wss://") && !u.hasPrefix("ws://") {
            u = "wss://" + u
        }
        while u.hasSuffix("/") { u.removeLast() }
        if !u.contains("?") {
            let encoded = token.trimmingCharacters(in: .whitespacesAndNewlines)
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
            u += "/ws?token=\(encoded)"
        }
        return u
    }

    private func fetchAllPages(account: CloudAccount) async throws -> [CloudDevice] {
        var result: [CloudDevice] = []
        var seen = Set<String>()
        let pageSize = 100

        for page in 1...20 {
            let root = try await executeJson(
                urlStr: bestmoonBase + "core/phone-order/search-with-node?PageNumber=\(page)&PageSize=\(pageSize)",
                headers: ["Authorization": "Bearer \(account.accessToken)"]
            )
            let items = (root["data"] as? [[String: Any]]) ?? []
            var added = 0
            for dto in items {
                guard let rawId = dto["id"] else { continue }
                let idStr = String(describing: rawId)
                guard !idStr.isEmpty, !seen.contains(idStr) else { continue }
                seen.insert(idStr)

                let st = (dto["status"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
                let low = st.lowercased()
                let online = (low == "online" || low == "running" || low == "active")

                let dtoName = (dto["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let dtoUid = (dto["uid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name: String
                if !dtoName.isEmpty {
                    name = dtoName
                } else if let idx = dto["index"] {
                    name = "Máy #\(idx)"
                } else if !dtoUid.isEmpty {
                    name = dtoUid
                } else {
                    name = String(idStr.prefix(8))
                }

                let wsUrl = Self.buildBestmoonWsUrl(
                    domain: dto["domain"] as? String,
                    uid: dto["uid"] as? String,
                    token: dto["token"] as? String,
                    deviceId: dto["deviceId"] as? String
                )

                result.append(CloudDevice(
                    id: idStr,
                    key: "\(account.id)_\(idStr)",
                    accountId: account.id,
                    accountLabel: account.username,
                    accountColorIndex: account.colorIndex,
                    name: name,
                    model: (dto["model"] as? String) ?? "CloudPhone",
                    status: st,
                    online: online,
                    isCustom: false,
                    autoSynced: false,
                    domain: (dto["domain"] as? String) ?? "",
                    lanIp: "",
                    lanUrl: "",
                    token: "",
                    wsUrl: wsUrl,
                    lanRawWsUrl: "",
                    lanTlsWsUrl: ""
                ))
                added += 1
            }
            let total = (root["total"] as? Int) ?? (root["count"] as? Int) ?? 0
            if items.count < pageSize || added == 0 || (total > 0 && result.count >= total) {
                break
            }
        }

        return result.sorted {
            if $0.online != $1.online { return $0.online && !$1.online }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    func fetchDevicesForAccount(_ account: CloudAccount) async throws -> (CloudAccount, [CloudDevice]) {
        var current = account
        if current.accessToken.isEmpty {
            let res = try await loginAccount(username: current.username, password: current.password)
            current.accessToken = res.accessToken
            current.refreshToken = res.refreshToken
            current.userId = res.userId
            current.roleName = res.roleName
        }

        do {
            let devices = try await fetchAllPages(account: current)
            return (current, devices)
        } catch ApiError.unauthorized {
            if !current.userId.isEmpty && !current.refreshToken.isEmpty {
                if let newAccess = try? await refreshAccessToken(userId: current.userId, refreshToken: current.refreshToken) {
                    var refreshed = current
                    refreshed.accessToken = newAccess
                    if let devices = try? await fetchAllPages(account: refreshed) {
                        return (refreshed, devices)
                    }
                }
            }
            let relog = try await loginAccount(username: current.username, password: current.password)
            current.accessToken = relog.accessToken
            current.refreshToken = relog.refreshToken
            current.userId = relog.userId
            current.roleName = relog.roleName
            let devices = try await fetchAllPages(account: current)
            return (current, devices)
        }
    }

    func syncPersonalDevice(accessToken: String? = nil, explicitToken: String? = nil) async -> PersonalSyncResult? {
        var urlStr = Self.syncEndpoint
        guard !urlStr.isEmpty else { return nil }
        var headers: [String: String] = [:]

        if let tok = explicitToken, !tok.isEmpty {
            let encoded = tok.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? tok
            urlStr += "?token=\(encoded)"
        } else if let jwt = accessToken, !jwt.isEmpty {
            headers["Authorization"] = "Bearer \(jwt)"
        } else {
            return nil
        }

        guard let root = try? await executeJson(urlStr: urlStr, headers: headers),
              let data = root["data"] as? [String: Any] else {
            return nil
        }

        let cfUrl = (data["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lanUrl = (data["lanUrl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lanIp = (data["lanIp"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = (data["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Pixel 3"
        let tok = (data["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (explicitToken ?? "")

        guard !cfUrl.isEmpty || !lanUrl.isEmpty || !lanIp.isEmpty else { return nil }
        return PersonalSyncResult(
            name: name.isEmpty ? "Pixel 3" : name,
            cfUrl: cfUrl,
            lanUrl: lanUrl,
            lanIp: lanIp,
            token: tok
        )
    }
}
