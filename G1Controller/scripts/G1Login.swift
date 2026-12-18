import Foundation
import Darwin

// Parse only OpenSSH's account password and first-use host-key questions.
// Neither the full prompt nor any SSH-provided annotations enter the UI.
enum LoginRequest: Equatable {
    case password
    case trust(String)

    static func parse(_ prompt: String, host: String, kind: String?) -> LoginRequest? {
        guard prompt.utf8.count <= 8192, (1...253).contains(host.utf8.count),
              host.range(of: #"^[A-Za-z0-9.:-]+\z"#, options: .regularExpression) != nil else { return nil }
        let message = prompt.replacingOccurrences(of: "\r\n", with: "\n")
        guard message.utf8.allSatisfy({ $0 == 10 || $0 == 9 || (32...126).contains($0) }) else { return nil }
        let lines = message.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let target = host.lowercased()
        if lines.count == 1, kind == nil, lines[0].hasPrefix("unitree@"),
           lines[0].lowercased() == "unitree@\(target)'s password:" { return .password }
        guard kind == nil || kind == "confirm", lines.count >= 3,
              lines.last?.lowercased() == "are you sure you want to continue connecting (yes/no/[fingerprint])?",
              matchesHost(lines[0].lowercased(), target: target) else { return nil }

        // OpenSSH 10.5 prints "is: SHA256:..." while older versions print
        // "is SHA256:...". Keep every digest character, including the last.
        let candidates = lines.dropFirst().dropLast().filter { $0.lowercased().contains("key fingerprint") }
        guard candidates.count == 1, let line = candidates.first,
              line.range(of: #"^[A-Za-z0-9_@.-]{1,64} key fingerprint is:? SHA256:[A-Za-z0-9/+]{43}\.?\z"#,
                         options: [.caseInsensitive, .regularExpression]) != nil else { return nil }
        let algorithm = line.prefix { $0 != " " }
        let digest = (line.hasSuffix(".") ? line.dropLast() : line[...]).suffix(43)
        return .trust("\(algorithm) SHA256:\(digest)")
    }

    private static func matchesHost(_ line: String, target: String) -> Bool {
        let prefix = "the authenticity of host '", suffix = "' can't be established"
        let header = line.hasSuffix(".") ? line.dropLast() : line[...]
        guard header.hasPrefix(prefix), header.hasSuffix(suffix) else { return false }
        let name = header.dropFirst(prefix.count).dropLast(suffix.count)
        if name == target { return true }
        guard name.hasPrefix(target + " ("), name.hasSuffix(")") else { return false }
        let address = String(name.dropFirst(target.count + 2).dropLast())
        guard !address.contains("%"), let resolved = ipBytes(address) else { return false }
        // IPv6 literals may have equivalent expanded and compressed spellings.
        if let literal = ipBytes(target) { return literal == resolved }
        return true
    }

    private static func ipBytes(_ address: String) -> [UInt8]? {
        let ipv6 = address.contains(":")
        var bytes = [UInt8](repeating: 0, count: ipv6 ? 16 : 4)
        return inet_pton(ipv6 ? AF_INET6 : AF_INET, address, &bytes) == 1 ? bytes : nil
    }
}

enum AskpassSource {
    private static func path(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        guard pid > 1, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func allowed(_ env: [String: String], parent: pid_t) -> Bool {
        env["G1_SSH_ASKPASS"] == "1" && isatty(STDOUT_FILENO) == 0 && path(parent) == "/usr/bin/ssh"
    }
}

#if !G1_LOGIN_TEST
import AppKit

let env = ProcessInfo.processInfo.environment
let parent=getppid()
guard CommandLine.arguments.count == 2, AskpassSource.allowed(env, parent: parent),
      let host=env["G1_SSH_HOST"], let request=LoginRequest.parse(CommandLine.arguments[1],
          host: host, kind: env["SSH_ASKPASS_PROMPT"]) else { exit(1) }
let app=NSApplication.shared
// Give the login prompt its own app identity so it can be found again with Command-Tab.
app.setActivationPolicy(.regular)
let dialog=NSAlert()
let secure=NSSecureTextField(frame:NSRect(x:0,y:0,width:310,height:26))
if case .trust(let firstKey) = request {
    dialog.messageText="首次连接 \(host)"
    dialog.informativeText="请与 PC2 的 SSH 主机指纹核对。确认一致后，Mac 会记住这台机器人。\n\n"+firstKey
    dialog.addButton(withTitle:"取消")
    dialog.addButton(withTitle:"信任并连接")
} else {
    dialog.messageText="登录 G1 机器人"
    dialog.informativeText="请输入 unitree@\(host) 的 SSH 登录密码。密码仅用于本次连接。"
    secure.placeholderString="机器人账户密码"
    dialog.accessoryView=secure
    dialog.addButton(withTitle:"登录")
    dialog.addButton(withTitle:"取消")
    dialog.window.initialFirstResponder=secure
}
dialog.window.level = .floating
app.activate(ignoringOtherApps:true)
let timer=Timer(timeInterval:0.4,repeats:true) { _ in
    if getppid() != parent { exit(1) }
}
RunLoop.main.add(timer,forMode:.modalPanel)
let result=dialog.runModal()
guard getppid()==parent, AskpassSource.allowed(env, parent: parent) else { exit(1) }
if case .trust = request {
    guard result == .alertSecondButtonReturn else { exit(1) }
    FileHandle.standardOutput.write(Data("yes\n".utf8))
} else {
    guard result == .alertFirstButtonReturn, !secure.stringValue.isEmpty,
          !secure.stringValue.contains(where: { $0.isNewline || $0 == "\0" }) else { exit(1) }
    FileHandle.standardOutput.write(Data((secure.stringValue+"\n").utf8))
    secure.stringValue=""
}
exit(0)
#endif
