// PC2 does a half-size JPEG IDCT, then samples floor(i * half / size).
// Inverting that nonuniform grid is required for parity with the Mac preview.
function previewPixel(source, half, size) {
  const r = (source - .5) / 2;
  if (r <= 0) return 0;
  if (r >= Math.floor((size - 1) * half / size)) return size - 1;
  const i = Math.floor(((Math.floor(r) + 1) * size - 1) / half);
  const lo = Math.floor(i * half / size);
  return i + (r - lo) / (Math.floor((i + 1) * half / size) - lo);
}

function mapPixels({ K, D, P }, w, h) {
  const preview = w === 848 && h === 480;
  if (!preview && !(w === 1920 && h === 1080)) throw Error('校正仅支持 848 × 480 预览和 1920 × 1080 原图。');
  const matrix = m => Array.isArray(m) && m.length === 3 &&
    m.every(row => Array.isArray(row) && row.length === 3 && row.every(Number.isFinite)) &&
    m[0][0] > 0 && m[1][1] > 0;
  if (!matrix(K) || !matrix(P) || !Array.isArray(D) || D.length !== 4 || !D.every(Number.isFinite))
    throw Error('缺少有效的鱼眼内参和校正投影。');
  const coordinates = new Float32Array(w * h * 2);
  let p = 0;
  for (let row = 0; row < h; ++row) {
    const y = ((row + .5) * 1080 / h - .5 - P[1][2]) / P[1][1];
    for (let col = 0; col < w; ++col) {
      const x = ((col + .5) * 1920 / w - .5 - P[0][2]) / P[0][0];
      const r = Math.sqrt(x*x + y*y), theta = Math.atan(r), z = theta*theta;
      const scale = r === 0 ? 1 : theta / r * (1 + z*(D[0] + z*(D[1] + z*(D[2] + z*D[3]))));
      const u = K[0][0] * x * scale + K[0][2], v = K[1][1] * y * scale + K[1][2];
      if (!(u >= 0 && u <= 1919 && v >= 0 && v <= 1079)) throw Error('校正坐标超出传感器范围，请检查内参。');
      coordinates[p++] = Math.round((preview ? previewPixel(u, 960, w) : u) * 256) / 256;
      coordinates[p++] = Math.round((preview ? previewPixel(v, 540, h) : v) * 256) / 256;
    }
  }
  return coordinates;
}

// Software fallback for PCs with disabled graphics acceleration or an existing 2D canvas.
function software(canvas) {
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  if (!ctx) throw Error('无法初始化相机画布。');
  let source, target;
  return {
    draw(frame, map) {
      if (!map) { ctx.drawImage(frame, 0, 0); return; }
      const w = canvas.width, h = canvas.height, stride = w * 4;
      if (!source || source.canvas.width !== w || source.canvas.height !== h) {
        source = new OffscreenCanvas(w, h).getContext('2d', { willReadFrequently: true });
        target = ctx.createImageData(w, h);
      }
      source.drawImage(frame, 0, 0);
      const src = source.getImageData(0, 0, w, h).data, dst = target.data;
      for (let i = 0, t = 0; i < map.length; i += 2, t += 4) {
        const x = Math.min(map[i] | 0, w - 2), y = Math.min(map[i+1] | 0, h - 2);
        const dx = map[i] - x, dy = map[i+1] - y;
        for (let c = 0; c < 3; ++c) {
          const s = y * stride + x * 4 + c;
          const a = src[s] * (1-dx) + src[s+4] * dx;
          const b = src[s+stride] * (1-dx) + src[s+stride+4] * dx;
          dst[t+c] = Math.round(a * (1-dy) + b * dy);
        }
        dst[t+3] = 255;
      }
      ctx.putImageData(target, 0, 0);
    },
    dispose() { source = target = null; }
  };
}

// Upload the inverse map only when optics or resolution changes. Keep the JPEG on
// the GPU during filtering, so 60 fps preview doesn't block robot controls.
function hardware(gl) {
  const program = gl.createProgram();
  function stage(type, source) {
    const shader = gl.createShader(type);
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  stage(gl.VERTEX_SHADER, `#version 300 es
    void main() {
      vec2 xy = vec2(gl_VertexID == 1 ? 3. : -1., gl_VertexID == 2 ? 3. : -1.);
      gl_Position = vec4(xy, 0., 1.);
    }`);
  stage(gl.FRAGMENT_SHADER, `#version 300 es
    precision highp float;
    uniform highp sampler2D frame;
    uniform highp sampler2D lookup;
    uniform bool rectify;
    out vec4 color;
    void main() {
      vec2 size = vec2(textureSize(frame, 0));
      vec2 pos = vec2(gl_FragCoord.x, size.y - gl_FragCoord.y);
      if (rectify) pos = texelFetch(lookup, ivec2(pos), 0).rg + 0.5;
      color = texture(frame, pos / size);
    }`);
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    throw Error('显卡无法初始化相机校正。');
  }
  gl.useProgram(program);
  function texture(name, unit, filter) {
    const tex = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0 + unit);
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.uniform1i(gl.getUniformLocation(program, name), unit);
    return tex;
  }
  const input = texture('frame', 0, gl.LINEAR);
  const table = texture('lookup', 1, gl.NEAREST);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG32F, 1, 1, 0, gl.RG, gl.FLOAT, null);
  const rectify = gl.getUniformLocation(program, 'rectify');
  return {
    draw(frame, map, update) {
      const { width, height } = frame;
      gl.viewport(0, 0, width, height);
      if (update && map) {
        gl.activeTexture(gl.TEXTURE1);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG32F, width, height, 0, gl.RG, gl.FLOAT, map);
      }
      gl.uniform1i(rectify, map ? 1 : 0);
      gl.activeTexture(gl.TEXTURE0);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, frame);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
      // getError() synchronizes the GPU. Check when allocating textures, not on
      // every new image on a stable feed.
      if (gl.isContextLost() || (update && gl.getError() !== gl.NO_ERROR))
        throw Error('相机绘制中断，请重新打开预览。');
    },
    dispose() {
      gl.deleteTexture(input);
      gl.deleteTexture(table);
      gl.deleteProgram(program);
    }
  };
}

// Only an explicit null requests raw playback. A missing calibration must
// never silently substitute a raw frame in a preview labelled as corrected.
export function createRectifier(canvas) {
  const gl = canvas.getContext('webgl2', { antialias: false, alpha: false, depth: false });
  const renderer = gl ? hardware(gl) : software(canvas);
  let key, map;
  return {
    draw(frame, optics) {
      const w = frame.width, h = frame.height;
      if (optics !== null && !optics) throw Error('相机未标定。');
      const next = JSON.stringify([w, h, optics]);
      const update = next !== key;
      if (update) {
        key = null;
        map = optics === null ? null : mapPixels(optics, w, h);
        if (canvas.width !== w) canvas.width = w;
        if (canvas.height !== h) canvas.height = h;
      }
      renderer.draw(frame, map, update);
      key = next;
    },
    dispose() { map = key = null; renderer.dispose(); }
  };
}
