R"G1HTML(<!doctype html><html lang="zh"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
<title>G1 遥操控制台</title>
<style>
:root{--bg:#111417;--card:#1b2026;--fg:#e8edf2;--muted:#8b98a5;--ok:#2ecc71;--warn:#f1c40f;--rec:#e74c3c;--off:#39424c}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
body{margin:0;background:var(--bg);color:var(--fg);font:16px/1.5 -apple-system,"PingFang SC","Microsoft YaHei",sans-serif;padding:14px;max-width:560px;margin:0 auto}
h1{font-size:18px;margin:6px 0 14px;font-weight:600;letter-spacing:.5px}
.pill{display:flex;gap:10px;flex-wrap:wrap;margin-bottom:16px}
.tag{background:var(--card);border-radius:10px;padding:8px 12px;font-size:13px;color:var(--muted)}
.tag b{color:var(--fg);font-weight:600}
.tag.on b{color:var(--ok)} .tag.pause b{color:var(--warn)} .tag.rec b{color:var(--rec)}
.msg{height:34px;font-size:12px;color:var(--muted);overflow:hidden}
button{width:100%;border:0;border-radius:14px;padding:20px;font-size:19px;font-weight:600;color:#fff;background:var(--card);margin-bottom:12px;transition:.15s;display:flex;align-items:center;justify-content:center;gap:10px}
button:active{transform:scale(.985)}
button[disabled]{opacity:.35}
.go{background:#1f6f43} .pause{background:#7a5b12} .rec{background:#1b4f72} .stop{background:#5c1f1f}
.rec.on{background:#a12f22}
.hint{font-size:12px;color:var(--muted);text-align:center;margin-top:6px}
.hold{position:relative;overflow:hidden}
.hold .fill{position:absolute;left:0;top:0;bottom:0;width:0;background:rgba(255,255,255,.25)}
</style></head><body>
<h1>G1 遥操控制台</h1>
<div class="pill">
  <div class="tag" id="t-follow">跟随 <b>-</b></div>
  <div class="tag" id="t-rec">录制 <b>-</b></div>
  <div class="tag" id="t-ep">Episode <b>-</b></div>
</div>
<button id="b-follow" class="go">开始跟随</button>
<button id="b-rec" class="rec">开始录制</button>
<button id="b-stop" class="stop">结束遥操（长按 2 秒）</button>
<div class="msg" id="msg"></div>
<div class="hint">暂停时保留画面与 XR 连接。恢复跟随需要头显授权和有效追踪。</div>
<script>
let st={};
const $=id=>document.getElementById(id);
function paint(){
  const live = st.START && !st.STOP;
  const paused = st.PAUSED && !st.STOP;
  $('t-follow').className='tag'+(live?' on':(paused?' pause':''));
  $('t-follow').innerHTML='跟随 <b>'+(st.STOP?'已退出':(live?'进行中':(paused?'已暂停':'未开始')))+'</b>';
  $('t-rec').className='tag'+(st.RECORD_RUNNING?' rec':'');
  $('t-rec').innerHTML='录制 <b>'+(st.RECORD_RUNNING?'进行中':'空闲')+'</b>';
  const bf=$('b-follow'), br=$('b-rec');
  if(live){ bf.textContent='暂停跟随'; bf.className='pause'; bf.disabled=false; }
  else{ bf.textContent='继续跟随'; bf.className='go'; bf.disabled=!!st.STOP; }
  br.textContent = st.RECORD_RUNNING?'停止录制':'开始录制';
  br.className = 'rec'+(st.RECORD_RUNNING?' on':'');
  br.disabled = !live;
  $('b-stop').disabled = !!st.STOP;
}
async function poll(){
  try{
    const r=await fetch('/state'); st=await r.json();
    $('t-ep').innerHTML='Episode <b>'+(st.episodes??'-')+'</b>';
    paint();
  }catch(e){}
}
async function cmd(c){
  try{
    const r=await fetch('/cmd?c='+c); const j=await r.json();
    $('msg').textContent = c+' -> '+(j.status||'?');
  }catch(e){ $('msg').textContent='请求失败：'+e; }
  poll();
}
$('b-follow').onclick=()=>{ cmd(st.START&&!st.PAUSED?'CMD_PAUSE':'CMD_START'); };
$('b-rec').onclick=()=>{ cmd('CMD_RECORD_TOGGLE'); };
// 长按结束
let timer=null;
function cancel(){ if(timer){clearTimeout(timer);timer=null;} $('b-stop').classList.remove('holding'); }
$('b-stop').onpointerdown=e=>{ if($('b-stop').disabled)return; timer=setTimeout(()=>{ timer=null; cmd('CMD_STOP'); },2000); };
['pointerup','pointerleave','pointercancel'].forEach(ev=>$('b-stop').addEventListener(ev,cancel));
setInterval(poll,500); poll();
</script></body></html>)G1HTML"
