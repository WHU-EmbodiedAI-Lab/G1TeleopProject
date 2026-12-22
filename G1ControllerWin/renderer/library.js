import { mountPlayback } from './playback.js'

const ungrouped = '未分组'
const dragType = 'application/x-g1-recording'
const names = new Intl.Collator('zh-CN', {numeric: true})
const dates = new Intl.DateTimeFormat('zh-CN', {dateStyle: 'medium', timeStyle: 'medium', hourCycle: 'h23'})
const shortDates = new Intl.DateTimeFormat('zh-CN', {
  month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23'
})

function dateText(created, brief = false) {
  const d = new Date(created * 1000)
  return isNaN(d.getTime()) ? '—' : (brief ? shortDates : dates).format(d)
}

function duration(seconds, kind) {
  if (!Number.isFinite(seconds) || seconds < 0) return '—'
  const ms = Math.round(seconds * 1000)
  const pair = n => String(Math.floor(n) % 60).padStart(2, '0')
  const hours = ms >= 3600000 ? Math.floor(ms / 3600000) + ':' : ''
  const precise = seconds < 1 || kind === 'live' || kind === 'emergency'
  return hours + pair(ms / 60000) + ':' + pair(ms / 1000) + (precise ? '.' + String(ms % 1000).padStart(3, '0') : '')
}

function kindName(kind) {
  if (kind === 'emergency') return '急停保存'
  if (kind === 'live') return '30sLive保存'
  return kind === 'manual' ? '机载录制' : ''
}

function origin(source) {
  if (['vision', 'vision_estop', 'headset'].includes(source)) return 'Vision Pro'
  if (['mac', 'mac_estop', 'mac_live'].includes(source)) return 'Mac'
  if (['win', 'windows', 'win_live', 'win_estop'].includes(source)) return 'Windows'
  return 'PC2'
}

function tag(kind) {
  if (!kindName(kind)) return ''
  const color = kind === 'emergency' ? 'bad' : kind === 'live' ? 'lib-live' : 'muted'
  return `<span class="lib-tag ${color}">${kindName(kind)}</span>`
}

function hasData(item) {
  return item.samples > 0 || Object.values(item.frames).some(count => count > 0)
}

function recorderMessage(recorder) {
  if (!recorder) return '未收到录制器状态'
  if (recorder.live_flushing) return '正在保存 30sLive'
  if (recorder.emergency_flushing || recorder.flushing) return '正在保存录制'
  if (recorder.recording) return '正在录制，保存后可下载'
  if (recorder.converting) return '正在转换数据，完成后可删除'
  return ''
}

const template = `
  <div class="row">
    <div class="segmented" aria-label="录制位置">
      <button data-lib="localTab">本机</button><button data-lib="robotTab">机器人</button>
    </div>
    <span class="spacer"></span><span data-lib="activity" class="muted small" role="status"></span>
    <div class="row" data-lib="localTools">
      <button data-lib="folder">打开资料库目录</button>
      <button data-lib="import" class="primary" title="选择本机录制文件夹">导入录制</button>
    </div>
    <div class="row" data-lib="robotTools">
      <span data-lib="address" class="muted"></span>
      <button data-lib="refresh" title="只更新清单，不下载文件">刷新清单</button>
    </div>
  </div>
  <div data-lib="transfer" class="card row lib-transfer" hidden>
    <span data-lib="progressText"></span><progress data-lib="progress" aria-label="当前录制下载进度"></progress>
    <button data-lib="pause">暂停下载</button><button data-lib="resume">继续下载</button>
  </div>
  <div data-lib="error" class="bad" role="alert" hidden></div>
  <div data-lib="localPage" class="lib-columns">
    <aside class="card lib-sidebar">
      <input data-lib="search" type="search" placeholder="搜索名称、备注或来源" aria-label="搜索本机录制" title="多个关键词用空格分隔">
      <div class="row">
        <b class="grow">分组</b><button data-lib="rename">重命名</button><button data-lib="add">新建</button>
      </div>
      <div data-lib="groups" class="lib-scroll" aria-label="录制分组" title="拖动下方录制到分组"></div>
      <div class="row lib-divider">
        <b data-lib="count" class="grow"></b>
        <select data-lib="sort" aria-label="录制排序">
          <option value="latest">最新优先</option><option value="first">最早优先</option><option value="name">按名称</option>
        </select>
      </div>
      <div data-lib="tapes" class="lib-scroll lib-tapes" aria-label="本机录制"></div>
    </aside>
    <div class="stack lib-detail">
      <div data-lib="detail" class="card"></div>
      <div data-lib="playback"></div>
    </div>
  </div>
  <div data-lib="robotPage" class="card stack" hidden>
    <div class="row"><b data-lib="remoteCount"></b><span class="spacer"></span>
      <span data-lib="remoteStatus" class="small"></span></div>
    <div data-lib="remoteActions" class="row">
      <button data-lib="selectAll">全选未下载</button><button data-lib="clear">清空选择</button>
      <button data-lib="batch" title="单独勾选要删除的录制，保留下载选择">批量删除…</button>
      <button data-lib="cancelBatch">取消批量删除</button><span class="spacer"></span>
      <span data-lib="selectedCount"></span>
      <button data-lib="download" class="primary">下载所选</button>
      <button data-lib="deleteBatch" class="danger">删除所选…</button>
    </div>
    <div data-lib="remote" class="lib-scroll lib-remote"></div>
  </div>
  <dialog data-lib="dialog" class="lib-dialog"></dialog>`

export function mount(root, ctx) {
  const view = document.createElement('section')
  view.className = 'lib-browser stack'
  view.innerHTML = template
  root.replaceChildren(view)
  const el = Object.fromEntries([...view.querySelectorAll('[data-lib]')].map(node => [node.dataset.lib, node]))
  const esc = value => ctx.esc(String(value ?? ''))
  let robot = ctx.param === 'robot'
  let selected = robot ? null : ctx.param
  let folder = '', folders = [], matches = [], playing = null, cleanup = null
  let data = {local: [], remote: [], groups: [], queue: []}
  let downloaded = new Set(), selection = new Set(), deleting = false
  const deletions = new Set()
  let disposed = false, initialized = false, revision = 0, action = '', error = ''
  let session = '', listed = '', fetching = false, pending = robot, lastSaved = '', recorderInfo = ''

  function report(e) {
    if (disposed) return
    error = e.message || String(e)
    el.error.textContent = error
    el.error.hidden = false
    ctx.toast(error, 'error')
  }

  function stopPlayer() {
    cleanup?.()
    cleanup = null
    playing = null
    el.playback.replaceChildren()
  }

  function renderDetail(tape) {
    if (!tape || tape.id !== playing) stopPlayer()
    if (!tape) {
      const filtered = folder || el.search.value
      el.detail.innerHTML = `<div class="lib-empty">
        ${!initialized ? '正在读取资料库…' : filtered
          ? '<b>没有匹配的录制</b><button data-request="clear">清除筛选</button>'
          : '<b>本机暂无录制</b><span>可导入本机录制文件夹，也可从机器人选择下载。</span><button data-request="robot">查看机载录制</button>'}
        </div>`
      return
    }
    const meta = tape.robot
    const labels = [tape.simulated && '模拟', tape.interrupted ? '录制中断' : meta?.complete === false && '数据有缺失',
      meta?.referenceOnly?.length && '触觉异常', tape.dropped > 0 && '丢帧 ' + tape.dropped].filter(Boolean)
    el.detail.innerHTML = `
      <div class="row"><strong class="lib-title">${esc(tape.name)}</strong>${tag(meta?.kind)}
        ${labels.map(label => `<span class="warn lib-tag">${esc(label)}</span>`).join('')}</div>
      <div class="row lib-detail-row">
        <span class="muted small grow">${[dateText(tape.created), tape.group, tape.source].filter(Boolean).map(esc).join(' · ')}</span>
        <button data-request="edit">编辑</button><button data-request="reveal">打开目录</button>
        <button data-request="export">导出</button><button data-request="trash" class="bad">删除…</button>
      </div>${tape.notes ? `<div class="lib-notes">${esc(tape.notes)}</div>` : ''}`
    if (!playing && action !== 'trash') {
      cleanup = mountPlayback(el.playback, ctx, tape)
      playing = tape.id
    }
  }

  function renderLocal(follow = false) {
    if (robot) return
    const counts = new Map()
    for (const t of data.local) counts.set(t.group, (counts.get(t.group) || 0) + 1)
    const groups = new Set([...(data.groups ?? []), ...counts.keys()])
    groups.delete(ungrouped)
    groups.delete('')
    folders = ['', ungrouped, ...[...groups].sort(names.compare)]
    if (!folders.includes(folder)) folder = ''
    el.rename.hidden = !folder || folder === ungrouped
    el.groups.innerHTML = folders.map((name, i) =>
      `<button data-group="${i}" aria-pressed="${folder === name}">
        <span class="lib-cut">${esc(name || '全部录制')}</span>
        <span class="small">${i ? counts.get(name) || 0 : data.local.length}</span></button>`).join('')
    const words = el.search.value.trim().toLocaleLowerCase().split(/\s+/)
    matches = data.local.filter(t => {
      if (folder && t.group !== folder) return false
      const text = [t.name, t.notes, t.group, t.source, kindName(t.robot?.kind)].join(' ').toLocaleLowerCase()
      return words.every(word => text.includes(word))
    })
    const sort = el.sort.value
    matches.sort((a, b) => sort === 'name' ? names.compare(a.name, b.name)
      : sort === 'first' ? a.created - b.created : b.created - a.created)
    const tape = matches.find(t => t.id === selected) ?? matches[0]
    if (tape) selected = tape.id
    el.count.textContent = '录制 · ' + matches.length
    el.tapes.innerHTML = matches.map((t, i) => `
      <button data-tape="${i}" aria-pressed="${selected === t.id}" draggable="true">
        ${t.robot?.kind === 'manual' ? '' : tag(t.robot?.kind)}
        <b class="lib-cut">${t.interrupted ? '⚠ ' : t.simulated ? '模拟 · ' : ''}${esc(t.name)}</b>
        <span class="lib-times small muted">${dateText(t.created, true)}<span>${duration(t.duration, t.robot?.kind)}</span></span>
        ${t.notes ? `<span class="lib-cut small muted">${esc(t.notes.slice(0, 96))}</span>` : ''}
      </button>`).join('')
    for (const button of el.tapes.children) button.title = matches[button.dataset.tape].name
    const current = el.tapes.querySelector('[aria-pressed=true]')
    if (current && follow) current.scrollIntoView({block: 'nearest'})
    renderDetail(tape)
  }

  function selectTape(index, keyboard = false) {
    const tape = matches[index]
    if (!tape) return
    selected = tape.id
    el.tapes.querySelector('[aria-pressed=true]')?.setAttribute('aria-pressed', 'false')
    const current = el.tapes.children[index]
    current.setAttribute('aria-pressed', 'true')
    if (keyboard) current.focus()
    renderDetail(tape)
  }

  function options(current) {
    return folders.slice(1).map((g, i) => `<option value="${i + 1}" ${g === current ? 'selected' : ''}>${esc(g)}</option>`).join('')
  }

  function editor(tape, oldGroup = '') {
    if (action || data.busy || fetching) return ctx.toast('录制资料库正在处理其他任务，请稍后再编辑。')
    cleanup?.pause?.()
    const dialog = el.dialog
    const choices = folders.slice()
    const limit = tape ? 80 : 48
    dialog.innerHTML = `<form class="stack">
      <b class="lib-title">${tape ? '编辑录制信息' : oldGroup ? '重命名分组' : '新建分组'}</b>
      <label>名称<input name="title" required autofocus maxlength="${limit}" placeholder="最多 ${limit} 个字符"></label>
      ${tape ? `<label>所属分组<select name="group">${options(tape.group)}</select></label>
        <label>备注<textarea name="notes" rows="5" maxlength="4096"></textarea></label>` : ''}
      <div class="row"><span class="bad small grow"></span><button type="button">取消</button>
        <button class="primary" type="submit">保存</button></div></form>`
    const form = dialog.querySelector('form')
    const fields = form.elements
    const title = fields.namedItem('title')
    title.value = tape ? tape.name : oldGroup
    if (tape) fields.notes.value = tape.notes
    form.querySelector('[type=button]').onclick = () => dialog.close()
    form.onsubmit = async event => {
      event.preventDefault()
      const name = title.value.trim()
      const group = tape ? choices[fields.group.value] : name
      const warning = form.querySelector('.bad')
      if (!name) return void (warning.textContent = '请输入名称')
      if (!tape && name === oldGroup) return dialog.close()
      if (!tape && folders.includes(name)) return void (warning.textContent = '已有同名分组')
      const followGroup = folder === (tape ? tape.group : oldGroup) && (tape || oldGroup)
      const args = tape ? ['edit', tape.id, {name, group, notes: fields.notes.value}]
        : oldGroup ? ['renameGroup', oldGroup, name] : ['addGroup', name]
      if (!await run(...args)) {
        warning.textContent = error
        return
      }
      if (tape) selected = tape.id
      if (followGroup) folder = group
      dialog.close()
      renderLocal(true)
    }
    dialog.showModal()
    title.select()
  }

  async function move(tape, group) {
    if (tape && group && tape.group !== group) await run('group', [tape.id], group)
  }

  function contextMenu(tape) {
    cleanup?.pause?.()
    const choices = folders.slice()
    const dialog = el.dialog
    dialog.innerHTML = `<div class="stack">
      <strong>${esc(tape.name)}</strong>
      <label>移到分组<select>${options(tape.group)}</select></label>
      <button data-request="edit">编辑名称和备注</button><button data-request="reveal">在文件资源管理器中显示</button>
      <button data-request="export">导出录制</button><button data-request="trash" class="bad">删除本机录制…</button>
      <button data-request="cancel">取消</button></div>`
    dialog.querySelector('select').onchange = event => {
      dialog.close()
      move(tape, choices[event.target.value])
    }
    dialog.querySelector('.stack').onclick = event => {
      const request = event.target.dataset.request
      if (!request) return
      dialog.close()
      localAction(request, tape)
    }
    dialog.showModal()
  }

  async function localAction(request, tape) {
    if (request === 'clear') {
      folder = el.search.value = ''
      return renderLocal(true)
    }
    if (request === 'robot') return switchPage(true)
    if (!tape || action) return
    if (request === 'edit') editor(tape)
    if (request === 'export') await run('export', [tape.id])
    if (request === 'reveal') await run('reveal', tape.id)
    if (request === 'trash') {
      if (playing === tape.id) stopPlayer()
      const next = matches[matches.indexOf(tape) + 1] ?? matches[matches.indexOf(tape) - 1]
      await run('trash', [tape.id])
      if (!data.local.some(t => t.id === tape.id)) selected = next?.id
      if (!disposed) renderLocal(true)
    }
  }

  // Download selections and delete selections must never alias one another.
  const pageSize = 80
  let offset = 0
  const blocked = () => !!action || fetching || data.busy || !session || listed !== session
  const canTrash = () => !blocked() && !recorderInfo
  const canDownload = item => hasData(item) && !downloaded.has(item.id)

  function setDeleteMode(value) {
    deleting = value
    deletions.clear()
  }

  function renderProgress() {
    const p = data.progress
    const paused = data.paused && data.queue.length > 0
    el.transfer.hidden = !p && !paused
    el.progress.hidden = !p
    el.pause.hidden = !p || paused
    el.pause.disabled = !!action
    el.resume.hidden = !paused
    el.resume.disabled = !session || !!action || fetching || data.busy
    if (p) {
      el.progress.max = p.total || 1
      el.progress.value = p.done
      el.progressText.textContent = `${paused ? '已暂停' : '正在下载'} · 第 ${p.index}/${p.count} 条 · ${p.done}/${p.total} 个文件 · ${(p.bytes / 1048576).toFixed(1)} MiB`
    } else if (paused) el.progressText.textContent = `下载暂停，剩余 ${data.queue.length} 条`
  }

  function renderActions() {
    el.activity.textContent = fetching ? '正在读取机载清单…' : action ? '正在处理…' : ''
    el.folder.disabled = !!action
    el.import.disabled = el.add.disabled = el.rename.disabled = !!action || fetching || data.busy
    for (const button of el.detail.querySelectorAll('button[data-request]')) {
      if (['edit', 'trash', 'export'].includes(button.dataset.request)) button.disabled = el.import.disabled
    }
    el.refresh.disabled = !session || fetching || data.busy || !!action
    el.remoteActions.hidden = !session || session !== listed || !data.remote.length
    el.selectedCount.textContent = deleting ? `待删除 ${deletions.size} 条` : `已选 ${selection.size} 条`
    el.selectAll.hidden = el.clear.hidden = el.batch.hidden = el.download.hidden = deleting
    el.deleteBatch.hidden = el.cancelBatch.hidden = !deleting
    el.selectAll.disabled = blocked() || !data.remote.some(canDownload)
    el.clear.disabled = !selection.size || !!action
    el.download.disabled = blocked() || !selection.size
    el.batch.disabled = !canTrash()
    el.deleteBatch.disabled = !canTrash() || !deletions.size
    renderProgress()
  }

  function remoteRow(item, index) {
    const local = downloaded.has(item.id)
    const checked = (deleting ? deletions : selection).has(item.id)
    const disabled = deleting ? !canTrash() : blocked() || !canDownload(item)
    const date = dateText(item.created)
    const failure = !local && data.failures?.[item.id]
    const phase = data.paused ? '已暂停' : data.progress?.id === item.id ? '下载中' : '等待下载'
    return `<div class="lib-record" data-record="${index}">
      <label title="录制 ID · ${esc(item.id)}">
        <input type="checkbox" ${checked ? 'checked' : ''} ${disabled ? 'disabled' : ''}>
        <span class="lib-record-main">
          <span class="row"><b>${date}</b> ${tag(item.kind)} <span class="muted">${origin(item.source)}</span>
            ${item.complete ? '' : '<span class="warn">数据有缺失</span>'}</span>
          <span class="row small muted"><span>${duration(item.duration, item.kind)}</span><span>传感器 ${esc(item.samples)} 次</span>
            <span>头部 ${esc(item.frames.front)} 帧</span><span>左腕 ${esc(item.frames.left)} 帧</span>
            <span>右腕 ${esc(item.frames.right)} 帧</span></span>
          ${failure ? `<span class="warn small">${esc(failure)}</span>` : ''}
        </span>
      </label>
      ${local ? '<button data-request="view" class="good ghost">已下载 · 查看</button>'
        : !hasData(item) ? '<span class="muted">无数据</span>'
        : data.queue.includes(item.id) || data.progress?.id === item.id ? `<span class="muted">${phase}</span>` : ''}
      ${deleting ? '' : `<button data-request="trash" class="bad ghost" ${canTrash() ? '' : 'disabled'}
        aria-label="删除机器人上 ${date} 的录制" title="移到机器人废纸篓，保留本机副本">删除…</button>`}
    </div>`
  }

  function renderRemote() {
    renderActions()
    if (!robot) return
    const valid = session && session === listed
    el.address.textContent = session ? 'PC2 · ' + ctx.state.host : '未连接'
    el.remoteStatus.textContent = session ? recorderInfo || (deleting ? '仅删除机器人上的录制' : '仅显示已保存的录制，勾选后手动下载') : ''
    el.remoteStatus.className = (recorderInfo || deleting ? 'warn' : 'muted') + ' small'
    const n = valid ? data.remote.length : 0
    el.remoteCount.textContent = valid ? `机载录制 · ${n} 条` : '机载录制'
    if (!n) {
      const empty = !session ? '连接机器人后即可查看机载录制。'
        : fetching || pending ? '正在读取机载录制清单…' : valid ? '机器人上暂无录制' : '清单不可用，请刷新重试。'
      el.remote.innerHTML = `<div class="lib-empty">${empty}${!session ? '<button data-request="settings">连接设置</button>' : ''}</div>`
      return
    }
    if (offset >= n) offset = 0
    const pager = n <= pageSize ? '' : `<div class="row lib-pager">
      <button data-request="previous" ${!offset ? 'disabled' : ''}>上一页</button>
      <span>${offset + 1} – ${Math.min(n, offset + pageSize)} / ${n}</span>
      <button data-request="next" ${offset + pageSize >= n ? 'disabled' : ''}>下一页</button>
    </div>`
    el.remote.innerHTML = pager + data.remote.slice(offset, offset + pageSize).map((item, i) => remoteRow(item, i + offset)).join('')
  }

  function applyCatalog(snapshot) {
    const initial = !initialized
    // Electron can freeze values received through the isolated preload bridge.
    data = { ...snapshot }
    initialized = true
    if (session && snapshot.runtime && snapshot.runtime === ctx.state.status?.runtime_id) listed = session
    else if (snapshot.runtime === null) listed = ''
    downloaded = new Set(data.local.filter(t => t.id === t.robot?.id).map(t => t.id))
    selection = new Set(data.remote.filter(t => selection.has(t.id) && canDownload(t)).map(t => t.id))
    renderLocal(initial)
    renderRemote()
    refreshIfNeeded()
  }

  async function readLocal(focusId) {
    const ticket = ++revision
    try {
      const snapshot = await ctx.call('library.list')
      if (ticket !== revision || disposed) return
      if (focusId && !robot && snapshot.local.some(t => t.id === focusId)) {
        selected = focusId
        folder = el.search.value = ''
      }
      applyCatalog(snapshot)
    } catch (e) {
      if (ticket === revision) report(e)
    }
  }

  // Fetching metadata on tab entry or after a recording closes never starts a transfer.
  async function refreshIfNeeded() {
    if (!robot || !session || !initialized || !pending || fetching || action || data.busy || disposed) return
    const target = session
    pending = false
    fetching = true
    setDeleteMode(false)
    el.error.hidden = true
    renderRemote()
    try {
      const snapshot = await ctx.call('library.refresh')
      if (disposed || session !== target) return
      ++revision
      listed = target
      applyCatalog(snapshot)
    } catch (e) {
      if (session === target) {
        listed = ''
        report(e)
      }
    } finally {
      fetching = false
      if (!disposed) {
        renderRemote()
        refreshIfNeeded()
      }
    }
  }

  async function run(name, ...args) {
    if (action || disposed) return false
    action = name
    error = ''
    el.error.hidden = true
    renderRemote()
    const prior = name === 'import' ? new Set(data.local.map(t => t.id)) : null
    try {
      const result = await ctx.call('library.' + name, ...args)
      if (disposed) return false
      if (result) ctx.toast(result, 'success')
      await readLocal()
      if (prior && !robot) {
        const first = data.local.find(t => !prior.has(t.id))
        if (first) {
          folder = el.search.value = ''
          selected = first.id
          renderLocal(true)
        }
      }
      return !!result
    } catch (e) {
      report(e)
      await readLocal()
      return false
    } finally {
      action = ''
      if (!disposed) {
        renderRemote()
        refreshIfNeeded()
      }
    }
  }

  async function trashRobot(ids) {
    if (!canTrash() || !ids.length) return
    setDeleteMode(false)
    await run('trashRemote', ids)
  }

  function switchPage(toRobot) {
    robot = toRobot
    setDeleteMode(false)
    el.localTab.classList.toggle('active', !robot)
    el.robotTab.classList.toggle('active', robot)
    el.localTab.setAttribute('aria-pressed', String(!robot))
    el.robotTab.setAttribute('aria-pressed', String(robot))
    el.localPage.hidden = el.localTools.hidden = robot
    el.robotPage.hidden = el.robotTools.hidden = !robot
    pending = robot
    if (robot) stopPlayer()
    else renderLocal(true)
    renderRemote()
    refreshIfNeeded()
  }

  function onState(state) {
    const next = state.connected && state.status?.runtime_id ? JSON.stringify([state.host, state.status.runtime_id]) : ''
    const recorder = state.status?.recorder
    const info = recorderMessage(recorder)
    const saved = [recorder?.last_live_id, recorder?.last_id, recorder?.last_emergency_id].join(',')
    const changed = next !== session
    if (changed) {
      session = next
      listed = ''
      selection.clear()
      setDeleteMode(false)
      offset = 0
    }
    if (robot && (changed || lastSaved !== saved)) pending = true
    if (deleting && info) setDeleteMode(false)
    if (changed || recorderInfo !== info || lastSaved !== saved) {
      lastSaved = saved
      recorderInfo = info
      renderRemote()
      refreshIfNeeded()
    }
  }

  el.localTab.onclick = () => robot && switchPage(false)
  el.robotTab.onclick = () => !robot && switchPage(true)
  el.folder.onclick = () => run('reveal')
  el.import.onclick = () => run('import')
  el.search.oninput = el.sort.onchange = () => renderLocal(true)
  el.add.onclick = () => editor(null)
  el.rename.onclick = () => editor(null, folder)
  el.groups.onclick = event => {
    const button = event.target.closest('[data-group]')
    if (!button) return
    folder = folders[button.dataset.group]
    renderLocal(true)
  }
  el.groups.oncontextmenu = event => {
    const button = event.target.closest('[data-group]')
    if (!button) return
    event.preventDefault()
    const group = folders[button.dataset.group]
    editor(null, group === ungrouped ? '' : group)
  }
  el.tapes.onclick = event => selectTape(event.target.closest('[data-tape]')?.dataset.tape)
  el.tapes.oncontextmenu = event => {
    const button = event.target.closest('[data-tape]')
    if (!button) return
    event.preventDefault()
    contextMenu(matches[button.dataset.tape])
  }
  el.tapes.onkeydown = event => {
    const index = Number(event.target.dataset.tape)
    if (event.key === 'Delete') localAction('trash', matches[index])
    if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
      event.preventDefault()
      selectTape(index + (event.key === 'ArrowUp' ? -1 : 1), true)
    }
  }
  el.tapes.ondragstart = event => {
    const tape = matches[event.target.closest('[data-tape]')?.dataset.tape]
    if (!tape) return
    event.dataTransfer.effectAllowed = 'move'
    event.dataTransfer.setData(dragType, tape.id)
  }
  el.groups.ondragover = event => {
    const button = event.target.closest('[data-group]')
    if (!Number(button?.dataset.group) || !event.dataTransfer.types.includes(dragType)) return
    event.preventDefault()
    button.classList.add('lib-target')
    event.dataTransfer.dropEffect = 'move'
  }
  el.groups.ondragleave = event => event.target.closest('[data-group]')?.classList.remove('lib-target')
  el.groups.ondrop = event => {
    event.preventDefault()
    const button = event.target.closest('[data-group]')
    button?.classList.remove('lib-target')
    const id = event.dataTransfer.getData(dragType)
    move(data.local.find(t => t.id === id), folders[button?.dataset.group])
  }
  el.detail.onclick = event => localAction(event.target.dataset.request, matches.find(t => t.id === selected))

  el.refresh.onclick = () => {
    pending = true
    if (initialized) refreshIfNeeded()
    else readLocal()
  }
  el.pause.onclick = () => run('pause')
  el.resume.onclick = () => run('resume')
  el.batch.onclick = () => { setDeleteMode(true); renderRemote() }
  el.cancelBatch.onclick = () => { setDeleteMode(false); renderRemote() }
  el.selectAll.onclick = () => { selection = new Set(data.remote.filter(canDownload).map(t => t.id)); renderRemote() }
  el.clear.onclick = () => { selection.clear(); renderRemote() }
  el.download.onclick = () => {
    if (!deleting && !blocked() && selection.size) run('download', [...selection])
  }
  el.deleteBatch.onclick = () => trashRobot([...deletions])
  el.remote.onchange = event => {
    const row = event.target.closest('[data-record]')
    const item = data.remote[row?.dataset.record]
    if (!item || blocked() || (deleting ? !canTrash() : !canDownload(item))) return
    const set = deleting ? deletions : selection
    if (event.target.checked) set.add(item.id)
    else set.delete(item.id)
    renderActions()
  }
  el.remote.onclick = event => {
    const request = event.target.dataset.request
    if (request === 'settings') return ctx.go('settings')
    if (request === 'previous' || request === 'next') {
      offset += request === 'next' ? pageSize : -pageSize
      el.remote.scrollTop = 0
      return renderRemote()
    }
    const item = data.remote[event.target.closest('[data-record]')?.dataset.record]
    if (!item) return
    if (request === 'trash') trashRobot([item.id])
    if (request === 'view') {
      selected = item.id
      folder = el.search.value = ''
      switchPage(false)
    }
  }

  switchPage(robot)
  const unwatch = ctx.subscribe(onState)
  const offChange = ctx.on('library.changed', id => readLocal(typeof id === 'string' ? id : null))
  const offProgress = ctx.on('library.progress', progress => {
    const changed = data.progress?.id !== progress?.id
    data.progress = progress
    if (changed) renderRemote()
    else renderProgress()
  })
  readLocal()
  return () => {
    disposed = true
    unwatch()
    offProgress()
    offChange()
    stopPlayer()
    view.remove()
  }
}
