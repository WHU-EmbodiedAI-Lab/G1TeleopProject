// Build the same portable x64 layout on macOS and Windows. No install scripts
// or host-native add-ons are copied into the Windows distribution.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { execFileSync } = require('node:child_process');
const { version, devDependencies } = require('../package.json');
const project = path.resolve(__dirname, '..');
const dist = path.join(project, 'dist');
const cache = path.join(dist, 'cache');
const name = 'G1ControllerWin';
const archive = name + '-' + version + '-win32-x64.zip';
const tools = process.platform === 'win32'
  ? path.join(process.env.SystemRoot, 'System32') : '/usr/bin';

function run(program, args, cwd) {
  execFileSync(program, args, {
    cwd, stdio: 'inherit', windowsHide: true, env: { ...process.env, COPYFILE_DISABLE: '1' }
  });
}

function systemTool(name) {
  return path.join(tools, name + (process.platform === 'win32' ? '.exe' : ''));
}

async function digest(file) {
  const hash = crypto.createHash('sha256');
  for await (const chunk of fs.createReadStream(file)) hash.update(chunk);
  return hash.digest('hex');
}

async function runtime(work) {
  const electron = require('electron/package.json').version;
  if (devDependencies.electron !== electron) throw Error('Electron 版本不匹配，请先运行 npm ci。');
  const asset = 'electron-v' + electron + '-win32-x64.zip';
  const expected = require('electron/checksums.json')[asset];
  if (!/^[a-f0-9]{64}$/.test(expected)) throw Error('找不到 Electron 的 SHA-256 校验值。');
  const cached = path.join(cache, asset);
  if (fs.existsSync(cached) && await digest(cached) === expected) return cached;
  const temp = path.join(work, asset);
  run(systemTool('curl'), ['--disable', '--fail', '--location', '--retry', '3',
    '--proto', '=https', '--proto-redir', '=https', '--output', temp,
    'https://github.com/electron/electron/releases/download/v' + electron + '/' + asset], work);
  if (await digest(temp) !== expected) throw Error('Electron Windows x64 运行时校验失败。');
  fs.renameSync(temp, cached);
  return cached;
}

function copy(source, destination) {
  if (!fs.lstatSync(source).isFile()) throw Error('需要常规文件 ' + source);
  fs.mkdirSync(path.dirname(destination), { recursive: true });
  fs.copyFileSync(source, destination);
}

function sources(dir, pattern, destination) {
  for (const file of fs.readdirSync(path.join(project, dir))) {
    if (pattern.test(file)) copy(path.join(project, dir, file), path.join(destination, file));
  }
}

function dependencies(app) {
  for (const file of ['package.json', 'package-lock.json']) {
    copy(path.join(project, file), path.join(app, file));
  }
  run(process.execPath, [process.env.npm_execpath, 'ci', '--os=win32', '--cpu=x64', '--omit=dev', '--omit=optional',
    '--ignore-scripts', '--no-audit', '--no-fund', '--prefer-offline'], app);
  fs.unlinkSync(path.join(app, 'package-lock.json'));
  // Keep the licenses. Drop SSH test keys, demo code and unused Three.js assets.
  for (const entry of ['.package-lock.json', 'ssh2/test', 'ssh2/examples', 'three/examples', 'three/src']) {
    fs.rmSync(path.join(app, 'node_modules', entry), { recursive: true, force: true });
  }
}

function resources(root) {
  const app = path.join(root, 'app');
  dependencies(app);
  for (const file of ['icon.png', 'index.html']) copy(path.join(project, file), path.join(app, file));
  sources('main', /^(?:[\w-]+\.cjs|tunnel\.py)$/, path.join(app, 'main'));
  sources('renderer', /^[\w-]+\.(?:js|css)$/, path.join(app, 'renderer'));
  sources('inference', /^(?:[\w-]+\.py|requirements[\w-]*\.txt|README\.md)$/, path.join(root, 'inference'));
  copy(path.resolve(project, '../robot_cpp/config/n17_stats.json'), path.join(root, 'inference/n17_stats.json'));
  const model = path.resolve(project, '../G1Controller/Sources/G1Controller/Model');
  for (const file of ['g1.bin', 'g1.json', 'UNITREE_LICENSE.txt',
    'FrontCamera/front-1920x1080.json', 'FrontCamera/left-1920x1080.json',
    'FrontCamera/right-1920x1080.json', 'FrontCamera/handeye-extrinsics.json']) {
    copy(path.join(model, file), path.join(root, 'Model', file));
  }

  for (const file of ['app/main/index.cjs', 'app/main/preload.cjs', 'app/main/tunnel.py',
    'app/renderer/app.js', 'app/renderer/app.css',
    'app/node_modules/ws/index.js', 'app/node_modules/ssh2/lib/index.js',
    'app/node_modules/three/build/three.module.js', 'app/node_modules/three/build/three.core.js',
    'inference/g1_stage_c.py', 'inference/stage_camera.py', 'inference/stage_model.py',
    'inference/stage_support.py', 'inference/requirements.txt']) {
    if (!fs.statSync(path.join(root, file)).size) throw Error('缺少资源 ' + file);
  }
}

async function build() {
  if (!process.env.npm_execpath) throw Error('请用 npm run pack:win 打包。');
  if (!['win32', 'darwin'].includes(process.platform)) throw Error('请在 Windows 或 macOS 中打包。');
  fs.mkdirSync(cache, { recursive: true });
  const work = fs.mkdtempSync(path.join(dist, 'build-'));
  try {
    const app = path.join(work, name);
    fs.mkdirSync(app);
    // Windows and macOS both ship bsdtar with ZIP support.
    run(systemTool('tar'), ['-xf', await runtime(work)], app);
    fs.renameSync(path.join(app, 'electron.exe'), path.join(app, name + '.exe'));
    fs.unlinkSync(path.join(app, 'resources/default_app.asar'));
    resources(path.join(app, 'resources'));
    run(systemTool('tar'), ['--format', 'zip', '-cf', archive, name], work);
    const file = path.join(work, archive);
    const checksum = (await digest(file)) + '  ' + archive + '\n';
    fs.writeFileSync(file + '.sha256', checksum);
    for (const suffix of ['', '.sha256']) fs.renameSync(file + suffix, path.join(dist, archive + suffix));
    console.log('Windows x64 便携版', path.join(dist, archive));
    console.log(checksum.trim());
  } finally {
    fs.rmSync(work, { recursive: true, force: true, maxRetries: 3 });
  }
}

build().catch(error => { console.error(error); process.exitCode = 1; });
