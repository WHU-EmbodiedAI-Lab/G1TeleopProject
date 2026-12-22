import XCTest
@testable import G1Controller

final class TunnelTests: XCTestCase {
    func testSafeErrorCategories() {
        XCTAssertEqual(RobotTunnel.failure(code:43,message:""),.missing)
        XCTAssertEqual(RobotTunnel.failure(code:255,message:"Host key verification failed."),.identity)
        XCTAssertEqual(RobotTunnel.failure(code:255,message:"Permission denied (publickey,password)."),.authentication)
        XCTAssertEqual(RobotTunnel.failure(code:255,message:"bind: Address already in use"),.port)
        XCTAssertEqual(RobotTunnel.failure(code:255,message:"connect to host 127.0.0.1 port 22: Connection refused"),.network)
    }
    func testCameraTrustIsPrivateAndBoundToPC2() throws {
        let base=FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        let file=base.appending(path:"Library/Application Support/local.tealab.G1CameraPreview/known_hosts")
        let fm=FileManager.default
        try fm.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        defer { try? fm.removeItem(at:base) }
        try Data().write(to:file)
        XCTAssertNil(RobotTunnel.cameraTrust(host:"pc2.invalid",home:base))
        XCTAssertNotNil(RobotTunnel.cameraTrust(host:"192.168.123.164",home:base))
        try fm.setAttributes([.posixPermissions:0o666],ofItemAtPath:file.path)
        XCTAssertNil(RobotTunnel.cameraTrust(host:"192.168.123.164",home:base))
    }
    func testPortConflictFallsBackWithoutDisturbingListener() throws {
        let fd=socket(AF_INET,SOCK_STREAM,0)
        defer { Darwin.close(fd) }
        var addr=sockaddr_in()
        addr.sin_len=UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family=sa_family_t(AF_INET)
        addr.sin_addr.s_addr=inet_addr("127.0.0.1")
        var len=socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok=withUnsafeMutablePointer(to:&addr) { p in
            p.withMemoryRebound(to:sockaddr.self,capacity:1) { ptr in
                Darwin.bind(fd,ptr,len)==0 && listen(fd,1)==0 && getsockname(fd,ptr,&len)==0
            }
        }
        XCTAssertTrue(ok)
        let taken=UInt16(bigEndian:addr.sin_port)
        let port=try RobotTunnel.availablePort(preferred:taken)
        XCTAssertNotEqual(port,taken)
        XCTAssertNotEqual(port,0)
        XCTAssertEqual(try RobotTunnel.availablePort(preferred:port),port)
        XCTAssertEqual(listen(fd,1),0)
    }

    func testAllowedHosts() {
        for host in ["192.168.123.164", "PC2", "g1-lab.local", "robot.example.", "2001:db8::1"] {
            XCTAssertTrue(RobotTunnel.validHost(host))
        }
        for host in ["", " ", ".", "a..b", "a-.b", "-option", "name@", "x\ny", "192.168.0.256",
                     "127.1", "1.2.3.04", "host:22", "host%h", "example.invalid/path", "a\0b",
                     "[::1]", "fe80::1%en0", "$(true)", "x;true", String(repeating: "a", count: 64)] {
            XCTAssertFalse(RobotTunnel.validHost(host))
        }
    }

    func testForwardingIsLocalStrictAndIndependent() {
        for askpass in [false, true] {
            let args = RobotTunnel.arguments(host: "pc2.local", port: 18423, askpass: askpass)
            XCTAssertEqual(args.first, "-T")
            XCTAssertEqual(args.dropLast().last, "unitree@pc2.local")
            XCTAssertTrue(args.contains("127.0.0.1:18423:127.0.0.1:8765"))
            XCTAssertEqual(args.filter { $0.hasPrefix("StrictHostKeyChecking=") },
                           [askpass ? "StrictHostKeyChecking=ask" : "StrictHostKeyChecking=yes"])
            XCTAssertTrue(args.contains("FingerprintHash=sha256"))
            XCTAssertTrue(args.contains("VerifyHostKeyDNS=no"))
            XCTAssertTrue(args.contains("UpdateHostKeys=no"))
            XCTAssertTrue(args.contains("ExitOnForwardFailure=yes"))
            XCTAssertTrue(args.contains("ControlPath=none"))
            XCTAssertTrue(args.contains("ForwardAgent=no"))
            XCTAssertTrue(args.contains("NumberOfPasswordPrompts=1"))
            XCTAssertTrue(args.contains(askpass ? "BatchMode=no" : "BatchMode=yes"))
            XCTAssertFalse(args.contains("-g"))
            XCTAssertTrue(args.last?.contains("mac.token") == true)
            // The remote script names the API credential *path* for the N1.7
            // execute loop. No credential value, host or shell input is embedded.
            XCTAssertFalse(args.last?.contains("pc2.local") == true)
        }
    }

    func testPrivatePipeRejectsBannersAndPartialData() throws {
        let valid = String(repeating: "aB9.-_~+/", count: 6) + "=="
        let line = "G1-MAC/1 " + valid + "\n"
        let result = try RobotTunnel.credential(Data(line.utf8))
        XCTAssertEqual(result.count, valid.count)
        for value in [line + line, "hello\n" + line, String(line.dropLast()), "G1-MAC/1 short\n",
                      line.replacingOccurrences(of: "a", with: "!"),
                      line.replacingOccurrences(of: "a", with: "="),
                      "G1-MAC/1 " + String(repeating: "x", count: 129) + "\n"] {
            XCTAssertThrowsError(try RobotTunnel.credential(Data(value.utf8)))
        }
    }

    func testCounterStreamFramingAndRecovery() throws {
        var output = RobotTunnel.Output()
        var sizes = [Int](), intervals = [[Int64]]()
        let parts = ["G1-MAC/1 ", String(repeating: "a", count: 43) + "\n100,2",
                     "00,300,400\n0,0,0,0\nbad\n-1,0,1,2\n1,2,3,4,5\n",
                     "1,2,3,\n99999999999999999999,0,0,1\n",
                     String(repeating: "9", count: 512) + "\n8,9,10,11\n"]
        for chunk in parts {
            for byte in chunk.utf8 {
                switch try output.push(byte) {
                case .credential(let token): sizes.append(token.count)
                case .traffic(let a, let b, let c, let d): intervals.append([a, b, c, d])
                case .n17Process: break
                case .n17Log: break
                case .n17Key: break
                case .recordingResult: break
                case .memory: break
                case nil: break
                }
            }
        }
        XCTAssertEqual(sizes, [43])
        XCTAssertEqual(intervals, [[100, 200, 300, 400], [0, 0, 0, 0], [8, 9, 10, 11]])
        var invalid = RobotTunnel.Output()
        XCTAssertThrowsError(try "1,2,3,4\n".utf8.forEach { _ = try invalid.push($0) })
    }

    // Execute only the embedded pure observation functions. There is no real
    // subprocess module, socket, SSH session or machine configuration in this fixture.
    func testSyntheticVisionCountersAndTrustedPeer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = #"""
        import os,sys,stat,ipaddress,json
        root=os.open(".",os.O_RDONLY|os.O_DIRECTORY)
        os.environ["SSH_CONNECTION"]="192.0.2.3 50000 192.0.2.1 22"
        def write_peer(value):
            doc={"G1_VISION_IP":value,"G1_MONITOR_IP":"192.0.2.4"}
            with open("peers.json","w") as fp: json.dump(doc,fp)
            os.chmod("peers.json",0o600)
        def denied():
            try: vision_peer(root)
            except (ValueError,OSError,KeyError): return
            raise AssertionError("accepted untrusted peer")
        denied()
        for addr in ["192.0.2.3","192.0.2.4","192.0.2.1","0.0.0.0","127.0.0.1","::1","224.0.0.1","not-ip",123]:
            write_peer(addr)
            denied()
        write_peer("192.0.2.2")
        os.chmod("peers.json",0o644)
        denied()
        os.chmod("peers.json",0o600)
        os.link("peers.json","other")
        denied()
        os.unlink("peers.json")
        os.symlink("other","peers.json")
        denied()
        os.unlink("peers.json")
        write_peer("192.0.2.2")
        assert vision_peer(root)=="192.0.2.2"

        def row(port,client,rx,tx,peer="192.0.2.2"):
            return ("0 0 192.0.2.1:%d %s:%d cubic rto:12 bytes_sent:%d bytes_acked:888 bytes_received:%d\n"
                    % (port,peer,client,tx,rx))
        frames=[
            row(8012,6000,100,200)+row(8012,6001,300,400)+row(8102,7000,1,100000),
            row(8012,6000,103,204)+row(8012,6001,302,403)+row(8102,7000,8,100011)
                +row(8012,6000,999,999,"192.0.2.99")+row(8099,7000,999,999),
            row(8012,6000,104,207)+row(8102,7001,950,850000),
            row(8102,7001,960,850200),
            row(8102,7001,5,7),
            row(8102,7001,5,7),
            "",row(8102,7001,999,12000),None,row(8102,7001,1999,22000),
            row(8102,7001,2000,22002)
        ]
        class subprocess:
            PIPE,DEVNULL=1,2
            @staticmethod
            def run(argv,**kw):
                assert argv==["/usr/bin/ss","-Ht4inO","state","established",
                              "( sport = :8012 or sport = :8102 )","dst","192.0.2.2"]
                assert not kw.get("shell") and 0<kw["timeout"]<1 and kw["stdin"]==2
                result=frames.pop(0)
                if result is None: raise TimeoutError()
                return type("Reply",(),{"stdout":result.encode("ascii")})()
        class time:
            instant=0.0
            @staticmethod
            def monotonic(): return time.instant
        class select:
            @staticmethod
            def select(read,write,error,delay):
                time.instant+=delay
                return ([sys.stdin] if not frames else [],[],[])
        observe_loop(root)
        assert not frames and time.instant==11
        """#
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.currentDirectoryURL = root
        child.arguments = ["-I", "-S", "-c", RobotTunnel.visionObserver + "\n" + fixture]
        child.standardInput = FileHandle.nullDevice
        let output = Pipe()
        child.standardOutput = output
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        let records = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(records, "5,7,7,11\n1,3,0,0\n0,0,10,200\n0,0,0,0\n0,0,1,2\n")
    }

    func testRemoteReaderWithSyntheticFilesOnly() throws {
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mac.token")
        let script = try XCTUnwrap(RobotTunnel.arguments(host: "pc2.invalid", port: 8765, askpass: false).last)
        let command = script.replacingOccurrences(of: #"os.path.expanduser("~/.config/g1-controller")"#,
                                                  with: #"os.environ["TEST_KEY_DIR"]"#)
        guard !command.contains("~/.config"), command.contains("TEST_KEY_DIR") else {
            XCTFail("Only synthetic credentials are permitted")
            return
        }
        func check(_ allowed: Bool) throws {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sh")
            child.arguments = ["-c", command]
            child.environment = ["PATH": "/usr/bin:/bin", "TEST_KEY_DIR": dir.path, "HOME": dir.path]
            child.standardInput = FileHandle.nullDevice
            let output = Pipe()
            child.standardOutput = output
            try child.run()
            child.waitUntilExit()
            let line = output.fileHandleForReading.readDataToEndOfFile()
            XCTAssertEqual(child.terminationStatus, allowed ? 0 : fs.fileExists(atPath:file.path) ? 42 : 43)
            if allowed { XCTAssertEqual(try RobotTunnel.credential(line).count, 130) }
            else { XCTAssertTrue(line.isEmpty) }
        }
        try check(false)
        try Data((String(repeating: "a", count: 128) + "==\n").utf8).write(to: file)
        try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try check(true)
        try fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try check(false)
        try fs.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        try check(true)
        let other = dir.appendingPathComponent("other")
        try fs.linkItem(at: file, to: other)
        try check(false)
        try fs.removeItem(at: file)
        try fs.createSymbolicLink(at: file, withDestinationURL: other)
        try check(false)
    }

    // Replace the executable and every argument BEFORE launch. No ssh,
    // host lookup, network access or local credential file in these tests.
    @MainActor private func fixture(_ script: String) -> RobotTunnel {
        RobotTunnel { process in
            XCTAssertEqual(process.executableURL?.path, "/usr/bin/ssh")
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.environment = ["PATH": "/bin:/usr/bin"]
            try process.run()
        }
    }

    @MainActor func testExplicitCloseDoesNotNotifyAndSessionIsReusable() async throws {
        let tunnel = fixture(#"printf 'G1-MAC/1 %040d\n' 0; read value"#)
        var exits = 0
        tunnel.onExit = { exits += 1 }
        defer { tunnel.close() }
        for _ in 0..<2 {
            let result = try await tunnel.open(host: "pc2.invalid", port: 8765)
            XCTAssertEqual(result.count, 40)
            do {
                _ = try await tunnel.open(host: "pc2.invalid", port: 8765)
                XCTFail("Duplicate session accepted")
            } catch {
                XCTAssertEqual(error as? RobotTunnel.Failure, .busy)
            }
            tunnel.close()
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(exits, 0)
    }

    @MainActor func testOptionalObserverOutputCannotBreakAuthentication() async throws {
        let tunnel = fixture(#"printf 'G1-MAC/1 %040d\n1,2,3,4\ninvalid\n' 0; read value"#)
        defer { tunnel.close() }
        var exits = 0
        tunnel.onExit = { exits += 1 }
        let result = try await tunnel.open(host: "pc2.invalid", port: 8765)
        XCTAssertEqual(result.count, 40)
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(exits, 0)
    }

    @MainActor func testUnexpectedExitNotifiesOnce() async throws {
        let tunnel = fixture(#"printf 'G1-MAC/1 %040d\n' 0; sleep 0.20; exit 1"#)
        defer { tunnel.close() }
        var exits = 0
        tunnel.onExit = { exits += 1 }
        _ = try await tunnel.open(host: "pc2.invalid", port: 8765)
        for _ in 0..<60 where exits == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(exits, 1)
    }

    @MainActor func testInvalidInputNeverLaunches() async throws {
        let tunnel = RobotTunnel { _ in XCTFail("Must not start any process") }
        for (host, port) in [("-flag", UInt16(22)), ("host", UInt16(0))] {
            do {
                _ = try await tunnel.open(host: host, port: port)
                XCTFail("Unexpected success")
            } catch {
                XCTAssertEqual(error as? RobotTunnel.Failure, .address)
            }
        }
    }

    @MainActor func testRemoteCredentialFailureIsSanitized() async {
        let tunnel = fixture("exit 42")
        do {
            _ = try await tunnel.open(host: "pc2.invalid", port: 8765)
            XCTFail("Unexpected success")
        } catch {
            XCTAssertEqual(error as? RobotTunnel.Failure, .credential)
        }
    }

    @MainActor func testOpeningTaskCanBeCancelled() async throws {
        let tunnel = fixture("read value")
        defer { tunnel.close() }
        let opening = Task { try await tunnel.open(host: "pc2.invalid", port: 8765) }
        try await Task.sleep(for: .milliseconds(30))
        opening.cancel()
        do {
            _ = try await opening.value
            XCTFail("Cancelled session succeeded")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    @MainActor func testTrashMatchesRequestEpisodeRuntimeAndExactReceipt() async throws {
        let id = UUID()
        let tunnel = fixture(#"""
        printf 'G1-MAC/1 %040d\n' 0
        result=missing
        while read action request recording runtime extra; do
            if [ "$action" != RECORD-TRASH ] || [ "$recording" != "\#(id.uuidString.lowercased())" ] ||
               [ "$runtime" != 123 ] || [ -n "$extra" ]; then exit 9; fi
            printf 'RECORD-RESULT %s %s 123 ok\n' "$recording" "$recording"
            printf 'RECORD-RESULT %s %s 123 ok\n' "$request" "$request"
            printf 'RECORD-RESULT %s %s 124 ok\n' "$request" "$recording"
            printf 'RECORD-RESULT %s %s 123 ok extra\n' "$request" "$recording"
            printf 'RECORD-RESULT %s %s 123 %s\n' "$request" "$recording" "$result"
            result=ok
        done
        """#)
        defer { tunnel.close() }
        _ = try await tunnel.open(host: "pc2.invalid", port: 8765)
        do {
            try await tunnel.trashRecording(id, runtime: 123)
            XCTFail("Accepted an unrelated success receipt")
        } catch {
            XCTAssertEqual(error as? RobotTunnel.TrashFailure, .missing)
        }
        try await tunnel.trashRecording(id, runtime: 123)
    }

    @MainActor func testTrashRejectsConcurrentRequestsAndCompletesOnDisconnect() async throws {
        let tunnel = fixture(#"""
        printf 'G1-MAC/1 %040d\n' 0
        while read action rest; do printf 'N17-LOG %s\n' "$action"; done
        """#)
        var commands = [String]()
        tunnel.onN17Log = { commands.append($0) }
        _ = try await tunnel.open(host: "pc2.invalid", port: 8765)
        defer { tunnel.close() }
        let request = Task { try await tunnel.trashRecording(UUID(), runtime: 1) }
        for _ in 0..<100 where commands.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(commands, ["RECORD-TRASH"])
        do {
            try await tunnel.trashRecording(UUID(), runtime: 1)
            XCTFail("Accepted two deletions at once")
        } catch {
            XCTAssertEqual(error as? RobotTunnel.TrashFailure, .busy)
        }
        tunnel.close()
        do {
            try await request.value
            XCTFail("Connection loss cannot confirm a deletion")
        } catch {
            XCTAssertEqual(error as? RobotTunnel.TrashFailure, .unknown)
        }
    }
}
