// Unit tests for site/rtc.js (DTLS fingerprint pinning, streaming Link, HostRelaySocket) and relay/src/index.js.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createRequire } from "node:module";

// Cloudflare Workers allows Response status 101 with a webSocket property; wrap Node's Response to support it.
const NativeResponse = globalThis.Response;
globalThis.Response = class WorkerResponse extends NativeResponse {
  constructor(body, init) {
    if (init?.status === 101) {
      super(null, { status: 200, headers: init.headers });
      Object.defineProperty(this, "status", { value: 101 });
      this.webSocket = init.webSocket;
      return;
    }
    super(body, init);
  }
};

globalThis.WebSocketRequestResponsePair = class WebSocketRequestResponsePair {
  constructor(request, response) {
    this.request = request;
    this.response = response;
  }
};

globalThis.self = globalThis;
createRequire(import.meta.url)("../../site/rtc.js");
const {
  Link, connectHost, base64url, fromBase64url, randomId, sdpFingerprint, verifySdpFingerprint,
} = globalThis.DroprrRtc;

const { default: relayWorker, Room } = await import("../../relay/src/index.js");

function hexFingerprint(bytes) {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, "0").toUpperCase()).join(":");
}

// ---- 1. SDP DTLS fingerprint pinning -----------------------------------------------------------------------

test("sdpFingerprint accepts valid single and matching multi-section sha-256 fingerprints", () => {
  const bytes = Uint8Array.from({ length: 32 }, (_, i) => (i * 7 + 3) & 0xff);
  const expected = base64url(bytes);
  const hex = hexFingerprint(bytes);

  const single = [
    "v=0",
    "o=- 123 2 IN IP4 127.0.0.1",
    "s=-",
    `a=fingerprint:sha-256 ${hex}`,
    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
    "",
  ].join("\r\n");
  assert.equal(sdpFingerprint(single), expected);
  assert.equal(verifySdpFingerprint(single, expected.slice(0, 22)), true);

  const sessionAndMedia = [
    "v=0",
    "s=-",
    `a=fingerprint:SHA-256 ${hex.toLowerCase()}`,
    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
    `a=fingerprint:sha-256 ${hex}`,
  ].join("\n");
  assert.equal(sdpFingerprint(sessionAndMedia), expected);
});

test("sdpFingerprint blocks s= spoofing, mismatched media fingerprints, non-sha256 algorithms, and missing lines", () => {
  const victimBytes = Uint8Array.from({ length: 32 }, (_, i) => i + 1);
  const attackerBytes = Uint8Array.from({ length: 32 }, (_, i) => 255 - i);
  const victimFp = base64url(victimBytes);
  const attackerFp = base64url(attackerBytes);
  const victimHex = hexFingerprint(victimBytes);
  const attackerHex = hexFingerprint(attackerBytes);

  // Unanchored spoof inside s= alone -> no real a=fingerprint line -> null.
  const spoofOnly = `v=0\r\ns=a=fingerprint:sha-256 ${victimHex}\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n`;
  assert.equal(sdpFingerprint(spoofOnly), null);
  assert.equal(verifySdpFingerprint(spoofOnly, victimFp.slice(0, 22)), false);

  // Unanchored spoof inside s= with attacker's actual media fingerprint -> extracts attackerFp, never victimFp.
  const spoofWithAttacker = [
    "v=0",
    `s=a=fingerprint:sha-256 ${victimHex}`,
    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
    `a=fingerprint:sha-256 ${attackerHex}`,
  ].join("\r\n");
  assert.equal(sdpFingerprint(spoofWithAttacker), attackerFp);
  assert.equal((sdpFingerprint(spoofWithAttacker) || "").startsWith(victimFp.slice(0, 22)), false);

  // Session-level victim fingerprint overridden by media-level attacker fingerprint -> null.
  const overriddenMedia = [
    "v=0",
    "s=-",
    `a=fingerprint:sha-256 ${victimHex}`,
    "m=application 9 UDP/DTLS/SCTP webrtc-datachannel",
    `a=fingerprint:sha-256 ${attackerHex}`,
  ].join("\r\n");
  assert.equal(sdpFingerprint(overriddenMedia), null);
  assert.equal((sdpFingerprint(overriddenMedia) || "").startsWith(victimFp.slice(0, 22)), false);

  // sha-384 alongside sha-256 -> null.
  const sha384Bytes = Uint8Array.from({ length: 48 }, (_, i) => i);
  const multiAlgo = [
    "v=0",
    "s=-",
    `a=fingerprint:sha-256 ${victimHex}`,
    `a=fingerprint:sha-384 ${hexFingerprint(sha384Bytes)}`,
  ].join("\r\n");
  assert.equal(sdpFingerprint(multiAlgo), null);

  // Missing or malformed fingerprint -> null.
  assert.equal(sdpFingerprint("v=0\r\ns=-\r\n"), null);
  assert.equal(sdpFingerprint(`a=fingerprint:sha-256 ${victimHex.slice(0, -3)}`), null);
  assert.equal(sdpFingerprint(` a=fingerprint:sha-256 ${victimHex}`), null);
});

// ---- 2. Link streaming, 512 KB coalescing, lazy sendFile, and abort handling -------------------------------

function createChannelPair() {
  const makeSide = () => ({
    readyState: "open",
    bufferedAmount: 0,
    bufferedAmountLowThreshold: 0,
    binaryType: "arraybuffer",
    onmessage: null,
    onclose: null,
    onbufferedamountlow: null,
    peer: null,
    sent: [],
    send(data) {
      if (this.readyState !== "open") throw new Error("channel not open");
      this.sent.push(data);
      const payload = typeof data === "string"
        ? data
        : data instanceof ArrayBuffer
          ? data.slice(0)
          : data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength);
      queueMicrotask(() => {
        if (this.peer.readyState === "open") this.peer.onmessage?.({ data: payload });
      });
    },
    close() {
      if (this.readyState === "closed") return;
      this.readyState = "closed";
      this.onclose?.();
      if (this.peer && this.peer.readyState !== "closed") {
        this.peer.readyState = "closed";
        this.peer.onclose?.();
      }
    },
  });
  const a = makeSide();
  const b = makeSide();
  a.peer = b;
  b.peer = a;
  return [a, b];
}

function concatChunks(chunks) {
  const total = chunks.reduce((sum, c) => sum + c.byteLength, 0);
  const out = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) {
    out.set(c, offset);
    offset += c.byteLength;
  }
  return out;
}

test("Link transfers text and streams multi-batch files with 512 KB coalescing and lazy sendFile", async () => {
  const [chA, chB] = createChannelPair();
  const receivedTexts = [];
  const streamedFiles = [];
  const readCalls = [];

  const linkA = new Link(chA, {});
  const linkB = new Link(chB, {
    onItem: async (item) => { receivedTexts.push(item); },
    onFileStream: async (meta) => {
      const record = { meta, batchSizes: [], chunks: [], finished: false, aborted: false };
      streamedFiles.push(record);
      return {
        async write(bytes) {
          // Simulate async I/O latency to exercise Link.inQueue ordering.
          await new Promise((r) => setTimeout(r, 2));
          record.batchSizes.push(bytes.byteLength);
          record.chunks.push(new Uint8Array(bytes));
        },
        async finish() {
          record.finished = true;
        },
        async abort() {
          record.aborted = true;
        },
      };
    },
  });

  await linkA.sendText("https://droprr.example/hello", "url");
  assert.equal(receivedTexts.length, 1);
  assert.equal(receivedTexts[0].kind, "url");
  assert.equal(receivedTexts[0].content, "https://droprr.example/hello");

  // 1,200,000 bytes = two full 512 KB (524,288) batches + one 151,424-byte final batch.
  const totalSize = 1_200_000;
  const sourceBytes = new Uint8Array(totalSize);
  for (let i = 0; i < totalSize; i++) sourceBytes[i] = (i * 31 + 17) & 0xff;

  const lazyReader = {
    size: totalSize,
    type: "application/octet-stream",
    async read(offset, length) {
      readCalls.push([offset, length]);
      return sourceBytes.buffer.slice(offset, offset + length);
    },
  };

  await linkA.sendFile(lazyReader, "video.mp4");

  assert.deepEqual(readCalls, [
    [0, 524288],
    [524288, 524288],
    [1048576, 151424],
  ]);
  assert.equal(streamedFiles.length, 1);
  assert.equal(streamedFiles[0].meta.name, "video.mp4");
  assert.equal(streamedFiles[0].meta.size, totalSize);
  assert.deepEqual(streamedFiles[0].batchSizes, [524288, 524288, 151424]);
  assert.equal(streamedFiles[0].finished, true);
  assert.equal(streamedFiles[0].aborted, false);
  assert.deepEqual(concatChunks(streamedFiles[0].chunks), sourceBytes);
  void linkB;
});

test("Link compacts Blob parts every 64 chunks when onFileStream is omitted", async () => {
  const [chA, chB] = createChannelPair();
  const receivedItems = [];
  const linkA = new Link(chA, {});
  new Link(chB, {
    onItem: async (item) => { receivedItems.push(item); },
  });

  // 70 * 16 KB = 1,146,880 bytes (> 64 chunks so compaction triggers).
  const sourceBytes = new Uint8Array(70 * 16 * 1024);
  for (let i = 0; i < sourceBytes.length; i++) sourceBytes[i] = (i * 13) & 0xff;

  await linkA.sendFile(new Blob([sourceBytes], { type: "application/pdf" }), "manual.pdf");
  assert.equal(receivedItems.length, 1);
  assert.equal(receivedItems[0].name, "manual.pdf");
  assert.equal(receivedItems[0].blob.type, "application/pdf");
  assert.deepEqual(new Uint8Array(await receivedItems[0].blob.arrayBuffer()), sourceBytes);
});

test("Link aborts active onFileStream writer on overflow, interruption, and incomplete done", async () => {
  const [rawSender, chReceiver] = createChannelPair();
  const replies = [];
  rawSender.onmessage = (event) => {
    if (typeof event.data === "string") replies.push(JSON.parse(event.data));
  };

  const streams = new Map();
  const link = new Link(chReceiver, {
    onFileStream: async ({ id, size }) => {
      const state = { id, size, writes: 0, finished: false, aborted: false };
      streams.set(id, state);
      return {
        async write() { state.writes++; },
        async finish() { state.finished = true; },
        async abort() { state.aborted = true; },
      };
    },
  });

  // 1. Overflow: declared 10 bytes, sent 12 bytes -> aborted + failed("too large").
  rawSender.send(JSON.stringify({ t: "file", id: "over", name: "over.bin", size: 10, type: "application/octet-stream" }));
  rawSender.send(new Uint8Array(12).buffer);
  rawSender.send(JSON.stringify({ t: "done", id: "over" }));
  await new Promise((r) => setTimeout(r, 20));
  await link.inQueue;

  assert.equal(streams.get("over").aborted, true);
  assert.equal(streams.get("over").finished, false);
  assert.deepEqual(replies.filter((r) => r.id === "over"), [{ t: "failed", id: "over", e: "too large" }]);

  // 2. Interruption: start "first", send partial data, then start "second" and complete "second".
  rawSender.send(JSON.stringify({ t: "file", id: "first", name: "a.bin", size: 100, type: "application/octet-stream" }));
  rawSender.send(new Uint8Array(32).buffer);
  rawSender.send(JSON.stringify({ t: "file", id: "second", name: "b.bin", size: 16, type: "application/octet-stream" }));
  rawSender.send(new Uint8Array(16).buffer);
  rawSender.send(JSON.stringify({ t: "done", id: "second" }));
  await new Promise((r) => setTimeout(r, 20));
  await link.inQueue;

  assert.equal(streams.get("first").aborted, true);
  assert.equal(streams.get("first").finished, false);
  assert.deepEqual(replies.filter((r) => r.id === "first"), [{ t: "failed", id: "first", e: "interrupted" }]);
  assert.equal(streams.get("second").aborted, false);
  assert.equal(streams.get("second").finished, true);
  assert.deepEqual(replies.filter((r) => r.id === "second"), [{ t: "saved", id: "second" }]);

  // 3. Incomplete: declared 50 bytes, sent 20 bytes, then done -> aborted + failed("incomplete").
  rawSender.send(JSON.stringify({ t: "file", id: "short", name: "c.bin", size: 50, type: "application/octet-stream" }));
  rawSender.send(new Uint8Array(20).buffer);
  rawSender.send(JSON.stringify({ t: "done", id: "short" }));
  await new Promise((r) => setTimeout(r, 20));
  await link.inQueue;

  assert.equal(streams.get("short").aborted, true);
  assert.equal(streams.get("short").finished, false);
  assert.deepEqual(replies.filter((r) => r.id === "short"), [{ t: "failed", id: "short", e: "incomplete" }]);
});

// ---- 2b. Dead connections and stalled sends ---------------------------------------------------------------

function createPeerConnection() {
  const pc = new EventTarget();
  pc.connectionState = "connected";
  pc.change = (state) => {
    pc.connectionState = state;
    pc.dispatchEvent(new Event("connectionstatechange"));
  };
  return pc;
}

const settle = () => new Promise((r) => setImmediate(r));

test("a failed peer connection rejects the pending send, aborts the open writer, and closes the link once", async () => {
  const [rawPeer, channel] = createChannelPair();
  const pc = createPeerConnection();
  const events = [];
  const link = new Link(channel, {
    pc,
    onFileStream: async () => ({
      async write() {},
      async finish() { events.push("finish"); },
      async abort(reason) { events.push(`abort: ${reason}`); },
    }),
    onClose: () => events.push("close"),
  });
  rawPeer.send(JSON.stringify({ t: "file", id: "in", name: "a.bin", size: 100, type: "application/octet-stream" }));
  rawPeer.send(new Uint8Array(10).buffer);
  await settle();
  await link.inQueue;
  const pending = assert.rejects(link.sendText("hello", "text"), { message: "the connection was lost" });
  await settle();

  pc.change("failed");
  await pending;
  pc.change("closed");
  channel.onclose();

  assert.deepEqual(events, ["abort: the connection was lost", "close"]);
  assert.equal(link.open, false);
  assert.equal(channel.readyState, "closed");
});

test("a connection that stays disconnected for 15 s ends the link; one that recovers doesn't", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const [, channel] = createChannelPair();
  const pc = createPeerConnection();
  let closes = 0;
  const link = new Link(channel, { pc, onClose: () => { closes++; } });

  pc.change("disconnected");
  t.mock.timers.tick(14_999);
  pc.change("connected");
  t.mock.timers.tick(60_000);
  assert.equal(link.open, true);
  assert.equal(closes, 0);

  pc.change("disconnected");
  t.mock.timers.tick(14_999);
  assert.equal(link.open, true);
  t.mock.timers.tick(1);
  assert.equal(link.open, false);
  assert.equal(closes, 1);
});

test("a send buffer stuck for 30 s fails the send; a slowly draining one doesn't", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "Date"] });
  const run = async (ticks) => {
    for (let i = 0; i < ticks; i++) {
      await settle();
      t.mock.timers.tick(250);
    }
    await settle();
  };
  const send = (drainedPerTick) => {
    const [chA, chB] = createChannelPair();
    chA.bufferedAmount = 2 * 1024 * 1024;
    const link = new Link(chA, {});
    new Link(chB, { onItem: async () => {} });
    const state = { link, channel: chA, result: null };
    state.done = link.sendFile(new Blob([new Uint8Array(32 * 1024)]), "a.bin")
      .then(() => { state.result = "sent"; }, (error) => { state.result = error.message; });
    state.run = async (ticks) => {
      for (let i = 0; i < ticks; i++) {
        chA.bufferedAmount -= drainedPerTick;
        await run(1);
      }
    };
    return state;
  };

  const stuck = send(0);
  await stuck.run(119);
  assert.equal(stuck.result, null);
  await stuck.run(6);
  assert.equal(stuck.result, "the other device stopped responding");
  assert.equal(stuck.link.open, false);

  const slow = send(1024);
  await slow.run(240); // 60 s, still above the 1 MB mark
  assert.equal(slow.result, null);
  assert.equal(slow.link.open, true);
  slow.channel.bufferedAmount = 0;
  slow.channel.onbufferedamountlow?.();
  await slow.done;
  assert.equal(slow.result, "sent");
});

// ---- 3. Relay Worker (/host/<room> v2 auth + legacy /host/<key> fallback) ----------------------------------

function createRelayHarness() {
  const rooms = new Map();

  class MockSocket {
    constructor() {
      this.peer = null;
      this.attachment = null;
      this.messages = [];
      this.closed = null;
      this.onServerClose = null;
    }
    serializeAttachment(value) {
      this.attachment = structuredClone(value);
    }
    deserializeAttachment() {
      return this.attachment ? structuredClone(this.attachment) : null;
    }
    send(data) {
      this.peer.messages.push(typeof data === "string" ? JSON.parse(data) : data);
    }
    close(code = 1000, reason = "") {
      if (this.closed) return;
      this.closed = { code, reason };
      if (this.peer && !this.peer.closed) this.peer.closed = { code, reason };
      this.onServerClose?.(code);
    }
  }

  globalThis.WebSocketPair = class WebSocketPair {
    constructor() {
      const client = new MockSocket();
      const server = new MockSocket();
      client.peer = server;
      server.peer = client;
      this[0] = client;
      this[1] = server;
    }
  };

  function getRoom(name) {
    if (!rooms.has(name)) {
      const sockets = new Map(); // server ws -> Set(tags)
      const state = {
        setWebSocketAutoResponse() {},
        acceptWebSocket(ws, tags = []) {
          sockets.set(ws, new Set(tags));
          ws.onServerClose = (code) => {
            sockets.delete(ws);
            room.webSocketClose(ws, code);
          };
        },
        getWebSockets(tag) {
          if (!tag) return [...sockets.keys()];
          return [...sockets.entries()].filter(([, tags]) => tags.has(tag)).map(([ws]) => ws);
        },
      };
      const room = new Room(state);
      rooms.set(name, { room, sockets });
    }
    return rooms.get(name);
  }

  const env = {
    ROOMS: {
      idFromName: (name) => name,
      get: (id) => ({ fetch: (req) => getRoom(id).room.fetch(req) }),
    },
  };

  async function upgrade(path) {
    const res = await relayWorker.fetch(new Request(`https://relay.example${path}`, {
      headers: { Upgrade: "websocket" },
    }), env);
    if (res.status !== 101) return { status: res.status };
    const client = res.webSocket;
    const server = client.peer;
    const entry = [...rooms.values()].find((r) => r.sockets.has(server));
    return {
      status: 101,
      client,
      async send(obj) {
        await entry.room.webSocketMessage(server, typeof obj === "string" ? obj : JSON.stringify(obj));
      },
      close(code = 1000) {
        entry.sockets.delete(server);
        entry.room.webSocketClose(server, code);
      },
    };
  }

  return { upgrade };
}

async function deriveRoom(key) {
  return base64url(await crypto.subtle.digest("SHA-256", fromBase64url(key))).slice(0, 22);
}

test("relay promotes /host/<22-char-room> after valid auth, rejects wrong keys with 4001, and replaces old hosts with 4000", async () => {
  const { upgrade } = createRelayHarness();
  const key = randomId(32);
  const wrongKey = randomId(32);
  const room = await deriveRoom(key);

  // Wrong key on /host/<room> -> 4001 unauthorized.
  const badHost = await upgrade(`/host/${room}`);
  assert.equal(badHost.status, 101);
  await badHost.send({ t: "auth", key: wrongKey });
  assert.equal(badHost.client.closed?.code, 4001);

  // While no authenticated host exists, a guest gets { t: "offline" }.
  const earlyGuest = await upgrade(`/join/${room}`);
  assert.deepEqual(earlyGuest.client.messages, [{ t: "offline" }]);
  earlyGuest.close();

  // Valid key on /host/<room> -> { t: "authed" } and bidirectional signaling with guests.
  const host1 = await upgrade(`/host/${room}`);
  await host1.send({ t: "auth", key });
  assert.deepEqual(host1.client.messages, [{ t: "authed" }]);

  const guest = await upgrade(`/join/${room}`);
  assert.equal(host1.client.messages.length, 2);
  assert.equal(host1.client.messages[1].t, "join");
  const cid = host1.client.messages[1].cid;

  await guest.send({ m: { t: "offer", sdp: "v=0" } });
  assert.deepEqual(host1.client.messages[2], { t: "from", cid, m: { t: "offer", sdp: "v=0" } });

  await host1.send({ t: "to", cid, m: { t: "answer", sdp: "v=0" } });
  assert.deepEqual(guest.client.messages[0], { t: "msg", m: { t: "answer", sdp: "v=0" } });

  // Second host authenticating in the same room replaces host1 with 4000 without sending offline to guest.
  const host2 = await upgrade(`/host/${room}`);
  await host2.send({ t: "auth", key });
  assert.equal(host1.client.closed?.code, 4000);
  assert.deepEqual(host2.client.messages, [{ t: "authed" }]);
  assert.equal(guest.client.messages.some((m) => m.t === "offline"), false);

  // When host2 disconnects normally, guest is notified { t: "offline" }.
  host2.close(1000);
  assert.equal(guest.client.messages.at(-1)?.t, "offline");
});

test("relay caps pending unauthenticated hosts at 8 per room and preserves legacy /host/<43-char-key>", async () => {
  const { upgrade } = createRelayHarness();
  const key = randomId(32);
  const room = await deriveRoom(key);

  const pending = [];
  for (let i = 0; i < 8; i++) {
    const conn = await upgrade(`/host/${room}`);
    assert.equal(conn.status, 101);
    pending.push(conn);
  }
  const ninth = await upgrade(`/host/${room}`);
  assert.equal(ninth.status, 429);
  for (const conn of pending) conn.close();

  // Legacy /host/<43-char-key> connects directly as active host.
  const legacyHost = await upgrade(`/host/${key}`);
  assert.equal(legacyHost.status, 101);
  const guest = await upgrade(`/join/${room}`);
  assert.equal(legacyHost.client.messages[0]?.t, "join");
  legacyHost.close();
  guest.close();
});

test("connectHost authenticates over /host/<room> and falls back to /host/<key> against pre-deploy 404 relays", async () => {
  const key = randomId(32);
  const room = await deriveRoom(key);
  const attempts = [];
  const prevWebSocket = globalThis.WebSocket;

  try {
    // 1. Modern v2 relay: accepts /host/<room>, expects { t: "auth", key }, replies { t: "authed" } + signaling.
    globalThis.WebSocket = class MockV2WebSocket {
      constructor(url) {
        this.url = url;
        this.readyState = 0;
        attempts.push(url);
        queueMicrotask(() => {
          this.readyState = 1;
          this.onopen?.();
        });
      }
      send(raw) {
        const msg = JSON.parse(raw);
        if (msg.t === "auth" && msg.key === key) {
          queueMicrotask(() => {
            this.onmessage?.({ data: JSON.stringify({ t: "authed" }) });
            this.onmessage?.({ data: JSON.stringify({ t: "join", cid: "guest1" }) });
          });
        }
      }
      close() {
        this.readyState = 3;
      }
    };

    const seen = [];
    let opened = 0;
    const v2Socket = connectHost("wss://v2-relay.example", key, {
      onOpen: () => { opened++; },
      onMessage: (msg) => { seen.push(msg); },
    });
    await new Promise((r) => setTimeout(r, 20));
    v2Socket.close();

    assert.deepEqual(attempts, [`wss://v2-relay.example/host/${room}`]);
    assert.equal(opened, 1);
    assert.deepEqual(seen, [{ t: "join", cid: "guest1" }]);

    // 2. Pre-deploy legacy relay: closes /host/<room> before onopen (404), accepts /host/<key>.
    attempts.length = 0;
    opened = 0;
    globalThis.WebSocket = class MockLegacyWebSocket {
      constructor(url) {
        this.url = url;
        this.readyState = 0;
        attempts.push(url);
        queueMicrotask(() => {
          if (url.endsWith(`/host/${room}`)) {
            this.readyState = 3;
            this.onclose?.({ code: 1006 });
          } else {
            this.readyState = 1;
            this.onopen?.();
          }
        });
      }
      send() {}
      close() {
        this.readyState = 3;
      }
    };

    const legacySocket = connectHost("wss://old-relay.example", key, {
      onOpen: () => { opened++; },
    });
    await new Promise((r) => setTimeout(r, 20));
    legacySocket.close();

    assert.deepEqual(attempts, [
      `wss://old-relay.example/host/${room}`,
      `wss://old-relay.example/host/${key}`,
    ]);
    assert.equal(opened, 1);
  } finally {
    globalThis.WebSocket = prevWebSocket;
  }
});
