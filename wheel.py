#!/usr/bin/env python3
"""iPhone as a steering wheel for a Mac. Stdlib only.
Run `python3 wheel.py`, then open the printed https URL in iPhone Safari (same Wi-Fi).
Tilt = steer, right button = gas, left button = brake. Sent to the Mac as arrow keys."""
import ctypes, json, os, socket, ssl, subprocess, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 8443
LEFT, RIGHT, GAS, BRAKE = 123, 124, 126, 125  # macOS keycodes for arrows. For WASD use 0, 2, 13, 1
DEADZONE = 0.08
PERIOD = 0.05  # steering PWM cycle: games only see on/off keys, so 0.4 tilt = key held 40% of the time
HERE = os.path.dirname(os.path.abspath(__file__))
CERT, KEY = os.path.join(HERE, "cert.pem"), os.path.join(HERE, "key.pem")

cg = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
cg.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
cg.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
cg.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
cg.CFRelease.argtypes = [ctypes.c_void_p]

held = {}
def key(code, down):
    if held.get(code) == down:
        return
    held[code] = down
    e = cg.CGEventCreateKeyboardEvent(None, code, down)
    cg.CGEventPost(0, e)  # 0 = kCGHIDEventTap
    cg.CFRelease(e)

def steer_key(steer, phase):
    """Which steering key is down at this point (phase 0..1) of the PWM cycle."""
    if abs(steer) < DEADZONE or phase >= abs(steer):
        return None
    return RIGHT if steer > 0 else LEFT

state = {"steer": 0.0, "gas": False, "brake": False, "t": 0.0}

def driver():
    while True:
        alive = time.time() - state["t"] < 0.3  # phone went quiet: release everything
        k = steer_key(state["steer"] if alive else 0, (time.time() % PERIOD) / PERIOD)
        key(LEFT, k == LEFT); key(RIGHT, k == RIGHT)
        key(GAS, alive and state["gas"]); key(BRAKE, alive and state["brake"])
        time.sleep(0.005)

PAGE = b"""<!doctype html><meta name=viewport content="width=device-width,initial-scale=1,user-scalable=no">
<style>body{margin:0;display:flex;height:100vh;font:20px system-ui;background:#111;color:#eee;-webkit-user-select:none;user-select:none;touch-action:none}
#b,#g{flex:1;border:0;font:inherit;color:#fff}#b{background:#822}#g{background:#282}
#m{flex:1;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:12px}
#m button{padding:12px 20px;border:0;border-radius:8px;background:#333;color:#eee;font:inherit}
/* iOS Safari can't lock orientation: when the page is portrait, draw it rotated so it always looks landscape
   (home button / bottom edge on the right). With iOS Portrait Orientation Lock on, the page never re-rotates. */
@media (orientation:portrait){body{position:fixed;top:0;left:0;width:100dvh;height:100dvw;transform-origin:top left;transform:rotate(90deg) translateY(-100%)}}</style>
<button id=b>BRAKE</button>
<div id=m><div id=s>Tap Start</div><button id=go>Start</button><button id=st>Steering: ON</button><button id=c>Center</button><button id=i>Invert</button></div>
<button id=g>GAS</button>
<script>
let gy=0,zero=0,inv=1,gas=false,brake=false,steerOn=true,busy=false,dirty=false;
const hold=(el,set)=>{el.ontouchstart=e=>{e.preventDefault();set(true);send()};el.ontouchend=el.ontouchcancel=()=>{set(false);send()}};
hold(g,v=>gas=v);hold(b,v=>brake=v);
go.onclick=async()=>{
  if(window.DeviceMotionEvent&&DeviceMotionEvent.requestPermission&&await DeviceMotionEvent.requestPermission()!=='granted'){s.textContent='Motion permission denied';return}
  addEventListener('devicemotion',e=>{gy=e.accelerationIncludingGravity.y/9.81;send()}); // ~60 Hz, also keeps the Mac's failsafe alive
  go.remove();
};
st.onclick=()=>{steerOn=!steerOn;st.textContent='Steering: '+(steerOn?'ON':'OFF');send()};
c.onclick=()=>zero=gy;i.onclick=()=>inv=-inv;
function send(){
  if(busy){dirty=true;return} // one request in flight; the newest state goes out the moment it returns
  const steer=steerOn?Math.max(-1,Math.min(1,inv*(gy-zero)/0.5)):0; // full lock at ~30 degrees of tilt
  s.textContent='steer '+steer.toFixed(2);
  busy=true;dirty=false;
  fetch('/',{method:'POST',body:JSON.stringify({steer,gas,brake})}).catch(()=>{}).finally(()=>{busy=false;if(dirty)send()});
}
</script>"""

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"  # keep-alive: no new TLS handshake per update
    disable_nagle_algorithm = True  # send each tiny reply at once instead of batching it
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(PAGE)))
        self.end_headers(); self.wfile.write(PAGE)
    def do_POST(self):
        try:
            d = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            state.update(steer=max(-1.0, min(1.0, float(d["steer"]))), gas=bool(d["gas"]),
                         brake=bool(d["brake"]), t=time.time())
            self.send_response(204)
        except (ValueError, KeyError, TypeError):
            self.send_response(400)
        self.send_header("Content-Length", "0"); self.end_headers()
    def log_message(self, *a):
        pass

if __name__ == "__main__":
    if not os.path.exists(CERT):  # iOS only allows motion sensors on https pages
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", KEY,
                        "-out", CERT, "-days", "825", "-subj", "/CN=wheel"], check=True, capture_output=True)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.connect(("8.8.8.8", 80)); ip = s.getsockname()[0]; s.close()
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), H)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); ctx.load_cert_chain(CERT, KEY)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    def handle_error(request, addr):  # phone dropping a connection is normal; only print real errors
        if not isinstance(sys.exc_info()[1], (ConnectionError, ssl.SSLError)):
            ThreadingHTTPServer.handle_error(srv, request, addr)
    srv.handle_error = handle_error
    threading.Thread(target=driver, daemon=True).start()
    print(f"Open https://{ip}:{PORT} on your iPhone (accept the certificate warning). Ctrl+C to quit.")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        for k in (LEFT, RIGHT, GAS, BRAKE):
            key(k, False)
