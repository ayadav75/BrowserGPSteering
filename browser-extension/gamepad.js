// Runs inside the page, so the game sees a standard gamepad:
//   left stick X (axes[0]) = steering, right trigger (buttons[7]) = gas, left trigger (buttons[6]) = brake.
// Values arrive from bridge.js as DOM events. Nothing connects until the page actually looks for gamepads.
(() => {
  const realGetGamepads = navigator.getGamepads.bind(navigator);
  const STALE_MS = 300; // phone went quiet: let go of everything, like the receiver does with keys

  // Vibration: hand it to bridge.js, which sends it to the phone as "strong,weak,milliseconds".
  const rumble = (strong, weak, ms) =>
    document.dispatchEvent(new CustomEvent("phonewheel-rumble", { detail: `${strong},${weak},${ms}` }));
  const vibrationActuator = {
    type: "dual-rumble",
    effects: ["dual-rumble"],
    playEffect(type, { duration = 0, strongMagnitude = 0, weakMagnitude = 0 } = {}) {
      if (type !== "dual-rumble") return Promise.reject(new DOMException("Unsupported effect", "NotSupportedError"));
      rumble(strongMagnitude, weakMagnitude, duration);
      return new Promise((done) => setTimeout(done, duration, "complete"));
    },
    reset() {
      rumble(0, 0, 0);
      return Promise.resolve("complete");
    },
  };

  // One object updated in place, for games that keep the reference from 'gamepadconnected'.
  const pad = {
    id: "PhoneWheel (STANDARD GAMEPAD Vendor: 0000 Product: 0000)",
    index: 0,
    connected: false,
    mapping: "standard",
    timestamp: 0,
    axes: [0, 0, 0, 0],
    buttons: Array.from({ length: 17 }, () => ({ pressed: false, touched: false, value: 0 })),
    vibrationActuator,
  };
  let lastUpdate = 0;
  let wanted = false;

  const want = () => {
    if (wanted) return;
    wanted = true;
    document.dispatchEvent(new CustomEvent("phonewheel-want"));
  };

  const setButton = (i, v) => {
    const b = pad.buttons[i];
    b.value = v;
    b.touched = v > 0;
    b.pressed = v > 0.05;
  };

  const set = (steer, gas, brake) => {
    pad.axes[0] = steer;
    setButton(7, gas);
    setButton(6, brake);
    pad.timestamp = performance.now();
  };

  const fire = (type) => {
    const ev = new Event(type);
    Object.defineProperty(ev, "gamepad", { value: pad });
    window.dispatchEvent(ev);
  };

  navigator.getGamepads = function () {
    want();
    if (!pad.connected) return realGetGamepads();
    if (performance.now() - lastUpdate > STALE_MS) set(0, 0, 0);
    return [pad, null, null, null];
  };

  // Games that wait for 'gamepadconnected' before polling also count as asking.
  // shortcut: a game that only sets window.ongamepadconnected is not detected; hook that setter if one turns up.
  const addEventListener = window.addEventListener;
  window.addEventListener = function (type, ...rest) {
    if (type === "gamepadconnected") want();
    return addEventListener.call(this, type, ...rest);
  };

  document.addEventListener("phonewheel", (e) => {
    const [steer, gas, brake] = String(e.detail).split(",").map(Number);
    if (![steer, gas, brake].every(Number.isFinite)) return;
    set(steer, gas, brake);
    lastUpdate = performance.now();
    if (!pad.connected) {
      pad.connected = true;
      fire("gamepadconnected");
    }
  });

  document.addEventListener("phonewheel-gone", () => {
    if (!pad.connected) return;
    set(0, 0, 0);
    pad.connected = false;
    fire("gamepaddisconnected");
  });
})();
