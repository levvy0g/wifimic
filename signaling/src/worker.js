// AirMic signaling relay. One Durable Object per room holds at most one "mac" and one "phone" socket and
// forwards their messages. Payloads are AES-GCM ciphertext (key only in the QR code's URL fragment), so this
// worker never sees SDP, candidates or audio. Everything else is served from ../web as static assets.
export class Room {
  constructor(state) {
    this.state = state;
    // Keepalive answered by Cloudflare itself, without waking this object: the phone pings to find out
    // whether a socket that looks open is still connected (iOS freezes pages, Wi-Fi changes).
    state.setWebSocketAutoResponse(new WebSocketRequestResponsePair('{"t":"ping"}', '{"t":"pong"}'));
  }

  async fetch(req) {
    const role = new URL(req.url).searchParams.get("role");
    if (req.headers.get("Upgrade") !== "websocket" || !["mac", "phone"].includes(role))
      return new Response("expected websocket with role=mac|phone", { status: 426 });
    const { 0: client, 1: server } = new WebSocketPair();
    for (const old of this.state.getWebSockets(role)) old.close(4000, "replaced");
    this.state.acceptWebSocket(server, [role]);
    const others = this.state.getWebSockets(other(role));
    server.send(JSON.stringify({ t: "peer", up: others.length > 0 }));
    for (const ws of others) ws.send(JSON.stringify({ t: "peer", up: true }));
    return new Response(null, { status: 101, webSocket: client });
  }

  webSocketMessage(ws, data) {
    if (typeof data !== "string" || data.length > 65536) return;
    let e;
    try { e = JSON.parse(data); } catch { return; }
    if (e.t !== "msg" || typeof e.iv !== "string" || typeof e.ct !== "string") return;
    const out = JSON.stringify({ t: "msg", iv: e.iv, ct: e.ct });
    for (const peer of this.state.getWebSockets(other(this.state.getTags(ws)[0]))) peer.send(out);
  }

  webSocketClose(ws) {
    const role = this.state.getTags(ws)[0];
    try { ws.close(1000, "bye"); } catch {}
    if (this.state.getWebSockets(role).some((s) => s !== ws && s.readyState === 1)) return;  // replaced, still up
    for (const peer of this.state.getWebSockets(other(role))) peer.send(JSON.stringify({ t: "peer", up: false }));
  }
  webSocketError(ws) { this.webSocketClose(ws); }
}

const other = (role) => (role === "mac" ? "phone" : "mac");

export default {
  async fetch(req, env) {
    const m = new URL(req.url).pathname.match(/^\/room\/([a-z0-9]{6,32})$/);
    if (m) return env.ROOMS.get(env.ROOMS.idFromName(m[1])).fetch(req);
    return env.ASSETS.fetch(req);
  },
};
