import SwiftUI
import UIKit
import CoreMotion
import CoreBluetooth
import CoreHaptics
import Network

// Must match mac-receiver/receiver.swift.
// Packet: 3 bytes = [steer as Int8 -100...100, gas 0...100, brake 0...100].
// Sent on every motion reading (100 per second) and the instant a pedal changes.
// The Mac sends vibration back: 3 bytes = [strong 0...100, weak 0...100, duration in 10 ms steps].
let usbPort: NWEndpoint.Port = 2345
let serviceUUID = CBUUID(string: "6E1F0001-5A4B-4C3D-9E2F-1A2B3C4D5E6F")
let charUUID = CBUUID(string: "6E1F0002-5A4B-4C3D-9E2F-1A2B3C4D5E6F")

@main
struct PhoneWheelApp: App {
    @StateObject private var c = Controller()
    var body: some Scene {
        WindowGroup {
            ContentView(c: c)
                .preferredColorScheme(.dark)
                .persistentSystemOverlays(.hidden)
                .defersSystemGestures(on: .all)  // otherwise iOS holds back touches near the screen edges, where the pedals are
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true; c.start() }
        }
    }
}

final class Controller: NSObject, ObservableObject, CBPeripheralManagerDelegate {
    // Screen state. `display` is refreshed ~33 times a second so redrawing never competes with input.
    @Published var display = 0.0
    @Published var usb = false
    @Published var ble = false
    @Published var steeringOn = true
    @Published var lockAngle = UserDefaults.standard.object(forKey: "lockAngle") as? Double ?? 90 {
        didSet { UserDefaults.standard.set(lockAngle, forKey: "lockAngle") }
    }
    @Published var inverted = UserDefaults.standard.bool(forKey: "inverted") {
        didSet { UserDefaults.standard.set(inverted, forKey: "inverted") }
    }

    // Live input.
    private var angle = 0.0, zero = 0.0, steer = 0.0
    private var gas = 0.0, brake = 0.0
    private var samples = 0

    private let motion = CMMotionManager()
    private var peripheral: CBPeripheralManager?
    private let ch = CBMutableCharacteristic(type: charUUID, properties: [.notify, .writeWithoutResponse], value: nil, permissions: [.readable, .writeable])
    private let rumble = Rumble()
    private var blePending = false
    private var listener: NWListener?
    private var conns: [NWConnection] = []

    func start() {
        guard listener == nil else { return }
        peripheral = CBPeripheralManager(delegate: self, queue: .main)

        // USB: the Mac reaches this port through the cable (usbmuxd), which arrives on loopback.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredInterfaceType = .loopback
        listener = try? NWListener(using: params, on: usbPort)
        listener?.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener?.start(queue: .main)

        motion.deviceMotionUpdateInterval = 1.0 / 100  // CoreMotion's top rate
        motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, let g = m?.gravity else { return }
            // Rotation in the screen's own plane, like turning a wheel. Using the full angle (not one
            // gravity component) keeps it linear all the way round and unaffected by tilting the phone back.
            self.angle = atan2(-g.y, -g.x) * 180 / .pi
            self.updateSteer()
            self.samples += 1
            if self.samples % 3 == 0 { self.display = self.steer }
        }
    }

    private func updateSteer() {
        var a = angle - zero
        if a > 180 { a -= 360 } else if a < -180 { a += 360 }
        steer = steeringOn ? max(-1, min(1, (inverted ? -a : a) / lockAngle)) : 0
        send()
    }

    func setGas(_ v: Double) { gas = v; send() }
    func setBrake(_ v: Double) { brake = v; send() }
    func center() { zero = angle }

    private func send() {
        let pkt = Data([UInt8(bitPattern: Int8((steer * 100).rounded())), UInt8((gas * 100).rounded()), UInt8((brake * 100).rounded())])
        for conn in conns {
            conn.send(content: pkt, completion: .contentProcessed { [weak conn] err in if err != nil { conn?.cancel() } })
        }
        if ble, let p = peripheral, !p.updateValue(pkt, for: ch, onSubscribedCentrals: nil) {
            blePending = true  // radio queue full: resend the latest state as soon as it drains
        }
    }

    private func accept(_ conn: NWConnection) {
        conns.append(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            if case .failed = state { conn.cancel() }
            if case .cancelled = state { self.conns.removeAll { $0 === conn }; self.usb = !self.conns.isEmpty }
        }
        conn.start(queue: .main)
        usb = true
        receive(conn)
    }

    private func receive(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 3, maximumLength: 3) { [weak self, weak conn] data, _, done, err in
            guard let self, let conn else { return }
            if let data { self.rumble.play([UInt8](data)) }
            if done || err != nil { conn.cancel() } else { self.receive(conn) }
        }
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        if let v = requests.last?.value { rumble.play([UInt8](v)) }
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        guard p.state == .poweredOn else { ble = false; return }
        let svc = CBMutableService(type: serviceUUID, primary: true)
        svc.characteristics = [ch]
        p.removeAllServices()
        p.add(svc)
        p.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceUUID], CBAdvertisementDataLocalNameKey: "PhoneWheel"])
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didSubscribeTo c: CBCharacteristic) {
        p.setDesiredConnectionLatency(.low, for: central)
        ble = true
    }

    func peripheralManager(_ p: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom c: CBCharacteristic) {
        ble = false
    }

    func peripheralManagerIsReady(toUpdateSubscribers p: CBPeripheralManager) {
        if blePending { blePending = false; send() }
    }
}

/// Game vibration on the iPhone's Taptic Engine. Main thread only. Does nothing on devices without one.
final class Rumble {
    private var engine: CHHapticEngine?
    private var player: CHHapticAdvancedPatternPlayer?
    private var playing = false
    private var stop: DispatchWorkItem?

    /// One endless buzz whose strength is changed live, because games resend the effect many times a second.
    private func prepare() throws -> CHHapticAdvancedPatternPlayer {
        if let player { return player }
        let e = try CHHapticEngine()
        e.playsHapticsOnly = true
        // iOS stops the engine when the app leaves the screen: rebuild it on the next vibration.
        e.stoppedHandler = { [weak self] _ in DispatchQueue.main.async { self?.drop() } }
        e.resetHandler = { [weak self] in DispatchQueue.main.async { self?.drop() } }
        try e.start()
        let buzz = CHHapticEvent(eventType: .hapticContinuous, parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0),
        ], relativeTime: 0, duration: 10)
        let p = try e.makeAdvancedPlayer(with: CHHapticPattern(events: [buzz], parameters: []))
        p.loopEnabled = true
        engine = e
        player = p
        return p
    }

    private func drop() { engine = nil; player = nil; playing = false }

    func play(_ b: [UInt8]) {
        guard b.count == 3, CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        stop?.cancel()
        let strong = min(1, Float(b[0]) / 100), weak = min(1, Float(b[1]) / 100)
        let level = max(strong, weak)
        guard level > 0, b[2] > 0 else { halt(); return }
        do {
            let p = try prepare()
            if !playing { try p.start(atTime: CHHapticTimeImmediate); playing = true }
            // A controller's strong motor is a deep rumble, the weak one a fine buzz: sharpness is the mix.
            try p.sendParameters([
                CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: level, relativeTime: 0),
                CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: weak / (strong + weak), relativeTime: 0),
            ], atTime: CHHapticTimeImmediate)
        } catch { drop(); return }
        let s = DispatchWorkItem { [weak self] in self?.halt() }
        stop = s
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(b[2]) / 100, execute: s)
    }

    private func halt() {
        if playing { try? player?.stop(atTime: CHHapticTimeImmediate) }
        playing = false
    }
}

/// Pedal with raw UIKit touches (no gesture-recognizer delay). Analog: finger height sets the amount,
/// sliding changes it live, the highest finger wins. Static: any touch = 100%.
final class PedalView: UIView {
    private let onChange: (Double) -> Void
    private let fill = UIView()
    private var fingers: [UITouch: Double] = [:]
    private var value = 0.0
    private var voiceOverValue = 0.0

    private let analog: Bool

    init(label: String, color: UIColor, analog: Bool, onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        self.analog = analog
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = color.withAlphaComponent(0.35)
        fill.backgroundColor = color
        fill.isUserInteractionEnabled = false
        addSubview(fill)
        let l = UILabel()
        l.text = label
        l.font = .systemFont(ofSize: 34, weight: .bold)
        l.textColor = .white
        l.translatesAutoresizingMaskIntoConstraints = false
        addSubview(l)
        NSLayoutConstraint.activate([l.centerXAnchor.constraint(equalTo: centerXAnchor), l.centerYAnchor.constraint(equalTo: centerYAnchor)])
        isAccessibilityElement = true
        accessibilityLabel = label
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutFill()
    }

    private func layoutFill() {
        let h = bounds.height * value
        fill.frame = CGRect(x: 0, y: bounds.height - h, width: bounds.width, height: h)
    }

    private func update() {
        let v = max(fingers.values.max() ?? 0, voiceOverValue)
        guard v != value else { return }
        value = v
        onChange(v)
        layoutFill()
        accessibilityValue = "\(Int(v * 100)) percent"
    }

    private func track(_ t: Set<UITouch>) {
        for touch in t where bounds.height > 0 {
            let h = max(0, min(1, 1 - touch.location(in: self).y / bounds.height))  // 0 = bottom edge, 1 = top
            fingers[touch] = analog ? h : 1
        }
        update()
    }

    private func lift(_ t: Set<UITouch>) {
        for touch in t { fingers[touch] = nil }
        update()
    }

    override func touchesBegan(_ t: Set<UITouch>, with e: UIEvent?) { track(t) }
    override func touchesMoved(_ t: Set<UITouch>, with e: UIEvent?) { track(t) }
    override func touchesEnded(_ t: Set<UITouch>, with e: UIEvent?) { lift(t) }
    override func touchesCancelled(_ t: Set<UITouch>, with e: UIEvent?) { lift(t) }

    // VoiceOver: swipe up/down on the pedal to change it in 25% steps.
    override func accessibilityIncrement() { voiceOverValue = min(1, voiceOverValue + 0.25); update() }
    override func accessibilityDecrement() { voiceOverValue = max(0, voiceOverValue - 0.25); update() }
}

struct Pedal: UIViewRepresentable {
    let label: String
    let color: UIColor
    var analog = false
    let onChange: (Double) -> Void
    func makeUIView(context: Context) -> PedalView { PedalView(label: label, color: color, analog: analog, onChange: onChange) }
    func updateUIView(_ v: PedalView, context: Context) {}
}

struct SteerBar: View {
    let value: Double
    var body: some View {
        GeometryReader { g in
            ZStack {
                Capsule().fill(.gray.opacity(0.3))
                Capsule().fill(.white).frame(width: 8).offset(x: value * (g.size.width - 8) / 2)
            }
        }
        .frame(height: 14)
        .accessibilityLabel("Steering")
        .accessibilityValue(String(format: "%+.2f", value))
    }
}

struct ContentView: View {
    @ObservedObject var c: Controller
    var body: some View {
        HStack(spacing: 0) {
            Pedal(label: "BRAKE", color: .systemRed) { c.setBrake($0) }
            VStack(spacing: 10) {
                SteerBar(value: c.display)
                Text(String(format: "%+.2f", c.display)).monospacedDigit()
                Text("USB \(c.usb ? "on" : "off") · Bluetooth \(c.ble ? "on" : "off")").font(.footnote)
                Toggle("Steering", isOn: $c.steeringOn)
                Text("Full lock at \(Int(c.lockAngle))°").font(.footnote)
                Slider(value: $c.lockAngle, in: 20...180, step: 5)
                HStack {
                    Button("Center") { c.center() }
                    Button(c.inverted ? "Inverted" : "Invert") { c.inverted.toggle() }
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, 16)
            .frame(width: 260)
            Pedal(label: "GAS", color: .systemGreen, analog: true) { c.setGas($0) }
                .padding([.top, .trailing], 40)  // keep full throttle (top) away from the phone's edge
        }
        .foregroundStyle(.white)
        .background(.black)
        .ignoresSafeArea()
    }
}
