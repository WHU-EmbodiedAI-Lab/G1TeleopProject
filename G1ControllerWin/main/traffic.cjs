'use strict';

// Counters are relative to G1, including the counters sampled on PC2.
const WINDOWS = ['supervision', 'front', 'left', 'right'];
const VISION = ['tracking', 'video'];
const SECONDS = 60;
const RING = SECONDS + 1; // keep the current, incomplete second separate
const now = () => performance.now() / 1000;
const pair = (toG1, fromG1) => ({ toG1, fromG1, sum: toG1 + fromG1 });
const validDelta = n => Number.isSafeInteger(n) && n >= 0 && n < 2 ** 40;

function readAPI(header) {
  if (typeof header !== 'string' || header.length > 80 ||
      !/^[0-9a-f]{16},[0-9]+,[0-9]+,[0-9]+$/.test(header)) return;
  const [session, sent, received, requests] = header.split(',');
  // The cumulative counters can be wider than a JS safe integer. Subtract
  // before converting to Number so individual bytes are still accounted for.
  const item = { session, sent: BigInt(sent), received: BigInt(received), requests: BigInt(requests) };
  if (item.sent > 2n ** 54n || item.received > 2n ** 54n || item.requests >= 2n ** 63n) return;
  return item;
}

function createTraffic(env) {
  const entries = new Map();
  let since = Date.now();
  let baseline;
  let disposed = false;

  function add(channel, toG1, fromG1, time) {
    if (!validDelta(toG1) || !validDelta(fromG1)) return;
    let entry = entries.get(channel);
    if (!entry) {
      entry = { toG1: 0, fromG1: 0, seconds: new Array(RING) };
      entries.set(channel, entry);
    }
    entry.last = time;
    entry.toG1 += toG1;
    entry.fromG1 += fromG1;
    const second = Math.floor(time);
    const slot = second % RING;
    if (entry.seconds[slot]?.second !== second) {
      entry.seconds[slot] = { second, toG1: 0, fromG1: 0 };
    }
    entry.seconds[slot].toG1 += toG1;
    entry.seconds[slot].fromG1 += fromG1;
  }

  function observeAPI(header, time) {
    const next = readAPI(header);
    if (!next) return;
    const old = baseline;
    if (old?.session !== next.session) {
      baseline = next;
      return;
    }
    if (next.sent < old.sent || next.received < old.received || next.requests < old.requests) return;
    baseline = next;
    if (next.requests > 0n) {
      add('api', Number(next.sent - old.sent), Number(next.received - old.received), time);
    }
  }

  function onTraffic(topic, data) {
    if (disposed || data == null) return;
    const time = now();
    if (topic === 'traffic' && WINDOWS.includes(data.channel)) {
      add(data.channel, data.toG1 ?? 0, data.fromG1 ?? 0, time);
    } else if (topic === 'vision-traffic') {
      add('tracking', data.trackingToG1, data.trackingFromG1, time);
      add('video', data.videoToG1, data.videoFromG1, time);
    } else if (topic === 'api-traffic') {
      // Only the ordered status loop supplies this header. API clients
      // (including VLA) do not increment any local channel themselves.
      observeAPI(data, time);
    }
  }

  function flow(names, time, includeHistory) {
    const values = names.map(name => entries.get(name)).filter(Boolean);
    const total = values.length ? pair(
      values.reduce((sum, item) => sum + item.toG1, 0),
      values.reduce((sum, item) => sum + item.fromG1, 0)
    ) : null;
    const end = Math.floor(time);
    const history = [];
    let sent = 0, received = 0;
    for (let second = end - (includeHistory ? SECONDS : 2); second < end; ++second) {
      let up = 0, down = 0;
      for (const item of values) {
        const bucket = item.seconds[second % RING];
        if (bucket?.second !== second) continue;
        up += bucket.toG1;
        down += bucket.fromG1;
      }
      if (includeHistory) history.push([up, down]);
      if (second >= end - 2) {
        sent += up;
        received += down;
      }
    }
    // Missing observations and a measured zero rate have different meanings.
    const rate = values.some(item => time - item.last < 3)
      ? pair(Math.floor(sent / 2), Math.floor(received / 2)) : null;
    return includeHistory ? { total, rate, history } : { total, rate };
  }

  function publish() {
    if (disposed) return;
    const time = now();
    const channels = {};
    for (const name of [...WINDOWS, ...VISION, 'api']) channels[name] = flow([name], time, false);
    // Send one curve per selectable link, not one per camera, to limit IPC.
    env.patch({ traffic: {
      since, tick: Math.floor(time), channels,
      windows: flow(WINDOWS, time, true),
      vision: flow(VISION, time, true),
      api: flow(['api'], time, true)
    } });
  }

  const timer = setInterval(publish, 1000);
  timer.unref();
  queueMicrotask(publish);
  return {
    onTraffic,
    onDisconnect() { baseline = undefined; },
    handlers: {
      'traffic.clear'() {
        since = Date.now();
        entries.clear();
        // Keep the API baseline, otherwise the next interval is lost.
        publish();
      }
    },
    dispose() {
      disposed = true;
      clearInterval(timer);
      entries.clear();
      baseline = undefined;
    }
  };
}

module.exports = { createTraffic };
