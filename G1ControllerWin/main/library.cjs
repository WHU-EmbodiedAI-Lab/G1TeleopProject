'use strict';

const fs = require('node:fs/promises');
const path = require('node:path');
const { isDeepStrictEqual } = require('node:util');
const { shell } = require('electron');
const { createPlayback } = require('./playback.cjs');
const { ingest, recover } = require('./library-import.cjs');
const { catalog, download, total } = require('./library-download.cjs');
const { check, uuid, id, validText, exists, folder, json, save, labels, fromDisk, saveTape } = require('./library-fs.cjs');

function selection(values) {
  check(Array.isArray(values) && values.length > 0 && values.length <= 100000, '请选择录制。');
  return [...new Set(values.map(id))];
}
function describe(error) {
  if (error?.code === 'ENOSPC') return '剩余磁盘空间不足，请留出至少 256 MiB。';
  if (error?.code === 'recording_busy') return 'PC2 正忙，请稍后重试。';
  if (['recording_not_found', 'recording_changed'].includes(error?.code)) return '机载录制已变化，请刷新清单。';
  if (error?.code === 'recordings_unavailable') return '无法读取机载录制目录。';
  if (['EACCES', 'EPERM', 'EBUSY'].includes(error?.code)) return '文件正被占用或没有访问权限。';
  if (error?.code === 'ENOENT') return '录制文件缺失。';
  if (error instanceof SyntaxError || error instanceof TypeError) return '录制索引无法解析。';
  return /^[\u4e00-\u9fff]/.test(error?.message) ? error.message.slice(0, 240) : '操作未完成，请检查连接和文件。';
}

function createLibrary(env) {
  const root = path.join(env.userData, 'Recordings');
  const cache = path.join(env.userData, 'RobotSync');
  const groupsFile = path.join(root, 'groups.json');
  const ensureRoot = () => folder(root, true);
  const scope = new AbortController();
  const recovering = new Map();
  let remote = [], revision = null, failures = {};
  let session = new AbortController(), job = null;
  let queue = [], paused = false, progress = null, downloadSession = null;
  const changed = () => { if (!scope.signal.aborted) env.emit('library.changed', null); };
  const details = (payload) => {
    progress = payload;
    if (!scope.signal.aborted) env.emit('library.progress', payload);
  };

  async function resolveTape(value) {
    const key = id(value);
    check(key !== env.capture?.activeId, '此录制尚未完成。');
    await ensureRoot();
    const dir = await folder(path.join(root, key));
    const tape = fromDisk(await json(path.join(dir, 'tape.json')));
    check(tape.id === key && key !== env.capture?.activeId, '录制信息已变化，请重新打开。');
    if (tape.interrupted && !tape.sampleCount && !Object.keys(tape.cameraCounts).length) {
      if (!recovering.has(key)) {
        const operation = recover(dir, tape, scope.signal).then(async result => {
          if (key !== env.capture?.activeId && (result.sampleCount || Object.keys(result.cameraCounts).length)) {
            await folder(dir);
            const current = fromDisk(await json(path.join(dir, 'tape.json')));
            if (isDeepStrictEqual(current, tape)) await saveTape(dir, result).catch(() => {});
          }
          return result;
        }).finally(() => recovering.delete(key));
        recovering.set(key, operation);
      }
      return { dir, tape: await recovering.get(key) };
    }
    return { dir, tape };
  }
  const playback = createPlayback(env, resolveTape);

  async function localRows() {
    const rows = [];
    for (const name of await fs.readdir(await ensureRoot())) {
      if (!uuid.test(name) || name.toLowerCase() === env.capture?.activeId) continue;
      try { rows.push((await resolveTape(name)).tape); }
      catch { /* Never grant playback or deletion access to invalid entries. */ }
    }
    return rows.sort((a, b) => b.created - a.created);
  }
  async function allGroups(rows) {
    const saved = await exists(groupsFile) ? await json(groupsFile) : [];
    check(Array.isArray(saved) && saved.every(n => validText(n, 48) && n.trim()), '本机分组文件损坏。');
    return [...new Set([...saved, ...rows.map(t => t.group)])].filter(n => n !== '未分组');
  }
  async function list() {
    const local = await localRows();
    const groups = await allGroups(local);
    return { local, groups, remote, runtime: revision?.runtime ?? null, progress, paused, queue, busy: !!job, failures };
  }
  const runtime = () => env.getState().status?.runtime_id;
  function verifySession(tag) {
    tag.signal.throwIfAborted();
    check(env.transport.connected && tag.runtime === runtime() && Number.isSafeInteger(tag.runtime) && tag.runtime > 0,
      '机器人服务已切换或断开，请重新刷新机载清单。');
  }
  function fetcher(tag, signal = tag.signal) {
    return async (action, body) => {
      signal.throwIfAborted();
      verifySession(tag);
      const result = await env.transport.request('POST', '/v1/mac/record/' + action, body, { timeout: 15000, signal })
        .catch(error => { throw Object.assign(new Error(describe(error)), { code: error.code, status: error.status }); });
      signal.throwIfAborted();
      verifySession(tag);
      return result;
    };
  }
  function selectedRemote(values) {
    check(revision, '请先刷新机载录制清单。');
    verifySession(revision);
    const rows = new Map(remote.map(item => [item.id, item]));
    const items = selection(values).map(key => rows.get(key));
    check(items.every(Boolean), '所选录制已变化，请刷新机载录制清单。');
    return items;
  }
  // One mutating job at a time. The flag is set before the first await, so a
  // confirmation dialog cannot race a second change through another IPC call.
  async function exclusive(kind, perform) {
    check(!job, '正在处理录制，请稍后再试。');
    scope.signal.throwIfAborted();
    job = kind;
    changed();
    try { return await perform(); }
    finally { job = null; changed(); }
  }
  async function refresh() {
    await exclusive('refresh', async () => {
      revision = null;
      const tag = { signal: session.signal, runtime: runtime() };
      const rows = await catalog(fetcher(tag));
      verifySession(tag);
      remote = rows;
      revision = tag;
      failures = {};
      if (paused && !queue.every(key => rows.some(row => row.id === key))) resetQueue();
    });
    return list();
  }
  function resetQueue() {
    queue = [];
    progress = null;
    paused = false;
  }
  async function runBatch(items, tag, controller) {
    const signal = AbortSignal.any([controller.signal, tag.signal, scope.signal]);
    const fetch = fetcher(tag, signal);
    const local = new Set((await localRows()).filter(t => t.robot).map(t => t.id));
    signal.throwIfAborted();
    const selected = items.filter(item => !local.has(item.id) && (item.samples || total(item) > 3));
    queue = selected.map(t => t.id);
    let saved = 0, warnings = 0;
    for (const [i, item] of selected.entries()) {
      if (signal.aborted) break;
      let last = 0;
      const update = (done, bytes) => {
        const now = Date.now();
        if (signal.aborted || (done !== total(item) && now - last < 200)) return;
        last = now;
        details({ id: item.id, index: i + 1, count: selected.length, done, total: total(item), bytes });
      };
      try {
        update(0, 0);
        const dir = await download(cache, item, signal, fetch, update);
        signal.throwIfAborted();
        const tape = await ingest(dir, root, [], signal, item);
        if (!item.complete || tape.robot.referenceOnly?.length) warnings++;
        saved++;
        await fs.rm(dir, { force: true, recursive: true }).catch(() => {});
      } catch (e) {
        if (signal.aborted) break;
        failures[item.id] = describe(e);
        env.log('下载机载录制 ' + item.id + ' 失败，' + failures[item.id], 'error');
        if ([401, 403].includes(e.status) || ['ENOSPC', 'EACCES', 'timeout', 'unavailable'].includes(e.code) ||
            runtime() !== tag.runtime) {
          paused = true;
          break;
        }
      }
      if (signal.aborted) break;
      queue = queue.slice(1);
      changed();
    }
    if (!signal.aborted) {
      const failed = Object.keys(failures).length;
      const summary = (paused ? '机载录制下载暂停' : '机载录制下载完成') + '，保存 ' + saved + ' 条，失败 ' + failed + ' 条。';
      env.log(summary + (warnings ? warnings + ' 条有缺失数据或异常触觉，请查看详情。' : ''), failed ? 'error' : 'info');
    }
  }
  function start(values) {
    check(!job, '正在处理录制，请稍后再试。');
    const items = selectedRemote(values);
    failures = {};
    paused = false;
    queue = items.map(t => t.id);
    const controller = new AbortController();
    downloadSession = controller;
    void exclusive('download', async () => {
      try { await runBatch(items, revision, controller); }
      finally {
        downloadSession = null;
        if (!paused || !queue.length) resetQueue();
      }
    }).catch(error => {
      if (!controller.signal.aborted) env.log('机载录制下载失败，' + describe(error), 'error');
    });
    return '已开始下载所选录制。';
  }

  async function confirm(message, detail) {
    const result = await env.dialog.showMessageBox(env.getWindow(), {
      type: 'warning', title: '确认移动录制', message, detail,
      buttons: ['取消', '移到回收站'], defaultId: 0, cancelId: 0, noLink: true
    });
    scope.signal.throwIfAborted();
    return result.response === 1;
  }
  async function trashRemote(values) {
    const items = selectedRemote(values);
    const tag = revision;
    const ids = new Set(items.map(item => item.id));
    const stored = async () => (await localRows()).filter(t => ids.has(t.id) && t.robot).map(t => t.id).sort();
    const before = await stored();
    const labels = { manual: '普通录制', emergency: '急停保存', live: '30sLive保存' };
    const preview = items.slice(0, 6).map(t => [
      labels[t.kind], new Date(t.created * 1000).toLocaleString('zh-CN'), before.includes(t.id) ? '已下载' : '未下载', t.id.slice(0, 8)
    ].join(' · ')).join('\n');
    const warning = '其中 ' + (items.length - before.length) + ' 条尚未下载。此操作不影响本机副本，暂不释放 PC2 磁盘空间。';
    if (!await confirm('将 ' + items.length + ' 条机载录制移到 PC2 回收站？', warning + '\n' + preview +
      (items.length > 6 ? '\n…' : ''))) return '';
    check(isDeepStrictEqual(before, await stored()) && revision === tag, '录制清单已变化，请重新确认。');
    let done = 0;
    verifySession(tag);
    const state = env.getState();
    const r = state.status?.recorder;
    check(!state.updatingRecorder && !state.livePending && !state.awaitingStop && !state.resuming &&
      !state.status?.restart_pending && r && !r.recording && !r.flushing && !r.emergency_flushing &&
      !r.live_flushing && !r.converting, '请等待 PC2 结束录制与保存。');
    env.patch({updatingRecorder:true});
    try {
      for (const item of items) {
        verifySession(tag);
        await env.transport.trashRecording(item.id, tag.runtime);
        verifySession(tag);
        remote = remote.filter(row => row.id !== item.id);
        queue = queue.filter(key => key !== item.id);
        delete failures[item.id];
        done++;
      }
    } catch (e) {
      revision = null; // A lost response must never trigger a second move.
      throw new Error('PC2 已确认移入 ' + done + ' 条，其余未确认。' + describe(e) + '请刷新清单核对。');
    } finally {
      if (!tag.signal?.aborted) env.patch({updatingRecorder:false});
      if (!queue.length) resetQueue();
    }
    return '已将 ' + done + ' 条机载录制移到 PC2 回收站。';
  }
  async function trashLocal(values) {
    const items = [];
    for (const key of selection(values)) items.push((await resolveTape(key)).tape);
    const preview = items.slice(0, 8).map(row => {
      const kind = { manual: '普通录制', emergency: '急停保存', live: '30sLive保存' }[row.robot?.kind] || '本机录制';
      return [kind, new Date(row.created * 1000).toLocaleString('zh-CN'), row.name.replace(/[\r\n]/g, ' ')].join(' · ');
    }).join('\n');
    if (!await confirm('将 ' + items.length + ' 条本机录制移到 Windows 回收站？',
      'PC2 上的原件会保留。\n' + preview + (items.length > 8 ? '\n…' : ''))) return '';
    const groups = await allGroups(await localRows());
    await save(groupsFile, groups);
    let done = 0;
    for (const old of items) {
      const { dir, tape } = await resolveTape(old.id);
      check(isDeepStrictEqual(tape, old), '录制已变化，请重新确认。');
      try { await shell.trashItem(dir); }
      catch { throw new Error('已移入 ' + done + ' 条。其余录制无法移到回收站，请检查文件占用或权限。'); }
      done++;
    }
    return '已将 ' + done + ' 条本机录制移到 Windows 回收站。';
  }

  async function update(key, fields) {
    const { dir, tape } = await resolveTape(key);
    await saveTape(dir, { ...tape, ...labels({ name: fields.name ?? tape.name, notes: fields.notes ?? tape.notes,
      group: fields.group ?? tape.group }) });
  }
  async function updateSelection(values, fields) {
    const rows = await localRows();
    const groups = await allGroups(rows);
    if (fields.group != null) {
      check(validText(fields.group, 48) && fields.group.trim(), '分组名限 1 至 48 字。');
      const name = fields.group.trim();
      if (name !== '未分组' && !groups.includes(name)) groups.push(name);
    }
    await save(groupsFile, groups);
    for (const key of selection(values)) await update(key, fields);
    return '录制信息已保存。';
  }
  async function changeGroup(value, old) {
    check(validText(value, 48), '分组名限 1 至 48 字。');
    const name = value.trim();
    const rows = await localRows(), groups = await allGroups(rows);
    check(name && name !== '未分组' && !groups.includes(name), '请输入不重复的分组名。');
    if (old != null) {
      check(groups.includes(old), '分组不存在。');
      for (const row of rows) if (row.group === old) await update(row.id, { group: name });
      groups[groups.indexOf(old)] = name;
    } else groups.push(name);
    await save(groupsFile, groups);
    return old == null ? '已创建分组。' : '已重命名分组。';
  }
  async function transfer(values, exporting = false) {
    const keys = exporting ? selection(values) : [];
    const { canceled, filePaths } = await env.dialog.showOpenDialog(env.getWindow(), {
      title: exporting ? '选择导出位置' : '选择 G1 Controller、示教或机载录制文件夹',
      properties: exporting ? ['openDirectory', 'createDirectory'] : ['openDirectory', 'multiSelections']
    });
    if (canceled || !filePaths.length) return '';
    const destination = exporting ? await folder(filePaths[0]) : await ensureRoot();
    const rows = exporting ? [] : await localRows();
    let success = 0;
    const issues = [];
    for (const value of exporting ? keys : filePaths) {
      scope.signal.throwIfAborted();
      try {
        const source = exporting ? (await resolveTape(value)).dir : value;
        rows.push(await ingest(source, destination, rows, scope.signal));
        success++;
      } catch (e) { issues.push(path.basename(value) + ' · ' + describe(e)); }
    }
    const status = (exporting ? '导出' : '导入') + '完成，已保存 ' + success + ' 条。';
    if (issues.length) {
      const message = status + '跳过 ' + issues.length + ' 条。' + issues.slice(0, 3).join(' ');
      if (!success) throw new Error(message);
      return message;
    }
    return status;
  }

  function onDisconnect() {
    session.abort();
    session = new AbortController();
    remote = [];
    revision = null;
    failures = {};
    resetQueue();
    changed();
  }
  const locked = (fn) => (...args) => exclusive('local', () => fn(...args));
  const handlers = {
    ...playback.handlers,
    'library.list': list,
    'library.refresh': refresh,
    'library.download': start,
    'library.pause': () => {
      check(downloadSession, '没有正在进行的下载。');
      paused = true;
      downloadSession.abort();
      changed();
      return '下载已暂停，已保存断点。';
    },
    'library.resume': () => {
      check(paused && queue.length, '没有暂停的下载。');
      return start(queue);
    },
    'library.trashRemote': locked(trashRemote),
    'library.trash': locked(trashLocal),
    'library.edit': locked((key, fields) => updateSelection([key], fields)),
    'library.group': locked((values, group) => updateSelection(values, { group })),
    'library.addGroup': locked(name => changeGroup(name)),
    'library.renameGroup': locked((old, name) => changeGroup(name, old)),
    'library.import': locked(() => transfer()),
    'library.export': locked(values => transfer(values, true)),
    'library.reveal': async key => {
      if (key) shell.showItemInFolder((await resolveTape(key)).dir);
      else check(!await shell.openPath(await ensureRoot()), '无法打开本机资料库目录。');
      return '';
    }
  };
  return { root, ensureRoot, handlers, onDisconnect,
    dispose() { scope.abort(); onDisconnect(); playback.dispose(); } };
}

module.exports = { createLibrary };
