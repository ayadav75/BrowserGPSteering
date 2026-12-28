// Toolbar button: starts the PhoneWheel receiver on this Mac, or stops it if it is running.
// Starting uses its phonewheel:// link (declared in mac-receiver/Info.plist). The badge says how it went.
const RECEIVER = "ws://127.0.0.1:2346"; // must match WS_PORT in mac-receiver/receiver.swift
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/// An open connection to the receiver, or null if it isn't running.
const connect = () =>
  new Promise((done) => {
    const ws = new WebSocket(RECEIVER);
    ws.onopen = () => done(ws);
    ws.onerror = () => done(null);
  });

const badge = (text, title) => {
  chrome.action.setBadgeText({ text });
  chrome.action.setTitle({ title });
};

async function start(tab) {
  badge("...", "Starting the PhoneWheel receiver");
  await chrome.tabs.update(tab.id, { url: "phonewheel://start" }); // the page itself stays open
  // 20 seconds: the browser first asks whether to open the receiver
  for (let i = 0; i < 20; i++) {
    await sleep(1000);
    const ws = await connect();
    if (ws) {
      ws.close();
      return badge("ON", "PhoneWheel receiver is running");
    }
  }
  badge("!", "Receiver did not start. Run mac-receiver/run.sh once, then try again");
}

async function stop(ws) {
  const closed = new Promise((done) => { ws.onclose = () => done(true); });
  ws.send("stop");
  if (await Promise.race([closed, sleep(2000)])) return badge("OFF", "PhoneWheel receiver stopped");
  ws.close();
  badge("!", "Receiver did not stop. Run mac-receiver/run.sh once to update it");
}

chrome.action.onClicked.addListener(async (tab) => {
  const ws = await connect();
  await (ws ? stop(ws) : start(tab));
  setTimeout(() => badge("", "Start or stop PhoneWheel receiver"), 5000); // it can change later, so don't keep claiming it
});
