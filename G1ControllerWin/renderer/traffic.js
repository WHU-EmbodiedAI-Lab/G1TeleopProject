const links = {
  windows: {
    name: 'Windows',
    icon: '<rect x="4" y="4" width="16" height="12" rx="2"/><path d="M2 19h20"/>',
    channels: { supervision: '状态与急停', front: '头部广角', left: '左手腕', right: '右手腕' },
    note: '状态与急停统计 HTTP 请求和响应。三路相机分别统计收到的图像和发出的确认消息。上述数据均不含 SSH、TLS 和 WebSocket 封装。'
  },
  vision: {
    name: 'Vision Pro',
    icon: '<path d="M7 6h10a5 5 0 0 1 5 5v4a3 3 0 0 1-3 3h-3c-2 0-2-3-4-3s-2 3-4 3H5a3 3 0 0 1-3-3v-4a5 5 0 0 1 5-5z"/>',
    channels: { tracking: '姿态追踪', video: '前向广角' },
    note: 'PC2 按已配置的头显地址，每秒采样追踪和图传的 TCP 字节数。统计包含 TLS，不含启动器轮询，短连接和尾包可能漏计。'
  },
  api: {
    name: 'VLA / API',
    icon: '<path d="m7 7-5 5 5 5m10-10 5 5-5 5M14 4l-4 16"/>',
    channels: { api: '接口请求与回复' },
    note: '汇总所有已认证 API 客户端的 HTTP 请求和响应，包含报头与正文。PC2 需要支持流量上报，每次连接或服务重启后的首个读数用作基线。'
  }
};

const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB'];
function formatBytes(value) {
  if (!Number.isFinite(value)) return '—';
  let unit = 0;
  while (value >= 1000 && unit < units.length - 1) {
    value /= 1000;
    unit++;
  }
  const digits = unit === 0 || value >= 100 ? 0 : value >= 10 ? 1 : 2;
  return value.toFixed(digits) + ' ' + units[unit];
}

export function formatRate(value) {
  return Number.isFinite(value) ? formatBytes(value) + '/s' : '—';
}

const columns = ['发往 G1', '来自 G1', '累计发往', '累计来自', '合计'];
function labels(first) {
  return `<div class="traffic-grid traffic-labels muted small">
    <span>${first}</span>${columns.map(label => `<span>${label}</span>`).join('')}
  </div>`;
}

const fields = '<span>—</span>'.repeat(columns.length);
function updateRow(row, flow) {
  const { rate, total } = flow || {};
  const values = [formatRate(rate?.toG1), formatRate(rate?.fromG1),
    formatBytes(total?.toG1), formatBytes(total?.fromG1), formatBytes(total?.sum)];
  row.classList.toggle('traffic-fresh', Boolean(rate));
  values.forEach((text, i) => { row.children[i + 1].textContent = text; });
  const summary = columns.map((label, i) => label + ' ' + values[i]).join('，');
  row.setAttribute('aria-label', row.firstElementChild.textContent.trim() + '，' + summary);
}

function graphMarkup() {
  const xs = [-59, -45, -30, -15, 0];
  return `<div class="traffic-chart">
    <div class="traffic-empty muted">暂无数据</div>
    <div class="traffic-plot" hidden role="img">
      ${xs.map(t => `<span class="traffic-x" style="left:${(t + 59) / 59 * 100}%">${t ? t + ' 秒' : '现在'}</span>`).join('')}
      ${[0, 50, 100].map(y => `<span class="traffic-y" style="top:${y}%"></span>`).join('')}
      <svg viewBox="0 0 590 100" preserveAspectRatio="none" aria-hidden="true">
        <path d="M0 0H590 M0 50H590 M0 100H590 M0 0V100 M140 0V100 M290 0V100 M440 0V100 M590 0V100"/>
        <polyline class="traffic-up"/><polyline class="traffic-down"/>
      </svg>
    </div>
  </div>`;
}

function draw(chart, flow, name) {
  const empty = chart.querySelector('.traffic-empty');
  const plot = chart.querySelector('.traffic-plot');
  const history = flow?.history || [];
  const peak = history.reduce((value, [up, down]) => Math.max(value, up, down), 0);
  empty.hidden = peak > 0;
  plot.hidden = !peak;
  if (!peak) {
    empty.textContent = flow?.total ? '近期无传输记录' : '暂无数据';
    return;
  }
  const step = 10 ** Math.floor(Math.log10(peak));
  const max = Math.max(2, Math.ceil(peak / step) * step);
  plot.querySelectorAll('.traffic-y').forEach((node, i) => {
    node.textContent = formatRate(Math.round(max * (2 - i) / 2));
  });
  plot.querySelectorAll('polyline').forEach((node, i) => {
    const points = history.map((sample, x) => `${x * 10},${(100 - sample[i] / max * 100).toFixed(3)}`);
    node.setAttribute('points', points.join(' '));
  });
  plot.setAttribute('aria-label', `${name} 与 G1 最近 60 秒双向速率，单向峰值 ${formatRate(peak)}`);
}

export function mount(root, ctx) {
  let selected = 'windows';
  let last;
  root.innerHTML = `<div class="stack traffic-panel">
    <div class="row muted small">
      <span class="traffic-since grow"></span><span>每秒刷新</span>
      <button type="button" class="traffic-clear" disabled>清零…</button>
    </div>
    <div class="card traffic-scroll">
      ${labels('设备链路')}
      ${Object.entries(links).map(([key, link]) => `
        <button type="button" class="traffic-grid traffic-peer" data-link="${key}"
                title="查看 ${link.name} 的通道与趋势">
          <span><svg width="20" height="20" viewBox="0 0 24 24" aria-hidden="true">${link.icon}</svg>
          ${link.name} ↔ G1</span>${fields}
        </button>`).join('')}
    </div>
    <div class="card">
      <div class="row">
        <strong class="traffic-title"></strong><span class="muted small grow">最近 60 秒</span>
        <span class="traffic-up">↗ 发往 G1</span><span class="traffic-down">↙ 来自 G1</span>
      </div>
      ${graphMarkup()}
      <div class="traffic-scroll">
        ${labels('通道')}
        <div class="traffic-channels"></div>
      </div>
    </div>
    <div class="muted small traffic-notes">
      <div class="traffic-note"></div>
      <div>速率取最近两个完整秒的平均值，1 MB 为 1,000,000 字节。缺少新读数时显示「—」。累计值保留至清零或退出应用。</div>
    </div>
  </div>`;

  const clear = root.querySelector('.traffic-clear');
  const peers = root.querySelectorAll('.traffic-peer');
  const channels = root.querySelector('.traffic-channels');
  const chart = root.querySelector('.traffic-chart');

  function update(sample) {
    last = sample;
    clear.disabled = !Object.keys(links).some(key => sample?.[key]?.total);
    root.querySelector('.traffic-since').textContent = Number.isFinite(sample?.since)
      ? '本机统计始于 ' + new Date(sample.since).toLocaleString('zh-CN', { hour12: false }) : '';
    peers.forEach(node => updateRow(node, sample?.[node.dataset.link]));
    for (const row of channels.children) updateRow(row, sample?.channels?.[row.dataset.channel]);
    draw(chart, sample?.[selected], links[selected].name);
  }

  function select(key) {
    selected = key;
    const link = links[key];
    peers.forEach(node => node.setAttribute('aria-pressed', String(node.dataset.link === selected)));
    root.querySelector('.traffic-title').textContent = link.name + ' ↔ G1';
    root.querySelector('.traffic-note').textContent = link.note;
    channels.innerHTML = Object.entries(link.channels).map(([id, name]) =>
      `<div class="traffic-grid traffic-channel" role="group" data-channel="${id}"><span>${name}</span>${fields}</div>`).join('');
    update(ctx.state.traffic);
  }

  peers.forEach(node => { node.onclick = () => select(node.dataset.link); });
  clear.onclick = async () => {
    if (await ctx.confirm('清零本机统计？', '清除本次累计值和速率曲线。连接、机器人状态与录制文件不受影响。', '清零')) {
      try { await ctx.call('traffic.clear'); }
      catch (error) { ctx.toast(error.message, 'error'); }
    }
  };
  select(selected);
  return ctx.subscribe(({ traffic }) => {
    if (traffic?.since !== last?.since || traffic?.tick !== last?.tick) update(traffic);
  });
}
