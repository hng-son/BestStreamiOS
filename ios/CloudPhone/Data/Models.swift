import Foundation

struct CloudAccount: Identifiable, Codable, Equatable {
    let id: String
    let username: String
    let password: String
    var accessToken: String
    var refreshToken: String
    var userId: String
    var roleName: String
    var enabled: Bool
    var colorIndex: Int
}

struct StreamEndpoint: Equatable, Hashable {
    let url: String
    let route: String // "LAN" | "CF" | ""
}

struct CloudDevice: Identifiable, Codable, Equatable {
    let id: String
    let key: String
    let accountId: String
    let accountLabel: String
    let accountColorIndex: Int
    let name: String
    let model: String
    let status: String
    let online: Bool
    let isCustom: Bool
    let autoSynced: Bool
    let domain: String
    let lanIp: String
    let lanUrl: String
    let token: String
    let wsUrl: String
    let lanRawWsUrl: String
    let lanTlsWsUrl: String

    var endpoints: [StreamEndpoint] {
        var list: [StreamEndpoint] = []
        if !lanRawWsUrl.isEmpty {
            // Priority 1: Direct zero-TLS LAN TCP with TCP_NODELAY + WMM AC_VI (1-3ms!)
            list.append(StreamEndpoint(url: lanRawWsUrl, route: "LAN"))
        }
        if !lanTlsWsUrl.isEmpty {
            list.append(StreamEndpoint(url: lanTlsWsUrl, route: "LAN"))
        }
        if !wsUrl.isEmpty {
            let extRoute: String
            if !isCustom {
                extRoute = ""
            } else if wsUrl.contains("trycloudflare.com") {
                extRoute = "CF"
            } else {
                extRoute = "WAN"
            }
            list.append(StreamEndpoint(url: wsUrl, route: extRoute))
        }
        return list
    }
}

enum StreamState: Equatable {
    case idle
    case connecting
    case streaming
    case reconnecting
    case standby
    case error
}

struct StreamTelemetry: Equatable {
    var state: StreamState = .idle
    var message: String = ""
    var route: String = ""
    var hasConnectedOnce: Bool = false
    var fps: Int = 0
    var latencyMs: Int = -1
    var bitrateKbps: Int = 0
    var videoWidth: Int = 720
    var videoHeight: Int = 1280
}

enum DisplayFitMode: String, Codable {
    case fit
    case fill
}

enum StreamQuality: Int, Codable, CaseIterable {
    case hd1080 = 0
    case smooth720 = 1
    case lite540 = 2

    var label: String {
        switch self {
        case .hd1080: return "1080p"
        case .smooth720: return "720p (4G)"
        case .lite540: return "540p"
        }
    }
}

enum AudioBoostLevel: Int, Codable, CaseIterable {
    case off = 0
    case medium = 1
    case loud = 2
    case max = 3

    var label: String {
        switch self {
        case .off: return "Âm: Tắt"
        case .medium: return "Âm: Vừa"
        case .loud: return "Âm: To"
        case .max: return "Âm: Rất to"
        }
    }

    var gain: Float {
        switch self {
        case .off: return 0.0
        case .medium: return 2.8
        case .loud: return 5.5
        case .max: return 8.8
        }
    }

    var next: AudioBoostLevel {
        switch self {
        case .off: return .medium
        case .medium: return .loud
        case .loud: return .max
        case .max: return .off
        }
    }
}

struct BubbleRatioPos: Codable, Equatable {
    var rx: Double
    var ry: Double
}

struct UiPrefs: Codable {
    var gridColumns: Int = 2
    var gridLive: Bool = true
    var fsMode: DisplayFitMode = .fill
    var quality: StreamQuality = .hd1080
    var audioLevel: AudioBoostLevel = .loud
    var showHud: Bool = false
    var menuPos: BubbleRatioPos = BubbleRatioPos(rx: 0.98, ry: 0.28)
    var lockPos: BubbleRatioPos = BubbleRatioPos(rx: 0.98, ry: 0.48)
    var switchPos: BubbleRatioPos = BubbleRatioPos(rx: 0.98, ry: 0.68)

    enum CodingKeys: String, CodingKey {
        case gridColumns, gridLive, fsMode, quality, audioLevel, showHud, menuPos, lockPos, switchPos
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gridColumns = (try? c.decode(Int.self, forKey: .gridColumns)) ?? 2
        gridLive = (try? c.decode(Bool.self, forKey: .gridLive)) ?? true
        fsMode = (try? c.decode(DisplayFitMode.self, forKey: .fsMode)) ?? .fill
        quality = (try? c.decode(StreamQuality.self, forKey: .quality)) ?? .hd1080
        audioLevel = (try? c.decode(AudioBoostLevel.self, forKey: .audioLevel)) ?? .loud
        showHud = (try? c.decode(Bool.self, forKey: .showHud)) ?? false
        menuPos = (try? c.decode(BubbleRatioPos.self, forKey: .menuPos)) ?? BubbleRatioPos(rx: 0.98, ry: 0.28)
        lockPos = (try? c.decode(BubbleRatioPos.self, forKey: .lockPos)) ?? BubbleRatioPos(rx: 0.98, ry: 0.48)
        switchPos = (try? c.decode(BubbleRatioPos.self, forKey: .switchPos)) ?? BubbleRatioPos(rx: 0.98, ry: 0.68)
    }
}
