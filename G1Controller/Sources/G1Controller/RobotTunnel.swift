import Foundation
import Darwin

/// A single non-multiplexed SSH session owns both forwarding and the private
/// response pipe. The tunnel never stores the bridge credential as a property.
@MainActor final class RobotTunnel {
    enum Failure: LocalizedError, Equatable {
        case address, busy, launch, connection, credential, timedOut, port, authentication, identity, network, missing, bridgeUnavailable, mismatch
        var errorDescription: String? {
            switch self {
            case .address: "请输入有效的机器人 IP 地址或主机名，并检查本地端口。"
            case .busy: "已有一条机器人连接。"
            case .launch: "无法启动本机 SSH 客户端。"
            case .connection: "SSH 连接中断。请确认 PC2 的 SSH 服务和账户状态。"
            case .authentication: "SSH 登录被拒绝或已取消，请核对 unitree 账户密码。"
            case .identity: "未能验证 PC2 的主机身份，请核对 SSH 指纹。"
            case .network: "无法访问 PC2 的 SSH 服务，请检查机器人地址和网络。"
            case .port: "无法绑定本机转发端口，请在高级设置中更换端口。"
            case .bridgeUnavailable: "SSH 已连接，PC2 上的控制桥没有响应。请检查机载服务和 8765 端口。"
            case .mismatch: "服务类型不符，请连接 G1 真机上的控制桥。"
            case .missing: "已登录 PC2，但未找到新版控制桥配置。请先核对机载遥操版本。"
            case .credential: "无法读取或验证机载控制桥的 Mac 凭据。请检查机载安装和文件权限。"
            case .timedOut: "机器人连接超时。请检查连接和登录状态。"
            }
        }
    }

    var onExit: (() -> Void)?
    var onN17Process: ((String) -> Void)?
    var onN17Log: ((String) -> Void)?
    var onN17Key: ((String) -> Void)?
    var onMemory: ((Int64, Int64) -> Void)?
    private(set) var connectedHost: String?
    private var process: Process?
    private var input: FileHandle?
    private var session: UUID?
    private var pending: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private var trashPending: (key: String, wait: CheckedContinuation<Void, Error>, timer: Task<Void, Never>)?
    private let launch: (Process) throws -> Void

    init() { launch = { try $0.run() } }

    // Tests replace the entire child before it launches. No network is needed.
    init(testLaunch: @escaping (Process) throws -> Void) { launch = testLaunch }

    nonisolated static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253,
              host.utf8.allSatisfy({ (33...126).contains($0) }) else { return false }
        if host.contains(":") {
            var ipv6 = in6_addr()
            return host.utf8.allSatisfy({ c in
                c == 46 || c == 58 || (48...57).contains(c) || (65...70).contains(c) || (97...102).contains(c)
            }) && inet_pton(AF_INET6, host, &ipv6) == 1
        }
        if host.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            return parts.count == 4 && parts.allSatisfy {
                (1...3).contains($0.count) && ($0.count == 1 || $0.first != "0") && UInt8($0) != nil
            }
        }
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { c in
                (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) || c == 45
            }
        }
    }

    /// Reserve nothing permanently. OpenSSH still verifies its own bind with
    /// ExitOnForwardFailure, including if another process wins the short race.
    nonisolated static func availablePort(preferred:UInt16) throws -> UInt16 {
        func localBind(_ port:UInt16) -> UInt16? {
            let fd=socket(AF_INET,SOCK_STREAM,0)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var addr=sockaddr_in()
            addr.sin_len=UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family=sa_family_t(AF_INET)
            addr.sin_addr.s_addr=inet_addr("127.0.0.1")
            addr.sin_port=port.bigEndian
            var len=socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok=withUnsafeMutablePointer(to:&addr) { p in
                p.withMemoryRebound(to:sockaddr.self,capacity:1) { ptr in
                    Darwin.bind(fd,ptr,len)==0 && getsockname(fd,ptr,&len)==0
                }
            }
            return ok ? UInt16(bigEndian:addr.sin_port) : nil
        }
        guard let value=localBind(preferred) ?? localBind(0), value>0 else { throw Failure.port }
        return value
    }

    // Local camera setup keeps a host-key pin separate from ~/.ssh. Only add
    // its known_hosts for this particular PC2, and only if the file belongs
    // to the user, is a regular file and is not writable by other users.
    nonisolated static func cameraTrust(host:String, home:URL) -> String? {
        guard host=="192.168.123.164" else { return nil }
        let file=home.appending(path:"Library/Application Support/local.tealab.G1CameraPreview/known_hosts")
        guard !file.path.contains("\""), !file.path.contains("%"), !file.path.contains("\n"),
              let attrs=try? FileManager.default.attributesOfItem(atPath:file.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              attrs[.ownerAccountID] as? UInt32 == geteuid(),
              let mode=attrs[.posixPermissions] as? Int, mode & 0o022 == 0 else { return nil }
        return "UserKnownHostsFile=~/.ssh/known_hosts ~/.ssh/known_hosts2 \"\(file.path)\""
    }

    nonisolated static func failure(code:Int32, message:String) -> Failure {
        if code==42 { return .credential }
        if code==43 { return .missing }
        let text=message.lowercased()
        if text.contains("host key verification failed") || text.contains("host identification has changed") { return .identity }
        if text.contains("permission denied") || text.contains("authentication failed") { return .authentication }
        if text.contains("address already in use") || text.contains("could not request local forwarding") { return .port }
        if ["connection refused","could not resolve hostname","connection timed out","no route to host","network is unreachable"].contains(where:text.contains) { return .network }
        return .connection
    }

    // Both sides frame the same number of payload bytes, excluding prefix and LF.
    nonisolated static let n17LogLimit = 4096
    // 2048 UTF-8 path bytes expand to 2732 Base64 characters. The optional
    // instruction adds at most 3200 Base64 characters plus the session fields.
    nonisolated static let n17CommandLimit = 6144

    // These helpers run only after the credential was validated and flushed.
    nonisolated static let visionObserver = #"""
    def unique_keys(items):
        result=dict(items)
        if len(result)!=len(items): raise ValueError()
        return result

    \#(recordingTrash)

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
    N17_LOG_LIMIT=\#(n17LogLimit)
    N17_COMMAND_LIMIT=\#(n17CommandLimit)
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
                        fd=os.open("api.token",os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=root)
                        raw=os.read(fd,256)
                        os.close(fd)
                        raw=raw.rstrip(b"\n")
                        if re.fullmatch(rb"[a-zA-Z0-9._~+/-]{32,128}={0,2}",raw):
                            try: emit(b"N17-KEY "+raw)
                            except Exception: pass
                    except OSError:
                        pass
                elif cmd=="N17-PING":
                    try: emit(b"N17-PONG")
                    except Exception: pass
            start=time.monotonic()
            if start-deadline>0.5: previous={}
            deadline=start+1.0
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
            memory_row()
    """#

    // Static command. No interpolation of a host name, key, path or user input.
    // SSH stdin stays untouched until the local writer closes.
    nonisolated private static let remote = #"""
    python3 -I -S -c '
    import os,re,stat,sys
    try:
        root=os.open(os.path.expanduser("~/.config/g1-controller"),os.O_DIRECTORY|os.O_RDONLY|os.O_NOFOLLOW)
        d=os.fstat(root)
        if d.st_uid!=os.geteuid() or stat.S_IMODE(d.st_mode)!=0o700: raise ValueError()
        fd=os.open("mac.token",os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=root)
        f=os.fstat(fd)
        if not stat.S_ISREG(f.st_mode) or f.st_uid!=d.st_uid or f.st_nlink!=1 or stat.S_IMODE(f.st_mode) not in (0o400,0o600): raise ValueError()
        raw=os.read(fd,256)
        os.close(fd)
        if not re.fullmatch(rb"[a-zA-Z0-9._~+/-]{32,128}={0,2}\n?",raw): raise ValueError()
    except FileNotFoundError:
        sys.exit(43)
    except Exception:
        sys.exit(42)
    sys.stdout.buffer.write(b"G1-MAC/1 "+raw.rstrip(b"\n")+b"\n")
    sys.stdout.buffer.flush()
    del raw
    \#(visionObserver)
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
    '
    """#

    nonisolated static func arguments(host: String, port: UInt16?, askpass: Bool) -> [String] {
        // Ask only for unknown keys via the bundled helper. OpenSSH refuses a
        // changed key in both modes. Never use "accept-new" or disable checking.
        var args = ["-T", "-o", askpass ? "StrictHostKeyChecking=ask" : "StrictHostKeyChecking=yes",
                    "-o", "UpdateHostKeys=no", "-o", "FingerprintHash=sha256", "-o", "VerifyHostKeyDNS=no",
                    "-o", "ExitOnForwardFailure=yes", "-o", "ControlMaster=no",
                    "-o", "ControlPath=none", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
                    "-o", "PermitLocalCommand=no", "-o", "PreferredAuthentications=publickey,password",
                    "-o", "KbdInteractiveAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
                    "-o", askpass ? "BatchMode=no" : "BatchMode=yes",
                    "-o", "ConnectTimeout=8", "-o", "ConnectionAttempts=1",
                    "-o", "ServerAliveInterval=3", "-o", "ServerAliveCountMax=2",
                    "-o", "LogLevel=ERROR", "-o", "EscapeChar=none"]
        if let port {
            args += ["-L", "127.0.0.1:\(port):127.0.0.1:8765", "unitree@\(host)", remote]
        } else {
            // Separate SSH process. Audio backpressure cannot delay control commands.
            args += ["-o", "ClearAllForwardings=yes", "unitree@\(host)", ChatAudioBridge.remote]
        }
        return args
    }

    static func makeProcess(host: String, port: UInt16?) -> Process {
        let ssh = Process()
        ssh.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        let keep = Set(["HOME", "USER", "LOGNAME", "SSH_AUTH_SOCK", "TMPDIR"])
        var env = ProcessInfo.processInfo.environment.filter { keep.contains($0.key) }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["LC_ALL"] = "C"
        let helper = Bundle.main.bundleURL.appending(path: "Contents/Helpers/G1Login.app/Contents/MacOS/G1Login")
        if Bundle.main.bundleURL.pathExtension == "app",
           FileManager.default.isExecutableFile(atPath: helper.path) {
            env["SSH_ASKPASS"] = helper.path
            env["SSH_ASKPASS_REQUIRE"] = "force"
            env["G1_SSH_ASKPASS"] = "1"
            env["G1_SSH_HOST"] = host
            env["DISPLAY"] = "G1"
        }
        ssh.environment = env
        var args = arguments(host: host, port: port, askpass: env["SSH_ASKPASS"] != nil)
        if let trust=cameraTrust(host:host,home:FileManager.default.homeDirectoryForCurrentUser) {
            args.insert(contentsOf:["-o",trust],at:1)
        }
        ssh.arguments = args
        ssh.standardError = FileHandle.nullDevice
        return ssh
    }

    /// Never include the received line or remote stderr in an error or log.
    nonisolated static func credential(_ data: Data) throws -> String {
        let prefix = Data("G1-MAC/1 ".utf8)
        guard data.starts(with: prefix), data.last == 10 else { throw Failure.credential }
        let secret = data.dropFirst(prefix.count).dropLast()
        guard (32...130).contains(secret.count), let token = String(data: secret, encoding: .ascii),
              token.range(of: #"^[a-zA-Z0-9._~+/-]{32,128}={0,2}\z"#, options: .regularExpression) != nil
        else { throw Failure.credential }
        return token
    }

    /// SSH is a byte stream. The required credential and optional counters
    /// may share a read, and either record may arrive in multiple fragments.
    struct Output {
        enum Message: Sendable {
            case credential(String)
            case traffic(Int64, Int64, Int64, Int64)
            case n17Process(String)
            case n17Log(String)
            case n17Key(String)
            case recordingResult(String)
            case memory(Int64, Int64)
        }
        private var line = Data()
        private var oversized = false
        private(set) var authenticated = false

        mutating func push(_ byte: UInt8) throws -> Message? {
            if byte != 10 {
                if line.count < (authenticated ? RobotTunnel.n17LogLimit + "N17-LOG ".utf8.count : 139) {
                    line.append(byte)
                } else if authenticated {
                    oversized = true
                } else {
                    throw Failure.credential
                }
                return nil
            }
            defer { line = Data(); oversized = false }
            if !authenticated {
                line.append(10)
                let token = try RobotTunnel.credential(line)
                authenticated = true
                return .credential(token)
            }
            guard !oversized, let text = String(data: line, encoding: .utf8) else { return nil }
            if text.hasPrefix("N17-LOG ") {
                return .n17Log(String(text.dropFirst("N17-LOG ".count)))
            }
            guard line.count <= 1024 + "N17-LOG ".utf8.count, text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
            if text.hasPrefix("RECORD-RESULT ") {
                return .recordingResult(String(text.dropFirst("RECORD-RESULT ".count)))
            }
            if text.hasPrefix("N17-PROC ") {
                return .n17Process(String(text.dropFirst("N17-PROC ".count)))
            }
            if text.hasPrefix("N17-KEY ") {
                return .n17Key(String(text.dropFirst("N17-KEY ".count)))
            }
            if text.hasPrefix("MEM-STAT ") {
                let fields = text.dropFirst("MEM-STAT ".count).split(separator: " ", omittingEmptySubsequences: false)
                guard fields.count == 2, let avail = Int64(fields[0]), let total = Int64(fields[1]),
                      total > 0, avail >= 0, avail <= total else { return nil }
                return .memory(avail, total)
            }
            let fields = text.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count == 4,
                  fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let a = Int64(fields[0]), let b = Int64(fields[1]),
                  let c = Int64(fields[2]), let d = Int64(fields[3]),
                  max(a, b, c, d) < 1 << 40 else { return nil }
            return .traffic(a, b, c, d)
        }
    }

    /// Deliver one command line over the established SSH stdin. The remote
    /// script processes one complete newline-framed command at a time.
    @discardableResult func command(_ text: String) -> Bool {
        guard let input else { return false }
        guard text.utf8.count <= Self.n17CommandLimit, !text.contains("\n"), !text.contains("\r"),
              text.utf8.allSatisfy({ (32...126).contains($0) }) else { return false }
        do {
            try input.write(contentsOf: Data((text + "\n").utf8))
            return true
        } catch { return false }
    }

    /// A fresh request ID prevents delayed results from completing a retry.
    func trashRecording(_ id: UUID, runtime: Int) async throws {
        guard (1..<(1 << 53)).contains(runtime) else { throw TrashFailure.stale }
        guard session != nil, pending == nil, process?.isRunning == true else { throw Failure.connection }
        guard trashPending == nil else { throw TrashFailure.busy }
        try Task.checkCancellation()
        let key = "\(UUID().uuidString.lowercased()) \(id.uuidString.lowercased()) \(runtime)"
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wait: CheckedContinuation<Void, Error>) in
                let timer = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(12)) } catch { return }
                    self?.cancelTrash(key, reason: TrashFailure.unknown)
                }
                trashPending = (key, wait, timer)
                if !command("RECORD-TRASH " + key) {
                    finishTrash(.failure(TrashFailure.unknown))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelTrash(key, reason: CancellationError()) }
        }
    }

    private func acceptTrash(_ receipt: String) {
        guard let key = trashPending?.key, receipt.hasPrefix(key + " ") else { return }
        let code = String(receipt.dropFirst(key.count + 1))
        if code == "ok" {
            finishTrash(.success(()))
        } else if let failure = TrashFailure(rawValue: code) {
            finishTrash(.failure(failure))
        }
    }

    private func cancelTrash(_ key: String, reason: Error) {
        guard trashPending?.key == key else { return }
        command("RECORD-CANCEL " + key)
        finishTrash(.failure(reason))
    }

    private func finishTrash(_ result: Result<Void, Error>) {
        guard let request = trashPending else { return }
        trashPending = nil
        request.timer.cancel()
        request.wait.resume(with: result)
    }

    func open(host: String, port: UInt16) async throws -> String {
        guard Self.validHost(host), port != 0 else { throw Failure.address }
        guard session == nil else { throw Failure.busy }
        try Task.checkCancellation()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wait in
                let ssh = Self.makeProcess(host: host.lowercased(), port: port)
                let stdin = Pipe(), stdout = Pipe(), errors = Pipe()
                guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                    wait.resume(throwing: Failure.launch)
                    return
                }
                ssh.standardError = errors
                ssh.standardInput = stdin
                ssh.standardOutput = stdout
                input = stdin.fileHandleForWriting
                process = ssh
                connectedHost = host.lowercased()
                session = id
                pending = wait
                ssh.terminationHandler = { [weak self] proc in
                    let code = proc.terminationStatus
                    // Keep only a failure category. Never show or persist SSH stderr.
                    let output = errors.fileHandleForReading
                    var bytes=[UInt8](repeating:0,count:8192)
                    let fd=output.fileDescriptor
                    _ = fcntl(fd,F_SETFL,O_NONBLOCK)
                    let n = Darwin.read(fd,&bytes,8192)
                    let reason=RobotTunnel.failure(code:code,message:String(decoding:bytes.prefix(max(0,n)),as:UTF8.self))
                    Task { @MainActor [weak self] in self?.ended(id, reason: reason) }
                }
                do { try launch(ssh) }
                catch {
                    finish(id, reason: Failure.launch)
                    return
                }
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    self?.finish(id, reason: Failure.timedOut)
                }
                let stream = stdout.fileHandleForReading
                // A blocking pipe read must not occupy the main actor or a
                // cooperative task thread for the lifetime of the SSH session.
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    var output = Output()
                    do {
                        while true {
                            var bytes = [UInt8](repeating: 0, count: 512)
                            let n = Darwin.read(stream.fileDescriptor, &bytes, 512)
                            if n == -1 && errno == EINTR { continue }
                            if n == 0 { return } // termination handler reports the SSH exit code
                            guard n > 0 else { throw Failure.credential }
                            for byte in bytes.prefix(n) {
                                guard let message = try output.push(byte) else { continue }
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, self.session == id else { return }
                                    switch message {
                                    case .credential(let token):
                                        self.received(id, credential: token)
                                    case .traffic(let a, let b, let c, let d):
                                        TrafficMeter.shared.vision(trackingToG1: a, trackingFromG1: b,
                                                                   videoToG1: c, videoFromG1: d)
                                    case .n17Process(let text):
                                        self.onN17Process?(text)
                                    case .n17Log(let text):
                                        self.onN17Log?(text)
                                    case .n17Key(let token):
                                        self.onN17Key?(token)
                                    case .recordingResult(let receipt):
                                        self.acceptTrash(receipt)
                                    case .memory(let avail, let total):
                                        self.onMemory?(avail, total)
                                    }
                                }
                            }
                        }
                    } catch {
                        if !output.authenticated {
                            DispatchQueue.main.async { [weak self] in self?.finish(id, reason: Failure.credential) }
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, reason: CancellationError()) }
        }
    }

    private func received(_ id: UUID, credential: String) {
        guard session == id, let wait = pending else { return }
        guard process?.isRunning == true else { finish(id, reason: Failure.connection); return }
        pending = nil
        timeout?.cancel()
        timeout = nil
        wait.resume(returning: credential)
    }

    private func ended(_ id: UUID, reason: Failure) {
        guard session == id else { return }
        let notify = pending == nil
        finish(id, reason: reason)
        if notify { onExit?() }
    }

    private func finish(_ id: UUID, reason: Error) {
        guard session == id else { return }
        session = nil
        connectedHost = nil
        if let key = trashPending?.key { cancelTrash(key, reason: TrashFailure.unknown) }
        let wait = pending
        pending = nil
        timeout?.cancel()
        timeout = nil
        try? input?.close()
        input = nil
        if let ssh = process {
            ssh.terminationHandler = nil
            if ssh.isRunning { ssh.terminate() }
        }
        process = nil
        wait?.resume(throwing: reason)
    }

    func close() {
        if let session { finish(session, reason: CancellationError()) }
    }

    deinit {
        try? input?.close()
        if let process, process.isRunning { process.terminate() }
    }
}
