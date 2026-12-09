import CoreBluetooth
import Foundation

@MainActor
final class ESP32Bluetooth: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let shared = ESP32Bluetooth()

    struct Device: Identifiable, Equatable {
        let id: UUID
        let name: String
    }

    struct UnsupportedDatedList: Error {}
    struct UnsupportedBookmarks: Error {}
    struct UnsupportedDeviceStatus: Error {}
    struct UnsupportedResources: Error {}
    struct UnsupportedRecordingManagement: Error {}

    private let serviceID = CBUUID(string: "78A77E51-10D7-4B23-A71F-26524C555901")
    private let requestID = CBUUID(string: "78A77E51-10D7-4B23-A71F-26524C555902")
    private let outputID = CBUUID(string: "78A77E51-10D7-4B23-A71F-26524C555903")
    private lazy var manager = CBCentralManager(delegate: self, queue: .main)
    private var peripheral: CBPeripheral?
    private var request: CBCharacteristic?
    private var connection: CheckedContinuation<Void, Error>?
    private var deadline = Date.distantPast
    private var watchdog: Task<Void, Never>?
    private var discovery: CheckedContinuation<[Device], Error>?
    private var scanTimer: Task<Void, Never>?
    private var found: [UUID: (Device, CBPeripheral)] = [:]

    private struct Transfer {
        let result: CheckedContinuation<Void, Error>
        let onData: (Data) throws -> Void
        let datedList: Bool
        let command: UInt8?
        var remaining: Int
    }
    private var transfer: Transfer?

    func discover() async throws -> [Device] {
        guard discovery == nil, connection == nil, transfer == nil else { throw AppIssue("蓝牙请求正在处理。") }
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let connectedName = peripheral.flatMap { found[$0.identifier]?.0.name ?? $0.name }
                found.removeAll()
                discovery = continuation
                if let peripheral, peripheral.state == .connected {
                    remember(peripheral, name: connectedName)
                }
                scanTimer = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                    guard let self else { return }
                    switch self.manager.state {
                    case .poweredOn:
                        self.finishDiscovery(.success(self.found.values.map(\.0).sorted { $0.name < $1.name }))
                    default:
                        self.finishDiscovery(.failure(AppIssue("蓝牙尚未就绪，请稍后重试。")))
                    }
                }
                updateState(manager)
            }
        } onCancel: {
            Task { @MainActor in self.finishDiscovery(.failure(CancellationError())) }
        }
    }

    private func finishDiscovery(_ result: Result<[Device], Error>) {
        guard let pending = discovery else { return }
        discovery = nil
        scanTimer?.cancel()
        scanTimer = nil
        manager.stopScan()
        pending.resume(with: result)
    }

    private func remember(_ peripheral: CBPeripheral, name: String?) {
        guard let name, name.range(of: "^Luyin-[0-9A-F]{4}$", options: .regularExpression) != nil else { return }
        found[peripheral.identifier] = (Device(id: peripheral.identifier, name: name), peripheral)
    }

    func writeLimit(for device: Device) async throws -> Int {
        try await connect(to: device)
        guard let peripheral else { throw AppIssue("请先连接录音卡。") }
        // Use one ATT write, even when Core Bluetooth could split a long write.
        return peripheral.maximumWriteValueLength(for: .withoutResponse)
    }

    func receive(_ bytes: Data, from device: Device, limit: Int, datedList: Bool = false, timeout: TimeInterval = 75,
                 onData: @escaping (Data) throws -> Void) async throws {
        try await connect(to: device)
        try Task.checkCancellation()
        guard let peripheral, let request, transfer == nil else { throw AppIssue("上一条蓝牙请求仍在处理。") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer = Transfer(result: continuation, onData: onData, datedList: datedList,
                                    command: bytes.first, remaining: limit)
                startWatchdog(seconds: timeout)
                peripheral.writeValue(bytes, for: request, type: .withResponse)
            }
        } onCancel: {
            Task { @MainActor in self.disconnect(CancellationError()) }
        }
    }

    private func connect(to device: Device) async throws {
        guard discovery == nil, connection == nil, transfer == nil else { throw AppIssue("蓝牙请求正在处理。") }
        if peripheral?.identifier == device.id, peripheral?.state == .connected, request != nil { return }
        try Task.checkCancellation()
        guard let target = found[device.id]?.1 else { throw AppIssue("请重新搜索并选择录音卡。") }
        disconnect(CancellationError())
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection = continuation
                peripheral = target
                startWatchdog(seconds: 20)
                updateState(manager)
            }
        } onCancel: {
            Task { @MainActor in self.disconnect(CancellationError()) }
        }
    }

    private func startWatchdog(seconds: TimeInterval) {
        deadline = Date().addingTimeInterval(seconds)
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self else { return }
                if Date() >= self.deadline {
                    self.disconnect(AppIssue("蓝牙连接超时。请靠近录音卡并确认墨水屏上的配对码。"))
                    return
                }
            }
        }
    }

    private func disconnect(_ error: Error) {
        finishDiscovery(.failure(error))
        if let peripheral, peripheral.state != .disconnected { manager.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        request = nil
        if let pending = connection {
            connection = nil
            pending.resume(throwing: error)
        }
        finish(.failure(error))
    }

    private func finish(_ result: Result<Void, Error>) {
        watchdog?.cancel()
        watchdog = nil
        guard let pending = transfer else { return }
        transfer = nil
        pending.result.resume(with: result)
    }

    private func updateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            if discovery != nil {
                central.scanForPeripherals(withServices: [serviceID])
            } else if connection != nil, let peripheral {
                peripheral.delegate = self
                if peripheral.state == .connected { peripheral.discoverServices([serviceID]) }
                else if peripheral.state == .disconnected { central.connect(peripheral) }
            }
        case .poweredOff: disconnect(AppIssue("请打开 iPhone 的蓝牙。"))
        case .unauthorized: disconnect(AppIssue("请在系统设置中允许「AI 录音」使用蓝牙。"))
        case .unsupported: disconnect(AppIssue("当前设备不支持低功耗蓝牙。"))
        case .resetting: disconnect(AppIssue("蓝牙正在重启，请刷新后重试。"))
        case .unknown: break
        @unknown default: disconnect(AppIssue("无法使用蓝牙。"))
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) { updateState(central) }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        guard discovery != nil else { return }
        remember(peripheral, name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral == self.peripheral else { central.cancelPeripheralConnection(peripheral); return }
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        disconnect(error ?? AppIssue("无法连接录音卡。"))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral == self.peripheral else { return }
        disconnect(AppIssue("蓝牙已断开。重新连接后可以继续导入。"))
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral == self.peripheral else { return }
        guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
            disconnect(error ?? AppIssue("录音卡未提供蓝牙文件服务。"))
            return
        }
        peripheral.discoverCharacteristics([requestID, outputID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral == self.peripheral else { return }
        guard error == nil, let output = service.characteristics?.first(where: { $0.uuid == outputID }),
              let request = service.characteristics?.first(where: { $0.uuid == requestID }) else {
            disconnect(error ?? AppIssue("录音卡的蓝牙固件版本不兼容。"))
            return
        }
        self.request = request
        peripheral.setNotifyValue(true, for: output)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral, characteristic.uuid == outputID else { return }
        guard error == nil, characteristic.isNotifying else {
            disconnect(error ?? AppIssue("无法启用录音卡的蓝牙传输。"))
            return
        }
        let pending = connection
        connection = nil
        watchdog?.cancel()
        watchdog = nil
        pending?.resume()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral, characteristic.uuid == requestID, let error else { return }
        let failure = error as NSError
        if transfer?.datedList == true, failure.domain == CBATTErrorDomain,
           failure.code == CBATTError.invalidAttributeValueLength.rawValue {
            finish(.failure(UnsupportedDatedList()))
        } else if transfer?.command == 8, failure.domain == CBATTErrorDomain,
                  failure.code == CBATTError.invalidAttributeValueLength.rawValue {
            finish(.failure(UnsupportedBookmarks()))
        } else if transfer?.command == 9, failure.domain == CBATTErrorDomain,
                  failure.code == CBATTError.invalidAttributeValueLength.rawValue {
            finish(.failure(UnsupportedDeviceStatus()))
        } else if transfer?.command == 14, failure.domain == CBATTErrorDomain,
                  failure.code == CBATTError.invalidAttributeValueLength.rawValue {
            finish(.failure(UnsupportedResources()))
        } else if transfer?.command == 16, failure.domain == CBATTErrorDomain,
                  failure.code == CBATTError.invalidAttributeValueLength.rawValue {
            finish(.failure(UnsupportedRecordingManagement()))
        } else if transfer?.command == 6, failure.domain == CBATTErrorDomain,
                  failure.code == CBATTError.invalidAttributeValueLength.rawValue {
            finish(.failure(AppIssue("使用 Wi‑Fi 快传需要录音卡固件 0.8.5 或更新版本。")))
        } else if failure.domain == CBATTErrorDomain,
           [CBATTError.insufficientAuthentication.rawValue, CBATTError.insufficientEncryption.rawValue].contains(failure.code) {
            disconnect(AppIssue("请完成蓝牙配对，输入录音卡屏幕上的六位配对码，再刷新重试。"))
        } else {
            disconnect(AppIssue("录音卡未接受蓝牙请求，请靠近后重试。"))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral == self.peripheral, characteristic.uuid == outputID, var transfer else { return }
        guard error == nil, let packet = characteristic.value, let kind = packet.first else {
            disconnect(error ?? AppIssue("蓝牙传输中断。"))
            return
        }
        deadline = Date().addingTimeInterval(12)
        switch (kind, packet.count) {
        case (0, 2...):
            let data = Data(packet.dropFirst())
            guard data.count <= transfer.remaining else {
                disconnect(AppIssue("录音卡传输长度异常。"))
                return
            }
            do {
                try transfer.onData(data)
                transfer.remaining -= data.count
                self.transfer = transfer
            } catch { disconnect(error) }
        case (1, 1):
            finish(.success(()))
        case (2, 2):
            if let command = transfer.command, command == 17 || command == 18 {
                let message = switch packet[1] {
                case 1: "录音卡正在录音或快传，请结束后再试。"
                case 3: "这条录音已从存储卡移除，请刷新列表。"
                default: "录音卡未能完成操作，请刷新列表确认后重试。"
                }
                finish(.failure(AppIssue(message)))
                return
            }
            if transfer.command == 15 {
                let message = packet[1] == 1 ? "录音卡正在录音或传输，请结束后再设置续航。"
                    : "录音卡没有保存续航基准，请重试。"
                finish(.failure(AppIssue(message)))
                return
            }
            if let command = transfer.command, (10...13).contains(command) {
                let message = packet[1] == 1 ? "录音卡正在录音或传输，请结束后再设置封面。"
                    : "录音卡未能读取或保存封面，请连接后重试。"
                finish(.failure(AppIssue(message)))
                return
            }
            let messages = [
                1: "录音卡正在写卡，保存后再导入。",
                2: "录音卡无法读取存储卡，请检查后重试。",
                3: "这条录音已从存储卡移除，请刷新列表。",
                4: "存储卡上的录音已变化，请刷新后重试。",
                5: "蓝牙传输已中断，重新导入可续传。",
                6: "录音卡未能校时，请稍后刷新录音。",
                7: "录音卡未能开启热点，请重试或使用蓝牙导入。"
            ]
            finish(.failure(AppIssue(messages[Int(packet[1])] ?? "录音卡无法完成请求。")))
        default:
            disconnect(AppIssue("录音卡返回了无效的蓝牙数据。"))
        }
    }
}
