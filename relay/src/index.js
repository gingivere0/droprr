// Droprr's introduction server (docs/PROTOCOL.md, "Browser access over the internet"). It passes WebRTC connection
// details between a computer and the browsers that scanned its code, and nothing else: no files, no text, and no
// storage. Everything that matters is encrypted end to end by WebRTC, and the browser checks the computer's key from
// the QR code, so this relay can't read or impersonate anything.
//
//   wss://<relay>/host/<room>  the host, using its public 22-char room id (the first 22 characters of
//                              base64url(SHA-256(key))), then authenticating in its first message with
//                              { t: "auth", key } -> { t: "authed" }. Legacy /host/<43-char-key> still works too.
//   wss://<relay>/join/<room>  a browser, with the room from the QR code: those 22 characters, or all 43 (older
//                              codes), which land in the same room.
//
// Messages are JSON text. A browser sends { m } and the computer receives { t: "from", cid, m }; the computer sends
// { t: "to", cid, m } and that browser receives { t: "msg", m }. The relay adds { t: "join", cid } and
// { t: "leave", cid } for the computer, and { t: "offline" } for browsers when there's no computer.

const ID = /^[A-Za-z0-9_-]{43}$/;
const SHORT_ROOM = /^[A-Za-z0-9_-]{22}$/;
const ROOM = /^[A-Za-z0-9_-]{22}(?:[A-Za-z0-9_-]{21})?$/;
const ROOM_LENGTH = 22;
const MAX_GUESTS = 16;
const MAX_PENDING_HOSTS = 8;
const MAX_MESSAGE = 16 * 1024;
const RATE_WINDOW_MS = 10_000;
const RATE_MAX = 300;

function base64url(bytes) {
  let text = "";
  for (const b of new Uint8Array(bytes)) text += String.fromCharCode(b);
  return btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function fromBase64url(text) {
  const plain = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4));
  return Uint8Array.from(plain, (c) => c.charCodeAt(0));
}

async function roomForKey(key) {
  return base64url(await crypto.subtle.digest("SHA-256", fromBase64url(key))).slice(0, ROOM_LENGTH);
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/") {
      return new Response("Droprr introduction server. It only passes connection details between devices.\n", {
        headers: { "content-type": "text/plain; charset=utf-8" },
      });
    }
    const match = url.pathname.match(/^\/(host|join)\/([^/]+)$/);
    if (!match) return new Response("not found", { status: 404 });
    const [, kind, value] = match;
    let role;
    let room;
    if (kind === "host") {
      if (SHORT_ROOM.test(value)) {
        role = "host-pending";
        room = value;
      } else if (ID.test(value)) {
        role = "host";
        room = await roomForKey(value);
      } else {
        return new Response("not found", { status: 404 });
      }
    } else if (ROOM.test(value)) {
      role = "join";
      room = value.slice(0, ROOM_LENGTH);
    } else {
      return new Response("not found", { status: 404 });
    }
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("expected a WebSocket", { status: 426 });
    }
    const stub = env.ROOMS.get(env.ROOMS.idFromName(room));
    const forwarded = new Request(request.url, { headers: request.headers });
    forwarded.headers.set("X-Droprr-Role", role);
    if (role === "host-pending") forwarded.headers.set("X-Droprr-Room", room);
    return stub.fetch(forwarded);
  },
};

// One room per computer. Uses WebSocket hibernation, so an idle computer costs nothing between messages.
export class Room {
  constructor(state) {
    this.state = state;
    // The computer's keepalive is answered without waking the room.
    if (typeof WebSocketRequestResponsePair !== "undefined") {
      state.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
    }
  }

  hosts() {
    return this.state.getWebSockets().filter(
      (w) => (w.readyState === undefined || w.readyState === 1) && w.deserializeAttachment()?.role === "host",
    );
  }

  retireHost(old) {
    const info = old.deserializeAttachment();
    if (info) {
      info.role = "replaced";
      try { old.serializeAttachment(info); } catch { /* already closed */ }
    }
    try { old.close(4000, "replaced"); } catch { /* already closed */ }
  }

  host() {
    return this.hosts()[0];
  }

  pendingHosts() {
    return this.state.getWebSockets().filter((w) => w.deserializeAttachment()?.role === "pending");
  }

  async fetch(request) {
    const role = request.headers.get("X-Droprr-Role");
    if (role === "host") {
      const [client, server] = Object.values(new WebSocketPair());
      // The newest connection wins, so a computer that restarted or changed networks takes over at once.
      for (const old of this.hosts()) this.retireHost(old);
      this.state.acceptWebSocket(server, ["host"]);
      server.serializeAttachment({ role: "host", start: Date.now(), count: 0 });
      return new Response(null, { status: 101, webSocket: client });
    }
    if (role === "host-pending") {
      if (this.pendingHosts().length >= MAX_PENDING_HOSTS) {
        return new Response("too many pending hosts", { status: 429 });
      }
      const room = request.headers.get("X-Droprr-Room") || "";
      const [client, server] = Object.values(new WebSocketPair());
      this.state.acceptWebSocket(server);
      server.serializeAttachment({ role: "pending", room, start: Date.now(), count: 0 });
      return new Response(null, { status: 101, webSocket: client });
    }
    if (this.state.getWebSockets("guest").length >= MAX_GUESTS) return new Response("too many browsers", { status: 429 });
    const [client, server] = Object.values(new WebSocketPair());
    const cid = base64url(crypto.getRandomValues(new Uint8Array(9)));
    this.state.acceptWebSocket(server, ["guest", `g:${cid}`]);
    server.serializeAttachment({ role: "guest", cid, start: Date.now(), count: 0 });
    const host = this.host();
    if (host) host.send(JSON.stringify({ t: "join", cid }));
    else server.send(JSON.stringify({ t: "offline" }));
    return new Response(null, { status: 101, webSocket: client });
  }

  // Counts messages per socket; a socket over the limit is closed.
  allowed(ws) {
    const info = ws.deserializeAttachment();
    if (!info) return null;
    const now = Date.now();
    if (now - info.start > RATE_WINDOW_MS) {
      info.start = now;
      info.count = 0;
    }
    info.count++;
    ws.serializeAttachment(info);
    if (info.count > RATE_MAX) {
      ws.close(4029, "too many messages");
      return null;
    }
    return info;
  }

  async webSocketMessage(ws, message) {
    if (typeof message !== "string" || message.length > MAX_MESSAGE) {
      ws.close(1009, "message too large");
      return;
    }
    const info = this.allowed(ws);
    if (!info) return;
    let data;
    try {
      data = JSON.parse(message);
    } catch {
      if (info.role === "pending") ws.close(4001, "unauthorized");
      return;
    }
    if (!data || typeof data !== "object") {
      if (info.role === "pending") ws.close(4001, "unauthorized");
      return;
    }
    if (info.role === "pending") {
      if (data.t !== "auth" || typeof data.key !== "string" || !ID.test(data.key) || !info.room) {
        ws.close(4001, "unauthorized");
        return;
      }
      if ((await roomForKey(data.key)) !== info.room) {
        ws.close(4001, "unauthorized");
        return;
      }
      const current = ws.deserializeAttachment();
      if (!current || current.role !== "pending") return;
      for (const old of this.hosts()) {
        if (old !== ws) this.retireHost(old);
      }
      current.role = "host";
      delete current.room;
      ws.serializeAttachment(current);
      ws.send(JSON.stringify({ t: "authed" }));
      return;
    }
    if (info.role === "guest") {
      const host = this.host();
      if (host) host.send(JSON.stringify({ t: "from", cid: info.cid, m: data.m }));
      else ws.send(JSON.stringify({ t: "offline" }));
    } else if (info.role === "host" && data.t === "to" && typeof data.cid === "string") {
      for (const guest of this.state.getWebSockets(`g:${data.cid}`)) guest.send(JSON.stringify({ t: "msg", m: data.m }));
    } else if (info.role === "host" && data.t === "drop" && typeof data.cid === "string") {
      for (const guest of this.state.getWebSockets(`g:${data.cid}`)) {
        guest.send(JSON.stringify({ t: "refused" }));
        guest.close(4003, "refused");
      }
    }
  }

  webSocketClose(ws, code) {
    const info = ws.deserializeAttachment();
    const role = info?.role;
    if (info) {
      info.role = "closed";
      try { ws.serializeAttachment(info); } catch { /* already closed */ }
    }
    if (role === "guest") {
      this.host()?.send(JSON.stringify({ t: "leave", cid: info.cid }));
    } else if (role === "host" && code !== 4000 && !this.hosts().some((other) => other !== ws)) {
      for (const guest of this.state.getWebSockets("guest")) guest.send(JSON.stringify({ t: "offline" }));
    }
    try { ws.close(); } catch { /* already closed */ }
  }

  webSocketError(ws) {
    this.webSocketClose(ws, 1011);
  }
}
