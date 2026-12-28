// Mac side of PhoneWheel: takes steering from the iPhone app over USB or Bluetooth and presses arrow keys.
// Build and run with ./run.sh (it packages this as a tiny .app: macOS only grants Bluetooth to an app with its own Info.plist).
// Self-check: swiftc receiver.swift -o /tmp/pw && /tmp/pw --test
import Foundation
import CoreBluetooth
import ApplicationServices  // CGEvent key presses + Accessibility check
import Network

let LEFT: CGKeyCode = 123, RIGHT: CGKeyCode = 124, GAS: CGKeyCode = 126, BRAKE: CGKeyCode = 125  // arrows. WASD: 0, 2, 13, 1
let DEADZONE = 0.03
let TICK = 1.0 / 60  // one key decision per game frame
let PORT: UInt16 = 2345  // must match the iPhone app
let WS_PORT: NWEndpoint.Port = 2346  // must match browser-extension/bridge.js
let serviceUUID = CBUUID(string: "6E1F0001-5A4B-4C3D-9E2F-1A2B3C4D5E6F")
let charUUID = CBUUID(string: "6E1F0002-5A4B-4C3D-9E2F-1A2B3C4D5E6F")

// State, touched only on the main thread.
var steer = 0.0, lastPacket = Date.distantPast
var held: [CGKeyCode: Bool] = [:]

func key(_ code: CGKeyCode, _ down: Bool) {
    if held[code] == down { return }
    held[code] = down
    CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
}

/// Games only see keys as on/off, so an analog amount (0...1) becomes a key pattern whose average equals
/// the amount, spread as evenly as possible: 0.5 = on,off,on,off; 0.25 = on,off,off,off; 1 = held.
/// (Error diffusion, one decision per tick.) Starting from zero, the first decision presses at once.
struct Modulator {
    private var acc = 0.999
    mutating func next(_ amount: Double) -> Bool {
        let m = amount < DEADZONE ? 0 : min(1, amount)
        guard m > 0 else { acc = 0.999; return false }  // primed for an instant press next time
        acc += m
        guard acc >= 1 else { return false }
        acc -= 1
        return true
    }
}

/// Packet: [steer as Int8 -100...100, gas 0...100, brake 0...100].
func parse(_ b: [UInt8]) -> (steer: Double, gas: Double, brake: Double)? {
    guard b.count >= 3 else { return nil }
    return (max(-1, min(1, Double(Int8(bitPattern: b[0])) / 100)), min(1, Double(b[1]) / 100), min(1, Double(b[2]) / 100))
}

var gas = 0.0, brake = 0.0, steerSide = 0.0
var steerMod = Modulator(), gasMod = Modulator(), brakeMod = Modulator()

func stepSteer(_ s: Double) {
    let side: Double = s > 0 ? 1 : -1
    if side != steerSide { steerSide = side; steerMod = Modulator() }  // a change of direction reacts at once
    let on = steerMod.next(abs(s))
    key(LEFT, on && side < 0)
    key(RIGHT, on && side > 0)
}

func stepPedals(_ g: Double, _ b: Double) {
    key(GAS, gasMod.next(g))
    key(BRAKE, brakeMod.next(b))
}

func apply(_ b: [UInt8]) {
    guard let p = parse(b) else { return }
    let started = (p.gas >= DEADZONE) != (gas >= DEADZONE) || (p.brake >= DEADZONE) != (brake >= DEADZONE)
    steer = p.steer
    gas = p.gas
    brake = p.brake
    lastPacket = Date()
    if started && browsers.isEmpty { stepPedals(gas, brake) }  // pressing or lifting a pedal hits the keyboard now, not on the next tick
    forward(b)
}

// MARK: Gamepad feed for the browser extension (local only)

/// Browsers running the PhoneWheel Gamepad extension. While any is connected, input goes to them as a
/// gamepad and the arrow keys stay up, so the game never gets both.
var browsers: [NWConnection] = []

func startGamepadFeed() {
    let params = NWParameters.tcp
    params.requiredInterfaceType = .loopback  // never reachable from the network
    params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
    guard let listener = try? NWListener(using: params, on: WS_PORT) else {
        print("Gamepad feed unavailable: port \(WS_PORT) is in use. Arrow keys still work.")
        return
    }
    listener.newConnectionHandler = { conn in
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                browsers.append(conn)
                print("Browser connected: sending gamepad input, arrow keys off")
                receiveRumble(conn)
            case .failed, .cancelled:
                let had = browsers.contains { $0 === conn }
                browsers.removeAll { $0 === conn }
                if case .failed = state { conn.cancel() }
                if had { print(browsers.isEmpty ? "Browser disconnected: back to arrow keys" : "A browser disconnected") }
            default:
                break
            }
        }
        conn.start(queue: .main)
    }
    listener.start(queue: .main)
}

func forward(_ b: [UInt8]) {
    guard !browsers.isEmpty else { return }
    let ctx = NWConnection.ContentContext(identifier: "pad", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
    for conn in browsers {
        conn.send(content: Data(b.prefix(3)), contentContext: ctx, isComplete: true,
                  completion: .contentProcessed { err in if err != nil { conn.cancel() } })
    }
}

/// Vibration from the game, passed to the phone unchanged: [strong 0...100, weak 0...100, duration in 10 ms steps].
func receiveRumble(_ conn: NWConnection) {
    conn.receiveMessage { data, ctx, _, err in
        let ws = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
        guard err == nil, let ws, ws.opcode != .close else { conn.cancel(); return }
        if ws.opcode == .binary, let data, data.count == 3 { sendToPhone([UInt8](data)) }
        receiveRumble(conn)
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
                DispatchQueue.main.async { apply(b) }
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
            print("Bluetooth connected")
        }
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        if let v = ch.value { apply([UInt8](v)) }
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

if CommandLine.arguments.contains("--test") {
    func duty(_ a: Double, _ n: Int = 600) -> Double {
        var m = Modulator(); var on = 0
        for _ in 0..<n where m.next(a) { on += 1 }
        return Double(on) / Double(n)
    }
    for a in [0.1, 0.25, 0.5, 0.8, 1.0] { precondition(abs(duty(a) - a) < 0.01, "average must match amount \(a)") }
    precondition(duty(0.02) == 0)                        // deadzone
    var m = Modulator()
    precondition(m.next(0.1))                            // starting from zero presses at once
    precondition(!m.next(0) && m.next(0.1))              // ...and again after letting go
    m = Modulator()
    precondition((0..<6).map { _ in m.next(0.5) } == [true, false, true, false, true, false])  // evenly spread
    precondition(parse([UInt8(bitPattern: -50), 30, 100])! == (-0.5, 0.3, 1))
    precondition(parse([UInt8(bitPattern: 127), 255, 0])! == (1, 1, 0))  // out-of-range values are clamped
    precondition(parse([1, 2]) == nil)
    precondition(UInt16(2345).bigEndian == 0x2909)       // port byte order usbmuxd expects
    print("ok")
    exit(0)
}

signal(SIGPIPE, SIG_IGN)  // a write to a closed usbmuxd socket must not kill the process
signal(SIGINT, SIG_IGN)
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
sigint.setEventHandler {
    for k in [LEFT, RIGHT, GAS, BRAKE] { key(k, false) }  // never leave a key stuck down
    exit(0)
}
sigint.resume()

let ticker = DispatchSource.makeTimerSource(queue: .main)
ticker.schedule(deadline: .now(), repeating: TICK, leeway: .milliseconds(1))
ticker.setEventHandler {
    // Keys only while no browser takes the gamepad feed; phone gone quiet releases everything.
    let keys = Date().timeIntervalSince(lastPacket) < 0.3 && browsers.isEmpty
    stepSteer(keys ? steer : 0)
    stepPedals(keys ? gas : 0, keys ? brake : 0)
}
ticker.resume()

// Without Accessibility permission macOS silently drops every key press, so say so up front (and ask).
let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
print(trusted ? "Accessibility: allowed" : "Accessibility: NOT allowed - turn on PhoneWheel Receiver in System Settings > Privacy & Security > Accessibility, then restart this")

let ble = BLE()
startGamepadFeed()
Thread { usbLoop() }.start()
print("PhoneWheel receiver running. Open the app on your iPhone (USB cable or Bluetooth). Ctrl+C to quit.")
RunLoop.main.run()
