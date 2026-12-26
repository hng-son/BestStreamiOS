import SwiftUI

enum AppScreen: Equatable {
    case wall
    case accounts
    case fullscreen
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var accounts: [CloudAccount]
    @Published var customDevices: [CloudDevice]
    @Published var devices: [CloudDevice]
    @Published var lockedKeys: Set<String>
    @Published var prefs: UiPrefs

    @Published var accountCounts: [String: Int] = [:]
    @Published var accountErrors: [String: String] = [:]
    @Published var selectedAccountId: String? = nil
    @Published var isRefreshing = false

    @Published var screen: AppScreen = .wall
    @Published var focusedDevice: CloudDevice? = nil

    @Published var toastText: String = ""
    @Published var toastColor: Color = CPTheme.border
    private var toastTask: Task<Void, Never>?

    private let storage = LocalStorage.shared

    init() {
        let accs = storage.loadAccounts()
        let customs = storage.loadCustomDevices()
        self.accounts = accs
        self.customDevices = customs
        self.devices = storage.loadDevicesCache()
        self.lockedKeys = storage.loadLockedKeys()
        self.prefs = storage.loadUiPrefs()
        if accs.isEmpty && customs.isEmpty {
            self.screen = .accounts
        }
    }

    var enabledAccounts: [CloudAccount] {
        accounts.filter { $0.enabled }
    }

    var filteredDevices: [CloudDevice] {
        let enabledIds = Set(enabledAccounts.map { $0.id })
        let all = customDevices + devices
        return all.filter { d in
            if !d.isCustom && !enabledIds.contains(d.accountId) { return false }
            if let sel = selectedAccountId, d.accountId != sel { return false }
            return true
        }
    }

    var switchableDevices: [CloudDevice] {
        let list = filteredDevices.filter { !$0.endpoints.isEmpty && ($0.online || $0.isCustom) }
        if !list.isEmpty { return list }
        if let f = focusedDevice { return [f] }
        return []
    }

    func boot() {
        Task {
            await syncPersonalDevice(explicitToken: nil, silent: true)
            if accounts.contains(where: { $0.enabled }) {
                await refreshDevices(silent: !devices.isEmpty)
            }
        }
    }

    func showToast(_ msg: String, tone: Color = CPTheme.border) {
        toastText = msg
        toastColor = tone
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            if !Task.isCancelled {
                toastText = ""
            }
        }
    }

    func savePrefs() {
        storage.saveUiPrefs(prefs)
    }

    func toggleLock(for key: String) {
        if lockedKeys.contains(key) {
            lockedKeys.remove(key)
            showToast("Đã mở khóa", tone: CPTheme.ok)
        } else {
            lockedKeys.insert(key)
            showToast("Đã khóa chạm", tone: CPTheme.warn)
        }
        storage.saveLockedKeys(lockedKeys)
    }

    func acquireStream(for device: CloudDevice) -> StreamController? {
        let eps = device.endpoints
        guard !eps.isEmpty else { return nil }
        return StreamSessionPool.shared.acquire(
            deviceKey: device.key,
            endpoints: eps,
            isCustom: device.isCustom,
            onTokenExpired: device.isCustom ? nil : { [weak self] in
                Task { @MainActor in
                    await self?.refreshDevices(silent: true)
                }
            }
        )
    }

    func syncPoolEndpoints() {
        let all = customDevices + devices
        StreamSessionPool.shared.pruneToKeys(Set(all.map { $0.key }))
        for d in all where !d.endpoints.isEmpty {
            StreamSessionPool.shared.updateIfExists(deviceKey: d.key, endpoints: d.endpoints)
        }
    }

    func addAccount(username: String, password: String) async throws {
        let u = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty && !password.isEmpty else {
            throw ApiError.server(400, "Nhập đủ tài khoản và mật khẩu")
        }
        if accounts.contains(where: { $0.username.caseInsensitiveCompare(u) == .orderedSame }) {
            throw ApiError.server(400, "Tài khoản đã có")
        }
        let res = try await ApiClient.shared.loginAccount(username: u, password: password)
        let acc = CloudAccount(
            id: UUID().uuidString,
            username: u,
            password: password,
            accessToken: res.accessToken,
            refreshToken: res.refreshToken,
            userId: res.userId,
            roleName: res.roleName,
            enabled: true,
            colorIndex: accounts.count
        )
        accounts.append(acc)
        storage.saveAccounts(accounts)
        screen = .wall
        await syncPersonalDevice(explicitToken: nil, silent: true)
        await refreshDevices(silent: false)
    }

    func toggleAccount(_ acc: CloudAccount) {
        guard let idx = accounts.firstIndex(where: { $0.id == acc.id }) else { return }
        accounts[idx].enabled.toggle()
        storage.saveAccounts(accounts)
        let enabledNow = accounts[idx].enabled
        if !enabledNow && selectedAccountId == acc.id {
            selectedAccountId = nil
        }
        if enabledNow {
            Task { await refreshDevices(silent: false) }
        } else {
            devices.removeAll { $0.accountId == acc.id }
            if !accounts.contains(where: { $0.enabled }) {
                customDevices.removeAll { $0.autoSynced }
                storage.saveCustomDevices(customDevices)
            }
            storage.saveDevicesCache(devices)
            syncPoolEndpoints()
        }
    }

    func deleteAccount(_ acc: CloudAccount) {
        accounts.removeAll { $0.id == acc.id }
        storage.saveAccounts(accounts)
        devices.removeAll { $0.accountId == acc.id }
        if !accounts.contains(where: { $0.enabled }) {
            customDevices.removeAll { $0.autoSynced }
            storage.saveCustomDevices(customDevices)
        }
        storage.saveDevicesCache(devices)
        if selectedAccountId == acc.id { selectedAccountId = nil }
        syncPoolEndpoints()
    }

    func refreshDevices(silent: Bool = false) async {
        let enabled = enabledAccounts
        if enabled.isEmpty {
            devices = []
            accountErrors = [:]
            isRefreshing = false
            return
        }

        if !silent { isRefreshing = true }

        var merged: [CloudDevice] = []
        var errors: [String: String] = [:]
        var counts: [String: Int] = [:]
        var updatedMap: [String: CloudAccount] = [:]

        await withTaskGroup(of: (CloudAccount, [CloudDevice]?, String?).self) { group in
            for acc in enabled {
                group.addTask {
                    do {
                        let (fresh, list) = try await ApiClient.shared.fetchDevicesForAccount(acc)
                        return (fresh, list, nil)
                    } catch {
                        return (acc, nil, error.localizedDescription)
                    }
                }
            }
            for await (fresh, list, errMsg) in group {
                updatedMap[fresh.id] = fresh
                if let list = list {
                    merged.append(contentsOf: list)
                    counts[fresh.id] = list.count
                } else {
                    errors[fresh.id] = errMsg ?? "Lỗi tải máy"
                    let cached = devices.filter { $0.accountId == fresh.id }
                    merged.append(contentsOf: cached)
                    counts[fresh.id] = cached.count
                }
            }
        }

        accounts = accounts.map { updatedMap[$0.id] ?? $0 }
        storage.saveAccounts(accounts)

        merged.sort {
            if $0.online != $1.online { return $0.online && !$1.online }
            if $0.accountColorIndex != $1.accountColorIndex { return $0.accountColorIndex < $1.accountColorIndex }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        devices = merged
        accountErrors = errors
        accountCounts = counts
        isRefreshing = false
        storage.saveDevicesCache(merged)

        if let focused = focusedDevice, !focused.isCustom,
           let refreshed = merged.first(where: { $0.key == focused.key }) {
            focusedDevice = refreshed
        }
        syncPoolEndpoints()
        await syncPersonalDevice(explicitToken: nil, silent: true)
    }

    @discardableResult
    func upsertCustomDevice(
        name: String,
        rawUrl: String,
        token: String,
        autoSynced: Bool = false,
        rawLanUrl: String = "",
        lanIp: String = ""
    ) -> CloudDevice? {
        let cfWs = ApiClient.buildCustomWsUrl(rawUrl: rawUrl, token: token)
        let lanTlsWs = rawLanUrl.isEmpty ? "" : ApiClient.buildCustomWsUrl(rawUrl: rawLanUrl, token: token)
        let lanRawWs = lanIp.isEmpty ? "" : ApiClient.buildCustomWsUrl(rawUrl: "http://\(lanIp):8899", token: token)
        guard !cfWs.isEmpty || !lanTlsWs.isEmpty || !lanRawWs.isEmpty else { return nil }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = cleanName.isEmpty ? "Pixel 3" : cleanName
        let existingIdx = customDevices.firstIndex { $0.name.caseInsensitiveCompare(finalName) == .orderedSame }
        let existing = existingIdx.map { customDevices[$0] }
        let devId = existing?.id ?? "custom_\(Int(Date().timeIntervalSince1970))"

        let item = CloudDevice(
            id: devId,
            key: existing?.key ?? devId,
            accountId: "__custom__",
            accountLabel: "Máy riêng",
            accountColorIndex: 2,
            name: finalName,
            model: "Pixel",
            status: "online",
            online: true,
            isCustom: true,
            autoSynced: autoSynced || (existing?.autoSynced ?? false),
            domain: rawUrl,
            lanIp: lanIp.isEmpty ? (existing?.lanIp ?? "") : lanIp,
            lanUrl: rawLanUrl.isEmpty ? (existing?.lanUrl ?? "") : rawLanUrl,
            token: token.trimmingCharacters(in: .whitespacesAndNewlines),
            wsUrl: cfWs,
            lanRawWsUrl: lanRawWs.isEmpty ? (existing?.lanRawWsUrl ?? "") : lanRawWs,
            lanTlsWsUrl: lanTlsWs.isEmpty ? (existing?.lanTlsWsUrl ?? "") : lanTlsWs
        )

        if let idx = existingIdx {
            customDevices[idx] = item
        } else {
            customDevices.append(item)
        }
        storage.saveCustomDevices(customDevices)
        syncPoolEndpoints()
        if focusedDevice?.key == item.key {
            focusedDevice = item
        }
        return item
    }

    func removeCustomDevices() {
        customDevices.removeAll()
        storage.saveCustomDevices(customDevices)
        syncPoolEndpoints()
    }

    @discardableResult
    func syncPersonalDevice(explicitToken: String?, silent: Bool) async -> CloudDevice? {
        var result: PersonalSyncResult? = nil
        var usedOwner = false

        if explicitToken == nil {
            for acc in enabledAccounts where !acc.accessToken.isEmpty {
                if let r = await ApiClient.shared.syncPersonalDevice(accessToken: acc.accessToken) {
                    result = r
                    usedOwner = true
                    break
                }
            }
        }
        if result == nil {
            let tok = explicitToken ?? customDevices.first(where: { !$0.autoSynced && !$0.token.isEmpty })?.token
            if let t = tok, !t.isEmpty {
                result = await ApiClient.shared.syncPersonalDevice(explicitToken: t)
            }
        }
        guard let res = result else { return nil }
        let updated = upsertCustomDevice(
            name: res.name,
            rawUrl: res.cfUrl,
            token: res.token,
            autoSynced: usedOwner,
            rawLanUrl: res.lanUrl,
            lanIp: res.lanIp
        )
        if !silent, updated != nil {
            showToast("Đã cập nhật link \(res.name)", tone: CPTheme.ok)
        }
        return updated
    }

    func openDevice(_ dev: CloudDevice) {
        focusedDevice = dev
        screen = .fullscreen
    }

    func exitFullscreen() {
        focusedDevice = nil
        screen = .wall
    }
}
