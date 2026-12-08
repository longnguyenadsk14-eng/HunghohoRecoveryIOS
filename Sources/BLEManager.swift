import Foundation
import CoreBluetooth
import Combine

struct NearbyRecoveryDevice: Identifiable, Equatable {
    let id: String
    var name: String
    var rssi: Int
    var isRecoveryAdv: Bool
    var isGattRecommended: Bool
    var hasHAPService: Bool
    var isAppleManufacturer: Bool
    var mfHex: String
    var identity: String
    var lastSeen: Date

    var isRecoveryCandidate: Bool {
        isRecoveryAdv || isGattRecommended
    }

    var shortID: String {
        String(id.prefix(8))
    }

    var displayTitle: String {
        if !identity.isEmpty { return identity }
        if !name.isEmpty { return name }
        return isRecoveryAdv ? "Thiết bị Nearby Recovery" : "Thiết bị BLE"
    }
}

final class BLEManager: NSObject, ObservableObject {

    @Published var devices: [NearbyRecoveryDevice] = []
    @Published var selectedID: String? = nil
    @Published var logText: String = ""
    @Published var statusText: String = "Sẵn sàng"
    @Published var bluetoothStateText: String = "Đang khởi tạo"

    @Published var isScanning: Bool = false
    @Published var showAllDevices: Bool = false
    @Published var isSweeping: Bool = false
    @Published var isIdentifying: Bool = false

    /* Two-stage SetupKit session state */
    @Published var engineStage: HHRecoveryStage = .idle
    @Published var awaitingPairingCode: Bool = false
    @Published var readyForErase: Bool = false
    @Published var readySecondsRemaining: Int = 0
    @Published var validatedConfig: [String: String] = [:]
    @Published var lastSessionResult: String = ""
    @Published var lastSessionSucceeded: Bool? = nil

    var isEngineBusy: Bool { engine.isBusy }
    var isAnyActivityRunning: Bool { isScanning || isSweeping || isIdentifying || engine.isBusy }

    var selectedDevice: NearbyRecoveryDevice? {
        guard let id = selectedID else { return nil }
        return devices.first { $0.id == id }
    }

    private let engine = HHRecoveryEngine()
    private var central: CBCentralManager!
    private var peripherals: [String: CBPeripheral] = [:]

    /* Scan / GATT inspection tracking */
    private var pendingScanAfterPowerOn: Bool = false
    private var timeoutWorkItem: DispatchWorkItem?
    private var sweepReadFallbackItem: DispatchWorkItem?
    private var pendingServicesCount: Int = 0
    private var pendingReadCharsCount: Int = 0
    private var discoveredServiceUUIDs: [String] = []

    /* Auto-Find GATT scoring state */
    private var sweepQueue: [String] = []
    private var sweepCurrentID: String? = nil
    private var sweepFinishedIDs: Set<String> = []
    private var sweepScores: [String: Int] = [:]
    private var sweepDeviceInfo: [String: [String: String]] = [:]
    private var sweepHasHAP: [String: Bool] = [:]
    private var sweepRSSI: [String: Int] = [:]

    private let logFileURL: URL?
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        if let docs {
            let logsDir = docs.appendingPathComponent("Logs", isDirectory: true)
            try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
            let stampFmt = DateFormatter()
            stampFmt.dateFormat = "yyyyMMdd_HHmmss"
            let fileName = "HunghohoRecovery_\(stampFmt.string(from: Date())).log"
            logFileURL = logsDir.appendingPathComponent(fileName)
        } else {
            logFileURL = nil
        }

        super.init()

        configureEngineCallbacks()
        central = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: true]
        )

        if let err = HHRecoveryEngine.runOfflineSelfTests() {
            appendLog("⚠ Tự kiểm tra offline phát hiện lỗi: \(err)")
        } else {
            appendLog("Hunghoho Recovery iOS sẵn sàng. Ghép đôi (6 số) và Xóa (gõ XOA) là hai bước tách biệt.")
        }
    }

    // MARK: - Logging

    func appendLog(_ message: String) {
        let line = "[\(timeFormatter.string(from: Date()))] \(message)\n"
        logText += line
        if logText.count > 70_000 {
            logText = String(logText.suffix(55_000))
        }
        guard let url = logFileURL, let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }

    func clearLog() {
        logText = ""
    }

    // MARK: - Engine Wiring

    private func configureEngineCallbacks() {
        engine.onLog = { [weak self] line in
            self?.appendLog(line)
        }

        engine.onStageChanged = { [weak self] stage, text in
            guard let self else { return }
            self.engineStage = stage
            self.statusText = text
            if stage != .awaitingCode {
                self.awaitingPairingCode = false
            }
            if stage != .readyForErase {
                self.readyForErase = false
                if stage != .sendingErase && stage != .awaitingDeviceStatus {
                    self.readySecondsRemaining = 0
                }
            }
        }

        engine.onPairingPrompt = { [weak self] _, _ in
            guard let self else { return }
            self.awaitingPairingCode = true
        }

        engine.onReadyForErase = { [weak self] summary, seconds in
            guard let self else { return }
            var formatted: [String: String] = [:]
            for (k, v) in summary {
                if let num = v as? NSNumber, CFGetTypeID(num as CFTypeRef) == CFBooleanGetTypeID() {
                    formatted[k] = num.boolValue ? "true" : "false"
                } else {
                    formatted[k] = "\(v)"
                }
            }
            self.validatedConfig = formatted
            self.readyForErase = true
            self.readySecondsRemaining = seconds
        }

        engine.onReadyCountdown = { [weak self] seconds in
            self?.readySecondsRemaining = seconds
        }

        engine.onFinished = { [weak self] success, summary in
            guard let self else { return }
            self.awaitingPairingCode = false
            self.readyForErase = false
            self.readySecondsRemaining = 0
            self.lastSessionResult = summary
            self.lastSessionSucceeded = success
        }
    }

    // MARK: - Scanning

    func startScan(allDevices: Bool) {
        guard !engine.isBusy else {
            appendLog("Đang có phiên ghép đôi/xóa hoạt động — hãy dừng phiên trước khi quét lại.")
            return
        }
        stopGattAndScanOnly(silent: true)

        showAllDevices = allDevices
        devices.removeAll()
        peripherals.removeAll()
        selectedID = nil
        validatedConfig = [:]
        lastSessionResult = ""
        lastSessionSucceeded = nil

        if central.state == .poweredOn {
            beginCentralScan()
        } else {
            pendingScanAfterPowerOn = true
            statusText = "Chờ Bluetooth"
            appendLog("Bluetooth chưa sẵn sàng (\(bluetoothStateText)). Bật Bluetooth & cấp quyền cho ứng dụng.")
        }
    }

    private func beginCentralScan() {
        isScanning = true
        statusText = showAllDevices ? "Đang quét tất cả BLE" : "Đang quét Recovery"
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
        appendLog(showAllDevices
                  ? "Bắt đầu quét tất cả thiết bị BLE (dùng khi iOS ẩn trường 0x0F). Chưa kết nối hay gửi lệnh."
                  : "Bắt đầu quét Nearby Recovery (Apple 0x004C · TLV 0x0F · action 0x25). Chưa kết nối hay gửi lệnh.")
    }

    // MARK: - GATT Auto-Find (when iOS redacts 0x0F Continuity advertisements)

    func autoFindRecoveryDevice() {
        guard !engine.isBusy else {
            appendLog("Đang có phiên SetupKit hoạt động — dừng phiên trước khi tự tìm GATT.")
            return
        }
        if isSweeping || isIdentifying {
            appendLog("Đang chạy nhận diện GATT — bấm Dừng trước nếu muốn chạy lại.")
            return
        }
        if central.isScanning {
            central.stopScan()
            isScanning = false
        }

        let candidates = devices
            .filter { dev in
                let lower = dev.name.lowercased()
                let isExcluded = lower.contains("mac") || lower.contains("airpods") || lower.contains("watch")
                return dev.rssi >= -75 && !isExcluded
            }
            .sorted { $0.rssi > $1.rssi }

        guard !candidates.isEmpty else {
            appendLog("Chưa có thiết bị ứng viên gần (RSSI ≥ -75 dBm). Hãy bấm 'Quét tất cả' trước rồi đưa 2 máy sát nhau.")
            return
        }

        sweepQueue = candidates.map { $0.id }
        sweepFinishedIDs.removeAll()
        sweepScores.removeAll()
        sweepDeviceInfo.removeAll()
        sweepHasHAP.removeAll()
        sweepRSSI.removeAll()
        for c in candidates { sweepRSSI[c.id] = c.rssi }

        isSweeping = true
        statusText = "Đang tự tìm GATT"
        appendLog("Tự tìm GATT (chỉ đọc, không ghép đôi): kiểm tra \(sweepQueue.count) thiết bị gần nhất…")
        advanceSweep()
    }

    private func advanceSweep() {
        guard isSweeping else { return }
        timeoutWorkItem?.cancel()
        sweepReadFallbackItem?.cancel()
        sweepCurrentID = nil

        guard !sweepQueue.isEmpty else {
            isSweeping = false
            isIdentifying = false
            finalizeSweepSelection()
            return
        }

        let nextID = sweepQueue.removeFirst()
        guard let peripheral = peripherals[nextID] else {
            advanceSweep()
            return
        }

        sweepCurrentID = nextID
        isIdentifying = true
        pendingServicesCount = 0
        pendingReadCharsCount = 0
        discoveredServiceUUIDs = []
        statusText = "Đang dò \(String(nextID.prefix(8)))…"
        appendLog("  Dò \(String(nextID.prefix(8)))… (RSSI \(sweepRSSI[nextID] ?? 0) dBm)")
        central.connect(peripheral, options: nil)

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.isSweeping, self.sweepCurrentID == nextID else { return }
            self.appendLog("  \(String(nextID.prefix(8))) quá thời gian kết nối (5s), bỏ qua.")
            self.sweepCurrentID = nil
            self.central.cancelPeripheralConnection(peripheral)
            self.advanceSweep()
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0, execute: timeout)
    }

    private func finishSweepDevice(_ peripheral: CBPeripheral) {
        let sid = peripheral.identifier.uuidString
        guard isSweeping, sweepCurrentID == sid, !sweepFinishedIDs.contains(sid) else { return }
        sweepFinishedIDs.insert(sid)

        sweepReadFallbackItem?.cancel()
        timeoutWorkItem?.cancel()

        let info = sweepDeviceInfo[sid] ?? [:]
        var score = sweepScores[sid] ?? 0
        var reasons: [String] = []

        if let mfr = info["2A29"], !mfr.isEmpty {
            reasons.append("Hãng=\(mfr)")
            if mfr.lowercased().contains("apple") {
                score += 60
            }
        }
        if let model = info["2A24"], !model.isEmpty {
            reasons.append("Model=\(model)")
            let lowerModel = model.lowercased()
            if lowerModel.contains("mac") {
                score -= 60
            } else if lowerModel.contains("iphone") || lowerModel.contains("ipad") {
                score += 20
            } else {
                score += 12
            }
        }
        if let sn = info["2A25"], !sn.isEmpty {
            score += 5
        }
        let rssi = sweepRSSI[sid] ?? -100
        if rssi >= -60 { score += 5 } else if rssi >= -75 { score += 2 }

        sweepScores[sid] = score
        appendLog("  → \(String(sid.prefix(8))): \(score) điểm"
                  + (reasons.isEmpty ? "" : " (\(reasons.joined(separator: ", ")))"))

        if let idx = devices.firstIndex(where: { $0.id == sid }) {
            let identityStr = [info["2A29"], info["2A24"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
            if !identityStr.isEmpty { devices[idx].identity = identityStr }
            if sweepHasHAP[sid] == true { devices[idx].hasHAPService = true }
        }

        /* Strong Apple iPhone/iPad + HAP match -> stop sweeping early */
        if score >= 90 {
            appendLog("  ★ Phát hiện ứng viên điểm rất cao, dừng quét các máy còn lại.")
            sweepQueue.removeAll()
        }

        central.cancelPeripheralConnection(peripheral)
    }

    private func finalizeSweepSelection() {
        func deviceMeta(_ id: String) -> (mfr: String, model: String) {
            (sweepDeviceInfo[id]?["2A29"] ?? "", sweepDeviceInfo[id]?["2A24"] ?? "")
        }

        let ranked = sweepScores.filter { $0.value >= 20 }.sorted { $0.value > $1.value }
        let qualified = ranked.filter { id, _ in
            let meta = deviceMeta(id)
            return meta.mfr.lowercased().contains("apple")
                && !meta.model.isEmpty
                && !meta.model.lowercased().contains("mac")
        }

        if !ranked.isEmpty {
            appendLog("—— Kết quả chấm điểm GATT (Top 3) ——")
            for (id, sc) in ranked.prefix(3) {
                let meta = deviceMeta(id)
                let ok = meta.mfr.lowercased().contains("apple") && !meta.model.isEmpty && !meta.model.lowercased().contains("mac")
                appendLog("  \(String(id.prefix(8))) · \(sc)đ · \(meta.mfr.isEmpty ? "?" : meta.mfr) / \(meta.model.isEmpty ? "?" : meta.model) \(ok ? "✓" : "✗")")
            }
        }

        guard let best = qualified.first else {
            statusText = "Không tìm thấy máy đích"
            appendLog("Tự tìm GATT kết thúc: chưa thấy máy Apple iPhone/iPad phù hợp.")
            appendLog("Mẹo: Rút cáp USB khỏi máy cần xóa để hiện màn hình hoạt ảnh 'Đưa lại gần iPhone/iPad khác', đặt sát nhau rồi bấm Quét tất cả -> Tự tìm GATT.")
            return
        }

        selectedID = best.key
        statusText = "Đã chọn ứng viên"
        if let idx = devices.firstIndex(where: { $0.id == best.key }) {
            let meta = deviceMeta(best.key)
            devices[idx].isGattRecommended = true
            devices[idx].identity = [meta.mfr, meta.model].filter { !$0.isEmpty }.joined(separator: " / ")
            sortDevices()
        }
        let meta = deviceMeta(best.key)
        appendLog("★ Đề xuất: \(String(best.key.prefix(8))) (\(best.value)đ — \(meta.mfr) / \(meta.model)). Kiểm tra kỹ trước khi bấm GHÉP ĐÔI.")
    }

    // MARK: - Single Device GATT Identify

    func identifySelectedDevice() {
        guard !engine.isBusy else {
            appendLog("Đang có phiên SetupKit hoạt động — dừng phiên trước khi nhận diện GATT.")
            return
        }
        guard let id = selectedID, let peripheral = peripherals[id] else {
            appendLog("Hãy chọn 1 thiết bị trong danh sách trước khi bấm Nhận diện.")
            return
        }
        stopGattAndScanOnly(silent: true)

        isIdentifying = true
        pendingServicesCount = 0
        pendingReadCharsCount = 0
        discoveredServiceUUIDs = []
        statusText = "Đang nhận diện GATT"
        appendLog("Nhận diện GATT \(id) (chỉ đọc Device Info 180A & kiểm tra HAP, không ghép đôi)…")
        central.connect(peripheral, options: nil)

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.isIdentifying else { return }
            self.appendLog("Nhận diện GATT quá thời gian (15s), đã ngắt kết nối.")
            self.isIdentifying = false
            self.statusText = "Hết thời gian"
            self.central.cancelPeripheralConnection(peripheral)
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: timeout)
    }

    // MARK: - Two-Stage Pairing & Erase Actions

    func runDryRunSelfCheck() {
        guard !engine.isBusy else {
            appendLog("Đang có phiên hoạt động; dừng trước khi tự kiểm tra.")
            return
        }
        let targetUUID = selectedID ?? "00000000-0000-0000-0000-000000000000"
        appendLog("Chạy tự kiểm tra SetupKit (không kết nối Bluetooth)…")
        engine.startDryRunSelfCheck(forUUID: targetUUID)
    }

    func startPairingSelectedDevice() {
        guard central.state == .poweredOn else {
            appendLog("Bluetooth chưa bật hoặc chưa được cấp quyền. Không thể ghép đôi.")
            return
        }
        guard let id = selectedID else {
            appendLog("Hãy chọn chính xác thiết bị cần khôi phục trong danh sách trước.")
            return
        }
        guard !engine.isBusy else {
            appendLog("Đang có phiên ghép đôi hoạt động. Bấm Dừng / Ngắt trước nếu muốn bắt đầu lại.")
            return
        }

        let hadOpenGATT = peripherals.values.contains { $0.state == .connected || $0.state == .connecting }
        stopGattAndScanOnly(silent: true)

        validatedConfig = [:]
        lastSessionResult = ""
        lastSessionSucceeded = nil

        if hadOpenGATT {
            appendLog("Đang đóng kết nối GATT tạm trước khi bàn giao Bluetooth cho SetupKit…")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.appendLog("Bắt đầu GIAI ĐOẠN 1 (Ghép đôi 6 số) với UUID \(id)…")
                self.engine.startPairing(forUUID: id)
            }
        } else {
            appendLog("Bắt đầu GIAI ĐOẠN 1 (Ghép đôi 6 số) với UUID \(id)…")
            engine.startPairing(forUUID: id)
        }
    }

    func submitPairingCode(_ code: String) {
        awaitingPairingCode = false
        engine.submitPairingCode(code)
    }

    @discardableResult
    func confirmAndSendErase(confirmationText: String) -> Bool {
        guard central.state == .poweredOn else {
            appendLog("Bluetooth không sẵn sàng; hủy gửi lệnh xóa.")
            return false
        }
        return engine.authorizeAndSendErase(withConfirmation: confirmationText)
    }

    func stopAll() {
        let engineWasBusy = engine.isBusy
        stopGattAndScanOnly(silent: true)
        if engineWasBusy {
            engine.cancel(withReason: nil)
        } else {
            statusText = "Đã dừng"
            appendLog("Đã dừng quét và ngắt kết nối.")
        }
    }

    private func stopGattAndScanOnly(silent: Bool) {
        pendingScanAfterPowerOn = false
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        sweepReadFallbackItem?.cancel()
        sweepReadFallbackItem = nil

        if central.isScanning {
            central.stopScan()
        }
        isScanning = false
        isSweeping = false
        isIdentifying = false
        sweepQueue.removeAll()
        sweepCurrentID = nil
        sweepFinishedIDs.removeAll()

        for p in peripherals.values where p.state != .disconnected {
            central.cancelPeripheralConnection(p)
        }
        if !silent {
            statusText = "Đã dừng"
        }
    }

    // MARK: - Helpers

    private func sortDevices() {
        devices.sort { lhs, rhs in
            if lhs.isRecoveryCandidate != rhs.isRecoveryCandidate {
                return lhs.isRecoveryCandidate && !rhs.isRecoveryCandidate
            }
            if lhs.isAppleManufacturer != rhs.isAppleManufacturer {
                return lhs.isAppleManufacturer && !rhs.isAppleManufacturer
            }
            return lhs.rssi > rhs.rssi
        }
    }

    private func parseManufacturerData(_ data: Data) -> (isApple: Bool, isRecovery: Bool, hex: String) {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        guard !data.isEmpty else { return (false, false, "") }
        var info = HHRecoveryAdvertisementInfo()
        let matched = data.withUnsafeBytes { rawBuf -> Bool in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            return HHParseRecoveryAdvertisement(ptr, data.count, &info)
        }
        return (info.isAppleManufacturer, matched, hex)
    }

    private func parseServiceData(_ serviceData: [CBUUID: Data]) -> (isRecovery: Bool, hex: String) {
        var matched = false
        var hexParts: [String] = []
        for (_, data) in serviceData {
            hexParts.append(data.map { String(format: "%02x", $0) }.joined())
            if !matched && !data.isEmpty {
                var info = HHRecoveryAdvertisementInfo()
                let ok = data.withUnsafeBytes { rawBuf -> Bool in
                    guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
                    return HHParseRecoveryServiceData(ptr, data.count, &info)
                }
                if ok { matched = true }
            }
        }
        return (matched, hexParts.joined(separator: ";"))
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            bluetoothStateText = "Bluetooth đang bật"
        case .poweredOff:
            bluetoothStateText = "Bluetooth đang tắt"
        case .unauthorized:
            bluetoothStateText = "Chưa cấp quyền Bluetooth"
        case .unsupported:
            bluetoothStateText = "Thiết bị không hỗ trợ BLE"
        case .resetting:
            bluetoothStateText = "Bluetooth đang khởi động lại"
        default:
            bluetoothStateText = "Trạng thái Bluetooth (\(central.state.rawValue))"
        }
        appendLog("Bluetooth: \(bluetoothStateText)")

        if central.state == .poweredOn {
            if pendingScanAfterPowerOn {
                pendingScanAfterPowerOn = false
                beginCentralScan()
            }
        } else {
            if isScanning || isSweeping || isIdentifying {
                stopGattAndScanOnly(silent: true)
            }
            if engine.isBusy {
                engine.cancel(withReason: "Phiên bị ngắt vì trạng thái Bluetooth thay đổi (\(bluetoothStateText)).")
            }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        /* Ignore invalid CoreBluetooth RSSI placeholder 127 */
        let rssiVal = RSSI.intValue == 127 ? -100 : RSSI.intValue
        let id = peripheral.identifier.uuidString
        peripherals[id] = peripheral

        let mfData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let sdDict = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""

        var isApple = false
        var isRecAdv = false
        var hex = ""

        if let mfData {
            let parsed = parseManufacturerData(mfData)
            isApple = parsed.isApple
            isRecAdv = parsed.isRecovery
            hex = parsed.hex
        }
        if !isRecAdv, let sdDict {
            let sdParsed = parseServiceData(sdDict)
            if sdParsed.isRecovery {
                isRecAdv = true
                if hex.isEmpty { hex = sdParsed.hex }
            }
        }

        if !showAllDevices && !isRecAdv { return }

        let now = Date()
        if let idx = devices.firstIndex(where: { $0.id == id }) {
            /* Preserve prior GATT identity & confirmed flags across duplicate packets! */
            devices[idx].rssi = rssiVal
            devices[idx].lastSeen = now
            if !localName.isEmpty { devices[idx].name = localName }
            if isApple { devices[idx].isAppleManufacturer = true }
            if isRecAdv { devices[idx].isRecoveryAdv = true }
            if !hex.isEmpty { devices[idx].mfHex = hex }
        } else {
            let item = NearbyRecoveryDevice(
                id: id,
                name: localName,
                rssi: rssiVal,
                isRecoveryAdv: isRecAdv,
                isGattRecommended: false,
                hasHAPService: false,
                isAppleManufacturer: isApple,
                mfHex: hex,
                identity: "",
                lastSeen: now
            )
            devices.append(item)
            sortDevices()

            let tag = isRecAdv ? "RECOVERY 0x25" : (isApple ? "Apple BLE" : "BLE")
            appendLog("Tìm thấy \(item.shortID) [\(tag)] RSSI=\(rssiVal) dBm"
                      + (localName.isEmpty ? "" : " name=\(localName)")
                      + (hex.isEmpty ? "" : " mf=\(hex.prefix(24))"))
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        let sid = peripheral.identifier.uuidString
        if isSweeping && sweepCurrentID != sid {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        timeoutWorkItem?.cancel()
        appendLog("Kết nối GATT thất bại (\(String(peripheral.identifier.uuidString.prefix(8)))): \(error?.localizedDescription ?? "-")")
        if isSweeping {
            sweepCurrentID = nil
            advanceSweep()
            return
        }
        isIdentifying = false
        statusText = "Lỗi kết nối GATT"
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        if isSweeping {
            sweepReadFallbackItem?.cancel()
            sweepCurrentID = nil
            advanceSweep()
            return
        }
        if isIdentifying {
            timeoutWorkItem?.cancel()
            isIdentifying = false
            statusText = "Đã xong nhận diện"
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            appendLog("Lỗi đọc dịch vụ GATT: \(error.localizedDescription)")
        }
        let services = peripheral.services ?? []
        let sid = peripheral.identifier.uuidString
        let uuids = services.map { $0.uuid.uuidString.uppercased() }

        let hasHAP = uuids.contains { $0.hasPrefix("D0611E78") }
        let hasPairData = uuids.contains { $0.hasPrefix("8667556C") }
        let hasDevInfo = uuids.contains { $0.hasPrefix("180A") }

        if isSweeping {
            guard sweepCurrentID == sid else { return }
            var score = 0
            var marks: [String] = []
            if hasHAP { score += 25; marks.append("HAP") }
            if hasPairData { score += 10; marks.append("PairData") }
            if hasDevInfo { score += 5; marks.append("180A") }
            sweepHasHAP[sid] = hasHAP
            sweepScores[sid] = (sweepScores[sid] ?? 0) + score

            if marks.isEmpty {
                appendLog("  \(String(sid.prefix(8))): không có dịch vụ Apple/180A, bỏ qua.")
                central.cancelPeripheralConnection(peripheral)
                return
            }
            appendLog("  \(String(sid.prefix(8))): có \(marks.joined(separator: ", "))")

            if let infoService = services.first(where: { $0.uuid.uuidString.uppercased().hasPrefix("180A") }) {
                pendingServicesCount = 1
                pendingReadCharsCount = 0
                peripheral.discoverCharacteristics(nil, for: infoService)

                let fallback = DispatchWorkItem { [weak self] in
                    self?.finishSweepDevice(peripheral)
                }
                sweepReadFallbackItem = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: fallback)
                return
            }

            finishSweepDevice(peripheral)
            return
        }

        /* Single-device Identify mode */
        discoveredServiceUUIDs = uuids
        pendingServicesCount = services.count
        pendingReadCharsCount = 0

        if let idx = devices.firstIndex(where: { $0.id == sid }), hasHAP {
            devices[idx].hasHAPService = true
        }

        if services.isEmpty {
            finishSingleIdentify(peripheral)
            return
        }

        appendLog("  Phát hiện \(services.count) dịch vụ GATT (HAP=\(hasHAP ? "CÓ" : "KHÔNG"), 180A=\(hasDevInfo ? "CÓ" : "KHÔNG"))")
        for s in services {
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        let chars = service.characteristics ?? []
        let isDevInfo = service.uuid.uuidString.uppercased().hasPrefix("180A")

        if isDevInfo {
            let readable = chars.filter { $0.properties.contains(.read) }
            pendingReadCharsCount += readable.count
            for c in readable {
                peripheral.readValue(for: c)
            }
        }

        if pendingServicesCount > 0 { pendingServicesCount -= 1 }

        if isSweeping {
            if pendingServicesCount == 0 && pendingReadCharsCount == 0 {
                finishSweepDevice(peripheral)
            }
        } else if isIdentifying {
            if pendingServicesCount == 0 && pendingReadCharsCount == 0 {
                finishSingleIdentify(peripheral)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let uuidKey = characteristic.uuid.uuidString.uppercased()
        let sid = peripheral.identifier.uuidString
        let valueText = characteristic.value.flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines)) ?? ""

        if !valueText.isEmpty {
            var info = sweepDeviceInfo[sid] ?? [:]
            info[uuidKey] = valueText
            sweepDeviceInfo[sid] = info

            if !isSweeping {
                let label: String
                switch uuidKey {
                case "2A29": label = "Hãng sản xuất"
                case "2A24": label = "Mã máy (Model)"
                case "2A25": label = "Số sê-ri"
                case "2A26": label = "Firmware"
                case "2A27": label = "Phần cứng"
                default: label = uuidKey
                }
                appendLog("  · \(label): \(valueText)")
            }

            if let idx = devices.firstIndex(where: { $0.id == sid }) {
                let meta = sweepDeviceInfo[sid] ?? [:]
                let idText = [meta["2A29"], meta["2A24"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / ")
                if !idText.isEmpty { devices[idx].identity = idText }
            }
        }

        if pendingReadCharsCount > 0 { pendingReadCharsCount -= 1 }

        if isSweeping {
            if pendingServicesCount == 0 && pendingReadCharsCount == 0 {
                finishSweepDevice(peripheral)
            }
        } else if isIdentifying {
            if pendingServicesCount == 0 && pendingReadCharsCount == 0 {
                finishSingleIdentify(peripheral)
            }
        }
    }

    private func finishSingleIdentify(_ peripheral: CBPeripheral) {
        timeoutWorkItem?.cancel()
        let hasHAP = discoveredServiceUUIDs.contains { $0.hasPrefix("D0611E78") }
        let sid = peripheral.identifier.uuidString
        let meta = sweepDeviceInfo[sid] ?? [:]
        let isAppleMobile = (meta["2A29"] ?? "").lowercased().contains("apple")
            && !(meta["2A24"] ?? "").lowercased().contains("mac")

        if hasHAP && isAppleMobile {
            appendLog("✓ Đánh giá: Có dịch vụ HAP + hãng Apple (\(meta["2A24"] ?? "?")) — rất phù hợp là máy đích Nearby Recovery.")
            if let idx = devices.firstIndex(where: { $0.id == sid }) {
                devices[idx].isGattRecommended = true
                sortDevices()
            }
        } else if hasHAP {
            appendLog("· Đánh giá: Có dịch vụ HAP (chưa đọc rõ model iPhone/iPad).")
        } else {
            appendLog("✗ Đánh giá: Không thấy dịch vụ HAP — ít khả năng là thiết bị đang ở Nearby Recovery.")
        }

        isIdentifying = false
        statusText = "Đã xong nhận diện"
        central.cancelPeripheralConnection(peripheral)
    }
}
