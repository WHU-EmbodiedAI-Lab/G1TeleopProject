'use strict';

const tls = require('node:tls');
const https = require('node:https');
const net = require('node:net');
const path = require('node:path');
const { createHash, timingSafeEqual } = require('node:crypto');
const WebSocket = require('ws');
const { selectedFile } = require('./camera-calibration.cjs');

async function pairing(file) {
  try {
    if (path.extname(file).toLowerCase() !== '.xcconfig') throw new Error();
    const source = new TextDecoder('utf-8', { fatal: true }).decode(await selectedFile(file, 4096));
    const fields = new Map();
    for (const line of source.split(/[\r\n]/)) {
      const row = line.trim();
      if (!row || row.startsWith('//')) continue;
      const match = /^(G1_USB_TOKEN|G1_USB_PIN)(?:\[sdk=xros\*\])?[ \t]*=[ \t]*([a-fA-F0-9]{64})$/.exec(row);
      if (!match || fields.has(match[1])) throw new Error();
      fields.set(match[1], match[2]);
    }
    if (fields.size !== 2) throw new Error();
    return { token: fields.get('G1_USB_TOKEN'), pin: Buffer.from(fields.get('G1_USB_PIN'), 'hex') };
  } catch {
    throw new Error('请导入带令牌与证书指纹的 USB 配对文件 usb-cameras.xcconfig。');
  }
}

function hostname(input) {
  const host = typeof input === 'string' ? input.trim().toLowerCase() : '';
  const labels = host.split('.');
  if (host.length <= 253 && labels.every(v => /^[a-z0-9-]{1,63}$/.test(v) && !v.startsWith('-') && !v.endsWith('-')) &&
      (!/^[0-9.]+$/.test(host) || net.isIPv4(host))) {
    try {
      if (new URL('wss://' + host).hostname === host) return host;
    } catch { /* Reject addresses subject to URL normalization. */ }
  }
  throw new Error('请填写 PC2 主机名或 IPv4 地址。');
}

// PC2 uses a private leaf certificate. Do not return the socket to ClientRequest
// (even synchronously) until the DER hash matches. Otherwise the queued bearer
// header may already be sent before the secureConnect callback runs.
function pinnedAgent(host, pin) {
  const agent = new https.Agent({ keepAlive: false, maxCachedSessions: 0 });
  let pending;
  agent.createConnection = (_options, done) => {
    const socket = tls.connect({
      host, port: 8102, servername: net.isIPv4(host) ? undefined : host,
      minVersion: 'TLSv1.2', rejectUnauthorized: false
    });
    pending = socket;
    function fail(error) {
      if (pending !== socket) return;
      pending = null;
      socket.destroy();
      done(error);
    }
    socket.once('error', fail);
    socket.once('close', () => fail(new Error('TLS closed')));
    socket.once('secureConnect', () => {
      if (pending !== socket) return;
      const raw = socket.getPeerCertificate()?.raw;
      if (!raw || !timingSafeEqual(createHash('sha256').update(raw).digest(), pin)) {
        return fail(Object.assign(new Error('TLS pin mismatch'), { code: 'G1_CERTIFICATE' }));
      }
      pending = null;
      socket.removeListener('error', fail);
      done(null, socket);
    });
  };
  return { agent, close() { pending?.destroy(); agent.destroy(); } };
}

// Limit dimensions before sending even a single JPEG to the renderer or recorder.
// The renderer separately reports decoder failures for the current stream generation.
function validJPEG(data) {
  if (data.length < 20 || data.readUInt16BE(0) !== 0xffd8 || data.readUInt16BE(data.length - 2) !== 0xffd9) return false;
  let foundFrame = false, offset = 2;
  while (offset < data.length - 4) {
    if (data[offset++] !== 0xff) return false;
    while (data[offset] === 0xff) ++offset;
    const marker = data[offset++];
    if (offset + 2 > data.length || marker === 0xd8 || marker === 0xd9) return false;
    const length = data.readUInt16BE(offset);
    if (length < 2 || offset + length > data.length - 2) return false;
    if (marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker)) {
      if (foundFrame || length < 11 || data[offset + 2] !== 8 ||
          data.readUInt16BE(offset + 3) !== 480 || data.readUInt16BE(offset + 5) !== 848) return false;
      foundFrame = true;
    }
    if (marker === 0xda) return foundFrame && length >= 8 && offset + length < data.length - 2;
    offset += length;
  }
  return false;
}

function stream({ host, id, credentials, fps, quality, frame, failed, traffic }) {
  const url = 'wss://' + host + ':8102/v1/camera/' + id + '?fps=' + fps + '&quality=' + quality;
  const tlsAgent = pinnedAgent(host, credentials.pin);
  const socket = new WebSocket(url, {
    agent: tlsAgent.agent, headers: { Authorization: 'Bearer ' + credentials.token },
    perMessageDeflate: false, maxPayload: 512 * 1024, followRedirects: false, handshakeTimeout: 5000
  });
  let stopped = false;
  const timeout = () => stop('相机接收超时');
  let timer = setTimeout(timeout, 5000);

  function stop(error) {
    if (stopped) return;
    stopped = true;
    clearTimeout(timer);
    socket.terminate();
    tlsAgent.close();
    if (error) failed(error);
  }

  socket.on('unexpected-response', (_request, response) => {
    const reason = { 401: '相机令牌未通过验证', 403: '相机令牌未通过验证', 409: '相机已由其他客户端占用', 404: '未检测到相机' };
    stop(reason[response.statusCode] || '相机握手失败');
    response.destroy();
  });
  socket.on('error', e => stop(e.code === 'G1_CERTIFICATE' ? '证书指纹不匹配' : '相机连接中断'));
  socket.on('close', () => stop('相机连接中断'));
  socket.on('message', (data, binary) => {
    if (stopped) return;
    if (!binary) {
      const code = data.length < 16 ? data.toString('utf8') : '';
      if (code === 'busy') return stop('相机已由其他客户端占用');
      if (code === 'offline') return stop('未检测到相机');
      return stop(code === 'timeout' ? '相机接收超时' : '相机响应无效');
    }
    if (!validJPEG(data)) return stop('JPEG 画面异常');
    clearTimeout(timer);
    timer = setTimeout(timeout, 1500);
    const received = performance.now();
    try {
      // A WebSocket payload may be a slice of a larger network buffer. Never
      // expose adjacent bytes through a structured-cloned view in renderer IPC.
      const jpeg = data.byteOffset === 0 && data.byteLength === data.buffer.byteLength
        ? data : Buffer.from(Uint8Array.from(data).buffer);
      frame(jpeg, received);
      if (stopped || socket.readyState !== WebSocket.OPEN) return;
      socket.send('ack', error => {
        traffic(data.length, error ? 0 : 3);
        if (error) stop('相机连接中断');
      });
    } catch {
      stop('相机画面处理失败');
    }
  });
  return () => stop();
}

module.exports = { pairing, hostname, stream };
