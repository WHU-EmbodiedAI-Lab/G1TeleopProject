'use strict';
const { app, BrowserWindow, Menu, Tray, nativeImage, dialog, ipcMain, protocol, session, shell, globalShortcut } = require('electron');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {createController, pages} = require('./controller.cjs');

const root = path.resolve(__dirname,'..');
const modelDir = app.isPackaged ? path.join(process.resourcesPath,'Model') :
  path.resolve(root,'../G1Controller/Sources/G1Controller/Model');
const start = 'app://g1/index.html';
const checkUI = !app.isPackaged && process.argv.includes('--check-ui');
const temp = checkUI ? fs.mkdtempSync(path.join(os.tmpdir(),'g1-ui-')) : null;
if (temp) app.setPath('userData',temp);
app.setName('G1ControllerWin');
app.setAppUserModelId('WHU.EmbodiedAI.G1ControllerWin');
protocol.registerSchemesAsPrivileged([{scheme:'app',privileges:{
  standard:true,secure:true,supportFetchAPI:true,stream:true
}}]);
const mime = {'.html':'text/html; charset=utf-8','.js':'text/javascript; charset=utf-8','.css':'text/css; charset=utf-8',
  '.json':'application/json','.bin':'application/octet-stream','.png':'image/png'};
async function localAsset(request) {
  const url = new URL(request.url);
  if (url.host !== 'g1' || request.method !== 'GET') return new Response(null,{status:403});
  const name = url.pathname.slice(1);
  let file;
  if (/^(?:index\.html|icon\.png|renderer\/[\w-]+\.(?:js|css))$/.test(name)) file = path.join(root,name);
  if (/^vendor\/three\.(?:module|core)\.js$/.test(name)) file = path.join(root,'node_modules/three/build',path.basename(name));
  if (/^Model\/g1\.(?:json|bin)$/.test(name)) file = path.join(modelDir,path.basename(name));
  if (file) {
    try {
      return new Response(await fs.promises.readFile(file), {headers:{
        'Content-Type':mime[path.extname(file)],'X-Content-Type-Options':'nosniff',
        'Content-Security-Policy':"default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; connect-src 'self'; worker-src 'self' blob:; font-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
      }});
    } catch {}
  }
  return new Response(null,{status:404});
}
let window, controller, tray, trayKey, quitting = false, closing = false;
function showConsole() {
  if (window.isMinimized()) window.restore();
  window.show();
  window.focus();
}
function updateTray(state) {
  if (!tray || quitting) return;
  const s = state.status;
  const label = !state.connected ? '未连接' : state.awaitingStop ? '急停待确认' :
    !s ? '等待反馈' : s.locked ? '已锁定' : s.hold_confirmed ? '持位已确认' :
    state.owns ? '已接管' : s.active ? '控制中' : '待命';
  const text = 'G1 · ' + label;
  const power = (v) => Number.isFinite(v) ? Math.round(v) + '%' : '未知';
  const battery = 'G1 ' + power(s?.battery) + ' · Vision Pro ' +
    power(s?.vision_power_age_ms < 3000 ? s.vision_battery : null);
  const key = [text,battery,state.connected,state.capture?.phase].join('|');
  if (trayKey === key) return;
  trayKey = key;
  tray.setToolTip('G1ControllerWin · ' + label);
  tray.setContextMenu(Menu.buildFromTemplate([
    {label:text, enabled:false}, {label:battery,enabled:false},
    {label:'急停', enabled:state.connected, click:()=>void controller.estop()},
    {type:'separator'},
    {label:'结束本机录制并保存', visible:state.capture?.phase === 'recording',
      click:()=>void controller.invoke('capture.stop',[]).catch(e=>controller.log(e.message,'error'))},
    {label:'显示控制台',click:showConsole}, {label:'退出 G1ControllerWin',click:()=>void close()}
  ]));
}
function send(topic, value) {
  if (topic === 'state') updateTray(value);
  if (window && !window.isDestroyed() && !window.webContents.isDestroyed()) window.webContents.send('g1:'+topic,value);
}
async function close() {
  if (closing || quitting) return;
  const s = controller?.state;
  closing = true;
  try {
    if (s && (s.owns || s.leaseActive || s.resuming || s.updatingRecorder || s.awaitingStop || s.activating || s.busy || s.posing || s.vlaBusy || s.capture?.phase === 'recording')) {
      const result = await dialog.showMessageBox(window, {type:'warning', title:'退出 G1ControllerWin',
        message:'关闭程序将停止本机监控、VLA 和控制续约。',
        detail:'若正在接管，请先取消并使用「退出接管」平滑交还。关闭连接后请现场核实状态。机载录制由 PC2 管理。',
        buttons:['取消','仍要关闭'],defaultId:0,cancelId:0});
      if (result.response !== 1) return;
    }
    await controller?.dispose();
    quitting = true;
    globalShortcut.unregisterAll();
    tray?.destroy();
    app.quit();
  } finally { closing = false; }
}
async function run() {
  protocol.handle('app',localAsset);
  session.defaultSession.setPermissionRequestHandler((_contents,_permission,callback)=>callback(false));
  session.defaultSession.setPermissionCheckHandler(()=>false);
  session.defaultSession.on('will-download',e=>e.preventDefault());
  Menu.setApplicationMenu(null);
  window = new BrowserWindow({
    width:1460, height:950, minWidth:1040, minHeight:700, show:false, title:'G1ControllerWin',
    icon:path.join(root,'icon.png'),backgroundColor:'#18202b',
    webPreferences:{
      preload:path.join(__dirname,'preload.cjs'), contextIsolation:true, sandbox:true,
      nodeIntegration:false, webSecurity:true, webviewTag:false, devTools:!app.isPackaged,
      spellcheck:false, backgroundThrottling:true
    }
  });
  const wc = window.webContents;
  wc.setWindowOpenHandler(()=>({action:'deny'}));
  wc.on('will-navigate',e=>e.preventDefault());
  wc.on('will-attach-webview',e=>e.preventDefault());
  controller = createController({userData:app.getPath('userData'),getWindow:()=>window,send,modelDir,dialog,shell});
  ipcMain.handle('g1:call', async (event,key,args)=>{
    try {
      if (event.sender !== wc || !event.senderFrame || event.senderFrame !== wc.mainFrame ||
          event.senderFrame.url !== start || typeof key !== 'string' || checkUI && key === 'connection.connect')
        throw new Error('不允许此请求。');
      return {ok:true,value:await controller.invoke(key,args)};
    } catch (error) {
      return {ok:false,error:(error.message || '操作失败。').slice(0,600)};
    }
  });
  window.on('blur',()=>controller.blur());
  window.on('close',e=>{
    if (quitting) return;
    e.preventDefault();
    if (tray && controller.state.connected) {
      controller.blur();
      window.hide();
    } else void close();
  });
  wc.on('unresponsive',()=>controller.blur());
  wc.on('render-process-gone',()=>{
    controller.blur();
    if (!quitting) void controller.invoke('vla.stop',[]).catch(()=>{});
    if (!checkUI && !quitting) void window.loadURL(start);
  });
  if (checkUI) {
    const failures = [];
    wc.on('console-message',d=>{ if (d.level === 'error') { console.error(d.message,d.sourceId,d.lineNumber); failures.push(d.message); } });
    const timer = setTimeout(()=>{ console.error('UI timeout');app.exit(1); },35000);
    try {
      await window.loadURL(start);
      for (let i=0;i<40 && !await wc.executeJavaScript("typeof window.checkPage === 'function'");i++)
        await new Promise(resolve=>setTimeout(resolve,100));
      for (const width of [1460,1040]) {
        window.setSize(width,width===1460?950:700);
        for (const page of pages) {
        // Only application-owned navigation, with an empty, isolated profile.
        const result = await wc.executeJavaScript('window.checkPage('+JSON.stringify(page)+')');
        if (width === 1460 && process.env.G1_UI_SNAPSHOTS) {
          const image = await wc.capturePage();
          fs.writeFileSync(path.join(process.env.G1_UI_SNAPSHOTS,page+'.png'), image.toPNG());
        }
        console.log(width,page, result);
        if (!result?.ok) failures.push(page);
        }
      }
      if (failures.length) throw new Error(failures.join('\n'));
    } catch (err) { console.error(err); process.exitCode = 1; }
    clearTimeout(timer);
    await controller.dispose();
    quitting = true;
    app.exit(process.exitCode || 0);
    return;
  }
  if (process.platform === 'win32') {
    try {
      tray = new Tray(nativeImage.createFromPath(path.join(root,'icon.png')).resize({width:32,height:32}));
      tray.on('click',showConsole);
      updateTray(controller.state);
    } catch { tray?.destroy(); tray = null; controller.log('托盘不可用，关闭窗口将退出程序。','warn'); }
  }
  let hotKeyActive = false;
  try { hotKeyActive = globalShortcut.register('Control+Alt+.',()=>void controller.estop()); } catch {}
  controller.patch({hotKeyActive});
  wc.on('before-input-event',(event,input)=>{
    if (input.type === 'keyDown' && !input.isAutoRepeat && input.control && input.code === 'Period') {
      event.preventDefault();
      void controller.estop();
    }
  });
  window.once('ready-to-show',()=>window.show());
  await window.loadURL(start);
}
if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on('second-instance',()=>{ if (window && !window.isDestroyed()) showConsole(); });
  app.on('before-quit',e=>{ if (!quitting && controller) { e.preventDefault(); void close(); } });
  app.whenReady().then(run).catch(error=>{
    console.error(error);
    if (!checkUI) dialog.showErrorBox('G1ControllerWin 启动失败',error.message);
    app.exit(1);
  });
}
