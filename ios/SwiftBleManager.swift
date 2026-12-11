import CoreBluetooth
import Foundation

@objc
public class SwiftBleManager: NSObject, CBCentralManagerDelegate,
    CBPeripheralDelegate
{
    static var shared: SwiftBleManager?
    static var sharedManager: CBCentralManager?
    // The queue sharedManager delivers its delegate methods on
    static var sharedQueue: DispatchQueue?

    private weak var bleManager: BleManager?
    private var manager: CBCentralManager?
    private var scanTimer: Timer?

    private var peripherals: [String: Peripheral]
    private var connectCallbacks: [String: [RCTResponseSenderBlock]]
    private var readCallbacks: [String: [RCTResponseSenderBlock]]
    private var readRSSICallbacks: [String: [RCTResponseSenderBlock]]
    private var readDescriptorCallbacks: [String: [RCTResponseSenderBlock]]
    private var writeDescriptorCallbacks: [String: [RCTResponseSenderBlock]]
    private var retrieveServicesCallbacks: [String: [RCTResponseSenderBlock]]
    private var writeCallbacks: [String: [RCTResponseSenderBlock]]
    private var writeQueues: [String: [Data]]
    private var notificationCallbacks: [String: [RCTResponseSenderBlock]]
    private var stopNotificationCallbacks: [String: [RCTResponseSenderBlock]]
    private var bufferedCharacteristics: [String: NotifyBufferContainer]

    private var connectedPeripherals: Set<String>

    private var retrieveServicesLatches: [String: Set<CBService>]
    private var characteristicsLatches: [CBService: Set<CBCharacteristic>]
    // Peripherals whose current discovery failed as a stale GATT cache. Its
    // replies still in flight start no further requests, since on a stale
    // table every reply is another chance for CoreBluetooth to route it to
    // the wrong attribute and abort. Cleared when a successful services
    // reply arrives that a pending call is waiting for. Touched only on the
    // delegate queue.
    private var abandonedDiscoveries = Set<String>()

    private let serialQueue = DispatchQueue(label: "BleManager.serialQueue")

    // The CBCentralManager's queue, where the delegate methods run
    private var delegateQueue = DispatchQueue.main

    // Writes without response waiting for room in CoreBluetooth's send
    // queue, per peripheral UUID. Touched only on the delegate queue.
    // delayAfter is the queueSleepTime pause after the write.
    private var pendingWritesWithoutResponse:
        [String: [(
            data: Data, characteristic: CBCharacteristic, delayAfter: Int,
            callback: RCTResponseSenderBlock?
        )]] = [:]

    // When the queueSleepTime pause after the last write ends, per
    // peripheral UUID. Touched only on the delegate queue.
    private var writeWithoutResponsePausedUntil: [String: DispatchTime] = [:]

    // Structured error payload so JS can detect specific failures by (domain, code).
    private static func errorPayload(_ error: Error) -> [String: Any] {
        return [
            "code": error._code,
            "domain": error._domain,
            "message": error.localizedDescription,
        ]
    }

    // The structured errors this module raises itself, rather than passes
    // on from CoreBluetooth, use the same shape in their own domain.
    static let errorDomain = "BleManagerErrorDomain"

    enum ErrorCode: Int {
        // The attribute table iOS cached for the peripheral no longer matches
        // the device (see failRetrieveServicesForStaleGattCache).
        case staleGattCache = 1
    }

    private static func errorPayload(_ code: ErrorCode, message: String)
        -> [String: Any]
    {
        return [
            "code": code.rawValue,
            "domain": errorDomain,
            "message": message,
        ]
    }

    private var exactAdvertisingName: [String]

    enum LogLevel: Int {
        case none = 0
        case normal = 1
        case verbose = 2
    }

    static var logLevel: LogLevel = .normal

    /// Regular message, shown in normal and verbose.
    static func log(_ message: @autoclosure () -> String) {
        if logLevel.rawValue >= LogLevel.normal.rawValue {
            NSLog("%@", message())
        }
    }

    /// Message that prints data (bytes/values) or extra detail, shown only in verbose.
    static func logVerbose(_ message: @autoclosure () -> String) {
        if logLevel.rawValue >= LogLevel.verbose.rawValue {
            NSLog("%@", message())
        }
    }

    /// Errors and warnings, hidden only in none.
    static func logError(_ message: @autoclosure () -> String) {
        if logLevel != .none {
            NSLog("%@", message())
        }
    }

    // From the discoverIncludedServices start option. Skipping the
    // included-services request also skips the second characteristic
    // discovery didDiscoverIncludedServicesFor starts for every service.
    private var discoverIncludedServices = true

    @objc public init(bleManager: BleManager) {
        peripherals = [:]
        connectCallbacks = [:]
        readCallbacks = [:]
        readRSSICallbacks = [:]
        readDescriptorCallbacks = [:]
        writeDescriptorCallbacks = [:]
        retrieveServicesCallbacks = [:]
        writeCallbacks = [:]
        writeQueues = [:]
        notificationCallbacks = [:]
        stopNotificationCallbacks = [:]
        bufferedCharacteristics = [:]
        retrieveServicesLatches = [:]
        characteristicsLatches = [:]
        exactAdvertisingName = []
        connectedPeripherals = []
        self.bleManager = bleManager

        super.init()

        SwiftBleManager.logVerbose("BleManager created")

        SwiftBleManager.shared = self

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(bridgeReloading),
            name: NSNotification.Name(
                rawValue: "RCTBridgeWillReloadNotification"
            ),
            object: nil
        )
    }

    @objc func bridgeReloading() {
        if let manager = manager {
            if let scanTimer = self.scanTimer {
                scanTimer.invalidate()
                self.scanTimer = nil
                manager.stopScan()
            }

            manager.delegate = nil
        }

        serialQueue.sync {
            for p in peripherals.values {
                p.instance.delegate = nil
            }
            peripherals = [:]
        }
    }

    // Helper method to find a peripheral by UUID
    func findPeripheral(byUUID uuid: String) -> Peripheral? {
        var foundPeripheral: Peripheral? = nil

        serialQueue.sync {
            if let peripheral = peripherals[uuid] {
                foundPeripheral = peripheral
            }
        }

        return foundPeripheral
    }

    // Helper method to insert callback in different queues
    func insertCallback(
        _ callback: @escaping RCTResponseSenderBlock,
        intoDictionary dictionary: inout [String: [RCTResponseSenderBlock]],
        withKey key: String
    ) {
        serialQueue.sync {
            var peripheralCallbacks =
                dictionary[key] ?? [RCTResponseSenderBlock]()
            peripheralCallbacks.append(callback)
            dictionary[key] = peripheralCallbacks
        }
    }

    // Helper method to call the callbacks for a specific peripheral and clear the queue
    func invokeAndClearDictionary(
        _ dictionary: inout [String: [RCTResponseSenderBlock]],
        withKey key: String,
        usingParameters parameters: [Any]
    ) {
        serialQueue.sync {
            invokeAndClearDictionary_THREAD_UNSAFE(
                &dictionary,
                withKey: key,
                usingParameters: parameters
            )
        }
    }

    private func clearDiscoveryLatches(for peripheral: CBPeripheral) {
        retrieveServicesLatches.removeValue(forKey: peripheral.uuidAsString())
        for service in Array(characteristicsLatches.keys)
        where service.peripheral?.identifier == peripheral.identifier {
            characteristicsLatches.removeValue(forKey: service)
        }
    }

    private func enqueueSplitMessages(
        _ messages: [Data],
        forKey key: String
    ) -> (firstChunk: Data?, remainingCount: Int) {
        var chunkToSend: Data?
        var remainingCount = 0

        serialQueue.sync {
            var queue = writeQueues[key] ?? []
            queue.append(contentsOf: messages)

            if !queue.isEmpty {
                chunkToSend = queue.removeFirst()
            }

            remainingCount = queue.count
            writeQueues[key] = queue
        }

        return (chunkToSend, remainingCount)
    }

    private func dequeueNextSplitMessage(forKey key: String) -> Data? {
        var nextMessage: Data?

        serialQueue.sync {
            if var queue = writeQueues[key], !queue.isEmpty {
                nextMessage = queue.removeFirst()
                writeQueues[key] = queue
            } else {
                writeQueues.removeValue(forKey: key)
            }
        }

        return nextMessage
    }

    func invokeAndClearDictionary_THREAD_UNSAFE(
        _ dictionary: inout [String: [RCTResponseSenderBlock]],
        withKey key: String,
        usingParameters parameters: [Any]
    ) {
        if let peripheralCallbacks = dictionary[key] {
            for callback in peripheralCallbacks {
                callback(parameters)
            }

            dictionary.removeValue(forKey: key)
        }
    }

    @objc func getContext(
        _ peripheralUUIDString: String,
        serviceUUIDString: String,
        characteristicUUIDString: String,
        prop: CBCharacteristicProperties,
        callback: @escaping RCTResponseSenderBlock
    ) -> BLECommandContext? {
        // Validate UUID formats to prevent CBUUID(string:) crash
        guard Helper.isValidBLEUUID(serviceUUIDString) else {
            let error = "Invalid service UUID format: \(serviceUUIDString)"
            SwiftBleManager.logError(error)
            callback([error])
            return nil
        }
        
        guard Helper.isValidBLEUUID(characteristicUUIDString) else {
            let error = "Invalid characteristic UUID format: \(characteristicUUIDString)"
            SwiftBleManager.logError(error)
            callback([error])
            return nil
        }
        
        let serviceUUID = CBUUID(string: serviceUUIDString)
        let characteristicUUID = CBUUID(string: characteristicUUIDString)

        guard let peripheral = findPeripheral(byUUID: peripheralUUIDString) else {
            let error = String(
                format: "Could not find peripheral with UUID %@",
                peripheralUUIDString
            )
            SwiftBleManager.logError(error)
            callback([error])
            return nil
        }

        guard
            let service = Helper.findService(
                fromUUID: serviceUUID,
                peripheral: peripheral.instance
            )
        else {
            let error = String(
                format:
                    "Could not find service with UUID %@ on peripheral with UUID %@",
                serviceUUIDString,
                peripheral.instance.uuidAsString()
            )
            SwiftBleManager.logError(error)
            callback([error])
            return nil
        }

        var characteristic = Helper.findCharacteristic(
            fromUUID: characteristicUUID,
            service: service,
            prop: prop
        )

        // Special handling for INDICATE. If characteristic with notify is not found, check for indicate.
        if prop == CBCharacteristicProperties.notify && characteristic == nil {
            characteristic = Helper.findCharacteristic(
                fromUUID: characteristicUUID,
                service: service,
                prop: CBCharacteristicProperties.indicate
            )
        }

        // As a last resort, try to find ANY characteristic with this UUID, even if it doesn't have the correct properties
        if characteristic == nil {
            characteristic = Helper.findCharacteristic(
                fromUUID: characteristicUUID,
                service: service
            )
        }

        guard let finalCharacteristic = characteristic else {
            let error = String(
                format:
                    "Could not find characteristic with UUID %@ on service with UUID %@ on peripheral with UUID %@",
                characteristicUUIDString,
                serviceUUIDString,
                peripheral.instance.uuidAsString()
            )
            SwiftBleManager.logError(error)
            callback([error])
            return nil
        }

        let context = BLECommandContext()
        context.peripheral = peripheral
        context.service = service
        context.characteristic = finalCharacteristic
        return context
    }

    @objc public func start(
        _ options: NSDictionary,
        callback: RCTResponseSenderBlock
    ) {
        if manager != nil && !(options["forceReinitialize"] as? Bool ?? false) {
            callback([])
            return
        }

        if let logLevel = options["logLevel"] as? String {
            switch logLevel {
            case "none": SwiftBleManager.logLevel = .none
            case "verbose": SwiftBleManager.logLevel = .verbose
            default: SwiftBleManager.logLevel = .normal
            }
        } else if let verboseLogging = options["verboseLogging"] as? Bool, verboseLogging {
            SwiftBleManager.logLevel = .verbose
        } else {
            SwiftBleManager.logLevel = .normal
        }

        SwiftBleManager.logVerbose("BleManager initialized")
        if let bluetoothUsageDescription = Bundle.main.object(
            forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription"
        ) as? String {
            // NSBluetoothAlwaysUsageDescription is ok
        } else {
            let error =
                "NSBluetoothAlwaysUsageDescription is not set in the infoPlist"
            SwiftBleManager.logError(error)
            callback([error])
            return
        }
        var initOptions = [String: Any]()

        if let showAlert = options["showAlert"] as? Bool {
            initOptions[CBCentralManagerOptionShowPowerAlertKey] = showAlert
        }

        discoverIncludedServices =
            options["discoverIncludedServices"] as? Bool ?? true

        var queue: DispatchQueue
        if let queueIdentifierKey = options["queueIdentifierKey"] as? String {
            queue = DispatchQueue(
                label: queueIdentifierKey,
                qos: DispatchQoS.background
            )
        } else {
            queue = DispatchQueue.main
        }
        delegateQueue = queue

        if let restoreIdentifierKey = options["restoreIdentifierKey"] as? String
        {
            initOptions[CBCentralManagerOptionRestoreIdentifierKey] =
                restoreIdentifierKey

            if let sharedManager = SwiftBleManager.sharedManager {
                manager = sharedManager
                manager?.delegate = self
                // A reused manager keeps the queue it was created with
                delegateQueue = SwiftBleManager.sharedQueue ?? queue
            } else {
                manager = CBCentralManager(
                    delegate: self,
                    queue: queue,
                    options: initOptions
                )
                SwiftBleManager.sharedManager = manager
                SwiftBleManager.sharedQueue = queue
            }
        } else {
            manager = CBCentralManager(
                delegate: self,
                queue: queue,
                options: initOptions
            )
            SwiftBleManager.sharedManager = manager
            SwiftBleManager.sharedQueue = queue
        }

        callback([])
    }

    @objc public func isStarted(_ callback: RCTResponseSenderBlock) {
        let started = manager != nil
        callback([NSNull(), started])
    }

    @objc public func scan(
        _ scanningOptions: NSDictionary,
        callback: RCTResponseSenderBlock
    ) {
        if Int(truncating: scanningOptions["seconds"] as? NSNumber ?? 0) > 0 {
            SwiftBleManager.log("scan with timeout \(scanningOptions["seconds"] ?? 0)")
        } else {
            SwiftBleManager.log("scan")
        }

        // Clear the peripherals before scanning again, otherwise cannot connect again after disconnection
        // Only clear peripherals that are not connected - otherwise connections fail silently (without any
        // onDisconnect* callback).
        serialQueue.sync {
            let disconnectedPeripherals = peripherals.filter({
                $0.value.instance.state != .connected
                    && $0.value.instance.state != .connecting
            })
            disconnectedPeripherals.forEach { (uuid, peripheral) in
                peripheral.instance.delegate = nil
                peripherals.removeValue(forKey: uuid)
            }
        }

        var serviceUUIDs = [CBUUID]()
        if let serviceUUIDStrings = scanningOptions["serviceUUIDs"]
            as? [String]
        {
            // Validate UUID formats to prevent CBUUID(string:) crash
            for uuidString in serviceUUIDStrings {
                if Helper.isValidBLEUUID(uuidString) {
                    serviceUUIDs.append(CBUUID(string: uuidString))
                } else {
                    SwiftBleManager.logError("Warning: Invalid UUID format in scan options: \(uuidString), skipping")
                }
            }
            // If serviceUUIDs were provided but none were valid, return error
            if !serviceUUIDStrings.isEmpty && serviceUUIDs.isEmpty {
                let error = "Invalid UUID format in serviceUUIDs: all UUIDs are invalid"
                SwiftBleManager.logError(error)
                callback([error])
                return
            }
        }

        var options: [String: Any]?
        let allowDuplicates =
            scanningOptions["allowDuplicates"] as? Bool ?? false
        if allowDuplicates {
            options = [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        }

        exactAdvertisingName.removeAll()
        if let names = scanningOptions["exactAdvertisingName"] as? [String] {
            exactAdvertisingName.append(contentsOf: names)
        }

        manager?.scanForPeripherals(
            withServices: serviceUUIDs.isEmpty ? nil : serviceUUIDs,
            options: options
        )

        let timeoutSeconds = scanningOptions["seconds"] as? Double ?? 0
        DispatchQueue.main.async {
            self.scanTimer?.invalidate()
            self.scanTimer = nil
            if timeoutSeconds > 0 {
                self.scanTimer = Timer.scheduledTimer(
                    timeInterval: timeoutSeconds,
                    target: self,
                    selector: #selector(self.stopTimer),
                    userInfo: nil,
                    repeats: false
                )
            }
        }

        callback([])
    }

    @objc func stopTimer() {
        SwiftBleManager.log("Stop scan")
        scanTimer = nil
        manager?.stopScan()
        bleManager?.emit(onStopScan: ["status": 10])
    }

    @objc public func stopScan(_ callback: @escaping RCTResponseSenderBlock) {
        if let scanTimer = self.scanTimer {
            scanTimer.invalidate()
            self.scanTimer = nil
        }

        manager?.stopScan()

        bleManager?.emit(onStopScan: ["status": 0])

        callback([])
    }

    @objc public func connect(
        _ peripheralUUID: String,
        options: NSDictionary,
        callback: @escaping RCTResponseSenderBlock
    ) {

        if let peripheral = findPeripheral(byUUID: peripheralUUID) {
            // Found the peripheral, connect to it
            SwiftBleManager.log("Connecting to peripheral with UUID: \(peripheralUUID)")

            insertCallback(
                callback,
                intoDictionary: &connectCallbacks,
                withKey: peripheral.instance.uuidAsString()
            )
            manager?.connect(peripheral.instance)
        } else {
            // Try to retrieve the peripheral
            SwiftBleManager.log("Retrieving peripheral with UUID: \(peripheralUUID)")

            if let uuid = UUID(uuidString: peripheralUUID) {
                let peripheralArray = manager?.retrievePeripherals(
                    withIdentifiers: [uuid])
                if let retrievedPeripheral = peripheralArray?.first {
                    serialQueue.sync {
                        peripherals[retrievedPeripheral.uuidAsString()] =
                            Peripheral(peripheral: retrievedPeripheral)
                    }
                    SwiftBleManager.log(
                        "Successfully retrieved and connecting to peripheral with UUID: \(peripheralUUID)"
                    )

                    // Connect to the retrieved peripheral
                    insertCallback(
                        callback,
                        intoDictionary: &connectCallbacks,
                        withKey: retrievedPeripheral.uuidAsString()
                    )
                    manager?.connect(retrievedPeripheral, options: nil)
                } else {
                    let error = "Could not find peripheral \(peripheralUUID)."
                    SwiftBleManager.logError(error)
                    callback([error, NSNull()])
                }
            } else {
                let error = "Wrong UUID format \(peripheralUUID)"
                callback([error, NSNull()])
            }
        }
    }

    @objc public func disconnect(
        _ peripheralUUID: String,
        force: Bool,
        callback: @escaping RCTResponseSenderBlock
    ) {
        if let peripheral = findPeripheral(byUUID: peripheralUUID) {
            SwiftBleManager.log("Disconnecting from peripheral with UUID: \(peripheralUUID)")

            for service in peripheral.instance.safeServices.attributes {
                for characteristic in service.safeCharacteristics.attributes
                where characteristic.isNotifying {
                    SwiftBleManager.log(
                        "Remove notification from: \(characteristic.uuid)"
                    )
                    peripheral.instance.setNotifyValue(
                        false,
                        for: characteristic
                    )
                }
            }

            manager?.cancelPeripheralConnection(peripheral.instance)
            callback([])

        } else {
            let error = "Could not find peripheral \(peripheralUUID)."
            SwiftBleManager.logError(error)
            callback([error])
        }
    }

    @objc public func retrieveServices(
        _ peripheralUUID: String,
        services: [String],
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("retrieveServices \(services)")

        if let peripheral = findPeripheral(byUUID: peripheralUUID),
            peripheral.instance.state == .connected
        {
            // Validated before the callback is queued: a call rejected here
            // but left queued would be called again when the next discovery
            // on this peripheral settles, and React Native's TurboModule
            // bridge treats a second call as fatal.
            var uuids: [CBUUID] = []
            for string in services {
                // Validate UUID format to prevent CBUUID(string:) crash
                guard Helper.isValidBLEUUID(string) else {
                    let error = "Invalid service UUID format: \(string)"
                    SwiftBleManager.logError(error)
                    callback([error])
                    return
                }
                uuids.append(CBUUID(string: string))
            }

            insertCallback(
                callback,
                intoDictionary: &retrieveServicesCallbacks,
                withKey: peripheral.instance.uuidAsString()
            )

            if !uuids.isEmpty {
                peripheral.instance.discoverServices(uuids)
            } else {
                peripheral.instance.discoverServices(nil)
            }

        } else {
            callback(["Peripheral not found or not connected"])
        }
    }

    @objc public func readRSSI(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("readRSSI")

        if let peripheral = findPeripheral(byUUID: peripheralUUID),
            peripheral.instance.state == .connected
        {
            insertCallback(
                callback,
                intoDictionary: &readRSSICallbacks,
                withKey: peripheral.instance.uuidAsString()
            )
            peripheral.instance.readRSSI()
        } else {
            callback(["Peripheral not found or not connected"])
        }
    }

    @objc public func readDescriptor(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        descriptorUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("readDescriptor")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.read,
                callback: callback
            )
        else {
            return
        }

        let peripheral = context.peripheral
        let characteristic = context.characteristic

        // Validate UUID format to prevent CBUUID(string:) crash
        guard Helper.isValidBLEUUID(descriptorUUID) else {
            let error = "Invalid descriptor UUID format: \(descriptorUUID)"
            SwiftBleManager.logError(error)
            callback([error])
            return
        }

        guard
            let descriptor = Helper.findDescriptor(
                fromUUID: CBUUID(string: descriptorUUID),
                characteristic: characteristic!
            )
        else {
            let error =
                "Could not find descriptor with UUID \(descriptorUUID) on characteristic with UUID \(String(describing: characteristic?.uuid.uuidString)) on peripheral with UUID \(peripheralUUID)"
            SwiftBleManager.logError(error)
            callback([error])
            return
        }

        if let peripheral = peripheral?.instance {
            let key = Helper.key(
                forPeripheral: peripheral,
                andCharacteristic: characteristic!,
                andDescriptor: descriptor
            )
            insertCallback(
                callback,
                intoDictionary: &readDescriptorCallbacks,
                withKey: key
            )

        }

        peripheral?.instance.readValue(for: descriptor)
    }

    @objc public func writeDescriptor(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        descriptorUUID: String,
        message: [UInt8],
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("writeDescriptor")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.read,
                callback: callback
            )
        else {
            return
        }

        let peripheral = context.peripheral
        let characteristic = context.characteristic

        // Validate UUID format to prevent CBUUID(string:) crash
        guard Helper.isValidBLEUUID(descriptorUUID) else {
            let error = "Invalid descriptor UUID format: \(descriptorUUID)"
            SwiftBleManager.logError(error)
            callback([error])
            return
        }

        guard
            let descriptor = Helper.findDescriptor(
                fromUUID: CBUUID(string: descriptorUUID),
                characteristic: characteristic!
            )
        else {
            let error =
                "Could not find descriptor with UUID \(descriptorUUID) on characteristic with UUID \(String(describing: characteristic?.uuid.uuidString)) on peripheral with UUID \(peripheralUUID)"
            SwiftBleManager.logError(error)
            callback([error])
            return
        }

        if let peripheral = peripheral?.instance {
            let key = Helper.key(
                forPeripheral: peripheral,
                andCharacteristic: characteristic!,
                andDescriptor: descriptor
            )
            insertCallback(
                callback,
                intoDictionary: &writeDescriptorCallbacks,
                withKey: key
            )

        }

        let dataMessage = Data(message)
        peripheral?.instance.writeValue(dataMessage, for: descriptor)
    }

    @objc public func getDiscoveredPeripherals(
        _ callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("Get discovered peripherals")
        var discoveredPeripherals: [[String: Any]] = []

        serialQueue.sync {
            for (_, peripheral) in peripherals {
                discoveredPeripherals.append(peripheral.advertisingInfo())
            }
        }

        callback([NSNull(), discoveredPeripherals])
    }

    @objc public func getConnectedPeripherals(
        _ serviceUUIDStrings: [String],
        callback: @escaping RCTResponseSenderBlock
    ) {
        getConnectedPeripherals(
            serviceUUIDStrings,
            onlyNotConnectedLocally: false,
            callback: callback
        )
    }

    @objc public func getConnectedPeripheralsNotConnectedLocally(
        _ serviceUUIDStrings: [String],
        callback: @escaping RCTResponseSenderBlock
    ) {
        getConnectedPeripherals(
            serviceUUIDStrings,
            onlyNotConnectedLocally: true,
            callback: callback
        )
    }

    private func getConnectedPeripherals(
        _ serviceUUIDStrings: [String],
        onlyNotConnectedLocally: Bool,
        callback: RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("Get connected peripherals")
        var serviceUUIDs: [CBUUID] = []

        for uuidString in serviceUUIDStrings {
            // Validate BLE UUID format to prevent CBUUID(string:) crash
            guard Helper.isValidBLEUUID(uuidString) else {
                let error = uuidString.isEmpty ? "Invalid UUID: empty string" : "Invalid UUID format: \(uuidString)"
                SwiftBleManager.logError(error)
                callback([error])
                return
            }
            
            // Create CBUUID only with validated UUID string (prevents crash)
            serviceUUIDs.append(CBUUID(string: uuidString))
        }

        var connectedPeripherals: [Peripheral] = []

        if serviceUUIDs.isEmpty {
            serialQueue.sync {
                connectedPeripherals = peripherals.filter({
                    $0.value.instance.state == .connected
                }).map({ p in
                    p.value
                })
            }
        } else {
            let connectedCBPeripherals: [CBPeripheral] =
                manager?.retrieveConnectedPeripherals(
                    withServices: serviceUUIDs
                ) ?? []

            serialQueue.sync {
                for ph in connectedCBPeripherals {
                    let peripheralUUID = ph.uuidAsString()
                    let cachedPeripheral = peripherals[peripheralUUID]
                    let peripheral = cachedPeripheral ?? Peripheral(peripheral: ph)

                    if cachedPeripheral == nil {
                        peripherals[peripheralUUID] = peripheral
                    }

                    if onlyNotConnectedLocally {
                        if peripheral.instance.state != .connected {
                            connectedPeripherals.append(peripheral)
                        }
                    } else if cachedPeripheral != nil {
                        connectedPeripherals.append(peripheral)
                    }
                }
            }
        }

        var foundedPeripherals: [[String: Any]] = []

        for peripheral in connectedPeripherals {
            foundedPeripherals.append(peripheral.advertisingInfo())
        }

        callback([NSNull(), foundedPeripherals])
    }

    @objc public func isPeripheralConnected(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        let isConnected = findPeripheral(byUUID: peripheralUUID)?.instance.state == .connected
        callback([NSNull(), isConnected])
    }

    @objc public func isScanning(_ callback: @escaping RCTResponseSenderBlock) {
        if let manager = manager {
            callback([NSNull(), manager.isScanning])
        } else {
            callback(["CBCentralManager not found"])
        }
    }

    @objc public func checkState(_ callback: @escaping RCTResponseSenderBlock) {
        if let manager = manager {
            centralManagerDidUpdateState(manager)

            let stateName = Helper.centralManagerStateToString(manager.state)
            callback([stateName])
        }
    }

    @objc public func write(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        message: [UInt8],
        maxByteSize: Int,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("write")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.write,
                callback: callback
            )
        else {
            return
        }

        let dataMessage = Data(message)

        if let peripheral = context.peripheral,
            let characteristic = context.characteristic
        {
            let key = Helper.key(
                forPeripheral: peripheral.instance,
                andCharacteristic: characteristic
            )
            insertCallback(
                callback,
                intoDictionary: &writeCallbacks,
                withKey: key
            )

            SwiftBleManager.logVerbose(
                "Message to write(\(dataMessage.count)): \(dataMessage.hexadecimalString())"
            )

            if dataMessage.count > maxByteSize {
                var count = 0
                var offset = 0
                var splitMessages = [Data]()

                while count < dataMessage.count,
                    (dataMessage.count - count) > maxByteSize
                {
                    let splitMessage = dataMessage.subdata(
                        in: offset..<offset + maxByteSize
                    )
                    splitMessages.append(splitMessage)
                    count += maxByteSize
                    offset += maxByteSize
                }

                if count < dataMessage.count {
                    let splitMessage = dataMessage.subdata(
                        in: offset..<dataMessage.count
                    )
                    splitMessages.append(splitMessage)
                }

                let enqueueResult = enqueueSplitMessages(
                    splitMessages,
                    forKey: key
                )

                SwiftBleManager.logVerbose(
                    "Queued splitted message for \(key): \(enqueueResult.remainingCount) chunk(s) pending"
                )

                if let firstMessage = enqueueResult.firstChunk {
                    peripheral.instance.writeValue(
                        firstMessage,
                        for: characteristic,
                        type: .withResponse
                    )
                }
            } else {
                peripheral.instance.writeValue(
                    dataMessage,
                    for: characteristic,
                    type: .withResponse
                )
            }
        }
    }

    @objc public func writeWithoutResponse(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        message: [UInt8],
        maxByteSize: Int,
        queueSleepTime: Int,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("writeWithoutResponse")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.writeWithoutResponse,
                callback: callback
            )
        else {
            return
        }

        let dataMessage = Data(message)

        SwiftBleManager.logVerbose(
            "Message to write(\(dataMessage.count)): \(dataMessage.hexadecimalString())"
        )

        if dataMessage.count > maxByteSize {
            var offset = 0
            guard let peripheral = context.peripheral?.instance,
                let characteristic = context.characteristic
            else { return }

            repeat {
                let thisChunkSize = min(maxByteSize, dataMessage.count - offset)
                let chunk = dataMessage.subdata(
                    in: offset..<offset + thisChunkSize
                )

                offset += thisChunkSize
                // The last chunk resolves the promise
                queueWriteWithoutResponse(
                    chunk,
                    for: characteristic,
                    peripheral: peripheral,
                    delayAfter: max(0, queueSleepTime),
                    callback: offset < dataMessage.count ? nil : callback
                )
            } while offset < dataMessage.count
        } else {
            guard let peripheral = context.peripheral?.instance,
                let characteristic = context.characteristic
            else { return }

            queueWriteWithoutResponse(
                dataMessage,
                for: characteristic,
                peripheral: peripheral,
                delayAfter: 0,
                callback: callback
            )
        }
    }

    // CoreBluetooth drops a write without response, without an error, when
    // its send queue is full (canSendWriteWithoutResponse is false). So the
    // writes wait in a queue and are sent only when there is room;
    // peripheralIsReady(toSendWriteWithoutResponse:) resumes. After a write
    // with delayAfter, the next one also waits for that pause; a timer
    // resumes. The callback runs once the write is handed to CoreBluetooth.
    private func queueWriteWithoutResponse(
        _ data: Data,
        for characteristic: CBCharacteristic,
        peripheral: CBPeripheral,
        delayAfter: Int,
        callback: RCTResponseSenderBlock?
    ) {
        delegateQueue.async {
            let key = peripheral.uuidAsString()
            if peripheral.state != .connected {
                callback?(["Peripheral is not connected: \(key)"])
                return
            }
            self.pendingWritesWithoutResponse[key, default: []].append(
                (data, characteristic, delayAfter, callback)
            )
            self.sendPendingWritesWithoutResponse(peripheral)
        }
    }

    // Runs on the delegate queue
    private func sendPendingWritesWithoutResponse(_ peripheral: CBPeripheral) {
        let key = peripheral.uuidAsString()
        while let write = pendingWritesWithoutResponse[key]?.first {
            if let until = writeWithoutResponsePausedUntil[key],
                DispatchTime.now() < until
            {
                return
            }
            if !peripheral.canSendWriteWithoutResponse {
                return
            }
            pendingWritesWithoutResponse[key]?.removeFirst()
            peripheral.writeValue(
                write.data,
                for: write.characteristic,
                type: .withoutResponse
            )
            if write.delayAfter > 0 {
                let until = DispatchTime.now() + .milliseconds(write.delayAfter)
                writeWithoutResponsePausedUntil[key] = until
                delegateQueue.asyncAfter(deadline: until) {
                    self.sendPendingWritesWithoutResponse(peripheral)
                }
            }
            write.callback?([])
        }
    }

    public func peripheralIsReady(
        toSendWriteWithoutResponse peripheral: CBPeripheral
    ) {
        sendPendingWritesWithoutResponse(peripheral)
    }

    @objc public func read(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("read")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.read,
                callback: callback
            )
        else {
            return
        }

        let peripheral = context.peripheral
        let characteristic = context.characteristic

        let key = Helper.key(
            forPeripheral: peripheral!.instance as CBPeripheral,
            andCharacteristic: characteristic!
        )
        insertCallback(callback, intoDictionary: &readCallbacks, withKey: key)

        peripheral?.instance.readValue(for: characteristic!)  // callback sends value
    }

    @objc public func startNotificationWithBuffer(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        bufferLength: NSNumber,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("startNotificationWithBuffer")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.notify,
                callback: callback
            )
        else { return }
        guard let peripheral = context.peripheral else { return }
        guard let characteristic = context.characteristic else { return }

        let key = Helper.key(
            forPeripheral: (peripheral.instance as CBPeripheral?)!,
            andCharacteristic: characteristic
        )
        insertCallback(
            callback,
            intoDictionary: &notificationCallbacks,
            withKey: key
        )

        self.bufferedCharacteristics[key] = NotifyBufferContainer(
            size: bufferLength.intValue
        )

        peripheral.instance.setNotifyValue(true, for: characteristic)
    }

    @objc public func startNotification(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("startNotification")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.notify,
                callback: callback
            )
        else {
            return
        }

        guard let peripheral = context.peripheral else { return }
        guard let characteristic = context.characteristic else { return }

        let key = Helper.key(
            forPeripheral: (peripheral.instance as CBPeripheral?)!,
            andCharacteristic: characteristic
        )
        insertCallback(
            callback,
            intoDictionary: &notificationCallbacks,
            withKey: key
        )

        peripheral.instance.setNotifyValue(true, for: characteristic)
    }

    @objc public func stopNotification(
        _ peripheralUUID: String,
        serviceUUID: String,
        characteristicUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("stopNotification")

        guard
            let context = getContext(
                peripheralUUID,
                serviceUUIDString: serviceUUID,
                characteristicUUIDString: characteristicUUID,
                prop: CBCharacteristicProperties.notify,
                callback: callback
            )
        else {
            return
        }

        let peripheral = context.peripheral
        guard let characteristic = context.characteristic else { return }

        if characteristic.isNotifying {
            let key = Helper.key(
                forPeripheral: (peripheral?.instance as CBPeripheral?)!,
                andCharacteristic: characteristic
            )
            insertCallback(
                callback,
                intoDictionary: &stopNotificationCallbacks,
                withKey: key
            )

            // Remove any buffered data if notification was started with buffer
            self.bufferedCharacteristics.removeValue(forKey: key)

            peripheral?.instance.setNotifyValue(false, for: characteristic)
            SwiftBleManager.log("Characteristic stopped notifying")
        } else {
            SwiftBleManager.log("Characteristic is not notifying")
            callback([])
        }
    }

    @objc public func getMaximumWriteValueLengthForWithoutResponse(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("getMaximumWriteValueLengthForWithoutResponse")

        guard let peripheral = findPeripheral(byUUID: peripheralUUID) else {
            callback(["Peripheral not found or not connected"])
            return
        }

        if peripheral.instance.state == .connected {
            let max = NSNumber(
                value: peripheral.instance.maximumWriteValueLength(
                    for: .withoutResponse
                )
            )
            callback([NSNull(), max])
        } else {
            callback(["Peripheral not found or not connected"])
        }
    }

    @objc public func getMaximumWriteValueLengthForWithResponse(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        SwiftBleManager.log("getMaximumWriteValueLengthForWithResponse")

        guard let peripheral = findPeripheral(byUUID: peripheralUUID) else {
            callback(["Peripheral not found or not connected"])
            return
        }

        if peripheral.instance.state == .connected {
            let max = NSNumber(
                value: peripheral.instance.maximumWriteValueLength(
                    for: .withResponse
                )
            )
            callback([NSNull(), max])
        } else {
            callback(["Peripheral not found or not connected"])
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        if let restoredPeripherals = dict[
            CBCentralManagerRestoredStatePeripheralsKey
        ] as? [CBPeripheral], restoredPeripherals.count > 0 {
            serialQueue.sync {
                var data = [[String: Any]]()
                for peripheral in restoredPeripherals {
                    let p = Peripheral(peripheral: peripheral)
                    peripherals[peripheral.uuidAsString()] = p
                    data.append(p.advertisingInfo())
                    peripheral.delegate = self
                }
                self.bleManager?.emit(onCentralManagerWillRestoreState: [
                    "peripherals": data
                ])
            }
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didConnect peripheral: CBPeripheral
    ) {
        SwiftBleManager.log("Peripheral Connected: \(peripheral.uuidAsString() )")
        peripheral.delegate = self

        /*
         The state of the peripheral isn't necessarily updated until a small
         delay after didConnectPeripheral is called and in the meantime
         didFailToConnectPeripheral may be called
         */
        DispatchQueue.main.async {
            Timer.scheduledTimer(withTimeInterval: 0.002, repeats: false) {
                timer in
                // didFailToConnectPeripheral should have been called already if not connected by now
                self.invokeAndClearDictionary(
                    &self.connectCallbacks,
                    withKey: peripheral.uuidAsString(),
                    usingParameters: [NSNull()]
                )

                self.connectedPeripherals.insert(peripheral.uuidAsString())
                self.bleManager?.emit(onConnectPeripheral: [
                    "peripheral": peripheral.uuidAsString()
                ])
            }
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        SwiftBleManager.logError(
            "Peripheral connection failure: \(peripheral.uuidAsString() ) (\(error?.localizedDescription ?? "")"
        )

        let errorParam: Any =
            error.map(SwiftBleManager.errorPayload)
            ?? "Peripheral connection failure: \(peripheral.uuidAsString())"
        invokeAndClearDictionary(
            &connectCallbacks,
            withKey: peripheral.uuidAsString(),
            usingParameters: [errorParam]
        )
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral:
            CBPeripheral,
        error: Error?
    ) {
        let peripheralUUIDString: String = peripheral.uuidAsString()
        SwiftBleManager.log("Peripheral Disconnected: \(peripheralUUIDString)")

        if let error = error {
            SwiftBleManager.logError("Error: \(error)")
        }

        let errorStr = "Peripheral did disconnect: \(peripheralUUIDString)"

        writeWithoutResponsePausedUntil[peripheralUUIDString] = nil
        let pendingWrites =
            pendingWritesWithoutResponse.removeValue(
                forKey: peripheralUUIDString
            ) ?? []
        for write in pendingWrites {
            write.callback?([errorStr])
        }

        invokeAndClearDictionary(
            &connectCallbacks,
            withKey: peripheralUUIDString,
            usingParameters: [errorStr]
        )
        invokeAndClearDictionary(
            &readRSSICallbacks,
            withKey: peripheralUUIDString,
            usingParameters: [errorStr]
        )
        invokeAndClearDictionary(
            &retrieveServicesCallbacks,
            withKey: peripheralUUIDString,
            usingParameters: [errorStr]
        )
        clearDiscoveryLatches(for: peripheral)

        for key in readCallbacks.keys {
            if let keyString = key as String?,
                keyString.hasPrefix(peripheralUUIDString)
            {
                invokeAndClearDictionary(
                    &readCallbacks,
                    withKey: key,
                    usingParameters: [errorStr]
                )
            }
        }

        for key in serialQueue.sync(execute: { Array(writeCallbacks.keys) }) {
            if let keyString = key as String?,
                keyString.hasPrefix(peripheralUUIDString)
            {
                invokeAndClearDictionary(
                    &writeCallbacks,
                    withKey: key,
                    usingParameters: [errorStr]
                )
            }
        }

        for key in notificationCallbacks.keys {
            if let keyString = key as String?,
                keyString.hasPrefix(peripheralUUIDString)
            {
                invokeAndClearDictionary(
                    &notificationCallbacks,
                    withKey: key,
                    usingParameters: [errorStr]
                )
            }
        }

        for key in readDescriptorCallbacks.keys {
            if let keyString = key as String?,
                keyString.hasPrefix(peripheralUUIDString)
            {
                invokeAndClearDictionary(
                    &readDescriptorCallbacks,
                    withKey: key,
                    usingParameters: [errorStr]
                )
            }
        }

        for key in stopNotificationCallbacks.keys {
            if let keyString = key as String?,
                keyString.hasPrefix(peripheralUUIDString)
            {
                invokeAndClearDictionary(
                    &stopNotificationCallbacks,
                    withKey: key,
                    usingParameters: [errorStr]
                )
            }
        }

        let bufferedCharacteristicsKeysToRemove = bufferedCharacteristics.keys
            .filter { key in
                if let keyString = key as String? {
                    return keyString.hasPrefix(peripheralUUIDString)
                }
                return false
            }
        for key in bufferedCharacteristicsKeysToRemove {
            bufferedCharacteristics.removeValue(forKey: key)
        }

        connectedPeripherals.remove(peripheralUUIDString)
        if let e: Error = error {
            self.bleManager?.emit(onDisconnectPeripheral: [
                "peripheral": peripheralUUIDString, "domain": e._domain,
                "code": e._code, "description": e.localizedDescription,
            ])
        } else {
            self.bleManager?.emit(onDisconnectPeripheral: [
                "peripheral": peripheralUUIDString
            ])
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let stateName = Helper.centralManagerStateToString(central.state)
        self.bleManager?.emit(onDidUpdateState: ["state": stateName])
        if stateName == "off" {
            for peripheralUUID in connectedPeripherals {
                if let peripheral = findPeripheral(byUUID: peripheralUUID) {
                    if peripheral.instance.state == .disconnected {
                        self.centralManager(
                            manager!,
                            didDisconnectPeripheral: peripheral.instance,
                            error: nil
                        )
                    }
                }
            }
        }
    }

    func handleDiscoveredPeripheral(
        _ peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        SwiftBleManager.logVerbose("Discover peripheral: \(peripheral.name ?? "NO NAME")")

        var cp: Peripheral? = nil
        serialQueue.sync {
            if let p = peripherals[peripheral.uuidAsString()] {
                cp = p
                cp?.setRSSI(rssi)
                cp?.setAdvertisementData(advertisementData)
            } else {
                cp = Peripheral(
                    peripheral: peripheral,
                    rssi: rssi,
                    advertisementData: advertisementData
                )
                peripherals[peripheral.uuidAsString()] = cp
            }
        }

        self.bleManager?.emit(onDiscoverPeripheral: cp?.advertisingInfo())
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        if exactAdvertisingName.count > 0 {
            if let peripheralName = peripheral.name {
                if exactAdvertisingName.contains(peripheralName) {
                    handleDiscoveredPeripheral(
                        peripheral,
                        advertisementData: advertisementData,
                        rssi: RSSI
                    )
                } else {
                    if let localName = advertisementData[
                        CBAdvertisementDataLocalNameKey
                    ] as? String {
                        if exactAdvertisingName.contains(localName) {
                            handleDiscoveredPeripheral(
                                peripheral,
                                advertisementData: advertisementData,
                                rssi: RSSI
                            )
                        }
                    }
                }
            }
        } else {
            handleDiscoveredPeripheral(
                peripheral,
                advertisementData: advertisementData,
                rssi: RSSI
            )
        }

    }

    // The first array in the peripheral's attribute tree that holds an
    // attribute of the wrong class, read through the KVC accessors.
    private func firstForeignArray(
        in peripheral: CBPeripheral
    ) -> (location: String, foreignClassNames: [String])? {
        let services = peripheral.safeServices
        if services.hasForeign {
            return ("services", services.foreignClassNames)
        }
        for service in services.attributes {
            let characteristics = service.safeCharacteristics
            if characteristics.hasForeign {
                return (
                    "characteristics of service \(service.uuid.uuidString)",
                    characteristics.foreignClassNames
                )
            }
            for characteristic in characteristics.attributes {
                let descriptors = characteristic.safeDescriptors
                if descriptors.hasForeign {
                    return (
                        "descriptors of characteristic \(characteristic.uuid.uuidString)",
                        descriptors.foreignClassNames
                    )
                }
            }
        }
        return nil
    }

    // The last check before a discovery reports success. Some arrays, such
    // as a characteristic's descriptors, are never iterated on the way here,
    // so the whole tree is read once more and any foreign entry fails the
    // discovery as stale.
    private func failIfTreeHoldsForeignAttributes(
        _ peripheral: CBPeripheral
    ) -> Bool {
        guard let foreign = firstForeignArray(in: peripheral) else {
            return false
        }
        failRetrieveServicesForStaleGattCache(
            peripheral,
            location: foreign.location,
            foreignClassNames: foreign.foreignClassNames
        )
        return true
    }

    // The attribute table iOS cached for this peripheral's bond no longer
    // matches the device, so CoreBluetooth built the attribute tree from the
    // wrong table and an array holds an attribute of the wrong class. Reads
    // and writes against that tree would land on the wrong handles, so the
    // pending retrieveServices fails instead. Discovering again on the same
    // connection returns the same tree; iOS reads the table again after
    // Bluetooth is turned off and on.
    private func failRetrieveServicesForStaleGattCache(
        _ peripheral: CBPeripheral,
        location: String,
        foreignClassNames: [String]
    ) {
        let key = peripheral.uuidAsString()
        // Called from the discovery delegates, on the delegate queue.
        // Dropping this peripheral's latches keeps the rest of the failed
        // discovery from settling a later retrieveServices with a tree read
        // from the stale table, and marking it abandoned stops it from
        // sending further requests.
        clearDiscoveryLatches(for: peripheral)
        abandonedDiscoveries.insert(key)
        let message =
            "Stale GATT cache: \(foreignClassNames.count) attribute(s) of unexpected type [\(foreignClassNames.joined(separator: ", "))] in \(location) of peripheral \(key); iOS reads the device's attribute table again after Bluetooth is turned off and on"
        SwiftBleManager.logError(message)
        invokeAndClearDictionary(
            &retrieveServicesCallbacks,
            withKey: key,
            usingParameters: [
                SwiftBleManager.errorPayload(.staleGattCache, message: message)
            ]
        )
    }

    // CoreBluetooth passes each discovery delegate the attribute it resolved
    // from the reply's handle, and Swift does not check that object's class
    // at this boundary. With a stale attribute cache it can be an attribute
    // of the wrong class. A reply without an error goes to that attribute's
    // own handler first, and CoreBluetooth aborts there before any delegate
    // runs; a reply that carries an error skips the handler and reaches the
    // delegate with the object as it is. Reading a property only the expected
    // class has, such as a characteristic's service on a CBService, then
    // raises an unrecognized selector. So the class is checked through the
    // runtime before anything else touches it, and discovery fails as stale.
    private func failIfForeignAttribute(
        _ attribute: NSObject,
        expected: AnyClass,
        peripheral: CBPeripheral,
        location: String
    ) -> Bool {
        guard !attribute.isKind(of: expected) else { return false }
        let actual = NSStringFromClass(type(of: attribute))
        failRetrieveServicesForStaleGattCache(
            peripheral,
            location: "\(location) (delegate received \(actual))",
            foreignClassNames: [actual]
        )
        return true
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverServices error: Error?
    ) {
        if let error = error {
            SwiftBleManager.logError("Error: \(error)")
            invokeAndClearDictionary(
                &retrieveServicesCallbacks,
                withKey: peripheral.uuidAsString(),
                usingParameters: [SwiftBleManager.errorPayload(error)]
            )
            return
        }
        SwiftBleManager.logVerbose("Services Discover")

        let key = peripheral.uuidAsString()
        if abandonedDiscoveries.contains(key) {
            // This peripheral's last discovery failed as stale. A services
            // reply no pending call is waiting for answers a request that
            // failure already settled, and another round of requests on the
            // same tree would only give CoreBluetooth more replies to route
            // to the wrong attribute.
            let isAwaited = serialQueue.sync {
                retrieveServicesCallbacks[key] != nil
            }
            guard isAwaited else { return }
            abandonedDiscoveries.remove(key)
        }

        let services = peripheral.safeServices
        if services.hasForeign {
            failRetrieveServicesForStaleGattCache(
                peripheral,
                location: "services",
                foreignClassNames: services.foreignClassNames
            )
            return
        }

        var servicesForPeripheral = Set<CBService>()
        servicesForPeripheral.formUnion(services.attributes)
        clearDiscoveryLatches(for: peripheral)
        retrieveServicesLatches[peripheral.uuidAsString()] =
            servicesForPeripheral

        for service in services.attributes {
            SwiftBleManager.logVerbose(
                "Service \(service.uuid.uuidString) \(service.description)"
            )
            if discoverIncludedServices {
                peripheral.discoverIncludedServices(nil, for: service)  // discover included services
            }
            peripheral.discoverCharacteristics(nil, for: service)  // discover characteristics for service
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverIncludedServicesFor service: CBService,
        error: Error?
    ) {
        if failIfForeignAttribute(
            service, expected: CBService.self, peripheral: peripheral,
            location: "included services"
        ) {
            return
        }
        if let error = error {
            SwiftBleManager.logError("Error: \(error)")
            return
        }
        if abandonedDiscoveries.contains(peripheral.uuidAsString()) {
            return
        }
        peripheral.discoverCharacteristics(nil, for: service)  // discover characteristics for included service
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if failIfForeignAttribute(
            service, expected: CBService.self, peripheral: peripheral,
            location: "characteristics"
        ) {
            return
        }
        if let error = error {
            SwiftBleManager.logError("Error: \(error)")
        }
        SwiftBleManager.logVerbose("Characteristics For Service Discover")

        let peripheralUUIDString = peripheral.uuidAsString()
        // Checked even for an errored reply, which leaves the array as it
        // was: a foreign element in it still shows the table is stale, and
        // failing now stops the discovery from sending more requests.
        let discovered = service.safeCharacteristics
        if discovered.hasForeign {
            failRetrieveServicesForStaleGattCache(
                peripheral,
                location:
                    "characteristics of service \(service.uuid.uuidString)",
                foreignClassNames: discovered.foreignClassNames
            )
            return
        }
        let characteristics = (error == nil) ? discovered.attributes : []

        if characteristics.isEmpty {
            if var servicesLatch = retrieveServicesLatches[peripheralUUIDString] {
                servicesLatch.remove(service)
                retrieveServicesLatches[peripheralUUIDString] = servicesLatch

                if servicesLatch.isEmpty {
                    if failIfTreeHoldsForeignAttributes(peripheral) {
                        return
                    }
                    if let peripheral = findPeripheral(byUUID: peripheralUUIDString) {
                        invokeAndClearDictionary(
                            &retrieveServicesCallbacks,
                            withKey: peripheralUUIDString,
                            usingParameters: [
                                NSNull(), peripheral.servicesInfo(),
                            ]
                        )
                    }
                    retrieveServicesLatches.removeValue(
                        forKey: peripheralUUIDString
                    )
                }
            }
            return
        }

        if abandonedDiscoveries.contains(peripheralUUIDString) {
            return
        }

        var characteristicsForService = Set<CBCharacteristic>()
        characteristicsForService.formUnion(characteristics)
        // Only track services still pending for this peripheral's
        // retrieveServices call (e.g. ignore late included-service callbacks).
        guard retrieveServicesLatches[peripheralUUIDString]?.contains(service) == true else {
            for characteristic in characteristics {
                peripheral.discoverDescriptors(for: characteristic)
            }
            return
        }
        // Keyed by the CBService instance, not its UUID: peripherals of the
        // same model share service UUIDs and may be discovered concurrently.
        characteristicsLatches[service] = characteristicsForService

        for characteristic in characteristics {
            peripheral.discoverDescriptors(for: characteristic)
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverDescriptorsFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if failIfForeignAttribute(
            characteristic, expected: CBCharacteristic.self,
            peripheral: peripheral, location: "descriptors"
        ) {
            return
        }
        if let error = error {
            SwiftBleManager.logError("Error: \(error)")
        }
        let peripheralUUIDString: String = peripheral.uuidAsString()
        // While the discovery is marked abandoned, a reply here belongs to
        // the discovery that failed as stale. Returning keeps it from
        // settling a retry or failing one through the missing-service path
        // below.
        if abandonedDiscoveries.contains(peripheralUUIDString) {
            return
        }
        let serviceUUIDString: String =
            characteristic.service?.uuid.uuidString ?? "unknown"

        SwiftBleManager.logVerbose(
            "Descriptor For Characteristic Discover \(serviceUUIDString) \(characteristic.uuid.uuidString)"
        )

        // characteristic.service is weak; if it's gone, recover the owning
        // service from the latch, otherwise fail retrieveServices instead of
        // leaving it pending.
        guard
            let service = characteristic.service
                ?? characteristicsLatches.first(where: {
                    $0.value.contains(characteristic)
                })?.key
        else {
            invokeAndClearDictionary(
                &retrieveServicesCallbacks,
                withKey: peripheralUUIDString,
                usingParameters: [
                    "Service for characteristic \(characteristic.uuid.uuidString) is no longer available"
                ]
            )
            clearDiscoveryLatches(for: peripheral)
            return
        }

        if var servicesLatch = retrieveServicesLatches[peripheralUUIDString],
            var characteristicsLatch = characteristicsLatches[service]
        {

            characteristicsLatch.remove(characteristic)

            if !characteristicsLatch.isEmpty {
                characteristicsLatches[service] = characteristicsLatch
            } else {
                // All characteristics for this service have been checked
                characteristicsLatches.removeValue(forKey: service)
                servicesLatch.remove(service)
                retrieveServicesLatches[peripheralUUIDString] = servicesLatch

                if servicesLatch.isEmpty {
                    // All characteristics and services have been checked
                    if failIfTreeHoldsForeignAttributes(peripheral) {
                        return
                    }
                    if let peripheral = findPeripheral(byUUID: peripheral.uuidAsString()) {
                        invokeAndClearDictionary(
                            &retrieveServicesCallbacks,
                            withKey: peripheralUUIDString,
                            usingParameters: [
                                NSNull(), peripheral.servicesInfo(),
                            ]
                        )
                    }
                    retrieveServicesLatches.removeValue(
                        forKey: peripheralUUIDString
                    )
                }
            }

        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didReadRSSI RSSI: NSNumber,
        error: Error?
    ) {
        SwiftBleManager.logVerbose("didReadRSSI \(RSSI)")

        if let error = error {
            invokeAndClearDictionary(
                &readRSSICallbacks,
                withKey: peripheral.uuidAsString(),
                usingParameters: [SwiftBleManager.errorPayload(error), RSSI]
            )
        } else {
            invokeAndClearDictionary(
                &readRSSICallbacks,
                withKey: peripheral.uuidAsString(),
                usingParameters: [NSNull(), RSSI]
            )
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor descriptor: CBDescriptor,
        error: Error?
    ) {
        let key = Helper.key(
            forPeripheral: peripheral,
            andCharacteristic: descriptor.characteristic!,
            andDescriptor: descriptor
        )

        if let error = error {
            SwiftBleManager.logError(
                "Error reading descriptor value for \(descriptor.uuid) on characteristic \(descriptor.characteristic!.uuid) :\(error)"
            )
            invokeAndClearDictionary(
                &readDescriptorCallbacks,
                withKey: key,
                usingParameters: [SwiftBleManager.errorPayload(error), NSNull()]
            )
            return
        }

        if let descriptorValue = descriptor.value as? Data {
            SwiftBleManager.logVerbose(
                "Read value [descriptor: \(descriptor.uuid), characteristic: \(descriptor.characteristic!.uuid)]: (\(descriptorValue.count)) \(descriptorValue.hexadecimalString())"
            )
        } else {
            SwiftBleManager.logVerbose(
                "Read value [descriptor: \(descriptor.uuid), characteristic: \(descriptor.characteristic!.uuid)]: \(String(describing: descriptor.value))"
            )
        }

        if readDescriptorCallbacks[key] != nil {
            // The most future proof way of doing this that I could find, other option would be running strcmp on CBUUID strings
            // https://developer.apple.com/documentation/corebluetooth/cbuuid/characteristic_descriptors
            if let descriptorValue = descriptor.value as? Data {
                SwiftBleManager.logVerbose("Descriptor value is Data")
                invokeAndClearDictionary(
                    &readDescriptorCallbacks,
                    withKey: key,
                    usingParameters: [NSNull(), descriptorValue.toArray()]
                )
            } else if let descriptorValue = descriptor.value as? NSNumber {
                SwiftBleManager.logVerbose("Descriptor value is NSNumber")
                var value = descriptorValue.uint64Value
                let byteData = Data(
                    bytes: &value,
                    count: MemoryLayout.size(ofValue: value)
                )
                invokeAndClearDictionary(
                    &readDescriptorCallbacks,
                    withKey: key,
                    usingParameters: [NSNull(), byteData.toArray()]
                )
            } else if let descriptorValue = descriptor.value as? String {
                SwiftBleManager.logVerbose("Descriptor value is String")
                if let byteData = descriptorValue.data(using: .utf8) {
                    invokeAndClearDictionary(
                        &readDescriptorCallbacks,
                        withKey: key,
                        usingParameters: [NSNull(), byteData.toArray()]
                    )
                }
            } else {
                SwiftBleManager.logVerbose(
                    "Unrecognized type of descriptor: (UUID: \(descriptor.uuid), value type: \(type(of: descriptor.value)), value: \(String(describing: descriptor.value)))"
                )
                if let descriptorValue = descriptor.value as? Data {
                    invokeAndClearDictionary(
                        &readDescriptorCallbacks,
                        withKey: key,
                        usingParameters: [NSNull(), descriptorValue.toArray()]
                    )
                }
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let key = Helper.key(
            forPeripheral: peripheral,
            andCharacteristic: characteristic
        )

        if let error = error {
            SwiftBleManager.logError("Error \(characteristic.uuid) :\(error)")
            invokeAndClearDictionary(
                &readCallbacks,
                withKey: key,
                usingParameters: [SwiftBleManager.errorPayload(error), NSNull()]
            )
            return
        }

        if let value = characteristic.value {
            SwiftBleManager.logVerbose(
                "Read value [\(characteristic.uuid)]: \( value.hexadecimalString())"
            )
        }

        serialQueue.sync {
            if readCallbacks[key] != nil {
                invokeAndClearDictionary_THREAD_UNSAFE(
                    &readCallbacks,
                    withKey: key,
                    usingParameters: [
                        NSNull(), characteristic.value!.toArray(),
                    ]
                )
            } else {
                guard let bufferContainer = self.bufferedCharacteristics[key]
                else {
                    // Standard notification
                    self.bleManager?.emitOnDidUpdateValue(forCharacteristic: [
                        "peripheral": peripheral.uuidAsString(),
                        "characteristic": characteristic.uuid.uuidString
                            .lowercased(),
                        "service": characteristic.service!.uuid.uuidString
                            .lowercased(),
                        "value": characteristic.value!.toArray(),
                    ])
                    return
                }

                // Notification with buffer
                var valueToEmit: Data = characteristic.value!
                while !valueToEmit.isEmpty {
                    let rest = bufferContainer.put(valueToEmit)
                    if bufferContainer.isBufferFull {
                        self.bleManager?.emitOnDidUpdateValue(
                            forCharacteristic: [
                                "peripheral": peripheral.uuidAsString(),
                                "characteristic": characteristic.uuid.uuidString
                                    .lowercased(),
                                "service": characteristic.service!.uuid
                                    .uuidString.lowercased(),
                                "value": bufferContainer.items.toArray(),
                            ])
                        bufferContainer.resetBuffer()
                    }

                    valueToEmit = rest
                }
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error = error {
            SwiftBleManager.logError(
                "Error in didUpdateNotificationStateForCharacteristic: \(error)"
            )

            // Remove any buffered data if notification was started with buffer
            let key = Helper.key(
                forPeripheral: peripheral,
                andCharacteristic: characteristic
            )
            self.bufferedCharacteristics.removeValue(forKey: key)

            self.bleManager?.emitOnDidUpdateNotificationState(for: [
                "peripheral": peripheral.uuidAsString(),
                "characteristic": characteristic.uuid.uuidString.lowercased(),
                "isNotifying": false,
                "domain": error._domain,
                "code": error._code,
            ])
        } else {
            self.bleManager?.emitOnDidUpdateNotificationState(for: [
                "peripheral": peripheral.uuidAsString(),
                "characteristic": characteristic.uuid.uuidString.lowercased(),
                "isNotifying": characteristic.isNotifying,
            ])
        }

        let key = Helper.key(
            forPeripheral: peripheral,
            andCharacteristic: characteristic
        )

        if let error = error {
            if notificationCallbacks[key] != nil {
                invokeAndClearDictionary(
                    &notificationCallbacks,
                    withKey: key,
                    usingParameters: [error]
                )
            }
            if stopNotificationCallbacks[key] != nil {
                invokeAndClearDictionary(
                    &stopNotificationCallbacks,
                    withKey: key,
                    usingParameters: [error]
                )
            }
        } else {
            if characteristic.isNotifying {
                SwiftBleManager.logVerbose("Notification began on \(characteristic.uuid)")
                if notificationCallbacks[key] != nil {
                    invokeAndClearDictionary(
                        &notificationCallbacks,
                        withKey: key,
                        usingParameters: []
                    )
                }
            } else {
                // Notification has stopped
                SwiftBleManager.logVerbose("Notification ended on \(characteristic.uuid)")
                if stopNotificationCallbacks[key] != nil {
                    invokeAndClearDictionary(
                        &stopNotificationCallbacks,
                        withKey: key,
                        usingParameters: []
                    )
                }
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor descriptor: CBDescriptor,
        error: Error?
    ) {
        SwiftBleManager.log("didWrite descriptor")

        let key = Helper.key(
            forPeripheral: peripheral,
            andCharacteristic: descriptor.characteristic!,
            andDescriptor: descriptor
        )
        let callbacks = writeDescriptorCallbacks[key]
        if callbacks != nil {
            if let error = error {
                SwiftBleManager.logError("\(error)")
                invokeAndClearDictionary(
                    &writeDescriptorCallbacks,
                    withKey: key,
                    usingParameters: [SwiftBleManager.errorPayload(error)]
                )
            } else {
                invokeAndClearDictionary(
                    &writeDescriptorCallbacks,
                    withKey: key,
                    usingParameters: []
                )
            }
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        SwiftBleManager.log("didWrite")

        let key = Helper.key(
            forPeripheral: peripheral,
            andCharacteristic: characteristic
        )
        let peripheralWriteCallbacks = serialQueue.sync { writeCallbacks[key] }

        if peripheralWriteCallbacks != nil {
            if let error = error {
                SwiftBleManager.logError("\(error)")
                invokeAndClearDictionary(
                    &writeCallbacks,
                    withKey: key,
                    usingParameters: [SwiftBleManager.errorPayload(error)]
                )
                serialQueue.sync {
                    writeQueues.removeValue(forKey: key)
                }
            } else {
                if let message = dequeueNextSplitMessage(forKey: key) {
                    SwiftBleManager.logVerbose("Message to write \(message.hexadecimalString())")
                    peripheral.writeValue(
                        message,
                        for: characteristic,
                        type: .withResponse
                    )
                } else {
                    invokeAndClearDictionary(
                        &writeCallbacks,
                        withKey: key,
                        usingParameters: []
                    )
                }
            }
        }
    }

    @objc public static func getCentralManager() -> CBCentralManager? {
        return sharedManager
    }

    @objc public static func getInstance() -> SwiftBleManager? {
        return shared
    }

    @objc public func enableBluetooth(
        _ callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func getBondedPeripherals(
        _ callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func createBond(
        _ peripheralUUID: String,
        devicePin: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func removeBond(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func removePeripheral(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func requestMTU(
        _ peripheralUUID: String,
        mtu: Int,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func requestConnectionPriority(
        _ peripheralUUID: String,
        connectionPriority: Int,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func refreshCache(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func setName(_ name: String) {
        // Not supported
    }

    @objc public func getAssociatedPeripherals(
        _ callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func removeAssociatedPeripheral(
        _ peripheralUUID: String,
        callback: @escaping RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }

    @objc public func supportsCompanion(
        _ callback: @escaping RCTResponseSenderBlock
    ) {
        callback([NSNull(), false])
    }

    @objc public func companionScan(
        _ serviceUUIDs: [Any],
        option: NSDictionary,
        callback: RCTResponseSenderBlock
    ) {
        callback(["Not supported"])
    }
}
