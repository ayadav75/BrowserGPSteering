// Mac side of PhoneWheel: takes steering from the iPhone app over USB or Bluetooth and hands it to the
// PhoneWheel Gamepad browser extension. Nothing else on the Mac gets input.
// Build and run with ./run.sh (it packages this as a tiny .app: macOS only grants Bluetooth to an app with its own Info.plist).
import Foundation
import CoreBluetooth
import Network

let PORT: UInt16 = 2345  // must match the iPhone app
let WS_PORT: NWEndpoint.Port = 2346  // must match browser-extension/bridge.js
let serviceUUID = CBUUID(string: "6E1F0001-5A4B-4C3D-9E2F-1A2B3C4D5E6F")
let charUUID = CBUUID(string: "6E1F0002-5A4B-4C3D-9E2F-1A2B3C4D5E6F")

// MARK: Gamepad feed for the browser extension (local only)

/// Pages running the PhoneWheel Gamepad extension. Touched only on the main thread.
var browsers: [NWConnection] = []

/// Browsers state which site or extension opened a connection, and a page can't fake it. bridge.js counts as the game's
/// site, start.js as the extension. Any other website is refused.
func isAllowed(origin: String?) -> Bool {
    guard let origin else { return false }
    return origin == "https://browsergp.com" || origin.hasPrefix("chrome-extension://")  // same site as in manifest.json
}

func startGamepadFeed() {
    let params = NWParameters.tcp
    params.requiredInterfaceType = .loopback  // never reachable from the network
    let ws = NWProtocolWebSocket.Options()
    ws.setClientRequestHandler(.main) { _, headers in
        let origin = headers.first { $0.name.lowercased() == "origin" }?.value
        if isAllowed(origin: origin) { return .init(status: .accept, subprotocol: nil) }
        print("Refused a connection from \(origin ?? "an unknown program")")
        return .init(status: .reject, subprotocol: nil)
    }
    params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
    guard let listener = try? NWListener(using: params, on: WS_PORT) else {
        print("Gamepad feed unavailable: port \(WS_PORT) is in use, so the extension can't connect.")
        return
    }
    listener.newConnectionHandler = { conn in
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                browsers.append(conn)
                print("Browser connected: sending gamepad input")
                receiveFromBrowser(conn)
            case .failed, .cancelled:
                let had = browsers.contains { $0 === conn }
                browsers.removeAll { $0 === conn }
                if case .failed = state { conn.cancel() }
                if had { print(browsers.isEmpty ? "Browser disconnected" : "A browser disconnected") }
            default:
                break
            }
        }
        conn.start(queue: .main)
    }
    listener.start(queue: .main)
}

/// Packet: [steer as Int8 -100...100, gas 0...100, brake 0...100]. The extension checks and clamps the values,
/// and lets go of everything if they stop coming.
func forward(_ b: [UInt8]) {
    guard !browsers.isEmpty else { return }
    let ctx = NWConnection.ContentContext(identifier: "pad", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
    for conn in browsers {
        conn.send(content: Data(b.prefix(3)), contentContext: ctx, isComplete: true,
                  completion: .contentProcessed { err in if err != nil { conn.cancel() } })
    }
}

/// From the extension: vibration, passed to the phone unchanged as [strong 0...100, weak 0...100, duration in 10 ms steps],
/// or the text "stop" from its toolbar button.
func receiveFromBrowser(_ conn: NWConnection) {
    conn.receiveMessage { data, ctx, _, err in
        let ws = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        guard err == nil, let ws, ws.opcode != .close else { conn.cancel(); return }
        if ws.opcode == .binary, let data, data.count == 3 { sendToPhone([UInt8](data)) }
        if ws.opcode == .text, data == Data("stop".utf8) { exit(0) }
        receiveFromBrowser(conn)
    }
}

var usbFD: Int32?  // main thread only

func sendToPhone(_ b: [UInt8]) {
    if let fd = usbFD {
        _ = b.withUnsafeBytes { Darwin.send(fd, $0.baseAddress!, b.count, MSG_DONTWAIT) }  // never stall input for a vibration
    } else {
        ble.write(b)
    }
}

// MARK: USB via usbmuxd (the service Finder and Xcode use to talk to a plugged-in iPhone)

func readAll(_ fd: Int32, _ buf: inout [UInt8]) -> Bool {
    let total = buf.count
    var n = 0
    while n < total {
        let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + n, total - n) }
        if r <= 0 { return false }
        n += r
    }
    return true
}

func writeAll(_ fd: Int32, _ buf: [UInt8]) -> Bool {
    var n = 0
    while n < buf.count {
        let r = buf.withUnsafeBytes { write(fd, $0.baseAddress! + n, buf.count - n) }
        if r <= 0 { return false }
        n += r
    }
    return true
}

func muxOpen() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { dst in "/var/run/usbmuxd".utf8CString.withUnsafeBytes { dst.copyMemory(from: $0) } }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if ok != 0 { close(fd); return nil }
    return fd
}

func muxSend(_ fd: Int32, _ msg: [String: Any]) -> Bool {
    var m = msg
    m["ClientVersionString"] = "phonewheel"
    m["ProgName"] = "phonewheel"
    guard let body = try? PropertyListSerialization.data(fromPropertyList: m, format: .xml, options: 0) else { return false }
    // Header: length (incl. header), version 1, type 8 = plist, tag. All little-endian UInt32.
    let header = [UInt32(16 + body.count), 1, 8, 1].flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
    return writeAll(fd, header + [UInt8](body))
}

func muxRecv(_ fd: Int32) -> [String: Any]? {
    var header = [UInt8](repeating: 0, count: 16)
    guard readAll(fd, &header) else { return nil }
    let len = Int(header[0]) | Int(header[1]) << 8 | Int(header[2]) << 16 | Int(header[3]) << 24
    guard len >= 16, len < 1 << 20 else { return nil }
    var body = [UInt8](repeating: 0, count: len - 16)
    guard readAll(fd, &body) else { return nil }
    return (try? PropertyListSerialization.propertyList(from: Data(body), format: nil)) as? [String: Any]
}

func usbDeviceID() -> Int? {
    guard let fd = muxOpen() else { return nil }
    defer { close(fd) }
    guard muxSend(fd, ["MessageType": "ListDevices"]), let r = muxRecv(fd),
          let list = r["DeviceList"] as? [[String: Any]] else { return nil }
    let usb = list.first { ($0["Properties"] as? [String: Any])?["ConnectionType"] as? String == "USB" }
    return usb?["DeviceID"] as? Int
}

func muxConnect(_ id: Int, _ port: UInt16) -> Int32? {
    guard let fd = muxOpen() else { return nil }
    // usbmuxd wants the port in network byte order
    if muxSend(fd, ["MessageType": "Connect", "DeviceID": id, "PortNumber": Int(port.bigEndian)]),
       let r = muxRecv(fd), r["Number"] as? Int == 0 {
        return fd
    }
    close(fd)
    return nil
}

func usbLoop() {
    while true {  // retry every second: phone unplugged, app not open, or DeviceID changed after replug
        if let id = usbDeviceID(), let fd = muxConnect(id, PORT) {
            print("USB connected")
            DispatchQueue.main.sync { usbFD = fd }
            var buf = [UInt8](repeating: 0, count: 3)
            while readAll(fd, &buf) {
                let b = buf
                DispatchQueue.main.async { forward(b) }
            }
            DispatchQueue.main.sync { usbFD = nil }  // before close, so nothing writes to a reused descriptor
            close(fd)
            print("USB disconnected")
        }
        sleep(1)
    }
}

// MARK: Bluetooth (Mac = central, iPhone app = peripheral)

final class BLE: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var cm: CBCentralManager!
    var phone: CBPeripheral?
    var rumbleChar: CBCharacteristic?

    override init() {
        super.init()
        cm = CBCentralManager(delegate: self, queue: .main)
    }

    func write(_ b: [UInt8]) {
        guard let ch = rumbleChar, let phone, phone.canSendWriteWithoutResponse else { return }
        phone.writeValue(Data(b), for: ch, type: .withoutResponse)
    }

    func scan() { cm.scanForPeripherals(withServices: [serviceUUID]) }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { print("Bluetooth on, looking for the iPhone app"); scan() }
        else if c.state == .unauthorized { print("Bluetooth permission denied: allow it in System Settings > Privacy & Security > Bluetooth") }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) {
        phone = p
        c.stopScan()
        c.connect(p)
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        p.delegate = self
        p.discoverServices([serviceUUID])
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] where s.uuid == serviceUUID { p.discoverCharacteristics([charUUID], for: s) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        for ch in s.characteristics ?? [] where ch.uuid == charUUID {
            p.setNotifyValue(true, for: ch)
            if ch.properties.contains(.writeWithoutResponse) { rumbleChar = ch }  // missing in older phone app builds
        }
    }

    /// The phone app only accepts a paired Mac, so the first time macOS and iOS ask to pair before this succeeds.
    func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor ch: CBCharacteristic, error: Error?) {
        if let error {
            print("Bluetooth pairing failed (\(error.localizedDescription)). Reopen the iPhone app and accept the pairing request.")
        } else if ch.isNotifying {
            print("Bluetooth connected")
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let v = ch.value { forward([UInt8](v)) }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        print("Bluetooth disconnected")
        phone = nil
        rumbleChar = nil
        scan()
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        phone = nil
        scan()
    }
}

// MARK: Main

signal(SIGPIPE, SIG_IGN)  // a write to a closed usbmuxd socket must not kill the process

let ble = BLE()
startGamepadFeed()
Thread { usbLoop() }.start()
print("PhoneWheel receiver running. Open the app on your iPhone (USB cable or Bluetooth). Ctrl+C to quit.")
RunLoop.main.run()
