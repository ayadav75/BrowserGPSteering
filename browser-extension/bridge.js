// Extension side: once the page asks for gamepads, connects to the PhoneWheel receiver on this Mac
// and hands every update to gamepad.js in the page. Runs in the extension's own world, so the
// site's security policy can't block the local connection.
const RECEIVER = "ws://127.0.0.1:2346"; // must match WS_PORT in mac-receiver/receiver.swift
let started = false;
let ws;

document.addEventListener("phonewheel-want", () => {
  if (started) return;
  started = true;
  connect();
});

// Vibration for the phone, 3 bytes: [strong 0...100, weak 0...100, duration in 10 ms steps]
document.addEventListener("phonewheel-rumble", (e) => {
  const [strong, weak, ms] = String(e.detail).split(",").map(Number);
  if (![strong, weak, ms].every(Number.isFinite) || ws?.readyState !== WebSocket.OPEN) return;
  const byte = (v, max) => Math.round(Math.max(0, Math.min(max, v)));
  ws.send(new Uint8Array([byte(strong * 100, 100), byte(weak * 100, 100), byte(ms / 10, 255)]));
});

function connect() {
  ws = new WebSocket(RECEIVER);
  ws.binaryType = "arraybuffer";
  ws.onmessage = (e) => {
    // Same 3 bytes the phone sends: [steer as Int8 -100...100, gas 0...100, brake 0...100]
    const b = new Uint8Array(e.data);
    if (b.length < 3) return;
    const steer = Math.max(-1, Math.min(1, ((b[0] << 24) >> 24) / 100));
    const gas = Math.min(1, b[1] / 100);
    const brake = Math.min(1, b[2] / 100);
    document.dispatchEvent(new CustomEvent("phonewheel", { detail: `${steer},${gas},${brake}` }));
  };
  ws.onclose = () => {
    document.dispatchEvent(new CustomEvent("phonewheel-gone"));
    setTimeout(connect, 1000); // receiver not running yet, or restarted
  };
}
