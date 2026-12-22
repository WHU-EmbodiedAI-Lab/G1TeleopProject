# Static PC2 SSH helper, run with python3 -I -S -c. Keep the wire format in
# sync with RobotTunnel.swift and RobotRecordingTrash.swift on macOS.
import os,re,stat,sys

def credential(root,name):
    d=os.fstat(root)
    if d.st_uid!=os.geteuid() or stat.S_IMODE(d.st_mode)!=0o700: raise ValueError()
    fd=os.open(name,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=root)
    try:
        f=os.fstat(fd)
        if not stat.S_ISREG(f.st_mode) or f.st_uid!=d.st_uid or f.st_nlink!=1 or stat.S_IMODE(f.st_mode) not in (0o400,0o600): raise ValueError()
        raw=os.read(fd,256)
        if len(raw)!=f.st_size: raise ValueError()
    finally:
        os.close(fd)
    if not re.fullmatch(rb"[a-zA-Z0-9._~+/-]{32,128}={0,2}\n?",raw): raise ValueError()
    return raw.rstrip(b"\n")

try:
    root=os.open(os.path.expanduser("~/.config/g1-controller"),os.O_DIRECTORY|os.O_RDONLY|os.O_NOFOLLOW)
    raw=credential(root,"mac.token")
except FileNotFoundError:
    sys.exit(43)
except Exception:
    sys.exit(42)
sys.stdout.buffer.write(b"G1-MAC/1 "+raw+b"\n")
sys.stdout.buffer.flush()
del raw
def unique_keys(items):
    result=dict(items)
    if len(result)!=len(items): raise ValueError()
    return result

trash_uuid=r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}"
trash_job=None

class TrashError(Exception):
    pass

def trash_directory(path):
    parts=path.rstrip("/").split("/")
    if parts[0] or len(parts)<2 or any(p in ("",".","..") for p in parts[1:]): raise ValueError()
    flags=os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW
    fd=os.open("/",flags)
    try:
        for part in parts[1:]:
            child=os.open(part,flags,dir_fd=fd)
            os.close(fd)
            fd=child
        return fd
    except BaseException:
        os.close(fd)
        raise

def trash_file(parent,name,limit,private_episode=False):
    fd=os.open(name,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=parent)
    try:
        st=os.fstat(fd)
        if (not stat.S_ISREG(st.st_mode) or st.st_uid!=os.geteuid() or st.st_nlink!=1
                or not 0<st.st_size<=limit): raise ValueError()
        if st.st_mode&0o022 and not (name=="ready.json" and private_episode): raise ValueError()
        if name=="mac.token" and stat.S_IMODE(st.st_mode) not in (0o400,0o600): raise ValueError()
        data=os.read(fd,limit+1)
        if len(data)!=st.st_size: raise ValueError()
        return data
    finally:
        os.close(fd)

def trash_service(root):
    pid=subprocess.check_output(["/usr/bin/systemctl","show","g1-runtime@standby.service","-p","MainPID","--value"],
            stdin=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=1.5).decode("ascii").strip()
    if not re.fullmatch("[1-9][0-9]{0,8}",pid): raise ValueError()
    proc="/proc/"+pid
    if os.stat(proc).st_uid!=os.geteuid(): raise ValueError()
    with open(proc+"/cmdline","rb") as f:
        exe,action,config,end=f.read(16384).decode("utf-8").split("\0")
    if (end or not exe.endswith("/bin/g1_server") or os.readlink(proc+"/exe")!=exe
            or action!="--serve" or not config.endswith("/server.json")): raise ValueError()
    parent=trash_directory(os.path.dirname(config))
    try:
        settings=json.loads(trash_file(parent,"server.json",1048576),object_pairs_hook=unique_keys)
    finally:
        os.close(parent)
    keys=trash_directory(settings["keys"])
    try:
        if not os.path.samestat(os.fstat(keys),os.fstat(root)): raise ValueError()
    finally:
        os.close(keys)
    return pid,config,settings["raw_dir"]

def trash_idle(root,runtime):
    import http.client
    token=trash_file(root,"mac.token",256).decode("ascii").rstrip("\n")
    if not re.fullmatch(r"[a-zA-Z0-9._~+/-]{32,128}={0,2}",token): raise ValueError()
    httpd=http.client.HTTPConnection("127.0.0.1",8765,timeout=1)
    try:
        httpd.request("GET","/v1/status",headers={"Authorization":"Bearer "+token})
        response=httpd.getresponse()
        data=response.read(65537)
        if response.status!=200 or len(data)>65536: raise ValueError()
        status=json.loads(data,object_pairs_hook=unique_keys)
    finally:
        httpd.close()
    if (type(status["runtime_id"]) is not int or status["runtime_id"]!=runtime
            or status["simulation"] is not False or status["restart_pending"] is not False):
        raise TrashError("stale")
    recorder=status["recorder"]
    if recorder.get("live_flushing",False) is not False or any(recorder[key] is not False for key in
           ("recording","flushing","emergency_flushing","converting")):
        raise TrashError("busy")

# Match the export catalog. ready.json is published after all writers close.
# A finalized recording may have complete=false when samples were dropped.
def trash_marker(raw,folder,uid):
    import math
    fd=os.open(folder,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=raw)
    try:
        st=os.fstat(fd)
        if st.st_uid!=os.geteuid() or st.st_mode&0o022: raise ValueError()
        # Existing PC2 writers may use 0666 markers inside private 0700 directories.
        private=(stat.S_IMODE(st.st_mode)==0o700 and stat.S_IMODE(os.fstat(raw).st_mode)==0o700)
        data=trash_file(fd,"ready.json",65536,private)
    finally:
        os.close(fd)
    row=json.loads(data,object_pairs_hook=unique_keys)
    kind,suffix=folder.split("_",1)
    if kind=="episode": kind="manual"
    if (not isinstance(row["id"],str) or row["id"].lower()!=uid
            or (kind in ("emergency","live") and suffix.lower()!=uid)
            or (kind=="live" and row["source"]!="mac_live")
            or row["kind"]!=kind
            or not isinstance(row["source"],str) or len(row["source"].encode())>64
            or type(row["complete"]) is not bool): return None
    for n in (row["created"],row["duration"]):
        if type(n) not in (int,float) or not math.isfinite(n) or n<0: return None
    if type(row["samples"]) is not int or not 0<=row["samples"]<2**53: return None
    for camera in ("front","left","right"):
        n=row["frames"][camera]
        if type(n) is not int or not 0<=n<=10**12: return None
    return st.st_dev,st.st_ino,st.st_ctime_ns,data

def trash_find(raw,uid,check):
    import errno
    found=None
    with os.scandir(raw) as entries:
        for entry in entries:
            check()
            name=entry.name
            if not re.fullmatch(r"episode_[0-9]{1,12}|(?:emergency|live)_(?i:"+trash_uuid+")",name): continue
            try:
                mark=trash_marker(raw,name,uid)
            except (KeyError,ValueError,TypeError,OverflowError,RecursionError):
                continue
            except OSError as e:
                if e.errno in (errno.ENOENT,errno.ENOTDIR,errno.ELOOP): continue
                raise
            if mark is not None:
                if found is not None: raise TrashError("conflict")
                found=(name,mark)
    if found is None: raise TrashError("missing")
    return found

def trash_private(parent,name):
    try:
        os.mkdir(name,0o700,dir_fd=parent)
    except FileExistsError:
        pass
    fd=os.open(name,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=parent)
    st=os.fstat(fd)
    if st.st_uid!=os.geteuid() or stat.S_IMODE(st.st_mode)!=0o700:
        os.close(fd)
        raise ValueError()
    return fd

def trash_move(root,uid,runtime,check):
    import ctypes,errno,fcntl
    from contextlib import ExitStack
    trash_idle(root,runtime)
    service=trash_service(root)
    with ExitStack() as scope:
        raw=trash_directory(service[2])
        scope.callback(os.close,raw)
        st=os.fstat(raw)
        if st.st_uid!=os.geteuid() or st.st_mode&0o022: raise ValueError()
        try:
            fcntl.flock(raw,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:
            raise TrashError("busy")
        name,marker=trash_find(raw,uid,check)
        if trash_service(root)!=service: raise TrashError("stale")
        current=trash_directory(service[2])
        scope.callback(os.close,current)
        if not os.path.samestat(st,os.fstat(current)): raise TrashError("stale")
        check()
        trash_idle(root,runtime)
        check()
        trash=trash_private(raw,".trash")
        scope.callback(os.close,trash)
        target=trash_private(trash,uid)
        scope.callback(os.close,target)
        if os.listdir(target) or trash_marker(raw,name,uid)!=marker: raise TrashError("conflict")
        move=ctypes.CDLL(None,use_errno=True).renameat2
        check()
        # RENAME_NOREPLACE. Never fall back to copying, replacing or unlinking.
        if move(raw,name.encode("ascii"),target,name.encode("ascii"),1)!=0:
            if ctypes.get_errno()==errno.EEXIST: raise TrashError("conflict")
            raise TrashError("unavailable")

def trash_reply(params,result):
    os.write(1,("RECORD-RESULT "+params+" "+result+"\n").encode("ascii"))

def trash_begin(root,params):
    global trash_job
    import threading
    if not re.fullmatch(trash_uuid+" "+trash_uuid+" [1-9][0-9]{0,15}",params): return
    _,uid,runtime=params.split()
    if int(runtime)>=2**53: return
    if trash_job and trash_job[2].is_alive():
        trash_reply(params,"busy")
        return
    cancel=threading.Event()
    deadline=time.monotonic()+9
    def check():
        if cancel.is_set() or time.monotonic()>=deadline: raise TrashError("unknown")
    def run():
        try:
            trash_move(root,uid,int(runtime),check)
            result="ok"
        except TrashError as e:
            result=str(e)
        except Exception:
            result="unavailable"
        if not cancel.is_set(): trash_reply(params,result)
    worker=threading.Thread(target=run,daemon=True)
    trash_job=(params,cancel,worker)
    worker.start()

def trash_cancel(params=None):
    if trash_job and (params is None or params==trash_job[0]): trash_job[1].set()

def vision_peer(root):
    d=os.fstat(root)
    if d.st_uid!=os.geteuid() or stat.S_IMODE(d.st_mode)!=0o700: raise ValueError()
    fd=os.open("peers.json",os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=root)
    try:
        f=os.fstat(fd)
        if (not stat.S_ISREG(f.st_mode) or f.st_uid!=d.st_uid or f.st_nlink!=1
                or stat.S_IMODE(f.st_mode) not in (0o400,0o600) or not 0<f.st_size<=1024):
            raise ValueError()
        raw=os.read(fd,1025)
        if len(raw)!=f.st_size: raise ValueError()
    finally:
        os.close(fd)
    config=json.loads(raw,object_pairs_hook=unique_keys)
    value=config["G1_VISION_IP"]
    if not isinstance(value,str): raise ValueError()
    peer=ipaddress.IPv4Address(value)
    if (str(peer)!=value or peer.is_loopback or peer.is_multicast or peer.is_reserved
            or peer.is_unspecified or peer.packed[0]==0): raise ValueError()
    mac,_,robot,_=os.environ["SSH_CONNECTION"].split()
    for addr in (mac,robot,config.get("G1_MONITOR_IP"),config.get("G1_MAC_IP")):
        if addr is None: continue
        parsed=ipaddress.ip_address(addr)
        if peer==(getattr(parsed,"ipv4_mapped",None) or parsed): raise ValueError()
    return value

def sockets(root):
    peer=vision_peer(root)
    data=subprocess.run(["/usr/bin/ss","-Ht4inO","state","established",
                         "( sport = :8012 or sport = :8102 )","dst",peer],
                        stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,
                        check=True,timeout=0.4,env={"LC_ALL":"C"}).stdout
    rows={}
    for line in data.decode("ascii").splitlines():
        fields=line.split()
        if fields[:1]==["ESTAB"]: fields=fields[1:]
        if len(fields)<6 or not all(v.isdigit() for v in fields[:2]): continue
        local,_,port=fields[2].rpartition(":")
        remote,_,client=fields[3].rpartition(":")
        if (port not in ("8012","8102") or remote!=peer or not client.isdigit()
                or not 0<int(client)<65536): continue
        ipaddress.IPv4Address(local)
        counters={}
        for field in fields[4:]:
            name,_,value=field.partition(":")
            if name in ("bytes_received","bytes_sent") and value.isdigit() and len(value)<=20:
                counters[name]=int(value)
        if len(counters)==2:
            rows[(local,port,remote,client)]=(counters["bytes_received"],counters["bytes_sent"])
    return rows

def increments(old,new):
    total=[0,0,0,0]
    matched=False
    for key,(rx,tx) in new.items():
        if key not in old: continue
        before_rx,before_tx=old[key]
        if rx<before_rx or tx<before_tx: continue
        offset=0 if key[1]=="8012" else 2
        total[offset]+=rx-before_rx
        total[offset+1]+=tx-before_tx
        matched=True
    return total if matched else None

N17_BIN="/home/unitree/.local/share/g1-stage-c/jetson-current/run"
N17_LOG_LIMIT=4096
N17_COMMAND_LIMIT=6144
n17=None

def emit(line):
    sys.stdout.buffer.write(line+b"\n")
    sys.stdout.buffer.flush()

# Read only the currently available pipe bytes. A partial diagnostic must
# never block STOP or be forwarded as a truncated execution receipt.
class N17Logs:
    def __init__(self,expected=None,prefix=b"",prompt=None):
        self.pending=b""
        self.prefix=prefix
        self.expected=expected
        self.prompt=prompt
        self.ready=False

    def check_ready(self,text):
        if not self.expected or self.ready: return
        try:
            msg=json.loads(text,object_pairs_hook=unique_keys)
            side,epoch,runtime=self.expected
            self.ready=(msg["mode"]=="ready" and msg["side"]==side
                         and type(msg["epoch"]) is int and msg["epoch"]==int(epoch)
                         and type(msg["runtime_id"]) is int and msg["runtime_id"]==int(runtime)
                         and (self.prompt is None or (msg.get("instruction_active") is True
                              and msg.get("prompt")==self.prompt)))
        except (KeyError,TypeError,ValueError,RecursionError):
            pass

    def feed(self,data):
        while data:
            piece,end,data=data.partition(b"\n")
            if self.pending is not None:
                self.pending+=piece
                if len(self.pending)+len(self.prefix)>N17_LOG_LIMIT: self.pending=None
            if end:
                text=self.pending if self.pending is not None else b"log_record_too_long"
                self.pending=b""
                if text:
                    self.check_ready(text)
                    try: emit(b"N17-LOG "+self.prefix+text)
                    except Exception: pass

def n17_stop():
    global n17
    if n17 is None: return
    proc=n17[0]
    n17=None
    proc.stdin.close()
    try:
        proc.terminate()
    except OSError:
        pass
    try:
        proc.wait(timeout=1)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
    try: emit(b"N17-PROC stopped")
    except Exception: pass

def n17_prepare(params):
    global n17
    import base64
    try:
        args=re.fullmatch(r"(left|right) ([1-9][0-9]{0,15}) ([1-9][0-9]{0,15}) "
                          r"([A-Za-z0-9+/=]+)(?: ([A-Za-z0-9+/=]{1,3200}))?",params)
        if not args or max(int(args[2]),int(args[3]))>=2**53: raise ValueError()
        side,epoch,runtime,encoded,instruction=args.groups()
        raw=base64.b64decode(encoded,validate=True)
        model=raw.decode("utf-8")
        if (len(raw)>2048 or not model.startswith(("/","~/"))
                or any(c<32 or c==127 for c in raw)): raise ValueError()
        prompt=None
        if instruction is not None:
            data=base64.b64decode(instruction,validate=True).decode("utf-8")
            payload=json.loads(data,object_pairs_hook=unique_keys)
            prompt,ids=payload["text"],payload["ids"]
            if (not isinstance(prompt,str) or not prompt or not isinstance(ids,list)
                    or not ids or any(type(i) is not int for i in ids)): raise ValueError()
    except (ValueError,KeyError,TypeError,RecursionError):
        n17_stop()
        try: emit(b"N17-PROC invalid")
        except Exception: pass
        return
    n17_stop()
    cmd=[N17_BIN,"prepare",side,epoch,runtime,model]
    if instruction is not None: cmd.append(instruction)
    try:
        proc=subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE,start_new_session=True,bufsize=0)
    except OSError:
        try: emit(b"N17-PROC launch-failed")
        except Exception: pass
        return
    n17=(proc,N17Logs((side,epoch,runtime),prompt=prompt),N17Logs(prefix=b"stderr: "))
    try: emit(("N17-PROC "+side).encode())
    except Exception: pass

def n17_send(params):
    if n17 is not None:
        proc,logs,_=n17
        if (logs.ready and logs.expected and params==" ".join(logs.expected)
                and proc.poll() is None):
            logs.ready=False
            logs.expected=None
            command=("execute "+params+"\n").encode("ascii")
            try:
                if proc.stdin.write(command)==len(command):
                    proc.stdin.close()
                    return
            except (OSError,ValueError):
                pass
    emit(b"N17-LOG "+json.dumps(dict(accepted=False,error="dispatch_failed")).encode())
    n17_stop()

def memory_row():
    try:
        avail=total=0
        for line in open("/proc/meminfo"):
            parts=line.split()
            if parts[0]=="MemTotal:": total=int(parts[1])//1024
            if parts[0]=="MemAvailable:": avail=int(parts[1])//1024
        if total:
            try: emit(("MEM-STAT %d %d" % (avail,total)).encode())
            except Exception: pass
    except OSError:
        pass

def observe_loop(root):
    previous={}
    deadline=time.monotonic()
    while True:
        inputs=[sys.stdin]
        if n17 is not None:
            inputs.append(n17[0].stdout)
            if not n17[0].stderr.closed: inputs.append(n17[0].stderr)
        readable,_,_=select.select(inputs,[],[],max(0,deadline-time.monotonic()))
        if n17 is not None and n17[0].stderr in readable:
            chunk=os.read(n17[0].stderr.fileno(),4096)
            n17[2].feed(chunk or b"\n")
            if not chunk: n17[0].stderr.close()
        if n17 is not None and n17[0].stdout in readable:
            chunk=os.read(n17[0].stdout.fileno(),4096)
            if chunk:
                n17[1].feed(chunk)
            else:
                n17[1].feed(b"\n")
                n17_stop()
        if sys.stdin in readable:
            # Avoid buffering a subsequent STOP beyond the next select().
            line=sys.stdin.buffer.raw.readline(N17_COMMAND_LIMIT+2)
            if len(line)>N17_COMMAND_LIMIT+1 or not line.endswith(b"\n"):
                n17_stop()
                return
            cmd=line[:-1].decode("ascii","replace")
            if cmd.startswith("RECORD-TRASH "):
                trash_begin(root,cmd[len("RECORD-TRASH "):])
            elif cmd.startswith("RECORD-CANCEL "):
                trash_cancel(cmd[len("RECORD-CANCEL "):])
            elif cmd.startswith("N17-PREPARE "):
                n17_prepare(cmd[len("N17-PREPARE "):])
            elif cmd.startswith("N17-SEND "):
                n17_send(cmd[len("N17-SEND "):])
            elif cmd=="N17-STOP":
                n17_stop()
            elif cmd=="N17-KEY":
                try:
                    emit(b"N17-KEY "+credential(root,"api.token"))
                except (OSError,ValueError):
                    emit(b"N17-KEY unavailable")
            elif cmd=="N17-PING":
                try: emit(b"N17-PONG")
                except Exception: pass
        start=time.monotonic()
        if start-deadline>0.5: previous={}
        deadline=start+1.0
        memory_row()
        try:
            current=sockets(root)
            delta=increments(previous,current)
            previous=current
        except Exception:
            previous={}
            continue
        if delta is not None:
            try: emit((",".join(map(str,delta))).encode())
            except Exception: pass
try:
    import ipaddress,json,select,subprocess,time,signal
    def cleanup(*args):
        trash_cancel()
        n17_stop()
        sys.exit(0)
    signal.signal(signal.SIGHUP,cleanup)
    signal.signal(signal.SIGTERM,cleanup)
    signal.signal(signal.SIGINT,cleanup)
    observe_loop(root)
except Exception:
    pass
finally:
    trash_cancel()
    try:
        n17_stop()
    except Exception:
        pass
    os.close(root)
