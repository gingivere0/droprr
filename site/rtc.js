// Droprr over WebRTC (docs/PROTOCOL.md, "Browser access over the internet"), shared by the website (the browser
// side) and the page the computer apps run in their built-in browser engine (the computer side). It covers the
// relay connection, the peer connection, and items sent over the "droprr" data channel.
"use strict";

(function (global) {
  const CHUNK = 16 * 1024;
  const STREAM_BATCH = 512 * 1024;
  const BLOB_COMPACT_CHUNKS = 64;
  const HIGH_WATER = 1024 * 1024;
  const ICE_SERVERS = [{ urls: "stun:stun.cloudflare.com:3478" }];
  // How long a sender waits for "saved" or "failed" once it has sent an item. The other side answers every item,
  // so this only ends a wait that would otherwise last until the connection closes.
  const REPLY_MS = 10 * 60 * 1000;
  // A send that can't get anything out for this long is stuck: the other side stopped reading (its app was closed
  // or put away, or the network dropped without the connection noticing yet).
  const STALL_MS = 30 * 1000;
  // A connection that stays "disconnected" this long is treated as gone, rather than waiting for "failed".
  const DISCONNECTED_MS = 15 * 1000;
  const LOST = "the connection was lost";

  function base64url(bytes) {
    let text = "";
    for (const b of new Uint8Array(bytes)) text += String.fromCharCode(b);
    return btoa(text).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  }

  function fromBase64url(text) {
    const plain = atob(text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4));
    return Uint8Array.from(plain, (c) => c.charCodeAt(0));
  }

  function randomId(bytes = 16) {
    return base64url(crypto.getRandomValues(new Uint8Array(bytes)));
  }

  const SDP_FINGERPRINT_ATTR = /^\s*a=fingerprint\b/i;
  const SDP_SHA256_FINGERPRINT = /^a=fingerprint:sha-256 ([0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){31})\s*$/i;

  // The SHA-256 DTLS fingerprint in an SDP ("a=fingerprint:sha-256 AB:CD:…") as base64url, or null when missing,
  // non-SHA-256, malformed, or not identical across every a=fingerprint line in the SDP.
  function sdpFingerprint(sdp) {
    if (typeof sdp !== "string") return null;
    let found = null;
    for (const line of sdp.split(/\r\n|\r|\n/)) {
      if (!SDP_FINGERPRINT_ATTR.test(line)) continue;
      const match = SDP_SHA256_FINGERPRINT.exec(line);
      if (!match) return null;
      const fp = base64url(Uint8Array.from(match[1].split(":"), (h) => parseInt(h, 16)));
      if (found !== null && found !== fp) return null;
      found = fp;
    }
    return found;
  }

  function verifySdpFingerprint(sdp, expectedPrefix) {
    if (typeof expectedPrefix !== "string" || expectedPrefix.length < 22) return false;
    const fp = sdpFingerprint(sdp);
    return fp !== null && fp.startsWith(expectedPrefix);
  }

  // Same length and same characters, without stopping at the first difference.
  function sameSecret(a, b) {
    if (typeof a !== "string" || typeof b !== "string" || a.length !== b.length || a.length === 0) return false;
    let diff = 0;
    for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
    return diff === 0;
  }

  // A WebSocket to the relay that reconnects with backoff. onMessage gets parsed JSON.
  class RelaySocket {
    constructor(url, { onMessage, onOpen, onClose, keepalive = false } = {}) {
      this.url = url;
      this.onMessage = onMessage;
      this.onOpen = onOpen;
      this.onClose = onClose;
      this.keepalive = keepalive;
      this.closed = false;
      this.delay = 1000;
      this.connect();
    }

    connect() {
      if (this.closed) return;
      const ws = new WebSocket(this.url);
      this.ws = ws;
      ws.onopen = () => {
        this.delay = 1000;
        if (this.keepalive) this.ping = setInterval(() => ws.readyState === 1 && ws.send("ping"), 30000);
        this.onOpen?.();
      };
      ws.onmessage = (event) => {
        if (event.data === "pong") return;
        let data;
        try { data = JSON.parse(event.data); } catch { return; }
        this.onMessage?.(data);
      };
      ws.onclose = (event) => {
        clearInterval(this.ping);
        this.onClose?.(event.code);
        // Refused, unauthorized, or replaced by a newer connection from the same computer: don't fight it.
        if (!this.closed && event.code !== 4003 && event.code !== 4001 && event.code !== 4000) {
          this.timer = setTimeout(() => this.connect(), this.delay);
          this.delay = Math.min(this.delay * 2, 30000);
        }
      };
    }

    send(data) {
      if (this.ws?.readyState === 1) this.ws.send(JSON.stringify(data));
    }

    close() {
      this.closed = true;
      clearInterval(this.ping);
      clearTimeout(this.timer);
      this.ws?.close();
    }
  }

  const v2Relays = new Set();

  // Host connection to the relay: joins /host/<22-char-room> and proves knowledge of the host key in the first
  // message ({ t: "auth", key } -> { t: "authed" }), keeping the secret key out of URLs. Falls back to /host/<key>
  // only if an older deployed Worker rejects /host/<room> before opening and v2 auth has never succeeded yet.
  class HostRelaySocket {
    constructor(relayBase, key, { onMessage, onOpen, onClose, keepalive = false } = {}) {
      this.relayBase = String(relayBase || "").replace(/\/+$/, "");
      this.key = key;
      this.onMessage = onMessage;
      this.onOpen = onOpen;
      this.onClose = onClose;
      this.keepalive = keepalive;
      this.closed = false;
      this.delay = 1000;
      this.room = null;
      this.v2 = v2Relays.has(this.relayBase);
      this.legacy = false;
      this.authed = false;
      this.attempt = 0;
      this.connect();
    }

    async connect() {
      if (this.closed) return;
      const attempt = ++this.attempt;
      if (!this.room) {
        const digest = await crypto.subtle.digest("SHA-256", fromBase64url(this.key));
        if (this.closed || this.attempt !== attempt) return;
        this.room = base64url(digest).slice(0, 22);
      }
      const useLegacy = this.legacy;
      const url = useLegacy ? `${this.relayBase}/host/${this.key}` : `${this.relayBase}/host/${this.room}`;
      const ws = new WebSocket(url);
      this.ws = ws;
      this.authed = false;
      let opened = false;

      ws.onopen = () => {
        if (this.closed || this.ws !== ws) return;
        opened = true;
        if (useLegacy) {
          this.authed = true;
          this.delay = 1000;
          if (this.keepalive) this.ping = setInterval(() => ws.readyState === 1 && ws.send("ping"), 30000);
          this.onOpen?.();
        } else {
          ws.send(JSON.stringify({ t: "auth", key: this.key }));
        }
      };

      ws.onmessage = (event) => {
        if (this.closed || this.ws !== ws) return;
        if (event.data === "pong") return;
        let data;
        try { data = JSON.parse(event.data); } catch { return; }
        if (!useLegacy && !this.authed) {
          if (data?.t === "authed") {
            this.authed = true;
            this.v2 = true;
            v2Relays.add(this.relayBase);
            this.delay = 1000;
            clearInterval(this.ping);
            if (this.keepalive) this.ping = setInterval(() => ws.readyState === 1 && ws.send("ping"), 30000);
            this.onOpen?.();
          }
          return;
        }
        if (data?.t === "authed") return;
        this.onMessage?.(data);
      };

      ws.onclose = (event) => {
        if (this.ws === ws) clearInterval(this.ping);
        this.authed = false;
        if (this.closed || this.ws !== ws) return;
        if (!useLegacy && !opened && !this.v2 && !v2Relays.has(this.relayBase)) {
          this.legacy = true;
          this.connect();
          return;
        }
        this.onClose?.(event.code);
        if (event.code !== 4000 && event.code !== 4001 && event.code !== 4003) {
          this.timer = setTimeout(() => this.connect(), this.delay);
          this.delay = Math.min(this.delay * 2, 30000);
        }
      };
    }

    send(data) {
      if (this.ws?.readyState === 1 && this.authed) this.ws.send(JSON.stringify(data));
    }

    close() {
      this.closed = true;
      clearInterval(this.ping);
      clearTimeout(this.timer);
      this.ws?.close();
    }
  }

  function connectHost(relayBase, key, options) {
    return new HostRelaySocket(relayBase, key, options);
  }

  // Items over an open "droprr" data channel, in both directions, one at a time each way.
  //   text:  { t: "text", id, kind: "text" | "url", content }
  //   file:  { t: "file", id, name, size, type }, then binary chunks of at most 16 KB totaling size, then { t: "done", id }
  //   reply: { t: "saved", id } or { t: "failed", id, e }
  // Anything else (hello, welcome, …) goes to onControl. Until accepting() is true (the computer side: until the
  // browser's hello was accepted), items and file chunks are ignored, so nothing piles up in memory unasked.
  // Receiving is idle (incoming is null) or collecting/streaming one file; every file that starts gets exactly one
  // reply, even when another one interrupts it or its "done" doesn't match.
  //
  // Pass the peer connection as pc: a connection that fails, or drops and doesn't come back, ends the link like a
  // closed channel, so sends waiting on it fail instead of waiting forever (a dead connection's channel can stay
  // "open" for a long time).
  class Link {
    constructor(channel, { onControl, onItem, onFileStream, onProgress, onClose, pc, accepting = () => true } = {}) {
      this.channel = channel;
      this.onControl = onControl;
      this.onItem = onItem;
      this.onFileStream = onFileStream;
      this.onProgress = onProgress;
      this.onClose = onClose;
      this.accepting = accepting;
      this.incoming = null;
      this.failedId = null;
      this.waiting = new Map();
      this.queue = Promise.resolve();
      this.inQueue = Promise.resolve();
      this.lost = false;
      channel.binaryType = "arraybuffer";
      channel.bufferedAmountLowThreshold = HIGH_WATER / 4;
      channel.onmessage = (event) => this.onMessage(event.data);
      channel.onclose = () => this.end("disconnected");
      if (pc) this.watch(pc);
    }

    get open() {
      return !this.lost && this.channel.readyState === "open";
    }

    watch(pc) {
      pc.addEventListener("connectionstatechange", () => {
        clearTimeout(this.disconnectTimer);
        if (this.lost) return;
        const state = pc.connectionState;
        if (state === "failed" || state === "closed") this.end(LOST);
        else if (state === "disconnected") {
          this.disconnectTimer = setTimeout(() => { if (pc.connectionState === "disconnected") this.end(LOST); }, DISCONNECTED_MS);
        }
      });
    }

    // The link is over (its channel closed or its connection died): fail everything waiting, once. The file being
    // received is aborted before onClose, so the app hears that it didn't arrive before it hears the link closed.
    end(reason) {
      if (this.lost) return;
      this.lost = true;
      clearTimeout(this.disconnectTimer);
      for (const { reject } of this.waiting.values()) reject(new Error(reason));
      this.waiting.clear();
      const active = this.incoming;
      this.incoming = null;
      if (active) this.abortIncoming(active, reason);
      this.wake?.();
      try { this.channel.close(); } catch { /* already closed */ }
      this.onClose?.();
    }

    control(message) {
      if (this.open) this.channel.send(JSON.stringify(message));
    }

    async abortIncoming(item, reason) {
      if (!item?.writer || item.aborted) return;
      item.aborted = true;
      try { await item.writer.abort?.(reason); } catch { /* best effort */ }
    }

    onMessage(data) {
      if (typeof data === "string") {
        let message;
        try { message = JSON.parse(data); } catch { return; }
        if (!message || typeof message !== "object") return;
        if (message.t === "saved" || message.t === "failed") {
          const waiter = this.waiting.get(message.id);
          this.waiting.delete(message.id);
          if (message.t === "saved") waiter?.resolve();
          else waiter?.reject(new Error(message.e || "the other side couldn't save it"));
          return;
        }
        const run = () => this.receiveMessage(message);
        this.inQueue = this.inQueue.then(run, run).catch(() => {});
        return;
      }
      const run = () => this.receiveChunk(data);
      this.inQueue = this.inQueue.then(run, run).catch(() => {});
    }

    async receiveChunk(data) {
      const item = this.incoming;
      if (!item || !this.accepting()) return;
      const bytes = data instanceof Uint8Array ? data : new Uint8Array(data);
      // More than the file said it was: refuse it rather than keep collecting.
      if (item.received + bytes.byteLength > item.size) {
        this.incoming = null;
        this.failedId = item.id;
        await this.abortIncoming(item, "too large");
        this.control({ t: "failed", id: item.id, e: "too large" });
        return;
      }
      item.received += bytes.byteLength;
      if (item.writer) {
        try {
          let offset = 0;
          while (offset < bytes.byteLength) {
            const space = item.buffer.length - item.buffered;
            const take = Math.min(space, bytes.byteLength - offset);
            item.buffer.set(bytes.subarray(offset, offset + take), item.buffered);
            item.buffered += take;
            offset += take;
            if (item.buffered === STREAM_BATCH) {
              const batch = item.buffer;
              item.flushed += batch.byteLength;
              item.buffer = new Uint8Array(Math.min(STREAM_BATCH, item.size - item.flushed));
              item.buffered = 0;
              await item.writer.write(batch);
            }
          }
        } catch (error) {
          if (this.incoming === item) this.incoming = null;
          this.failedId = item.id;
          const reason = String(error?.message || error).slice(0, 200);
          await this.abortIncoming(item, reason);
          this.control({ t: "failed", id: item.id, e: reason });
          return;
        }
      } else {
        item.parts.push(data);
        item.chunks++;
        if (item.chunks % BLOB_COMPACT_CHUNKS === 0) {
          item.parts = [new Blob(item.parts, { type: item.type })];
        }
      }
      this.onProgress?.({ direction: "in", id: item.id, name: item.name, done: item.received, total: item.size });
    }

    async receiveMessage(message) {
      if (["text", "file", "done"].includes(message.t) && (this.lost || !this.accepting())) return;
      switch (message.t) {
        case "text":
          this.deliver({ id: message.id, kind: message.kind === "url" ? "url" : "text", content: String(message.content ?? "") });
          break;
        case "file": {
          const prev = this.incoming;
          this.incoming = null;
          this.failedId = null;
          if (prev) {
            await this.abortIncoming(prev, "interrupted");
            this.control({ t: "failed", id: prev.id, e: "interrupted" });
          }
          const size = Number(message.size ?? 0);
          if (!Number.isSafeInteger(size) || size < 0) {
            this.failedId = message.id;
            this.control({ t: "failed", id: message.id, e: "invalid size" });
            return;
          }
          const name = String(message.name || "File");
          const type = String(message.type || "application/octet-stream");
          if (this.onFileStream) {
            let writer;
            try {
              writer = await this.onFileStream({ id: message.id, name, size, type });
            } catch (error) {
              this.failedId = message.id;
              this.control({ t: "failed", id: message.id, e: String(error?.message || error).slice(0, 200) });
              return;
            }
            const item = {
              id: message.id, name, size, type, received: 0,
              writer, flushed: 0, buffered: 0, buffer: new Uint8Array(Math.min(STREAM_BATCH, size)), aborted: false,
            };
            if (!this.open) {
              await this.abortIncoming(item, LOST);
              return;
            }
            this.incoming = item;
          } else {
            this.incoming = { id: message.id, name, size, type, parts: [], chunks: 0, received: 0 };
          }
          break;
        }
        case "done": {
          const item = this.incoming;
          this.incoming = null;
          if (!item) {
            if (this.failedId !== null && this.failedId === message.id) {
              this.failedId = null;
              return;
            }
            this.control({ t: "failed", id: message.id, e: "unknown file" });
            return;
          }
          if (item.id !== message.id) {
            await this.abortIncoming(item, "incomplete");
            this.control({ t: "failed", id: item.id, e: "incomplete" });
            this.control({ t: "failed", id: message.id, e: "unknown file" });
            return;
          }
          if (item.received !== item.size) {
            await this.abortIncoming(item, "incomplete");
            this.control({ t: "failed", id: item.id, e: "incomplete" });
            return;
          }
          if (item.writer) {
            try {
              if (item.buffered > 0) {
                const tail = item.buffered === item.buffer.length ? item.buffer : item.buffer.subarray(0, item.buffered);
                item.buffered = 0;
                await item.writer.write(tail);
              }
              await item.writer.finish();
              this.control({ t: "saved", id: item.id });
            } catch (error) {
              const reason = String(error?.message || error).slice(0, 200);
              await this.abortIncoming(item, reason);
              this.control({ t: "failed", id: item.id, e: reason });
            }
          } else {
            this.deliver({ id: item.id, kind: "file", name: item.name, blob: new Blob(item.parts, { type: item.type }) });
          }
          break;
        }
        default:
          this.onControl?.(message);
      }
    }

    // The receiver's handler saves the item; its result decides the reply.
    async deliver(item) {
      try {
        await this.onItem?.(item);
        this.control({ t: "saved", id: item.id });
      } catch (error) {
        this.control({ t: "failed", id: item.id, e: String(error?.message || error).slice(0, 200) });
      }
    }

    reply(id) {
      return new Promise((resolve, reject) => {
        const waiter = { timer: null };
        waiter.resolve = (value) => { clearTimeout(waiter.timer); resolve(value); };
        waiter.reject = (error) => { clearTimeout(waiter.timer); reject(error); };
        this.waiting.set(id, waiter);
      });
    }

    // Starts the wait for an item's reply once all of it is sent (a big file can take longer than REPLY_MS to send).
    deadline(id) {
      const waiter = this.waiting.get(id);
      if (!waiter) return;
      waiter.timer = setTimeout(() => {
        if (this.waiting.get(id) !== waiter) return;
        this.waiting.delete(id);
        waiter.reject(new Error("the other side didn't answer"));
      }, REPLY_MS);
    }

    // Waits until the channel's buffer has room. Fails if the link ends, or if nothing leaves the buffer for
    // STALL_MS (the other side stopped reading).
    async drain() {
      let lowest = this.channel.bufferedAmount;
      let since = Date.now();
      while (this.channel.bufferedAmount > HIGH_WATER) {
        if (!this.open) throw new Error(this.lost ? LOST : "disconnected");
        const amount = this.channel.bufferedAmount;
        if (amount < lowest) {
          lowest = amount;
          since = Date.now();
        } else if (Date.now() - since > STALL_MS) {
          this.end("the other device stopped responding");
          throw new Error("the other device stopped responding");
        }
        await new Promise((resolve) => {
          const done = () => {
            clearTimeout(timer);
            this.channel.onbufferedamountlow = null;
            this.wake = null;
            resolve();
          };
          const timer = setTimeout(done, 250);
          this.channel.onbufferedamountlow = done;
          this.wake = done; // end() doesn't wait for the timer
        });
      }
    }

    // Sends one chunk once there is room. read() returns its bytes; the link can end while they're read.
    async sendChunk(read) {
      await this.drain();
      const chunk = await read();
      if (!this.open) throw new Error(this.lost ? LOST : "disconnected");
      try {
        this.channel.send(chunk);
      } catch {
        // The channel closed between the check and the send.
        throw new Error(this.lost ? LOST : "disconnected");
      }
    }

    // Queued so items go one after another. Resolves once the other side has saved it.
    sendText(content, kind) {
      return this.enqueue(async () => {
        if (!this.open) throw new Error("disconnected");
        const id = randomId(9);
        const saved = this.reply(id);
        saved.catch(() => {});
        this.control({ t: "text", id, kind: kind === "url" ? "url" : "text", content });
        this.deadline(id);
        await saved;
      });
    }

    sendFile(source, name) {
      return this.enqueue(async () => {
        if (!this.open) throw new Error("disconnected");
        const id = randomId(9);
        const fileName = name || source.name || "File";
        const size = Number(source.size) || 0;
        const type = source.type || "application/octet-stream";
        const saved = this.reply(id);
        saved.catch(() => {});
        try {
          this.control({ t: "file", id, name: fileName, size, type });
          if (typeof source.read === "function") {
            for (let offset = 0; offset < size; ) {
              const want = Math.min(STREAM_BATCH, size - offset);
              const raw = await source.read(offset, want);
              const window = raw instanceof Uint8Array ? raw : new Uint8Array(raw);
              if (window.byteLength === 0 || window.byteLength > want) {
                throw new Error("couldn't read the file");
              }
              for (let pos = 0; pos < window.byteLength; pos += CHUNK) {
                const end = Math.min(pos + CHUNK, window.byteLength);
                await this.sendChunk(() => window.buffer.slice(window.byteOffset + pos, window.byteOffset + end));
                this.onProgress?.({ direction: "out", id, name: fileName, done: offset + end, total: size });
              }
              offset += window.byteLength;
            }
          } else {
            for (let offset = 0; offset < size; offset += CHUNK) {
              await this.sendChunk(() => source.slice(offset, offset + CHUNK).arrayBuffer());
              this.onProgress?.({ direction: "out", id, name: fileName, done: Math.min(offset + CHUNK, size), total: size });
            }
          }
          this.control({ t: "done", id });
          this.deadline(id);
        } catch (error) {
          const waiter = this.waiting.get(id);
          if (waiter) {
            clearTimeout(waiter.timer);
            this.waiting.delete(id);
          }
          throw error;
        }
        await saved;
      });
    }

    enqueue(task) {
      const run = this.queue.then(task, task);
      this.queue = run.catch(() => {});
      return run;
    }
  }

  global.DroprrRtc = {
    ICE_SERVERS, RelaySocket, HostRelaySocket, connectHost, Link,
    base64url, fromBase64url, randomId, sdpFingerprint, verifySdpFingerprint, sameSecret,
  };
})(typeof self !== "undefined" ? self : this);
