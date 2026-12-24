import Foundation

public enum ConnectionRole: String, Codable, Sendable {
    case control
    case file
    case mirror
    case camera
}

public struct HelloMessage: Codable, Equatable, Sendable {
    public let version: Int
    public let role: ConnectionRole
    public let sessionId: String?
    public let deviceId: String
    public let name: String
    public let os: String
    public let osVersion: String
    public let appVersion: String
    public let paired: Bool
    public let nonceHex: String
    public let capabilities: [String]

    public init(
        version: Int = IDroidConstants.protocolVersion,
        role: ConnectionRole,
        sessionId: String? = nil,
        deviceId: String,
        name: String,
        os: String,
        osVersion: String,
        appVersion: String = "0.1.0",
        paired: Bool,
        nonceHex: String,
        capabilities: [String] = ["files", "clipboard", "notifications", "calls", "sms", "hotspot", "mirror", "camera"]
    ) {
        self.version = version
        self.role = role
        self.sessionId = sessionId
        self.deviceId = deviceId
        self.name = name
        self.os = os
        self.osVersion = osVersion
        self.appVersion = appVersion
        self.paired = paired
        self.nonceHex = nonceHex
        self.capabilities = capabilities
    }
}

public struct PairMessage: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let sasCode: String

    public init(accepted: Bool, sasCode: String) {
        self.accepted = accepted
        self.sasCode = sasCode
    }
}

public struct ClientAuthMessage: Codable, Equatable, Sendable {
    public let certDerB64: String
    public let signatureB64: String

    public init(certDerB64: String, signatureB64: String) {
        self.certDerB64 = certDerB64
        self.signatureB64 = signatureB64
    }
}

public struct PingPongMessage: Codable, Equatable, Sendable {
    public let tsMs: Int64

    public init(tsMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        self.tsMs = tsMs
    }
}

public struct ErrorMessage: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let refType: UInt8?

    public init(code: String, message: String, refType: UInt8? = nil) {
        self.code = code
        self.message = message
        self.refType = refType
    }
}

public struct ByeMessage: Codable, Equatable, Sendable {
    public let reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

public struct StatusUpdateMessage: Codable, Equatable, Sendable {
    public let batteryPercent: Int
    public let charging: Bool
    public let batterySaver: Bool
    public let wifiSsid: String?
    public let wifiRssiDbm: Int?
    public let hotspotEnabled: Bool
    public let storageFreeBytes: Int64?
    public let updatedAtMs: Int64

    public init(
        batteryPercent: Int,
        charging: Bool,
        batterySaver: Bool,
        wifiSsid: String? = nil,
        wifiRssiDbm: Int? = nil,
        hotspotEnabled: Bool = false,
        storageFreeBytes: Int64? = nil,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.batteryPercent = batteryPercent
        self.charging = charging
        self.batterySaver = batterySaver
        self.wifiSsid = wifiSsid
        self.wifiRssiDbm = wifiRssiDbm
        self.hotspotEnabled = hotspotEnabled
        self.storageFreeBytes = storageFreeBytes
        self.updatedAtMs = updatedAtMs
    }
}

public struct HotspotTriggerMessage: Codable, Equatable, Sendable {
    public let action: String
    public let mode: String

    public init(action: String = "enable", mode: String = "auto") {
        self.action = action
        self.mode = mode
    }
}

public struct HotspotInfoMessage: Codable, Equatable, Sendable {
    public let enabled: Bool
    public let requiresUserAction: Bool
    public let message: String?

    public init(enabled: Bool, requiresUserAction: Bool, message: String? = nil) {
        self.enabled = enabled
        self.requiresUserAction = requiresUserAction
        self.message = message
    }
}

public struct BleKeySyncMessage: Codable, Equatable, Sendable {
    public let bleKeyHex: String

    public init(bleKeyHex: String) {
        self.bleKeyHex = bleKeyHex.lowercased()
    }
}

public struct FileMetadata: Codable, Equatable, Sendable {
    public let fileIndex: UInt32
    public let name: String
    public let sizeBytes: UInt64
    public let mimeType: String

    public init(fileIndex: UInt32, name: String, sizeBytes: UInt64, mimeType: String) {
        self.fileIndex = fileIndex
        self.name = name
        self.sizeBytes = sizeBytes
        self.mimeType = mimeType
    }
}

public struct FileOfferMessage: Codable, Equatable, Sendable {
    public let transferId: UInt64
    public let files: [FileMetadata]
    public let totalBytes: UInt64

    public init(transferId: UInt64, files: [FileMetadata], totalBytes: UInt64) {
        self.transferId = transferId
        self.files = files
        self.totalBytes = totalBytes
    }
}

public struct FileAcceptMessage: Codable, Equatable, Sendable {
    public let transferId: UInt64
    public let sessionId: String
    public let resumeOffset: UInt64

    public init(transferId: UInt64, sessionId: String, resumeOffset: UInt64 = 0) {
        self.transferId = transferId
        self.sessionId = sessionId
        self.resumeOffset = resumeOffset
    }
}

public struct FileRejectCancelMessage: Codable, Equatable, Sendable {
    public let transferId: UInt64
    public let reason: String

    public init(transferId: UInt64, reason: String) {
        self.transferId = transferId
        self.reason = reason
    }
}

public struct FileCompleteMessage: Codable, Equatable, Sendable {
    public let transferId: UInt64
    public let fileIndex: UInt32
    public let sha256Hex: String

    public init(transferId: UInt64, fileIndex: UInt32, sha256Hex: String) {
        self.transferId = transferId
        self.fileIndex = fileIndex
        self.sha256Hex = sha256Hex
    }
}

public struct LinkShareMessage: Codable, Equatable, Sendable {
    public let url: String
    public let title: String?
    public let openImmediately: Bool

    public init(url: String, title: String? = nil, openImmediately: Bool = false) {
        self.url = url
        self.title = title
        self.openImmediately = openImmediately
    }
}

public struct ClipboardSetMessage: Codable, Equatable, Sendable {
    public let contentId: String
    public let text: String
    public let origin: String
    public let tsMs: Int64

    public init(
        contentId: String,
        text: String,
        origin: String,
        tsMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.contentId = contentId
        self.text = text
        self.origin = origin
        self.tsMs = tsMs
    }
}

public struct NotificationActionItem: Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let isReply: Bool

    public init(id: String, label: String, isReply: Bool) {
        self.id = id
        self.label = label
        self.isReply = isReply
    }
}

public struct NotificationPostMessage: Codable, Equatable, Sendable {
    public let key: String
    public let appName: String
    public let packageName: String
    public let title: String
    public let body: String
    public let tsMs: Int64
    public let canReply: Bool
    public let actions: [NotificationActionItem]
}

public struct NotificationDismissMessage: Codable, Equatable, Sendable {
    public let key: String
}

public struct NotificationActionMessage: Codable, Equatable, Sendable {
    public let key: String
    public let actionId: String
    public let replyText: String?

    public init(key: String, actionId: String, replyText: String? = nil) {
        self.key = key
        self.actionId = actionId
        self.replyText = replyText
    }
}

public struct CallStateMessage: Codable, Equatable, Sendable {
    public let state: String
    public let number: String?
    public let displayName: String?
    public let tsMs: Int64
}

public struct CallActionMessage: Codable, Equatable, Sendable {
    public let action: String

    public init(action: String) {
        self.action = action
    }
}
