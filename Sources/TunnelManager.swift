import Foundation

/// 管理 fudan-connect 子进程的生命周期。
/// 所有对外回调都切回主线程，UI 层直接更新即可。
final class TunnelManager {

    enum Phase: Equatable {
        case idle
        case launching
        case connected
        case failed(String)
    }

    private(set) var phase: Phase = .idle {
        didSet {
            guard oldValue != phase else { return }
            let p = phase
            DispatchQueue.main.async { [weak self] in
                self?.onPhase?(p)
            }
        }
    }

    private(set) var connectedAt: Date?

    /// 这次启动是「拿缓存会话静默试一次」而不是扫码换来的。
    /// 只影响界面措辞：两种情况下引擎看到的东西不一样。
    private(set) var silentAttempt = false

    var onPhase: ((Phase) -> Void)?
    var onLog: ((String) -> Void)?

    /// 缓存会话过期了，需要用户重新扫码。上层据此直接弹登录页。
    var onNeedsLogin: (() -> Void)?

    /// 引擎用这个退出码表示「缓存会话已失效」。必须与 `engine/main.go`
    /// 里的 `exitNeedsLogin` 一致；改一边就要改另一边。
    static let exitNeedsLogin: Int32 = 3

    private var process: Process?
    private var pipe: Pipe?
    private var watchdog: DispatchWorkItem?

    // MARK: 路径

    static var binaryURL: URL? {
        Bundle.main.url(forResource: "fudan-connect", withExtension: nil)
    }

    /// 会话文件的固定位置。连接时交给引擎，退出时按需删掉，
    /// 两处必须是同一个路径——所以只在这里拼一次。
    static var clientDataURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("FudanVPN", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("client_data.json")
    }

    // MARK: 登录状态

    static let rememberLoginKey = "RememberLogin"

    /// 是否把 aTrust 会话留在本机。
    ///
    /// 默认留：不留的话每次打开都要重新扫码，而扫码必须有人拿着手机。
    /// 文件是 0600，内容是服务端下发的会话 cookie，不是密码。
    static var rememberLoginWanted: Bool {
        UserDefaults.standard.object(forKey: rememberLoginKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: rememberLoginKey)
    }

    /// 本地是否存着上一次的会话。没存就别白起一次引擎。
    var hasSavedSession: Bool {
        Self.rememberLoginWanted
            && FileManager.default.fileExists(atPath: Self.clientDataURL.path)
    }

    /// 删掉本地会话，下次必须重新扫码。
    static func forgetSavedSession() {
        try? FileManager.default.removeItem(at: clientDataURL)
    }

    // MARK: 上游

    /// 是否把非校内流量交给本机另一个代理（Clash、Surge 之类）。
    ///
    /// 默认开启：浏览器被指到分流口之后，Google、ChatGPT 总得有个出口。
    /// 但当本程序自己被 Clash 当成上游（Clash 里把 fudan.edu.cn 指向 1082）
    /// 时必须关掉，否则判成 DIRECT 的域名会交回 Clash 再送回来，形成闭环。
    static let upstreamKey = "UpstreamProxyEnabled"

    static var upstreamWanted: Bool {
        UserDefaults.standard.object(forKey: upstreamKey) == nil
            ? true
            : UserDefaults.standard.bool(forKey: upstreamKey)
    }

    // MARK: 连接

    /// 起隧道。
    ///
    /// `code` 为 nil 表示「不扫码，只拿本地保存的会话试一次」。成功的话
    /// 连扫码页都不用打开；会话过期时引擎会以退出码 3 结束，再由
    /// `onNeedsLogin` 把用户领到登录页。
    func connect(code: String?) {
        guard process == nil else { return }
        guard let binary = Self.binaryURL else {
            phase = .failed("App 内缺少 fudan-connect 可执行文件")
            return
        }

        phase = .launching
        connectedAt = nil
        silentAttempt = (code == nil)

        let proc = Process()
        proc.executableURL = binary
        var args = [
            "-protocol",        "atrust",
            "-server",          "vpn.fudan.edu.cn",
            "-port",            "443",
            "-bind-interface",  Self.primaryInterface(),
            "-socks-bind",      "127.0.0.1:\(LocalPorts.tunnel)",
            "-http-bind",       "127.0.0.1:\(LocalPorts.http)",
            "-router-bind",     "127.0.0.1:\(LocalPorts.split)",
            "-router-rules",    SplitRules.fileURL.path,
            "-client-data-file", Self.clientDataURL.path
        ]

        if let code, !code.isEmpty {
            args += [
                "-auth-type",     "auth/httpsOauth2",
                "-login-domain",  "id.fudan.edu.cn",
                "-oauth2-code",   code
            ]
        } else {
            // 授权码是一次性的，重启 App 必然没有新的。让引擎只拿
            // client_data.json 里的 cookie 去问服务端「还认得我吗」。
            args += ["-reuse-session"]
        }

        // 本机还开着别的代理（Clash 之类）时，把非校内的流量顺着它出去。
        // 不然浏览器被指到 1082 之后，Google、ChatGPT 会被兜底规则判成直连，
        // 在墙内直接连不上——用户只能在「连校园网」和「用 GPT」之间二选一。
        if !Self.upstreamWanted {
            // 反过来用的时候必须关：Clash 把 fudan.edu.cn 指到 1082 之后，
            // 分流口里判成 DIRECT 的那几条（id、vpn）会交回 Clash，Clash 又
            // 按 fudan 规则送回来，就是 1082 -> 7890 -> 1082 的无限递归。
            args += ["-no-upstream"]
            emit("上游转发已关闭：非校内流量直接走本机网络（适合被 Clash 当作上游）")
        } else if let upstream = SystemProxy.upstreamProxyPort() {
            args += ["-dial-direct-proxy", "socks://127.0.0.1:\(upstream)"]
            emit("检测到本地代理 127.0.0.1:\(upstream)，非校内流量经它转发")
        } else {
            // 交给引擎自己找。用户常常先连 VPN 再开 Clash，
            // 端口定死在启动那一刻会漏掉「后开的代理」。
            args += ["-dial-direct-proxy", "auto"]
            emit("暂未发现其他代理，启动后会继续留意")
        }
        proc.arguments = args

        // Go 的 net/http 会自动读取这些变量。不清掉的话，
        // 连校内服务器的流量会被系统里配置的代理接管，绕出国再绕回来。
        var env = ProcessInfo.processInfo.environment
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
                    "http_proxy", "https_proxy", "all_proxy",
                    "NO_PROXY", "no_proxy"] {
            env.removeValue(forKey: key)
        }
        proc.environment = env

        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = outPipe
        self.pipe = outPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            self?.ingest(text)
        }

        proc.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self else { return }
                self.watchdog?.cancel()
                self.watchdog = nil
                self.pipe?.fileHandleForReading.readabilityHandler = nil
                self.pipe = nil
                self.process = nil
                self.connectedAt = nil

                // 退出码 3 是引擎约定的「缓存会话过期」。这不是故障：静默试
                // 的那一次失败本来就在预期内，交给上层弹登录页，别显示成
                // 「启动失败」吓人。
                if finished.terminationStatus == Self.exitNeedsLogin, self.phase == .launching {
                    self.phase = .idle
                    self.onNeedsLogin?()
                    return
                }

                switch self.phase {
                case .connected:
                    self.phase = .failed("隧道已断开（退出码 \(finished.terminationStatus)）")
                case .launching:
                    self.phase = .failed("启动失败（退出码 \(finished.terminationStatus)）")
                default:
                    break
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            startPortWatchdog()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    func disconnect() {
        watchdog?.cancel()
        watchdog = nil
        pipe?.fileHandleForReading.readabilityHandler = nil
        pipe = nil
        process?.terminate()
        process = nil
        connectedAt = nil
        silentAttempt = false
        phase = .idle
        emit("已手动断开")
    }

    // MARK: 日志

    /// 引擎自报的名字统一换成本项目的名字。
    ///
    /// 隧道引擎是基于 zju-connect 的实现（见 README 的致谢），它启动时会打印
    /// "Start ZJU Connect v1.3.1" 这类自带品牌名的日志。界面上不该出现别人的
    /// 名字，所以在日志出口统一改名——改的是显示文本，不动二进制。
    ///
    /// 不改二进制的原因：Go 的字符串常量是「指针 + 编译期常量长度」，
    /// 换长度会打出乱码，等长替换又要在 arm64 上重新做 ad-hoc 签名，
    /// 而且上游一升级就白改。日志层改名没有这些代价。
    private static let displayRenames: [(from: String, to: String)] = [
        ("Start ZJU Connect", "Start FDU Connect"),
        ("ZJU Connect",       "FDU Connect"),
        ("ZJU-Connect",       "FDU Connect"),
        ("zju-connect",       "fdu-connect")
    ]

    static func displayText(_ line: String) -> String {
        var result = line
        for pair in displayRenames {
            result = result.replacingOccurrences(of: pair.from, with: pair.to)
        }
        return result
    }

    private func ingest(_ text: String) {
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            // 去掉 "2026/11/01 18:30:00 " 前缀
            let raw_body: String
            if line.count > 21, line[line.index(line.startIndex, offsetBy: 4)] == "/" {
                raw_body = String(line.dropFirst(20)).trimmingCharacters(in: .whitespaces)
            } else {
                raw_body = line
            }
            // 先判定状态再用显示文本，避免改名影响关键字匹配
            let body = Self.displayText(raw_body)

            if phase == .launching,
               body.contains("SOCKS") || body.contains("listening") || body.contains("HTTP proxy") {
                connectedAt = Date()
                phase = .connected
            }

            if Self.shouldSurfaceEngineLog(body) {
                emit(body)
            }
        }
    }

    /// 只把对排错有价值的引擎日志推到界面（拨号失败、ACL 拒绝、规则重载、错误等），
    /// 避免每条普通连接刷屏把日志框撑爆。
    private static func shouldSurfaceEngineLog(_ line: String) -> Bool {
        let lower = line.lowercased()
        let keywords = [
            "隧道拨号失败", "直连代理不可用", "已重载分流规则", "规则文件有错",
            "acl:", "failed", "error", "refused", "unreachable", "timeout", "shutdown"
        ]
        return keywords.contains { lower.contains($0) }
    }

    private func emit(_ line: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?(line)
        }
    }

    /// 兜底：日志里没有可直接匹配的关键字时，直接探 1080 端口。
    private func startPortWatchdog() {
        let item = DispatchWorkItem { [weak self] in
            for _ in 0..<40 {
                guard let self, self.phase == .launching else { return }
                if Self.portIsOpen(port: 1080) {
                    self.connectedAt = Date()
                    self.phase = .connected
                    return
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        watchdog = item
        DispatchQueue.global(qos: .utility).async(execute: item)
    }

    private static func portIsOpen(port: Int) -> Bool {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    // MARK: 网卡

    /// 默认路由所用的物理网卡。
    /// 把 VPN 底层连接钉在这块网卡上，就完全绕开了 Clash 的 TUN ——
    /// 既不会被送到国外节点绕一圈，也不会触发官方 issue #57 里的死循环。
    static func primaryInterface() -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/route")
        proc.arguments = ["-n", "get", "default"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return "en0" }
        proc.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return "en0" }

        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("interface:") {
                let name = trimmed
                    .replacingOccurrences(of: "interface:", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if !name.isEmpty && !name.hasPrefix("utun") && !name.hasPrefix("lo") {
                    return name
                }
            }
        }
        return "en0"
    }
}
