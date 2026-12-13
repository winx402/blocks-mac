import BlocksCore
import Darwin
import Foundation

enum DeviceCLI {
    static let help = """
    blocks device list [--json]
    blocks device ssh DEVICE [--account USER] [--batch] [-- COMMAND ...]
    \(cliText("DEVICE is a saved name, device ID or SSH entry ID. Commands after -- run in the remote shell.",
              "DEVICE 可填设备名、设备 ID 或 SSH 入口 ID。-- 后的命令在远端 Shell 执行。",
              "DEVICE は保存した名前、デバイス ID または SSH ID です。-- 以降はリモートシェルで実行します。"))
    """

    static func run(_ args: [String]) -> Never {
        if args.isEmpty || args == ["--help"] || args == ["help"] { print(help); exit(0) }
        let env = ProcessInfo.processInfo.environment
        if args.first == "_host" {
            guard args.count == 3, let pins = env["BLOCKS_DEVICE_PINS"] else { exit(1) }
            if let host = DeviceSSHAccess.knownHost(algorithm: args[1], key: args[2], pins: pins.components(separatedBy: ",")) {
                print(host)
            }
            exit(0)
        }
        do {
            let storage = try StorageEnvironment.appSupport()
            if args.first == "_ready" {
                guard let entry = UUID(uuidString: env["BLOCKS_DEVICE_ENTRY"] ?? ""),
                      let device = UUID(uuidString: env["BLOCKS_DEVICE_ID"] ?? ""),
                      let parent = Int32(env["BLOCKS_DEVICE_PID"] ?? "") else { exit(1) }
                try DeviceSSHSession.authenticated(entry: entry, device: device, parent: parent, in: storage)
                exit(0)
            }
            let directory = try DeviceSSHAccess(environment: storage)
            let active = DeviceSSHSession.active(in: storage)
            if args == ["list"] || args == ["list", "--json"] { emit(directory.list(sessions: active)) }
            guard args.first == "ssh", args.count >= 2 else { fail(help) }
            var batch = false
            var account: String?
            var rest = args.dropFirst(2)
            while let flag = rest.popFirst() {
                if flag == "--", !rest.isEmpty { break }
                if flag == "--batch", !batch { batch = true; continue }
                if flag == "--account", account == nil, let user = rest.popFirst(), !user.hasPrefix("-") {
                    account = user
                    continue
                }
                fail(help)
            }
            let route = try directory.resolve(args[1], account: account)
            try connect(route, batch: batch, command: Array(rest))
        } catch DeviceSSHAccess.Failure.ambiguous {
            fail(cliText("Ambiguous target. Use an SSH entry ID from device list.", "目标不唯一，请使用 device list 中的 SSH 入口 ID。", "SSH ID で接続先を指定してください。"))
        } catch DeviceSSHAccess.Failure.identityReview {
            fail(cliText("Review the server identity in Blocks.", "请先在设备档案中确认主机身份变化。", "ホストの変更を確認してください。"))
        } catch DeviceSSHAccess.Failure.needsVerification {
            fail(cliText("Verify the SSH login in Blocks first.", "请先在设备档案中验证该 SSH 账号。", "SSH ログインを検証してください。"))
        } catch {
            fail(cliText("Saved SSH configuration unavailable. Check device list.", "找不到可用的 SSH 配置，请检查设备列表。", "保存した SSH 設定を確認してください。"))
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(2)
    }

    private static func connect(_ route: DeviceSSHAccess.Route, batch: Bool, command: [String]) throws -> Never {
        guard let tool = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              !tool.contains(where: { "\"\\%\n\r".contains($0) }) else { throw DeviceSSHAccess.Failure.invalidRoute }
        let login = route.login
        var arguments = ["ssh", "-S", "none", "-l", login.username]
        if login.alias == nil { arguments += ["-F", "/dev/null", "-p", String(route.port)] }
        let env = [
            "BLOCKS_DEVICE_PINS": route.pins.joined(separator: ","),
            "BLOCKS_DEVICE_ENTRY": route.entry.uuidString,
            "BLOCKS_DEVICE_ID": route.device.uuidString,
            "BLOCKS_DEVICE_PID": String(getpid()), "BLOCKS_DEVICE_TOOL": tool
        ]
        for (key, value) in env {
            guard setenv(key, value, 1) == 0 else { throw DeviceSSHAccess.Failure.unavailable }
        }
        // No user-supplied host, username or remote command is interpolated into a local shell.
        var options = [
            "KnownHostsCommand=\"\(tool)\" device _host %t %K",
            "UserKnownHostsFile=/dev/null", "GlobalKnownHostsFile=/dev/null",
            "NoHostAuthenticationForLocalhost=no", "StrictHostKeyChecking=yes", "UpdateHostKeys=no", "VerifyHostKeyDNS=no", "CheckHostIP=no",
            "ControlMaster=no", "ControlPersist=no", "PermitLocalCommand=yes",
            "LocalCommand=exec \"$BLOCKS_DEVICE_TOOL\" device _ready",
            "RemoteCommand=none", "ClearAllForwardings=yes", "ForwardAgent=no", "ForwardX11=no",
            "Tunnel=no", "EscapeChar=none", "ForkAfterAuthentication=no", "ConnectionAttempts=1",
            "ConnectTimeout=12", "ServerAliveInterval=15", "ServerAliveCountMax=3"
        ]
        if batch { options.append("BatchMode=yes") }
        switch login.method {
        case "password": options += ["PreferredAuthentications=password", "PubkeyAuthentication=no"]
        case "privateKey": options += ["IdentitiesOnly=yes", "PreferredAuthentications=publickey", "IdentityAgent=none"]
        case "agent": options += ["IdentityFile=none", "PreferredAuthentications=publickey"]
        default: break
        }
        if let key = login.privateKeyPath, !key.isEmpty {
            let path = (key as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), !path.contains("\0"), setenv("BLOCKS_DEVICE_KEY", path, 1) == 0 else {
                throw DeviceSSHAccess.Failure.invalidRoute
            }
            options.append("IdentityFile=${BLOCKS_DEVICE_KEY}")
        } else if login.method == "privateKey" { throw DeviceSSHAccess.Failure.invalidRoute }
        arguments += options.map { "-o" + $0 }
        arguments += ["--", login.alias ?? route.host] + command
        var argv = arguments.map { strdup($0) } + [nil]
        guard argv.dropLast().allSatisfy({ $0 != nil }) else { throw DeviceSSHAccess.Failure.unavailable }
        execv("/usr/bin/ssh", &argv)
        throw DeviceSSHAccess.Failure.unavailable
    }
}
