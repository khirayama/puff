import CloudKit
import Foundation

/// iCloud（CloudKit のプライベート DB）上に「最新のクリップボード」1 レコードだけを置く。
/// 同じ Apple Account の Mac 同士でだけ読み書きでき、中身は暗号化フィールド／アセットとして保存される。
@MainActor
final class CloudStore {
    struct Meta {
        let deviceID: String
        let deviceName: String
        let hash: String
        let preview: String
        let copiedAt: Date
    }

    enum StoreError: LocalizedError {
        case noAccount(CKAccountStatus)
        case missingPayload

        var errorDescription: String? {
            switch self {
            case .noAccount(let status):
                switch status {
                case .noAccount: return "iCloud にサインインしていません"
                case .restricted: return "iCloud の利用が制限されています"
                case .temporarilyUnavailable: return "iCloud が一時的に利用できません"
                default: return "iCloud の状態を確認できません"
                }
            case .missingPayload: return "クリップボードのデータが見つかりません"
            }
        }
    }

    static let subscriptionID = "clipboard-changes"

    private let container: CKContainer
    private var database: CKDatabase { container.privateCloudDatabase }
    private let zoneID = CKRecordZone.ID(zoneName: "Clipboard", ownerName: CKCurrentUserDefaultName)
    private var recordID: CKRecord.ID { CKRecord.ID(recordName: "latest", zoneID: zoneID) }
    private var isPrepared = false

    private enum Key {
        static let deviceID = "deviceID"
        static let deviceName = "deviceName"
        static let hash = "hash"
        static let preview = "preview"
        static let copiedAt = "copiedAt"
        static let payload = "payload"
    }

    init() {
        let identifier = Bundle.main.object(forInfoDictionaryKey: "PuffCloudContainer") as? String
        container = identifier.map { CKContainer(identifier: $0) } ?? CKContainer.default()
    }

    func invalidate() { isPrepared = false }

    /// ゾーンとプッシュ通知用サブスクリプションを用意する（何度呼んでも安全）。
    func prepare() async throws {
        if isPrepared { return }
        let status = try await container.accountStatus()
        log.info("iCloud account status: \(status.rawValue, privacy: .public) (0 couldNotDetermine, 1 available, 2 restricted, 3 noAccount, 4 temporarilyUnavailable)")
        guard status == .available else { throw StoreError.noAccount(status) }

        _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: [])

        let subscription = CKDatabaseSubscription(subscriptionID: Self.subscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        _ = try await database.modifySubscriptions(saving: [subscription], deleting: [])

        isPrepared = true
    }

    func upload(_ payload: ClipPayload, hash: String, deviceID: String, deviceName: String) async throws {
        try await prepare()

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("puff-\(UUID().uuidString).plist")
        try payload.encoded().write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let record = CKRecord(recordType: "Clip", recordID: recordID)
        record[Key.deviceID] = deviceID
        record[Key.copiedAt] = Date()
        record.encryptedValues[Key.deviceName] = deviceName
        record.encryptedValues[Key.hash] = hash
        record.encryptedValues[Key.preview] = payload.preview
        record[Key.payload] = CKAsset(fileURL: fileURL)

        try await withZoneRetry {
            let (results, _) = try await self.database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .allKeys, atomically: true)
            _ = try results[self.recordID]?.get()
        }
    }

    /// 小さいメタデータだけ取得する（ペイロードはダウンロードしない）。
    func fetchMeta() async throws -> Meta? {
        try await prepare()
        let keys = [Key.deviceID, Key.deviceName, Key.hash, Key.preview, Key.copiedAt]
        guard let record = try await fetchRecord(desiredKeys: keys) else { return nil }
        return Meta(
            deviceID: record[Key.deviceID] as? String ?? "",
            deviceName: record.encryptedValues[Key.deviceName] as? String ?? "?",
            hash: record.encryptedValues[Key.hash] as? String ?? "",
            preview: record.encryptedValues[Key.preview] as? String ?? "",
            copiedAt: record[Key.copiedAt] as? Date ?? .distantPast)
    }

    func fetchPayload() async throws -> (Meta, ClipPayload)? {
        try await prepare()
        guard let record = try await fetchRecord(desiredKeys: nil) else { return nil }
        guard let asset = record[Key.payload] as? CKAsset, let url = asset.fileURL else {
            throw StoreError.missingPayload
        }
        let payload = try ClipPayload.decode(Data(contentsOf: url))
        let meta = Meta(
            deviceID: record[Key.deviceID] as? String ?? "",
            deviceName: record.encryptedValues[Key.deviceName] as? String ?? "?",
            hash: record.encryptedValues[Key.hash] as? String ?? "",
            preview: record.encryptedValues[Key.preview] as? String ?? "",
            copiedAt: record[Key.copiedAt] as? Date ?? .distantPast)
        return (meta, payload)
    }

    private func fetchRecord(desiredKeys: [CKRecord.FieldKey]?) async throws -> CKRecord? {
        do {
            return try await withZoneRetry {
                let results = try await self.database.records(for: [self.recordID], desiredKeys: desiredKeys)
                return try results[self.recordID]?.get()
            }
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }

    /// ゾーンが（別の Mac でのリセット等で）消えていたら作り直して 1 回だけ再試行する。
    private func withZoneRetry<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            isPrepared = false
            try await prepare()
            return try await body()
        }
    }
}
