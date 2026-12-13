import AppKit
import CloudKit

/// クリップボードの監視と iCloud との送受信をまとめる。
@MainActor
final class SyncEngine {
    enum Status: Equatable {
        case idle
        case syncing
        case paused
        case error(String)
    }

    struct Event {
        let preview: String
        let date: Date
        let deviceName: String?
    }

    var onStateChange: (() -> Void)?
    var onReceive: (() -> Void)?

    private(set) var status: Status = .idle { didSet { onStateChange?() } }
    private(set) var lastSent: Event? { didSet { onStateChange?() } }
    private(set) var lastReceived: Event? { didSet { onStateChange?() } }

    var autoSync: Bool {
        get { defaults.object(forKey: "autoSync") as? Bool ?? true }
        set {
            defaults.set(newValue, forKey: "autoSync")
            status = newValue ? .idle : .paused
            if newValue { Task { await pull() } }
        }
    }

    /// これを超えるクリップボードは同期しない。
    var maxBytes: Int { defaults.object(forKey: "maxBytes") as? Int ?? 20 * 1024 * 1024 }

    private let defaults = UserDefaults.standard
    private let pasteboard = NSPasteboard.general
    private let store = CloudStore()
    private lazy var deviceID: String = {
        if let id = defaults.string(forKey: "deviceID") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "deviceID")
        return id
    }()
    private let deviceName = Host.current().localizedName ?? "Mac"

    private var lastChangeCount: Int
    /// 最後に送信 or 受信した内容。同じものを往復させないために使う。
    private var lastSyncedHash: String?

    private var watchTimer: Timer?
    private var pollTimer: Timer?

    private var pendingUpload: ClipPayload?
    private var isUploading = false
    private var isPulling = false
    private var needsPullAgain = false
    private var retryAfter: Date?

    init() {
        lastChangeCount = NSPasteboard.general.changeCount
    }

    func start() {
        if !autoSync { status = .paused }

        // 0.5 秒ごとに changeCount だけを見る（中身の読み取りは変化時のみ）。
        watchTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPasteboard() }
        }
        watchTimer?.tolerance = 0.2

        // プッシュが届かなかった場合の保険。
        pollTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.autoSync else { return }
                Task { await self.pull() }
            }
        }
        pollTimer?.tolerance = 10

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.autoSync else { return }
                Task { await self.pull() }
            }
        }
        NotificationCenter.default.addObserver(
            forName: .CKAccountChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.store.invalidate()
                Task { await self.pull() }
            }
        }

        Task { await pull() }
    }

    // MARK: - 送信

    private func checkPasteboard() {
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        guard autoSync else { return }
        enqueueCurrentClipboard(force: false)
    }

    /// 手動送信。自動同期オフでも使える。
    func sendNow() {
        lastChangeCount = pasteboard.changeCount
        enqueueCurrentClipboard(force: true)
    }

    private func enqueueCurrentClipboard(force: Bool) {
        let types = Set((pasteboard.types ?? []).map(\.rawValue))
        if types.contains(ClipPayload.markerType.rawValue), !force { return }

        switch ClipPayload.read(from: pasteboard, maxBytes: maxBytes) {
        case .skipped:
            return
        case .payload(let payload):
            if !force, payload.contentHash == lastSyncedHash { return }
            pendingUpload = payload
            Task { await drainUploads() }
        }
    }

    private func drainUploads() async {
        guard !isUploading else { return }
        isUploading = true
        defer { isUploading = false }

        while let payload = pendingUpload {
            pendingUpload = nil
            if let retryAfter, retryAfter > Date() {
                try? await Task.sleep(for: .seconds(retryAfter.timeIntervalSinceNow))
            }
            let hash = payload.contentHash
            status = .syncing
            do {
                try await store.upload(payload, hash: hash, deviceID: deviceID, deviceName: deviceName)
                lastSyncedHash = hash
                log.info("sent: \(payload.preview, privacy: .private)")
                lastSent = Event(preview: payload.preview, date: Date(), deviceName: nil)
                status = autoSync ? .idle : .paused
            } catch {
                handle(error)
                // ネットワーク系の一時的な失敗は、新しいコピーが無ければ再送を試みる。
                if isTransient(error), pendingUpload == nil {
                    pendingUpload = payload
                    try? await Task.sleep(for: .seconds(retryDelay(for: error)))
                }
            }
        }
    }

    // MARK: - 受信

    /// プッシュ通知・定期ポーリング・スリープ復帰・手動操作から呼ばれる。
    func pull() async {
        if isPulling { needsPullAgain = true; return }
        isPulling = true
        defer { isPulling = false }

        repeat {
            needsPullAgain = false
            await pullOnce()
        } while needsPullAgain
    }

    private func pullOnce() async {
        if let retryAfter, retryAfter > Date() { return }
        do {
            guard let meta = try await store.fetchMeta() else {
                if case .error = status { status = autoSync ? .idle : .paused }
                return
            }
            if case .error = status { status = autoSync ? .idle : .paused }
            guard meta.deviceID != deviceID, meta.hash != lastSyncedHash else { return }

            status = .syncing
            guard let (fullMeta, payload) = try await store.fetchPayload() else { return }
            // ダウンロード中に自分が新しくコピーしていたら、そちらを優先する。
            guard pendingUpload == nil, !isUploading, pasteboard.changeCount == lastChangeCount else {
                status = autoSync ? .idle : .paused
                return
            }
            lastChangeCount = payload.write(to: pasteboard)
            lastSyncedHash = fullMeta.hash
            log.info("received from \(fullMeta.deviceName, privacy: .public)")
            lastReceived = Event(preview: fullMeta.preview, date: fullMeta.copiedAt, deviceName: fullMeta.deviceName)
            status = autoSync ? .idle : .paused
            onReceive?()
        } catch {
            handle(error)
        }
    }

    func handleRemoteNotification(_ userInfo: [String: Any]) {
        guard autoSync,
              let note = CKNotification(fromRemoteNotificationDictionary: userInfo),
              note.subscriptionID == CloudStore.subscriptionID
        else { return }
        Task { await pull() }
    }

    // MARK: - エラー

    private func handle(_ error: Error) {
        if let ck = error as? CKError {
            if let seconds = ck.retryAfterSeconds {
                retryAfter = Date().addingTimeInterval(seconds)
            }
            switch ck.code {
            case .notAuthenticated:
                store.invalidate()
                status = .error("iCloud にサインインしていません")
            case .networkUnavailable, .networkFailure:
                status = .error("オフライン")
            case .quotaExceeded:
                status = .error("iCloud の容量が不足しています")
            case .requestRateLimited, .zoneBusy, .serviceUnavailable:
                status = .error("iCloud が混雑しています。しばらくして再試行します")
            default:
                status = .error(ck.localizedDescription)
            }
        } else {
            status = .error(error.localizedDescription)
        }
        log.error("sync error: \(String(describing: error), privacy: .public)")
    }

    private func isTransient(_ error: Error) -> Bool {
        guard let ck = error as? CKError else { return false }
        return [.networkUnavailable, .networkFailure, .requestRateLimited, .zoneBusy, .serviceUnavailable]
            .contains(ck.code)
    }

    private func retryDelay(for error: Error) -> Double {
        (error as? CKError)?.retryAfterSeconds ?? 10
    }
}
