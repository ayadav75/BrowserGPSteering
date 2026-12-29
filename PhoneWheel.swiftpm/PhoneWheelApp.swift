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
    @Published var display = 0.0  // steering sent to the game, -1...1
    @Published var turn = 0.0     // how far the phone is turned from center, in degrees
    @Published var usb = false
    @Published var ble = false
    @Published var steeringOn = true
    @Published var lockAngle = UserDefaults.standard.object(forKey: "lockAngle") as? Double ?? 90 {
        didSet { UserDefaults.standard.set(lockAngle, forKey: "lockAngle") }
    }
    @Published var inverted = UserDefaults.standard.bool(forKey: "inverted") {
        didSet { UserDefaults.standard.set(inverted, forKey: "inverted") }
    }
    // Dynamic pedals follow the finger's height; fixed ones are fully on at any touch.
    @Published var brakeDynamic = UserDefaults.standard.bool(forKey: "brakeDynamic") {
        didSet { UserDefaults.standard.set(brakeDynamic, forKey: "brakeDynamic") }
    }
    @Published var gasDynamic = UserDefaults.standard.object(forKey: "gasDynamic") as? Bool ?? true {
        didSet { UserDefaults.standard.set(gasDynamic, forKey: "gasDynamic") }
    }

    // Live input.
    private var angle = 0.0, zero = 0.0, turned = 0.0, steer = 0.0
    private var gas = 0.0, brake = 0.0
    private var samples = 0

    private let motion = CMMotionManager()
    private var peripheral: CBPeripheralManager?
    // Encryption required: only a Mac paired with this iPhone can read the steering or send vibration.
    private let ch = CBMutableCharacteristic(type: charUUID, properties: [.notifyEncryptionRequired, .writeWithoutResponse], value: nil,
                                             permissions: [.readEncryptionRequired, .writeEncryptionRequired])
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
            if self.samples % 3 == 0 { self.display = self.steer; self.turn = self.turned }
        }
    }

    private func updateSteer() {
        var a = angle - zero
        if a > 180 { a -= 360 } else if a < -180 { a += 360 }
        turned = a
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

/// Tarmac, chalk, and the two pedal colors. Yellow marks the wheel's center stripe and anything switched away from normal.
enum Paint {
    static let tarmac = Color(red: 0.149, green: 0.161, blue: 0.180)
    static let raised = Color(red: 0.243, green: 0.259, blue: 0.290)
    static let chalk = Color(red: 0.953, green: 0.945, blue: 0.925)
    static let stripe = Color(red: 1.0, green: 0.773, blue: 0.239)
    static let brake = UIColor(red: 0.898, green: 0.220, blue: 0.176, alpha: 1)
    static let gas = UIColor(red: 0.071, green: 0.541, blue: 0.286, alpha: 1)
}

/// Pedal with raw UIKit touches (no gesture-recognizer delay). Analog: finger height sets the amount,
/// sliding changes it live, the highest finger wins. Static: any touch = 100%.
/// The visible plate stops short of the phone's edge, but touches in that gap still count.
final class PedalView: UIView {
    private let onChange: (Double) -> Void
    private let insets: UIEdgeInsets
    private let plate = UIView(), fill = UIView(), level = UIView()
    private let ribs = (0..<3).map { _ in UIView() }  // 25, 50 and 75%, analog only
    private let amount = UILabel()
    private var fingers: [UITouch: Double] = [:]
    private var value = 0.0
    private var voiceOverValue = 0.0

    var analog: Bool { didSet { if analog != oldValue { setNeedsLayout() } } }

    init(label: String, color: UIColor, insets: UIEdgeInsets, analog: Bool, onChange: @escaping (Double) -> Void) {
        self.onChange = onChange
        self.insets = insets
        self.analog = analog
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        plate.isUserInteractionEnabled = false
        plate.backgroundColor = color.withAlphaComponent(0.28)
        plate.layer.cornerRadius = 28
        plate.layer.cornerCurve = .continuous
        plate.clipsToBounds = true
        addSubview(plate)
        fill.backgroundColor = color
        let chalk = UIColor(Paint.chalk)
        level.backgroundColor = chalk
        ribs.forEach { $0.backgroundColor = chalk.withAlphaComponent(0.22); $0.layer.cornerRadius = 3 }
        let name = UILabel()
        name.text = label
        name.font = .systemFont(ofSize: 22, weight: .semibold, width: .expanded)
        name.adjustsFontSizeToFitWidth = true
        amount.font = .monospacedDigitSystemFont(ofSize: 30, weight: .bold)
        amount.text = " "
        [name, amount].forEach { $0.textColor = chalk }
        let text = UIStackView(arrangedSubviews: [name, amount])
        text.axis = .vertical
        text.translatesAutoresizingMaskIntoConstraints = false
        ([fill, level] + ribs + [text]).forEach(plate.addSubview)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: plate.topAnchor, constant: 14),
            text.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 22),
            text.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -22),
        ])
        isAccessibilityElement = true
        accessibilityLabel = label
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        plate.frame = bounds.inset(by: insets)
        for (i, rib) in ribs.enumerated() {
            rib.isHidden = !analog
            rib.frame = CGRect(x: 22, y: plate.bounds.height * CGFloat(i + 1) / 4 - 3, width: plate.bounds.width - 44, height: 6)
        }
        layoutFill()
    }

    private func layoutFill() {
        let h = plate.bounds.height * value
        fill.frame = CGRect(x: 0, y: plate.bounds.height - h, width: plate.bounds.width, height: h)
        level.frame = CGRect(x: 0, y: plate.bounds.height - h, width: plate.bounds.width, height: value > 0 ? 3 : 0)
        amount.text = value > 0 ? "\(Int((value * 100).rounded()))%" : " "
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
        for touch in t where plate.bounds.height > 0 {
            let h = max(0, min(1, 1 - touch.location(in: plate).y / plate.bounds.height))  // 0 = bottom of the plate, 1 = top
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
    let insets: UIEdgeInsets
    let analog: Bool
    let onChange: (Double) -> Void
    func makeUIView(context: Context) -> PedalView { PedalView(label: label, color: color, insets: insets, analog: analog, onChange: onChange) }
    func updateUIView(_ v: PedalView, context: Context) { v.analog = analog }
}

/// The gauge stays level in the real world while the phone turns around it; the yellow stripe is fixed to the
/// phone, like the tape at the top of a racing wheel. The band between the two stops is the usable turn.
struct WheelDial: View {
    let turn: Double, steer: Double, lock: Double
    let on: Bool
    private let band = 14.0

    var body: some View {
        ZStack {
            ZStack {
                arc(-lock, lock).stroke(Paint.raised, style: StrokeStyle(lineWidth: band))
                if on { arc(min(0, held), max(0, held)).stroke(Paint.chalk, style: StrokeStyle(lineWidth: band)) }
                ForEach([-lock, 0, lock], id: \.self) { a in
                    Capsule().fill(Paint.chalk).frame(width: 3, height: 24)
                        .frame(maxHeight: .infinity, alignment: .top).rotationEffect(.degrees(a))
                }
                VStack(spacing: 0) {
                    Text(on ? "\(Int(abs(turn).rounded()))°" : "Off")
                        .font(.system(size: 40, weight: .bold).width(.expanded)).monospacedDigit()
                    Text(caption).font(.subheadline.weight(.medium)).foregroundStyle(Paint.chalk.opacity(0.75))
                }
            }
            .rotationEffect(.degrees(on ? -turn : 0))
            Capsule().fill(on ? Paint.stripe : Paint.raised).frame(width: 12, height: 30)
                .frame(maxHeight: .infinity, alignment: .top).offset(y: -3)
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityElement()
        .accessibilityLabel("Steering")
        .accessibilityValue(on ? "\(Int(abs(turn).rounded())) degrees, \(caption)" : "Off")
    }

    private var held: Double { max(-lock, min(lock, turn)) }

    private var caption: String {
        if !on { return "Pedals only" }
        if abs(steer) >= 1 { return "Full lock" }
        return abs(steer) < 0.03 ? "Straight" : steer < 0 ? "Left" : "Right"
    }

    /// Angles in degrees, 0 = top, positive = clockwise.
    private func arc(_ from: Double, _ to: Double) -> some Shape {
        Circle().inset(by: 12).trim(from: 0, to: (to - from) / 360).rotation(.degrees(from - 90))
    }
}

struct PadButton: ButtonStyle {
    var changed = false  // switched away from normal
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 46)
            .foregroundStyle(changed ? Paint.tarmac : Paint.chalk)
            .background(changed ? Paint.stripe : Paint.raised, in: .rect(cornerRadius: 14, style: .continuous))
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

struct SettingsView: View {
    @ObservedObject var c: Controller
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    pedalMode("Brakes", $c.brakeDynamic)
                    pedalMode("Accelerator", $c.gasDynamic)
                } footer: {
                    Text("Dynamic: the higher you press, the stronger. Fixed: any touch is 100%.")
                }
                Section("Steering") {
                    HStack(spacing: 16) {
                        Text("Full lock at \(Int(c.lockAngle))°").monospacedDigit()
                        Slider(value: $c.lockAngle, in: 20...180, step: 5) { Text("Full lock angle") }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Paint.tarmac)
            .tint(Paint.stripe)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
    }

    private func pedalMode(_ name: String, _ dynamic: Binding<Bool>) -> some View {
        LabeledContent(name) {
            Picker(name, selection: dynamic) {
                Text("Dynamic").tag(true)
                Text("Fixed").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 220)
        }
    }
}

struct ContentView: View {
    @ObservedObject var c: Controller
    @State private var showSettings = false
    var body: some View {
        HStack(spacing: 0) {
            // The gap at the top and outer side keeps a full press off the phone's edge.
            Pedal(label: "Brakes", color: Paint.brake, insets: .init(top: 40, left: 40, bottom: 16, right: 8),
                  analog: c.brakeDynamic) { c.setBrake($0) }
            VStack(spacing: 10) {
                Label(connection, systemImage: c.usb ? "cable.connector" : c.ble ? "iphone.radiowaves.left.and.right" : "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium)).multilineTextAlignment(.center)
                    .foregroundStyle(c.usb || c.ble ? Paint.chalk.opacity(0.75) : Paint.stripe)
                    .frame(minHeight: 36)
                WheelDial(turn: c.turn, steer: c.display, lock: c.lockAngle, on: c.steeringOn)
                Button("Center") { c.center() }.buttonStyle(PadButton())
                HStack(spacing: 8) {
                    Button(c.inverted ? "Inverted" : "Invert") { c.inverted.toggle() }
                        .buttonStyle(PadButton(changed: c.inverted))
                    Button(c.steeringOn ? "Steering on" : "Steering off") { c.steeringOn.toggle() }
                        .buttonStyle(PadButton(changed: !c.steeringOn))
                    Button { showSettings = true } label: { Image(systemName: "gearshape.fill") }
                        .buttonStyle(PadButton()).frame(width: 50)
                        .accessibilityLabel("Settings")
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 14)
            .padding(.bottom, 24)
            .frame(width: 272)
            Pedal(label: "Accelerator", color: Paint.gas, insets: .init(top: 40, left: 8, bottom: 16, right: 40),
                  analog: c.gasDynamic) { c.setGas($0) }
        }
        .foregroundStyle(Paint.chalk)
        .background(Paint.tarmac)
        .ignoresSafeArea()
        .sheet(isPresented: $showSettings) { SettingsView(c: c) }
    }

    private var connection: String {
        if c.usb { return "Connected by cable" }
        return c.ble ? "Connected by Bluetooth" : "Not connected\nStart the receiver on your Mac"
    }
}
