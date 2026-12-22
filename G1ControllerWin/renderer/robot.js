import * as THREE from '../vendor/three.module.js'

// G1 SDK order. This pose is only drawn while there is no 29-axis feedback.
const referencePose = [
  -0.12, 0, 0, 0.25, -0.12, 0, -0.12, 0, 0, 0.25, -0.12, 0, 0, 0, 0,
  0.07, 0.21, 0, 1.14, 0, 0, 0, 0.07, -0.21, 0, 1.14, 0, 0, 0
]
const legs = ['髋俯仰', '髋侧摆', '髋旋转', '膝关节', '踝俯仰', '踝侧摆']
const arms = ['肩俯仰', '肩侧摆', '肩旋转', '肘关节', '腕滚转', '腕俯仰', '腕偏航']
const groups = [
  ['左臂', '双臂', 15, arms], ['右臂', '双臂', 22, arms],
  ['腰部', '腰部', 12, ['腰偏航', '腰滚转', '腰俯仰']],
  ['左腿', '双腿', 0, legs], ['右腿', '双腿', 6, legs]
]
const clamp = (value, min, max) => Math.max(min, Math.min(value, max))
const degrees = x => (x * 180 / Math.PI).toFixed(1) + '°'
const valid = (v, n) => Array.isArray(v) && v.length === n && v.every(Number.isFinite)
const feedback = state => state.connected && state.status?.ready ? state.status : null
const joints = s => valid(s?.joints, 29) ? s.joints : null

function selectButtons(container, choices, change, signal) {
  const buttons = choices.map(label => {
    const button = document.createElement('button')
    button.type = 'button'
    button.textContent = label
    button.addEventListener('click', () => {
      select(label)
      change(label)
    }, { signal })
    container.append(button)
    return button
  })
  function select(label) {
    buttons.forEach((button, i) => {
      const active = choices[i] === label
      button.classList.toggle('active', active)
      button.setAttribute('aria-pressed', String(active))
    })
  }
  select(choices[0])
}

async function loadParts(signal) {
  const response = await fetch('./Model/g1.json', { signal })
  if (!response.ok) throw new Error('无法读取 G1 关节模型')
  const parts = await response.json()
  const axes = parts.filter(p => p.index != null).sort((a, b) => a.index - b.index)
  if (axes.length !== 29 || axes.some((p, i) => i !== p.index || !valid(p.axis, 3) ||
      !valid(p.limits, 2) || p.limits[0] >= p.limits[1])) throw new Error('G1 关节模型不完整')
  return { parts, axes }
}

async function loadGeometry(signal) {
  const response = await fetch('./Model/g1.bin', { signal })
  if (!response.ok) throw new Error('无法读取 G1 三维模型')
  return response.arrayBuffer()
}

function geometry({ offset, vertices, triangles }, data) {
  // Shared with the SceneKit renderer: interleaved Float32 positions and normals,
  // followed by UInt16 triangle indices. Offsets in the manifest are in bytes.
  const g = new THREE.BufferGeometry()
  const buffer = new THREE.InterleavedBuffer(new Float32Array(data, offset, vertices * 6), 6)
  g.setAttribute('position', new THREE.InterleavedBufferAttribute(buffer, 3, 0))
  g.setAttribute('normal', new THREE.InterleavedBufferAttribute(buffer, 3, 3))
  g.setIndex(new THREE.BufferAttribute(new Uint16Array(data, offset + vertices * 24, triangles * 3), 1))
  return g
}

// Nominal BrainCo motor travel in manual_joints.hpp. The distal links are
// coupled by the mimic joints in brainco_{left,right}.urdf, never measured.
function fingerDrive(name) {
  const match = /^(left|right)_(thumb|index|middle|ring|pinky)_(metacarpal|proximal|distal)_link$/i.exec(name)
  if (!match) return null
  const [, side, finger, segment] = match
  let motor, span
  if (finger === 'thumb') {
    motor = segment === 'metacarpal' ? 0 : 1
    span = motor === 0 ? 1.52 : 1.05
  } else {
    motor = ['index', 'middle', 'ring', 'pinky'].indexOf(finger) + 2
    span = 1.47 * (segment === 'distal' ? 1.155 : 1)
  }
  return { key: 'hand_' + side, motor, span }
}

function createScene(scene, parts, data) {
  const frame = new THREE.Group()
  scene.add(frame, new THREE.AmbientLight(0xe0edff, 1.2))
  for (const [color, intensity, x, y, z] of [
    [0xffffff, 2.4, 3, 3, 6], [0xb7dcff, 1.9, -2, -2, 1], [0xd0e5ff, 1.1, 2, -4, 0.5]
  ]) {
    const light = new THREE.DirectionalLight(color, intensity)
    light.position.set(x, y, z)
    scene.add(light)
  }

  const paint = (color, shininess) => new THREE.MeshPhongMaterial({
    color, shininess, specular: 0x636c7c, side: THREE.DoubleSide
  })
  const porcelain = paint(0xc2ccdb, 64), graphite = paint(0x161c29, 88), hand = paint(0x5e6e82, 50)
  const links = new Map(), drives = []
  for (const part of parts) {
    const base = new THREE.Group()
    if (part.xyz) base.position.fromArray(part.xyz)
    if (part.rpy) base.rotation.set(...part.rpy, 'ZYX')
    const finger = fingerDrive(part.name)
    const isHand = finger || part.name.includes('_base_')
    const material = part.dark ? graphite : isHand ? hand : porcelain
    const node = part.vertices ? new THREE.Mesh(geometry(part, data), material) : new THREE.Group()
    node.name = part.name
    base.add(node)
    links.set(part.name, node)
    if (part.index != null || finger) {
      drives.push({ node, axis: new THREE.Vector3(...part.axis).normalize(), index: part.index, finger })
    }
  }
  for (const { name, parent } of parts) {
    const anchor = parent ? links.get(parent) : frame
    anchor.add(links.get(name).parent)
  }
  // Display-only shrouds and sensor strip omitted by the source URDF.
  const sphere = new THREE.SphereGeometry(1, 32, 24)
  function shell(name, center, size, material) {
    const mesh = new THREE.Mesh(sphere, material)
    mesh.position.fromArray(center)
    mesh.scale.fromArray(size)
    links.get(name).add(mesh)
  }
  shell('head_link', [0.007, 0, 0.443], [0.059, 0.048, 0.068], graphite)
  shell('head_link', [0.065, 0, 0.449], [0.002, 0.015, 0.002], new THREE.MeshBasicMaterial({ color: 0x57c4ff }))
  shell('waist_yaw_link', [0, 0, 0.032], [0.054, 0.064, 0.054], graphite)
  const floor = new THREE.Group()
  floor.position.z = -0.788
  scene.add(floor)
  const ring = new THREE.MeshBasicMaterial({ color: 0x5291e0, transparent: true, opacity: 0.4, depthWrite: false })
  for (const r of [0.215, 0.338, 0.478]) floor.add(new THREE.Mesh(new THREE.TorusGeometry(r, 0.0012, 6, 160), ring))
  const canvas = document.createElement('canvas')
  canvas.width = canvas.height = 128
  const c = canvas.getContext('2d')
  const shadow = c.createRadialGradient(64, 64, 0, 64, 64, 64)
  shadow.addColorStop(0, 'rgba(13,36,76,0.4)')
  shadow.addColorStop(1, 'rgba(13,36,76,0)')
  c.fillStyle = shadow
  c.fillRect(0, 0, 128, 128)
  const texture = new THREE.CanvasTexture(canvas)
  texture.colorSpace = THREE.SRGBColorSpace
  floor.add(new THREE.Mesh(new THREE.PlaneGeometry(0.55, 0.66),
    new THREE.MeshBasicMaterial({ map: texture, transparent: true, depthWrite: false })))

  return status => {
    const positions = joints(status) ?? referencePose
    const rpy = valid(status?.rpy, 3) ? status.rpy : [0, 0, 0]
    frame.rotation.set(...rpy, 'ZYX')
    for (const { node, axis, index, finger } of drives) {
      let angle = positions[index]
      if (finger) {
        const values = status?.[finger.key]
        angle = valid(values, 6) ? clamp(values[finger.motor], 0, 1) * finger.span : 0
      }
      node.quaternion.setFromAxisAngle(axis, angle)
    }
  }
}

function cameraControls(panel, camera, redraw, signal) {
  const canvas = panel.querySelector('canvas')
  const pointers = new Map()
  let upper = false, azimuth, tilt, scale
  camera.up.set(0, 0, 1)
  function aim() {
    const z = upper ? 0.186 : -0.095
    const aspect = canvas.clientWidth / Math.max(1, canvas.clientHeight)
    const height = scale * Math.max(1, 0.7 / Math.max(0.1, aspect))
    camera.left = -height * aspect
    camera.right = height * aspect
    camera.top = height
    camera.bottom = -height
    camera.position.set(4 * Math.cos(azimuth) * Math.cos(tilt),
      4 * Math.sin(azimuth) * Math.cos(tilt), z + 4 * Math.sin(tilt))
    camera.lookAt(0, 0, z)
    camera.updateProjectionMatrix()
    redraw()
  }
  function reset() {
    azimuth = -0.4
    tilt = 0.1
    scale = upper ? 0.51 : 0.825
    aim()
  }
  function orbit(dx, dy) {
    azimuth -= dx * 0.008
    tilt = clamp(tilt + dy * 0.008, -0.7, 1.1)
    aim()
  }
  function zoom(ratio) {
    scale = clamp(scale * ratio, 0.34, 2.7)
    aim()
  }
  selectButtons(panel.querySelector('.g1-pose-focus'), ['全身', '上半身'], label => {
    upper = label === '上半身'
    reset()
  }, signal)
  panel.querySelector('.g1-pose-reset').addEventListener('click', reset, { signal })
  canvas.addEventListener('dblclick', reset, { signal })
  canvas.addEventListener('pointerdown', e => {
    if (e.button !== 0 || pointers.size >= 2) return
    canvas.setPointerCapture(e.pointerId)
    pointers.set(e.pointerId, e)
  }, { signal })
  for (const event of ['pointerup', 'pointercancel', 'lostpointercapture']) {
    canvas.addEventListener(event, e => pointers.delete(e.pointerId), { signal })
  }
  canvas.addEventListener('pointermove', e => {
    const old = pointers.get(e.pointerId)
    if (!old) return
    pointers.set(e.pointerId, e)
    if (pointers.size === 1) return orbit(e.clientX - old.clientX, e.clientY - old.clientY)
    const other = [...pointers.values()].find(p => p.pointerId !== e.pointerId)
    const distance = p => Math.max(1, Math.hypot(p.clientX - other.clientX, p.clientY - other.clientY))
    zoom(distance(old) / distance(e))
  }, { signal })
  canvas.addEventListener('wheel', e => {
    e.preventDefault()
    const delta = e.deltaY * (e.deltaMode ? 16 : 1)
    if (e.ctrlKey || e.deltaMode || (!e.deltaX && Math.abs(e.deltaY) >= 48)) {
      zoom(Math.exp(delta * (e.ctrlKey ? 0.01 : 0.0015)))
    } else {
      orbit(e.deltaX, e.deltaY)
    }
  }, { passive: false, signal })
  canvas.addEventListener('keydown', e => {
    if (e.ctrlKey || e.altKey || e.metaKey) return
    switch (e.key) {
      case 'ArrowLeft': orbit(-16, 0); break
      case 'ArrowRight': orbit(16, 0); break
      case 'ArrowUp': orbit(0, -16); break
      case 'ArrowDown': orbit(0, 16); break
      case '+': case '=': zoom(0.9); break
      case '-': zoom(1 / 0.9); break
      case 'Home': reset(); break
      default: return
    }
    e.preventDefault()
  }, { signal })
  reset()
  return aim
}

export function mountRobot(root, ctx) {
  const panel = document.createElement('section')
  panel.className = 'card g1-pose'
  panel.innerHTML = `
    <header class="row">
      <div class="grow"><strong>Unitree G1</strong><div class="g1-pose-status small muted"></div></div>
      <button class="g1-pose-reset" type="button" aria-label="复位视角" title="复位视角">
        <svg width="17" height="17" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-linecap="round" stroke-width="1.8" aria-hidden="true">
          <path d="M8 3H5a2 2 0 0 0-2 2v3m13-5h3a2 2 0 0 1 2 2v3M3 16v3a2 2 0 0 0 2 2h3m8 0h3a2 2 0 0 0 2-2v-3"/>
          <circle cx="12" cy="12" r="4"/>
        </svg>
      </button>
    </header>
    <div class="g1-pose-view">
      <canvas tabindex="0" aria-label="G1 三维姿态，拖动或方向键旋转，加减键缩放，Home 复位视角"></canvas>
      <div class="g1-pose-message muted" role="status">正在加载三维模型…</div>
    </div>
    <div class="small muted">拖动或双指滑动旋转 · 滚轮或捏合缩放</div>
    <div class="segmented g1-pose-focus" role="group" aria-label="视角"></div>
    <div class="g1-rpy">
      <div><span>横滚</span><strong>—</strong></div>
      <div><span>俯仰</span><strong>—</strong></div>
      <div><span>偏航</span><strong>—</strong></div>
    </div>`
  root.replaceChildren(panel)
  const canvas = panel.querySelector('canvas')
  const viewport = panel.querySelector('.g1-pose-view')
  const message = panel.querySelector('.g1-pose-message')
  const title = panel.querySelector('.g1-pose-status')
  const readings = panel.querySelectorAll('.g1-rpy strong')
  const controller = new AbortController()
  const { signal } = controller
  const scene = new THREE.Scene()
  const camera = new THREE.OrthographicCamera(-1, 1, 1, -1, 0.1, 30)
  let renderer, pose, frame, status
  function redraw() {
    if (!renderer || frame || signal.aborted) return
    frame = requestAnimationFrame(() => {
      frame = null
      if (!canvas.clientWidth || !canvas.clientHeight) return
      pose(status)
      renderer.render(scene, camera)
    })
  }
  const aim = cameraControls(panel, camera, redraw, signal)
  function resize() {
    if (!renderer || !canvas.clientWidth || !canvas.clientHeight) return
    renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2))
    renderer.setSize(canvas.clientWidth, canvas.clientHeight, false)
    aim()
  }
  const observer = new ResizeObserver(resize)
  observer.observe(viewport)
  const unsubscribe = ctx.subscribe(state => {
    const next = feedback(state)
    if (next === status) return
    status = next
    const label = !joints(next) ? '参考模型 · 无实时姿态' :
      next.simulation ? '模拟姿态 · 29 轴' : '实测姿态 · 29 轴'
    if (label !== title.textContent) title.textContent = label
    readings.forEach((el, i) => {
      const value = valid(next?.rpy, 3) ? degrees(next.rpy[i]) : '—'
      if (value !== el.textContent) el.textContent = value
    })
    redraw()
  })
  Promise.all([loadParts(signal), loadGeometry(signal)]).then(([{ parts }, data]) => {
    if (signal.aborted) return
    pose = createScene(scene, parts, data)
    renderer = new THREE.WebGLRenderer({ canvas, alpha: true, antialias: true })
    canvas.addEventListener('webglcontextlost', () => {
      message.textContent = '三维视图暂不可用，正在等待图形设备恢复'
      message.hidden = false
    }, { signal })
    canvas.addEventListener('webglcontextrestored', () => {
      message.hidden = true
      resize()
    }, { signal })
    resize()
    message.hidden = true
  }).catch(error => {
    if (signal.aborted) return
    message.textContent = '三维视图不可用，请检查模型文件及 WebGL 2 支持'
    ctx.log('加载三维视图失败 · ' + error.message, 'error')
  })

  return () => {
    controller.abort()
    unsubscribe()
    observer.disconnect()
    cancelAnimationFrame(frame)
    const resources = new Set()
    scene.traverse(node => {
      if (node.geometry) resources.add(node.geometry)
      if (node.material) resources.add(node.material)
      if (node.material?.map) resources.add(node.material.map)
    })
    resources.forEach(resource => resource.dispose())
    renderer?.dispose()
    renderer?.forceContextLoss()
    panel.remove()
  }
}

export function mountJoints(root, ctx) {
  const controller = new AbortController()
  const { signal } = controller
  const panel = document.createElement('div')
  panel.className = 'stack g1-joints'
  panel.innerHTML = `
    <div class="row">
      <div class="segmented g1-joints-filter" role="group" aria-label="部位"></div>
      <span class="grow"></span>
      <span class="g1-joints-state muted"></span>
      <div class="segmented g1-joints-unit" role="group" aria-label="角度单位"></div>
    </div>
    <div class="row small muted">
      <span class="grow g1-joints-note">SDK 关节序号 0–28 · 刻度为模型行程，橙色表示超出行程</span>
      <button class="ghost" type="button">查看灵巧手</button>
    </div>
    <div class="g1-joints-list"></div>`
  root.replaceChildren(panel)
  const list = panel.querySelector('.g1-joints-list')
  const stateLabel = panel.querySelector('.g1-joints-state')
  const rows = []
  let axes, radians = false, status
  panel.querySelector('.ghost').addEventListener('click', () => ctx.go('hands'), { signal })
  for (const [title, group, first, names] of groups) {
    const section = document.createElement('section')
    section.className = 'card g1-joints-section'
    section.dataset.group = group
    const heading = document.createElement('strong')
    heading.textContent = title
    section.append(heading)
    names.forEach((name, offset) => {
      const index = first + offset
      const row = document.createElement('div')
      row.className = 'g1-joint-row'
      row.innerHTML = `
        <span class="mono muted"></span><span></span><span class="muted"></span>
        <span class="g1-joint-track" aria-hidden="true"><i></i></span>
        <span class="muted"></span><b>—</b>`
      const [id, label, low, track, high, value] = row.children
      id.textContent = String(index).padStart(2, '0')
      label.textContent = name
      rows.push({ row, index, low, high, track, value })
      section.append(row)
    })
    list.append(section)
  }

  function format(v) {
    return radians ? v.toFixed(3) : degrees(v)
  }
  function update(refreshLimits = false) {
    const q = joints(status)
    stateLabel.textContent = !q ? '暂无关节反馈' : status.simulation ? '模拟关节数据' : '实测关节角'
    for (const { row, index, low, high, track, value } of rows) {
      const current = q?.[index]
      const text = q ? format(current) : '—'
      if (text !== value.textContent) value.textContent = text
      if (!axes) continue
      const [min, max] = axes[index].limits
      if (refreshLimits) {
        low.textContent = format(min)
        high.textContent = format(max)
        track.style.setProperty('--zero', (-min / (max - min) * 100) + '%')
      }
      const outside = !!q && (current < min || current > max)
      row.classList.toggle('g1-outside', outside)
      track.classList.toggle('g1-missing', !q)
      if (q) track.firstElementChild.style.width = (clamp((current - min) / (max - min), 0, 1) * 100) + '%'
    }
  }
  selectButtons(panel.querySelector('.g1-joints-filter'), ['全部', '双臂', '腰部', '双腿'], choice => {
    for (const section of list.children) section.hidden = choice !== '全部' && section.dataset.group !== choice
  }, signal)
  selectButtons(panel.querySelector('.g1-joints-unit'), ['度', '弧度'], choice => {
    radians = choice === '弧度'
    update(true)
  }, signal)
  const unsubscribe = ctx.subscribe(state => {
    const next = feedback(state)
    if (next === status) return
    status = next
    update()
  })
  loadParts(signal).then(model => {
    if (signal.aborted) return
    axes = model.axes
    update(true)
  }).catch(() => {
    if (signal.aborted) return
    panel.querySelector('.g1-joints-note').textContent = '无法读取 G1 模型行程，仅显示关节角'
    panel.classList.add('g1-no-limits')
  })
  return () => {
    controller.abort()
    unsubscribe()
    panel.remove()
  }
}
