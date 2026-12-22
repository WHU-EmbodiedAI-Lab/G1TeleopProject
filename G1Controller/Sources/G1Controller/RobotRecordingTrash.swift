import Foundation

extension RobotTunnel {
    enum TrashFailure: String, LocalizedError {
        case busy, stale, missing, conflict, unavailable, unknown

        var errorDescription: String? {
            switch self {
            case .busy: "机器人正在录制、保存或处理资料，请稍后再试。"
            case .stale: "机载服务已切换，请刷新录制列表。"
            case .missing: "机器人上找不到这条已保存的录制，请刷新列表。"
            case .conflict: "录制标识重复、内容已变化或回收站已有同名记录，已取消删除。"
            case .unavailable: "无法确认机器人录制目录或服务状态，已取消删除。"
            case .unknown: "未收到机器人删除结果，请刷新列表核对。"
            }
        }
    }

    // Part of the authenticated SSH observer. Only a request UUID, an episode
    // UUID and a runtime ID cross the wire. All paths come from PC2 itself.
    nonisolated static let recordingTrash = #"""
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
    """#
}
