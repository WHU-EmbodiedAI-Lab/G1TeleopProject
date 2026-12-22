function elapsedText(ms) {
  const seconds = Math.floor(Math.max(0, ms) / 1000)
  const two = n => String(Math.floor(n) % 60).padStart(2, '0')
  const hours = seconds >= 3600 ? Math.floor(seconds / 3600) + ':' : ''
  return hours + two(seconds / 60) + ':' + two(seconds) + '.' + Math.floor(ms % 1000 / 100)
}

function metric(node, text, healthy, warning = false) {
  if (node.textContent !== text) node.textContent = text
  node.classList.toggle('capture-online', healthy)
  node.classList.toggle('capture-warning', warning)
}

export function mount(root, ctx) {
  root.innerHTML = `
    <section class="capture-bar card" aria-label="本机录制">
      <div class="capture-notice row" hidden>
        <span role="status" class="grow"></span>
        <button type="button" class="ghost" data-action="library">打开资料库</button>
        <button type="button" class="ghost" data-action="dismiss" aria-label="关闭录制提示">×</button>
      </div>
      <div class="row">
        <strong class="capture-label" title="本机录制与 PC2 机载录制相互独立"></strong>
        <span class="capture-dot capture-video"></span>
        <span class="capture-dot capture-joints"></span>
        <span class="capture-dot capture-hands" title="左右手各 6 路电机位置，与触觉分开保存。"></span>
        <span class="capture-dot capture-touch"></span>
        <span class="capture-drop warn" hidden></span>
        <div class="row capture-buttons">
          <button type="button" data-action="connect" hidden>连接设备</button>
          <button type="button" data-action="sensors" hidden
            title="保存关节、双手和可用触觉，不保存相机画面。">仅录传感器</button>
          <button type="button" data-action="cameras" hidden>连接相机</button>
          <button type="button" class="primary" data-action="video" hidden
            title="同步保存头部广角相机画面、关节、双手和可用触觉。">同步录制</button>
          <button type="button" data-action="stop" hidden>结束录制</button>
        </div>
      </div>
    </section>`
  const $ = selector => root.querySelector(selector)
  const label = $('.capture-label'), front = $('.capture-video'), joints = $('.capture-joints')
  const hands = $('.capture-hands'), touch = $('.capture-touch'), drops = $('.capture-drop')
  const notice = $('.capture-notice'), message = $('.capture-notice span')
  const buttons = Object.fromEntries(Array.from(root.querySelectorAll('button'), b => [b.dataset.action, b]))
  let pending = false, disposed = false, clock

  function updateTime() {
    const now = Date.now()
    const capture = ctx.state.capture
    if (capture?.phase !== 'recording') return
    // A running clock should survive page changes, even if the user adjusts Windows time.
    if (clock?.start !== capture.startedAt) {
      clock = { start: capture.startedAt, offset: performance.now() - Math.max(0, now - capture.startedAt) }
    }
    const text = '录制中 ' + elapsedText(performance.now() - clock.offset)
    if (label.textContent !== text) label.textContent = text
  }

  function render(state) {
    if (disposed) return
    const { connected, status, page, capture: c = {} } = state
    const active = !!c.phase && c.phase !== 'idle'
    const sensorsOnly = active && !c.includeVideo
    const live = connected ? !!c.frontLive : state.cameras?.feeds?.front?.state === 'live'
    const canStart = connected && status?.ready && !status.restart_pending && c.joints === 29
    const warnings = (c.faults || 0) + (c.timeouts || 0)
    notice.hidden = !c.notice
    if (message.textContent !== (c.notice || '')) message.textContent = c.notice || ''
    buttons.library.hidden = !c.savedId
    label.classList.toggle('capture-running', c.phase === 'recording')
    const idleText = status?.simulation ? '模拟录制' : '本机录制'
    if (c.phase === 'recording') updateTime()
    else if (label.textContent !== idleText) label.textContent = idleText
    metric(front, sensorsOnly ? '仅传感器' : live ? '前向在线' : '前向未连接', !sensorsOnly && live,
      active && !sensorsOnly && !live)
    metric(joints, `关节 ${c.joints || 0}/29`, c.joints === 29)
    metric(hands, `手指 ${c.motors || 0}/12`, c.motors === 12)
    const counts = c.touches ? `${c.touches}/10` : c.statuses ? '仅状态' : '无数据'
    const details = c.faults ? `${c.faults} 指异常` : c.timeouts ? `${c.touches} 有效 · ${c.timeouts} 持续触发` : counts
    metric(touch, '触觉 ' + details, c.touches === 10 && !warnings, !!warnings)
    const touchInfo = `有效 ${c.touches || 0}/10，持续触发 ${c.timeouts || 0} 指（其中 ${c.references || 0} 指有参考值），其他异常 ${c.faults || 0} 指。参考值单独保存。`
    if (touch.title !== touchInfo) touch.title = touchInfo
    drops.hidden = !c.dropped
    if (c.dropped) drops.textContent = `丢弃 ${c.dropped} 条`
    buttons.connect.hidden = active || connected
    buttons.sensors.hidden = active || !connected || page !== 'hands'
    buttons.sensors.disabled = pending || !canStart
    buttons.cameras.hidden = active || !connected || live || page === 'cameras'
    buttons.video.hidden = active || !connected || (!live && page !== 'cameras')
    buttons.video.disabled = pending || !canStart || !live
    const startText = page === 'hands' ? '同步录制' : '开始录制'
    if (buttons.video.textContent !== startText) buttons.video.textContent = startText
    buttons.stop.hidden = !active
    buttons.stop.disabled = pending || c.phase !== 'recording'
    const stopText = c.phase === 'saving' ? '保存中…' : c.phase === 'starting' ? '准备中…' : '结束录制'
    if (buttons.stop.textContent !== stopText) buttons.stop.textContent = stopText
  }

  async function call(name, ...args) {
    if (pending) return
    pending = true
    render(ctx.state)
    try { await ctx.call('capture.' + name, ...args) }
    catch (error) { ctx.toast(error.message || '本机录制操作失败。', 'error') }
    finally { pending = false; render(ctx.state) }
  }

  buttons.connect.onclick = () => ctx.go('settings')
  buttons.sensors.onclick = () => call('start', false)
  buttons.cameras.onclick = () => ctx.go('cameras')
  buttons.video.onclick = () => call('start', true)
  buttons.stop.onclick = () => call('stop')
  buttons.dismiss.onclick = () => call('dismiss')
  buttons.library.onclick = () => ctx.go('library', ctx.state.capture?.savedId)
  const cancel = ctx.subscribe(render)
  const timer = setInterval(updateTime, 100)
  return () => {
    disposed = true
    cancel()
    clearInterval(timer)
    root.replaceChildren()
  }
}
