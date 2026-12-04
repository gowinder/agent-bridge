// Agent Bridge menu bar app: shows who is connected to the local bridge, and
// lets you cut a device off or revoke its credential without a terminal.
import AppKit
import CoreImage
import Darwin
import Foundation
import UserNotifications

let appName = "Agent Bridge"

struct DeviceInfo: Decodable {
    let deviceId: String
    let name: String
    let createdAt: Double
    let expiresAt: Double?
    let revokedAt: Double?
    let lastSeenAt: Double?
    /// MCP 客户端自报的类型；旧 Bridge 的 /status 没有这个字段，必须可选。
    let clientType: String?
    let online: Bool
    /// 最近操作日志，最新的在最前面。
    let log: [String]?
}

struct ConnectionInfo: Decodable {
    let channel: String
    let kind: String
    let deviceId: String?
    let name: String?
    let since: Double
}

struct PairingInfo: Decodable {
    let channel: String
    let code: String?
    let since: Double
}

struct DevtoolsCapabilityInfo: Decodable {
    let enabled: Bool
    let expiresAt: Double?
}

/// File browsing (read-only, one project) and command execution (can write) switch separately.
struct DevtoolsInfo: Decodable {
    let files: DevtoolsCapabilityInfo?
    let terminal: DevtoolsCapabilityInfo?
}

/// 客户端发来的一条用户消息：谁发的、发到哪个会话、正文前 500 字。
struct ReceivedMessage: Decodable {
    let at: Double
    let deviceId: String
    let deviceName: String
    let sessionId: String
    let title: String?
    let project: String?
    let agent: String?
    let text: String
}

/// 白名单里的一个托管目录。
struct HostedDir: Decodable {
    let path: String
    /// false = 目录已经被删掉了，记录还留着（可以移除）。
    let exists: Bool
    /// 用这个目录的托管会话数。
    let sessionCount: Int
    /// 目录到底能不能读：ok / denied / pending / unknown（老 Bridge 没有这个字段）。
    let auth: String?

    /// 老 Bridge 的 `/hosted` 给的是路径字符串数组，读出来当「存在、0 个会话」，设定页不至于空掉。
    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let path = try? single.decode(String.self) {
            self.init(path: path, exists: true, sessionCount: 0)
            return
        }
        let keyed = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            path: try keyed.decode(String.self, forKey: .path),
            exists: try keyed.decodeIfPresent(Bool.self, forKey: .exists) ?? true,
            sessionCount: try keyed.decodeIfPresent(Int.self, forKey: .sessionCount) ?? 0,
            auth: try keyed.decodeIfPresent(String.self, forKey: .auth)
        )
    }

    init(path: String, exists: Bool, sessionCount: Int, auth: String? = nil) {
        self.path = path
        self.exists = exists
        self.sessionCount = sessionCount
        self.auth = auth
    }

    private enum CodingKeys: String, CodingKey {
        case path, exists, sessionCount, auth
    }
}

/// 托管会话的设定，对应状态目录里的 hosted.json。
struct HostedConfig: Decodable {
    let allowBypassPermissions: Bool
    let dirs: [HostedDir]
    let idleTimeoutMs: Double
}

/// 从上往下排的容器。设定页内容比窗口高，滚动时非 flipped 的 documentView 会贴着底边显示。
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 多行说明文字。
///
/// Auto Layout 下 NSTextField 的换行高度依赖 `preferredMaxLayoutWidth`：宽度由约束决定、
/// 这个值却是 0 时，字段会按「一行」上报固有尺寸，后面几行就被裁掉。这里在每次布局时
/// 把真实宽度同步回去，高度因此总是被换行结果撑开。
final class WrappingLabel: NSTextField {
    init(_ text: String, size: CGFloat = 11.5, color: NSColor = .secondaryLabelColor) {
        super.init(frame: .zero)
        stringValue = text
        font = .systemFont(ofSize: size)
        textColor = color
        isEditable = false
        isSelectable = false
        isBordered = false
        drawsBackground = false
        usesSingleLineMode = false
        lineBreakMode = .byWordWrapping
        maximumNumberOfLines = 0
        cell?.wraps = true
        cell?.isScrollable = false
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        // 初值不能是 0：为 0 时固有宽度等于「一整行文字」，会把窗口撑到比设定尺寸更宽。
        preferredMaxLayoutWidth = 240
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        if bounds.width > 0, preferredMaxLayoutWidth != bounds.width {
            preferredMaxLayoutWidth = bounds.width
            super.layout()
        }
    }
}

/// 动态系统色只有绘制那一刻才有明确外观：`.cgColor` 提前赋给 layer，会把赋值时刻
/// （视图还没挂进窗口时）的解析结果——通常是浅色——冻进 layer；深色窗口里卡片
/// 就永远是白的，而文字跟着 effectiveAppearance 重新解析成白色，白字落在白卡上。
/// 设定页的卡片、描边统一走这里：updateLayer 是绘制路径，每次重画都按本视图的
/// effectiveAppearance 现解析，系统外观切换时 AppKit 会自动触发重画。
class DynamicLayerView: NSView {
    var applyLayerColors: ((NSView) -> Void)?
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        super.updateLayer()
        if let applyLayerColors {
            applyLayerColors(self)
        }
    }
    // AppKit 切外观时会自动失效绘制，但头文件没有明文承诺；这里显式补一次
    // needsDisplay，把「外观变化一定重画」从隐式依赖变成保证。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// 设定页的分组卡片：内容从上往下排（isFlipped），底色按绘制时刻的外观解析。
final class DynamicCardView: DynamicLayerView {
    override var isFlipped: Bool { true }
}

/// NSScrollView 自己管理绘制路径，不能改成 updateLayer；改成外观变化时补一次重着色。
final class DynamicLayerScrollView: NSScrollView {
    var applyLayerColors: ((NSView) -> Void)?
    // 挂窗时补一次重着色：初写发生在视图尚未入窗、effectiveAppearance 可能还是
    // 默认值的时候，这里显式保证真正进入窗口后立即用对的颜色。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            applyLayerColors?(self)
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerColors?(self)
    }
}

struct Snapshot: Decodable {
    let version: String
    let hostName: String
    let roomId: String
    let webUrl: String
    let relayOnline: Bool
    let bridgePid: Int
    let devices: [DeviceInfo]
    let connections: [ConnectionInfo]
    let devtools: DevtoolsInfo?
    let hostLog: [String]?
    let pairings: [PairingInfo]?
    let error: String?
}

struct BridgeInfo: Decodable {
    let initialized: Bool
    let relayUrl: String?
    let roomId: String?
    let webUrl: String?
    let hostName: String?
    let stateDir: String
    let version: String
}

enum AdminError: LocalizedError {
    case notConfigured(String)
    case http(Int, String)
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured(let detail): return detail
        case .http(let code, let body): return TF(T("管理接口返回 %d：%@"), code, body)
        case .transport(let detail): return detail
        }
    }
}

final class AdminClient {
    static let stateDir: URL = {
        if let home = ProcessInfo.processInfo.environment["AGENT_BRIDGE_HOME"], !home.isEmpty {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        // 预览版与正式版各用一份状态目录，名字由 build.sh 写进 Info.plist：
        // 桥的数据库、白名单、托管会话都不会互相覆盖，也能同时跑两份。
        let name = (Bundle.main.object(forInfoDictionaryKey: "AgentBridgeStateDir") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "AgentBridge"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(name)", isDirectory: true)
    }()

    static let portFileName = "admin-port"

    /// 中继地址在启动时从 `agent-bridge info` 读到，用来区分 preview / 生产默认端口。
    static var relayHint: String?

    static var port: Int {
        if let raw = ProcessInfo.processInfo.environment["AGENT_BRIDGE_ADMIN_PORT"],
           let value = validPort(Int(raw.trimmingCharacters(in: .whitespaces))) {
            return value
        }
        return readPortFile() ?? defaultPort
    }

    /// 环境变量存在时菜单栏保存的端口不生效，设置界面要据此提示。
    static var hasPortEnv: Bool {
        guard let raw = ProcessInfo.processInfo.environment["AGENT_BRIDGE_ADMIN_PORT"] else { return false }
        return validPort(Int(raw.trimmingCharacters(in: .whitespaces))) != nil
    }

    private static func validPort(_ value: Int?) -> Int? {
        guard let value, value >= 1024, value <= 65_535 else { return nil }
        return value
    }

    static var defaultPort: Int {
        let relay = relayHint ?? UserDefaults.standard.string(forKey: "relayUrl")
        return isPreviewRelay(relay) ? 47826 : 47825
    }

    static func isPreviewRelay(_ relay: String?) -> Bool {
        guard let relay, !relay.isEmpty else { return false }
        let host = URL(string: relay)?.host ?? relay
        return host.range(of: "preview", options: .caseInsensitive) != nil
            || host.range(of: "staging", options: .caseInsensitive) != nil
    }

    static func readPortFile() -> Int? {
        let path = stateDir.appendingPathComponent(portFileName)
        guard let text = try? String(contentsOf: path, encoding: .utf8) else { return nil }
        return validPort(Int(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    static func savePort(_ port: Int) throws {
        guard let value = validPort(port) else {
            throw AdminError.transport(T("端口必须在 1024–65535 之间"))
        }
        try FileManager.default.createDirectory(
            at: stateDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = stateDir.appendingPathComponent(portFileName)
        try "\(value)\n".write(to: path, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }

    /// 删掉保存的端口，回到按中继环境取默认值。
    static func clearPort() {
        try? FileManager.default.removeItem(at: stateDir.appendingPathComponent(portFileName))
    }

    private func token() throws -> String {
        let path = Self.stateDir.appendingPathComponent("admin-token")
        guard let text = try? String(contentsOf: path, encoding: .utf8) else {
            throw AdminError.notConfigured(TF(T("Bridge 还没启动过，找不到管理令牌（%@）"), path.path))
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            throw AdminError.notConfigured(TF(T("管理令牌为空：%@"), path.path))
        }
        return trimmed
    }

    func request(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> Data {
        let token = try token()
        guard let url = URL(string: "http://127.0.0.1:\(Self.port)\(path)") else {
            throw AdminError.transport(T("管理接口地址无效"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 6
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                throw AdminError.http(code, String(data: data, encoding: .utf8) ?? "")
            }
            return data
        } catch let error as AdminError {
            throw error
        } catch {
            throw AdminError.transport(TF(T("Bridge 未响应（127.0.0.1:%d）"), Self.port))
        }
    }

    func status() async throws -> Snapshot {
        let data = try await request("GET", "/status")
        return try JSONDecoder().decode(Snapshot.self, from: data)
    }

    func disconnect(_ deviceId: String) async throws {
        _ = try await request("POST", "/devices/\(deviceId)/disconnect")
    }

    func revoke(_ deviceId: String) async throws {
        _ = try await request("POST", "/devices/\(deviceId)/revoke")
    }

    @discardableResult
    func disconnectAll() async throws -> Int {
        let data = try await request("POST", "/devices/disconnect-all")
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["closed"] as? Int ?? 0
    }

    func revokeAll() async throws -> (revoked: Int, failed: [String]) {
        let data = try await request("POST", "/devices/revoke-all")
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (
            object?["revoked"] as? Int ?? 0,
            object?["failed"] as? [String] ?? []
        )
    }

    func invite() async throws -> String {
        let data = try await request("POST", "/invite", body: ["ttlSeconds": 300])
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = object["url"] as? String else {
            throw AdminError.transport(T("邀请响应无法解析"))
        }
        return url
    }

    /// Turns one remote capability on or off. `ttl` nil keeps it on until turned off.
    func setDevtools(capability: String, enabled: Bool, ttlSeconds: Double?) async throws {
        var body: [String: Any] = ["capability": capability, "enabled": enabled]
        if let ttlSeconds { body["ttlSeconds"] = ttlSeconds }
        _ = try await request("POST", "/devtools", body: body)
    }

    /// 最近从客户端发过来的用户消息；`since` 是毫秒时间戳，0 表示取最近一批。
    func messages(since: Double) async throws -> [ReceivedMessage] {
        let data = try await request("GET", "/messages?since=\(Int(since))")
        struct Payload: Decodable { let messages: [ReceivedMessage] }
        return try JSONDecoder().decode(Payload.self, from: data).messages
    }

    @discardableResult
    func purgeRevoked() async throws -> (purged: Int, failed: [String]) {
        let data = try await request("POST", "/devices/purge-revoked")
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (object?["purged"] as? Int ?? 0, object?["failed"] as? [String] ?? [])
    }

    func hostedConfig() async throws -> HostedConfig {
        let data = try await request("GET", "/hosted")
        return try JSONDecoder().decode(HostedConfig.self, from: data)
    }

    func setHostedAllowBypass(_ enabled: Bool) async throws -> HostedConfig {
        let data = try await request("POST", "/hosted", body: ["allowBypassPermissions": enabled])
        return try JSONDecoder().decode(HostedConfig.self, from: data)
    }

    /// 菜单栏自己的动作也记进本机操作日志；改设置那些 Bridge 自己会记。
    func log(_ line: String) {
        Task { _ = try? await request("POST", "/log", body: ["line": line]) }
    }

    /// 这台机器上已有工程的目录，用于把白名单一次配好。
    func projectDirs() async throws -> [String] {
        let data = try await request("GET", "/projects")
        struct Payload: Decodable { let dirs: [String] }
        return try JSONDecoder().decode(Payload.self, from: data).dirs
    }

    /// 整份替换托管白名单：远程设备没有这条通路，只有本机 admin 接口能改。
    func setHostedDirs(_ dirs: [String], probe: [String] = []) async throws -> HostedConfig {
        var body: [String: Any] = ["dirs": dirs]
        // 显式要求 Bridge 重新探一次这些目录：已在白名单但没授权时，重新添加是唯一的补救动作。
        if !probe.isEmpty { body["probe"] = probe }
        let data = try await request("POST", "/hosted", body: body)
        return try JSONDecoder().decode(HostedConfig.self, from: data)
    }

    /// 复核整份白名单的授权状态（不修改配置）：打开设定时用，人就在机器前，弹窗才不突兀。
    func reprobeHostedDirs() async throws -> HostedConfig {
        let data = try await request("POST", "/hosted", body: ["reprobe": true])
        return try JSONDecoder().decode(HostedConfig.self, from: data)
    }
}

/// Runs the bridge CLI for the two things the admin API cannot answer: whether
/// this state directory is initialized at all, and `init` itself.
enum BridgeCLI {
    struct Result {
        let code: Int32
        let output: String
        let error: String
    }

    /// DMG 安装版把运行时和 CLI 放在 Contents/Resources 里，源码树和本机 Node 都不需要。
    static func bundledPath(_ relative: String) -> String? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let path = resources.appendingPathComponent(relative).path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    static func nodePath() -> String? {
        if let explicit = ProcessInfo.processInfo.environment["AGENT_BRIDGE_NODE"],
           FileManager.default.isExecutableFile(atPath: explicit) {
            return explicit
        }
        if let bundled = bundledPath("node/bin/node"),
           FileManager.default.isExecutableFile(atPath: bundled) {
            return bundled
        }
        for candidate in ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        let nvm = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nvm/versions/node")
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm.path).sorted(by: >) {
            for version in versions {
                let path = nvm.appendingPathComponent("\(version)/bin/node").path
                if FileManager.default.isExecutableFile(atPath: path) { return path }
            }
        }
        // GUI apps get a minimal PATH; ask the login shell where node lives.
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-lc", "command -v node"]
        let pipe = Pipe()
        shell.standardOutput = pipe
        shell.standardError = FileHandle.nullDevice
        try? shell.run()
        shell.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return path.isEmpty || !FileManager.default.isExecutableFile(atPath: path) ? nil : path
    }

    /// env override, else the CLI bundled into the app, else the source tree in Info.plist.
    static func scriptPath() -> String? {
        if let bin = ProcessInfo.processInfo.environment["AGENT_BRIDGE_BIN"], !bin.isEmpty,
           FileManager.default.fileExists(atPath: bin) {
            return bin
        }
        if let bundled = bundledPath("bridge/apps/bridge/dist/main.js") {
            return bundled
        }
        guard let repo = Bundle.main.object(forInfoDictionaryKey: "AgentBridgeRepo") as? String else {
            return nil
        }
        let path = (repo as NSString).appendingPathComponent("apps/bridge/dist/main.js")
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    static func run(_ args: [String], timeout: TimeInterval = 20) -> Result? {
        guard let node = nodePath(), let script = scriptPath() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [script] + args
        var environment = ProcessInfo.processInfo.environment
        environment["AGENT_BRIDGE_HOME"] = AdminClient.stateDir.path
        process.environment = environment
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err

        do {
            try process.run()
        } catch {
            return Result(code: -1, output: "", error: error.localizedDescription)
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            process.terminate()
            return Result(code: -2, output: "", error: T("命令超时"))
        }
        let output = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let error = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return Result(code: process.terminationStatus, output: output, error: error)
    }

    /// True when something already listens on the local admin port, even if it
    /// does not accept this state directory's token.
    static func adminPortBusy(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }

    /// 本包里携带的 Bridge 版本（`Resources/bridge/package.json`）。开发时用
    /// `AGENT_BRIDGE_BIN` 指到源码树，读不到就返回 nil，跳过版本核对。
    static func bundledVersion() -> String? {
        guard let path = Bundle.main.resourceURL?.appendingPathComponent("bridge/package.json"),
              let data = try? Data(contentsOf: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = json["version"] as? String,
              !version.isEmpty
        else { return nil }
        return version
    }

    static func info() -> BridgeInfo? {
        guard let result = run(["info"], timeout: 8), result.code == 0 else { return nil }
        let line = result.output.split(separator: "\n").last.map(String.init) ?? result.output
        guard let data = line.data(using: .utf8) else { return nil }
        guard let info = try? JSONDecoder().decode(BridgeInfo.self, from: data) else { return nil }
        // 端口默认值要跟中继环境一致：preview 47826、生产 47825。
        AdminClient.relayHint = info.relayUrl
        return info
    }
}

func relativeTime(_ millis: Double?) -> String {
    guard let millis, millis > 0 else { return T("从未连接") }
    let seconds = max(0, Date().timeIntervalSince1970 - millis / 1000)
    if seconds < 60 { return T("刚刚") }
    if seconds < 3600 { return TF(T("%d 分钟前"), Int(seconds / 60)) }
    if seconds < 86_400 { return TF(T("%d 小时前"), Int(seconds / 3600)) }
    return TF(T("%d 天前"), Int(seconds / 86_400))
}

// AppKit 的 UI 只能在主线程碰：`Task { }` 在 await 之后会跑到协作后台线程上，
// 之前在后台线程 new NSAlert 会直接抛 NSException（NSWindow 非主线程初始化）→ SIGABRT。
// 整类标 @MainActor，让所有 Task 继承主 actor 隔离。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // 顶层代码创建 delegate 时不在主 actor 上下文里，初始化本身不碰 UI，所以放行。
    nonisolated override init() {
        super.init()
    }

    private let client = AdminClient()
    /// 旧 Bridge 只处理一次，别在 5 秒一轮的刷新里反复重启。
    private var staleBridgeHandled = false
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var snapshot: Snapshot?
    private var bridge: BridgeInfo?
    private var reachable = false
    private var lastError: String?
    private var bridgeProcess: Process?
    private var bridgeStartedAt: Date?
    private var autoStartAttempted = false
    private var pairWindow: NSWindow?
    private var pairTimer: Timer?
    private var pairCodeLabel: NSTextField?
    private var pairStatusLabel: NSTextField?
    private var pairUrlLabel: NSTextField?
    private var pairLink = ""
    private var pairDeviceCountBefore = 0
    private var pairSawChannel = false
    private var pairOpenedAt: Double = 0
    private let updater = Updater()
    private var updateTimer: Timer?
    private var promptedUpdate: String?

    // 设定窗口与消息气泡
    private var settingsWindow: NSWindow?
    private let sleepAssertion = SleepAssertionManager()
    private var settingsSegmented: NSSegmentedControl?
    private var settingsPages: [NSView] = []
    private var settingsStatusDot: NSView?
    /// 状态点当前颜色（动态色）：renderSettings 只改这里，由 dot 的 updateLayer 按绘制时刻外观解析。
    private var settingsStatusColor: NSColor = .systemGray
    private var settingsStatusLabel: NSTextField?
    private var settingsRelayLabel: NSTextField?
    private var settingsRoomLabel: NSTextField?
    private var settingsStateDirLabel: NSTextField?
    private var settingsPortLabel: NSTextField?
    private var settingsBypassSwitch: NSSwitch?
    private var settingsDirsDoc: FlippedView?
    private var settingsDirsScroll: NSScrollView?
    /// 「确认中…」的轮询计数：设置页关掉后不该继续无限重拉。
    private var settingsAuthTicks = 0
    private var settingsAddDirButton: NSButton?
    private var settingsImportDirsButton: NSButton?
    private var settingsIdleLabel: NSTextField?
    private var settingsFilesSwitch: NSSwitch?
    private var settingsTerminalSwitch: NSSwitch?
    private var settingsExpiryReminderSwitch: NSSwitch?
    private var settingsMessageBubbleSwitch: NSSwitch?
    private var settingsPreventSleepSwitch: NSSwitch?
    private var settingsAutoUpdateSwitch: NSSwitch?
    private var settingsReleaseUpgradeSwitch: NSSwitch?
    private var autoUpdateTimer: Timer?
    /// 自动更新失败（网络、没有写权限）后先退避一小时，别每 10 分钟重试一遍。
    private var autoUpdateBackoffUntil: Date?

    /// 打开后在后台每 10 分钟查一次，有新版本直接下载装上，不弹确认。
    private var autoUpdateEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "autoUpdateEnabled") as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: "autoUpdateEnabled") }
    }
    /// 已经提醒过的「能力 + 到期时间」，refresh 每 5 秒跑一次，不能重复弹。
    private var expiryReminded: Set<String> = []
    private let expiryReminderLeadMs: Double = 30 * 60 * 1000

    /// 远程工具到期前 30 分钟是否发系统通知；默认开。
    private var expiryReminderEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "devtoolsExpiryReminder") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "devtoolsExpiryReminder") }
    }

    /// 网页发来消息时在状态图标下方弹的那个气泡。默认开，关掉后消息只进「日志」页。
    private var messageBubbleEnabled: Bool {
        get { UserDefaults.standard.object(forKey: "messageBubbleEnabled") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "messageBubbleEnabled") }
    }

    /// 阻止系统空闲睡眠。默认关：多数人只有跑长任务时才需要。
    private var preventSystemSleep: Bool {
        get { UserDefaults.standard.bool(forKey: SleepAssertionManager.defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: SleepAssertionManager.defaultsKey) }
    }
    private var settingsTable: NSTableView?
    private var settingsCountLabel: NSTextField?
    private var settingsEmptyLabel: NSTextField?
    private var settingsSearch: NSSearchField?
    private var messageFilter = ""
    private var hostedConfig: HostedConfig?
    private var messageLog: [ReceivedMessage] = []
    private var lastMessageAt: Double = 0
    private var messageTimer: Timer?
    private var bubbleWindow: NSWindow?
    private var bubbleToken = 0

    /// 预览版以前和正式版共用一个 bundle id，分开之后偏好会留空（自动更新、到期提醒、
    /// 输入校正都得重新勾一遍）。第一次启动时从旧 domain 搬一次，中继地址不搬：
    /// 预览版连的是 preview 中继，搬过来会指错环境。
    private func migratePreviewDefaults() {
        guard let id = Bundle.main.bundleIdentifier, id.hasSuffix(".preview") else { return }
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "previewDefaultsMigrated") == nil else { return }
        let legacy = defaults.persistentDomain(forName: "dev.agent-bridge.menubar") ?? [:]
        for (key, value) in legacy where key != "relayUrl" && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: "previewDefaultsMigrated")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migratePreviewDefaults()
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = statusIcon()
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        paint()
        updater.onChange = { [weak self] in self?.paint() }
        Task {
            // 先读一次 info，端口默认值要靠中继地址区分 preview / 生产。
            if bridge == nil { bridge = BridgeCLI.info() }
            await refresh()
            autoStartBridgeIfIdle()
        }
        // 提醒是默认开着的：启动时要先把通知权限拿到，否则到点也弹不出来。
        if expiryReminderEnabled { requestNotificationPermission() }
        // 开机恢复「阻止系统休眠」：偏好开着就立刻拿电源断言。
        sleepAssertion.apply(preventSystemSleep)
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            await checkForUpdates(automatic: true)
        }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { await self?.checkForUpdates(automatic: true) }
        }
        // 只看这之后到达的消息：刚启动时不该把历史消息全弹一遍。
        lastMessageAt = Date().timeIntervalSince1970 * 1000
        messageTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { await self?.pollMessages() }
        }
        scheduleAutoUpdate()
    }

    /// 预览版和正式版在菜单栏上换个图标，扫一眼就知道装的是哪一个。
    private func statusIcon() -> NSImage? {
        let name = Updater.currentVersionIsPrerelease ? "testtube.2" : "antenna.radiowaves.left.and.right"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "Agent Bridge")
            ?? NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: "Agent Bridge")
        image?.isTemplate = true
        return image
    }

    /// 版本号后面跟的通道名：菜单版本行用。
    private func channelLabel() -> String {
        Updater.currentVersionIsPrerelease ? T("预览版") : T("正式版")
    }

    // MARK: - 自动更新

    /// 打开时每 10 分钟查一次并直接安装；关掉就停掉定时器。
    private func scheduleAutoUpdate() {
        autoUpdateTimer?.invalidate()
        autoUpdateTimer = nil
        guard autoUpdateEnabled else { return }
        // 启动后先等一会：初始化、配对和首轮状态刷新都比更新更该先跑。
        Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await autoUpdateTick()
        }
        autoUpdateTimer = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            Task { await self?.autoUpdateTick() }
        }
    }

    private func autoUpdateTick() async {
        guard autoUpdateEnabled, !updater.isBusy, pairWindow == nil else { return }
        if let until = autoUpdateBackoffUntil, until > Date() { return }
        await updater.check()
        guard autoUpdateEnabled, !updater.isBusy, pairWindow == nil, let release = updater.available else {
            if case .failed = updater.phase { autoUpdateBackoffUntil = Date().addingTimeInterval(3_600) }
            return
        }
        // 静默安装：不弹确认。下载或替换失败时 summary 里能看到原因，其它环节不打扰人。
        startUpdate(release)
    }

    @objc private func toggleAutoUpdate(_ sender: NSSwitch) {
        autoUpdateEnabled = sender.state == .on
        autoUpdateBackoffUntil = nil
        scheduleAutoUpdate()
    }

    @objc private func toggleAllowReleaseUpgrade(_ sender: NSSwitch) {
        Updater.allowsReleaseUpgrade = sender.state == .on
        // 旧的更新目标已经不属于这个通道，先清掉再重查（不弹窗）。
        updater.clearAvailable()
        Task { await updater.check() }
    }

    private func paint() {
        guard let button = statusItem.button else { return }
        let version = snapshot?.version ?? bridge?.version
        let update = updater.available.map { TF(T(" · 可更新 %@"), $0.tag) } ?? ""
        let suffix = (version.map { " · v\($0)" } ?? "") + update
        if reachable {
            let online = snapshot?.connections.filter { $0.kind == "device" }.count ?? 0
            button.title = online > 0 ? " \(online)" : ""
            button.toolTip = (online > 0 ? TF(T("%d 个客户端已连接"), online) : appName + T(" · 就绪")) + suffix
        } else {
            button.title = ""
            let state = bridge?.initialized == true ? appName + " " + T("未运行") : appName + " " + T("尚未初始化")
            button.toolTip = state + suffix
        }
    }

    private func refresh() async {
        do {
            snapshot = try await client.status()
            reachable = true
            lastError = nil
        } catch {
            reachable = false
            if BridgeCLI.adminPortBusy(AdminClient.port) {
                lastError = TF(T("管理端口 %d 被另一份 Bridge 占用"), AdminClient.port)
            } else {
                lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                if let fresh = BridgeCLI.info() { bridge = fresh }
            }
        }
        paint()
        checkDevtoolsExpiry()
        if settingsWindow?.isVisible == true { renderSettings() }
        await restartStaleBridge()
    }

    /// 更新完还连着一个旧 Bridge 时把它换掉。
    ///
    /// 0.11.9 之前的替换脚本只停「当前这份 app 自己起的」Bridge，上一个实例留下的一直活着：
    /// 新 app 起来发现端口已占就接管它，菜单顶部报的还是旧版本号，看起来像「更新没生效」。
    /// 这里比 `/status` 报的版本与本包携带的 Bridge 版本，对不上就停掉重新起一份。
    private func restartStaleBridge() async {
        guard !staleBridgeHandled, reachable, bridgeProcess == nil, let snapshot,
              snapshot.bridgePid > 0,
              let bundled = BridgeCLI.bundledVersion(), snapshot.version != bundled else { return }
        // 只试一次：换完还对不上（比如端口被另一份安装占着）就交给界面报错，不能来回重启。
        staleBridgeHandled = true
        kill(pid_t(snapshot.bridgePid), SIGTERM)
        // 端口没释放就 startBridge 会直接撞「已有 Bridge 在运行」。
        for _ in 0 ..< 25 where BridgeCLI.adminPortBusy(AdminClient.port) {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        startBridge()
        // 新进程要几百毫秒才开始监听，起来后再刷新一次，菜单上的版本号立刻就对。
        try? await Task.sleep(nanoseconds: 800_000_000)
        await refresh()
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if !reachable {
            let initialized = bridge?.initialized == true
            let state = initialized ? T("Bridge 未运行") : T("Bridge 尚未初始化")
            let version = bridge.map { " · v\($0.version)" } ?? ""
            menu.addItem(disabled(state + version))
            if let stateDir = bridge?.stateDir {
                menu.addItem(disabled(TF(T("状态目录：%@"), stateDir)))
            } else if !initialized {
                menu.addItem(disabled(TF(T("状态目录：%@"), AdminClient.stateDir.path)))
            }
            if let lastError, initialized { menu.addItem(disabled(lastError)) }
            menu.addItem(.separator())
            if initialized {
                let start = NSMenuItem(title: T("启动 Bridge"), action: #selector(startBridge), keyEquivalent: "")
                start.target = self
                start.isEnabled = BridgeCLI.nodePath() != nil && BridgeCLI.scriptPath() != nil
                menu.addItem(start)
                menu.addItem(item(T("打开日志"), #selector(openLog), ""))
            } else {
                menu.addItem(item(T("初始化 Bridge…"), #selector(initBridge), ""))
            }
            menu.addItem(item(T("设定…"), #selector(showSettings), ","))
            menu.addItem(languageMenuItem())
            menu.addItem(item(TF(T("管理端口…（%d）"), AdminClient.port), #selector(changePort), ""))
            addUpdateItems(to: menu)
            menu.addItem(.separator())
            menu.addItem(item(T("刷新"), #selector(refreshNow), "r"))
            menu.addItem(item(T("退出"), #selector(quit), "q"))
            return
        }

        guard let snapshot else { return }
        menu.addItem(disabled(header(snapshot)))
        if let error = snapshot.error {
            menu.addItem(disabled(TF(T("设备列表读取失败：%@"), error)))
        }
        menu.addItem(.separator())

        let active = snapshot.connections.filter { $0.kind == "device" }
        if snapshot.devices.isEmpty {
            menu.addItem(disabled(T("还没有配对过设备")))
        }
        for device in snapshot.devices {
            let revoked = device.revokedAt != nil
            let expired = device.expiresAt.map { $0 < Date().timeIntervalSince1970 * 1000 } ?? false
            let state = revoked ? T("已作废") : expired ? T("已过期") : device.online ? T("在线") : T("离线")
            let isMcp = device.clientType == "mcp"
            // MCP 是专有缩写，各语言同形，不进 L10n；图标也换掉，菜单里一眼能分。
            let badge = isMcp ? " · MCP" : ""
            let entry = NSMenuItem(
                title: "\(device.name)\(badge) · \(state) · \(relativeTime(device.lastSeenAt))",
                action: nil,
                keyEquivalent: ""
            )
            entry.isEnabled = true
            entry.image = NSImage(
                systemSymbolName: isMcp ? "network" : device.online ? "circle.fill" : "circle",
                accessibilityDescription: state
            )
            entry.image?.isTemplate = true

            let sub = NSMenu()
            let cut = NSMenuItem(title: T("断开连接"), action: #selector(disconnectDevice(_:)), keyEquivalent: "")
            cut.target = self
            cut.representedObject = device.deviceId
            cut.isEnabled = device.online
            sub.addItem(cut)
            let revoke = NSMenuItem(title: T("作废证书…"), action: #selector(revokeDevice(_:)), keyEquivalent: "")
            revoke.target = self
            revoke.representedObject = device.deviceId
            revoke.isEnabled = !revoked
            sub.addItem(revoke)
            sub.addItem(.separator())
            sub.addItem(logMenuItem(for: device))
            entry.submenu = sub
            menu.addItem(entry)
        }

        if !snapshot.devices.isEmpty {
            menu.addItem(.separator())
            let disconnectAllItem = item(T("断开全部连接"), #selector(disconnectAllDevices), "")
            disconnectAllItem.isEnabled = !snapshot.connections.isEmpty
            menu.addItem(disconnectAllItem)
            let revokeAllItem = item(T("作废全部证书…"), #selector(revokeAllDevices), "")
            revokeAllItem.isEnabled = snapshot.devices.contains { $0.revokedAt == nil }
            menu.addItem(revokeAllItem)
            let purgeItem = item(T("删除全部作废的设备…"), #selector(purgeRevokedDevices), "")
            purgeItem.isEnabled = snapshot.devices.contains { $0.revokedAt != nil }
            menu.addItem(purgeItem)
        }

        if active.count > 0 {
            menu.addItem(disabled(TF(T("当前连接 %d 条"), active.count)))
        }
        menu.addItem(.separator())
        menu.addItem(item(T("邀请新设备…"), #selector(inviteDevice), "i"))

        let devtools = snapshot.devtools
        let devItem = NSMenuItem(title: devtoolsTitle(devtools), action: nil, keyEquivalent: "")
        devItem.isEnabled = true
        let devSub = NSMenu()
        devSub.addItem(disabled(T("文件浏览（只读，仅当前项目目录）")))
        devSub.addItem(item(T("开启 1 小时"), #selector(enableFilesOneHour), ""))
        devSub.addItem(item(T("开启 8 小时"), #selector(enableFilesEightHours), ""))
        devSub.addItem(item(T("开启 24 小时"), #selector(enableFilesTwentyFourHours), ""))
        devSub.addItem(item(T("关闭"), #selector(disableFiles), ""))
        devSub.addItem(.separator())
        devSub.addItem(disabled(T("命令执行（可写，可访问整台机器）")))
        devSub.addItem(item(T("开启 1 小时"), #selector(enableTerminalOneHour), ""))
        devSub.addItem(item(T("开启 8 小时"), #selector(enableTerminalEightHours), ""))
        devSub.addItem(item(T("开启 24 小时"), #selector(enableTerminalTwentyFourHours), ""))
        devSub.addItem(item(T("关闭"), #selector(disableTerminal), ""))
        devItem.submenu = devSub
        menu.addItem(devItem)

        menu.addItem(item(T("设定…"), #selector(showSettings), ","))
        menu.addItem(languageMenuItem())
        menu.addItem(item(TF(T("管理端口：%d…"), AdminClient.port), #selector(changePort), ""))
        menu.addItem(item(T("在浏览器中打开"), #selector(openWeb), "o"))
        addUpdateItems(to: menu)
        menu.addItem(item(T("刷新"), #selector(refreshNow), "r"))
        menu.addItem(.separator())
        if bridgeProcess?.isRunning == true {
            menu.addItem(item(T("停止 Bridge"), #selector(stopBridge), ""))
        }
        if let hostLog = snapshot.hostLog, !hostLog.isEmpty {
            menu.addItem(hostLogMenuItem(hostLog))
        }
        menu.addItem(item(T("打开日志"), #selector(openLog), ""))
        menu.addItem(item(T("退出"), #selector(quit), "q"))
    }

    /// 菜单顶栏那行：设备名 · 版本 · 中继状态。设置窗口也复用同一份拼法。
    private func header(_ snapshot: Snapshot) -> String {
        let version = " · v" + snapshot.version
        return snapshot.hostName + version + " · " + T("中继") + (snapshot.relayOnline ? T("在线") : T("离线"))
    }

    private func devtoolsTitle(_ info: DevtoolsInfo?) -> String {
        let files = info?.files?.enabled == true
        let terminal = info?.terminal?.enabled == true
        guard files || terminal else { return T("远程工具：已关闭") }
        let parts = [files ? T("文件") : nil, terminal ? T("命令") : nil].compactMap { $0 }
        return TF(T("远程工具：%@ 已开启"), parts.joined(separator: " + "))
    }

    /// 语言做成子菜单：每条都用该语言的自称，另有一条「跟随系统」。
    private func languageMenuItem() -> NSMenuItem {
        let node = NSMenuItem(title: T("语言"), action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.addItem(languageOption(nil))
        for lang in L10n.Lang.allCases {
            sub.addItem(languageOption(lang))
        }
        node.submenu = sub
        return node
    }

    private func languageOption(_ lang: L10n.Lang?) -> NSMenuItem {
        let node = item(lang?.label ?? T("跟随系统"), #selector(pickLanguage(_:)), "")
        node.representedObject = lang?.rawValue
        node.state = L10n.stored == lang ? .on : .off
        return node
    }

    @objc private func pickLanguage(_ sender: NSMenuItem) {
        let raw = sender.representedObject as? String
        L10n.set(raw.flatMap(L10n.Lang.init(rawValue:)))
        refreshNow()
        if settingsWindow?.isVisible == true { renderSettings() }
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    /// 版本区：有新版本给一条可点的更新项，检查/下载中只显示状态。
    private func addUpdateItems(to menu: NSMenu) {
        menu.addItem(.separator())
        if let release = updater.available, !updater.isBusy {
            menu.addItem(item(TF(T("发现新版本 %@ — 立即更新"), release.tag), #selector(installUpdate), ""))
            if case .failed(let reason) = updater.phase {
                menu.addItem(disabled(TF(T("上次更新失败：%@"), reason)))
            }
        } else if updater.isBusy {
            menu.addItem(disabled(updater.summary))
        } else {
            menu.addItem(disabled(TF(T("菜单栏 app v%@ · %@"), Updater.currentVersion, channelLabel())))
            // 锁在预览版通道时不升级正式版，得让人知道这是有意的、去哪改。
            if Updater.isPreviewInstall {
                menu.addItem(disabled(T("预览版与正式版是两份独立安装，各自更新")))
            } else if Updater.currentVersionIsPrerelease && !Updater.allowsReleaseUpgrade {
                menu.addItem(disabled(T("只更新预览版，正式版不提示（设定里可勾选升级到正式版）")))
            }
            if let failure = updater.lastFailure {
                menu.addItem(disabled(TF(T("检查更新失败：%@"), failure)))
            }
        }
        if !updater.isBusy {
            menu.addItem(item(T("检查更新…"), #selector(checkForUpdates), ""))
        }
    }

    /// 设备子菜单里的「最近操作日志」：先列最近三条，后面再挂一个「更多」子菜单放全部历史。
    private func logMenuItem(for device: DeviceInfo) -> NSMenuItem {
        let entry = NSMenuItem(title: T("最近操作日志"), action: nil, keyEquivalent: "")
        entry.isEnabled = true
        let sub = NSMenu()
        let lines = device.log ?? []
        if lines.isEmpty {
            sub.addItem(disabled(T("暂无操作记录")))
            entry.submenu = sub
            return entry
        }
        for line in lines.prefix(3) { sub.addItem(logLineItem(line)) }
        if lines.count > 3 {
            sub.addItem(.separator())
            let more = NSMenuItem(title: TF(T("更多…（共 %d 条）"), lines.count), action: nil, keyEquivalent: "")
            more.isEnabled = true
            let moreSub = NSMenu()
            for line in lines { moreSub.addItem(logLineItem(line)) }
            more.submenu = moreSub
            sub.addItem(more)
        }
        entry.submenu = sub
        return entry
    }

    /// 菜单里的「本机操作日志」：最近三条，后面挂「更多」看全部。
    private func hostLogMenuItem(_ lines: [String]) -> NSMenuItem {
        let entry = NSMenuItem(title: T("本机操作日志"), action: nil, keyEquivalent: "")
        entry.isEnabled = true
        let sub = NSMenu()
        for line in lines.prefix(3) { sub.addItem(logLineItem(line)) }
        if lines.count > 3 {
            sub.addItem(.separator())
            let more = NSMenuItem(title: TF(T("更多…（共 %d 条）"), lines.count), action: nil, keyEquivalent: "")
            more.isEnabled = true
            let moreSub = NSMenu()
            for line in lines { moreSub.addItem(logLineItem(line)) }
            more.submenu = moreSub
            sub.addItem(more)
        }
        entry.submenu = sub
        return entry
    }

    private func logLineItem(_ line: String) -> NSMenuItem {
        let item = disabled(line.count > 90 ? String(line.prefix(90)) + "…" : line)
        item.toolTip = line
        return item
    }

    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func refreshNow() {
        Task { await refresh() }
    }

    @objc private func checkForUpdates() {
        Task { await checkForUpdates(automatic: false) }
    }

    /// 自动检查发现新版本时弹一次确认；同一个版本在一次运行里只提示一次。
    private func checkForUpdates(automatic: Bool) async {
        await updater.check()
        // 自动更新开着时由 autoUpdateTick 直接装，这里不再弹「发现新版本」。
        guard automatic, !autoUpdateEnabled, pairWindow == nil,
              let release = updater.available, promptedUpdate != release.tag else { return }
        promptedUpdate = release.tag
        let prompt = NSAlert()
        prompt.messageText = TF(T("发现新版本 %@"), release.tag)
        prompt.informativeText = TF(T("菜单栏 app 当前 v%@。点「立即更新」会下载 DMG、替换应用，完成后自动重启。"), Updater.currentVersion)
        prompt.addButton(withTitle: T("立即更新"))
        prompt.addButton(withTitle: T("稍后"))
        NSApp.activate(ignoringOtherApps: true)
        if prompt.runModal() == .alertFirstButtonReturn { startUpdate(release) }
    }

    @objc private func installUpdate() {
        guard let release = updater.available else { return }
        let confirm = NSAlert()
        confirm.messageText = TF(T("更新到 %@？"), release.tag)
        confirm.informativeText = T("会下载安装包并替换当前应用，完成后自动重启。由菜单栏启动的 Bridge 会跟着重启。")
        confirm.addButton(withTitle: T("更新"))
        confirm.addButton(withTitle: T("取消"))
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        startUpdate(release)
    }

    private func startUpdate(_ release: GitHubRelease) {
        updater.install(release)
    }

    @objc private func disconnectDevice(_ sender: NSMenuItem) {
        guard let deviceId = sender.representedObject as? String else { return }
        Task {
            do {
                try await client.disconnect(deviceId)
                await refresh()
            } catch {
                alert(T("断开失败"), error.localizedDescription)
            }
        }
    }

    @objc private func revokeDevice(_ sender: NSMenuItem) {
        guard let deviceId = sender.representedObject as? String else { return }
        let name = snapshot?.devices.first { $0.deviceId == deviceId }?.name ?? deviceId
        let confirm = NSAlert()
        confirm.messageText = TF(T("作废「%@」的证书？"), name)
        confirm.informativeText = T("作废后这个设备无法再连接，需要重新配对才能使用。")
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: T("作废"))
        confirm.addButton(withTitle: T("取消"))
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                try await client.revoke(deviceId)
                await refresh()
            } catch {
                alert(T("作废失败"), error.localizedDescription)
            }
        }
    }

    @objc private func disconnectAllDevices() {
        Task {
            do {
                try await client.disconnectAll()
                await refresh()
            } catch {
                alert(T("断开失败"), error.localizedDescription)
            }
        }
    }

    @objc private func revokeAllDevices() {
        let pending = snapshot?.devices.filter { $0.revokedAt == nil }.count ?? 0
        guard pending > 0 else { return }
        let confirm = NSAlert()
        confirm.messageText = TF(T("作废全部 %d 个设备的证书？"), pending)
        confirm.informativeText = T("作废后这些设备都无法再连接，需要重新配对才能使用。")
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: T("全部作废"))
        confirm.addButton(withTitle: T("取消"))
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                let result = try await client.revokeAll()
                await refresh()
                if !result.failed.isEmpty {
                    alert(T("部分设备作废失败"), result.failed.joined(separator: "\n"))
                }
            } catch {
                alert(T("作废失败"), error.localizedDescription)
            }
        }
    }

    @objc private func inviteDevice() {
        Task {
            do {
                let url = try await client.invite()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url, forType: .string)
                pairDeviceCountBefore = snapshot?.devices.count ?? 0
                showPairWindow(url: url)
            } catch {
                alert(T("生成邀请失败"), error.localizedDescription)
            }
        }
    }

    @objc private func enableFilesOneHour() {
        setDevtools(capability: "files", enabled: true, ttlSeconds: 3_600)
    }

    @objc private func enableFilesEightHours() {
        setDevtools(capability: "files", enabled: true, ttlSeconds: 8 * 3_600)
    }

    @objc private func enableFilesTwentyFourHours() {
        setDevtools(capability: "files", enabled: true, ttlSeconds: 24 * 3_600)
    }

    @objc private func disableFiles() {
        setDevtools(capability: "files", enabled: false, ttlSeconds: nil)
    }

    @objc private func enableTerminalOneHour() {
        setDevtools(capability: "terminal", enabled: true, ttlSeconds: 3_600)
    }

    @objc private func enableTerminalEightHours() {
        setDevtools(capability: "terminal", enabled: true, ttlSeconds: 8 * 3_600)
    }

    @objc private func enableTerminalTwentyFourHours() {
        setDevtools(capability: "terminal", enabled: true, ttlSeconds: 24 * 3_600)
    }

    @objc private func disableTerminal() {
        setDevtools(capability: "terminal", enabled: false, ttlSeconds: nil)
    }

    /// 命令执行不受目录限制，唯一一道防线是使用者知道自己在开什么：连过三次确认才真开。
    private func setDevtools(capability: String, enabled: Bool, ttlSeconds: Double?, confirmed: Bool = false) {
        if capability == "terminal", enabled, !confirmed {
            confirmTerminal(ttlSeconds: ttlSeconds)
            return
        }
        Task {
            do {
                try await client.setDevtools(capability: capability, enabled: enabled, ttlSeconds: ttlSeconds)
                await refresh()
            } catch {
                alert(T("设置远程工具失败"), error.localizedDescription)
            }
        }
    }

    /// 三步警告；任一步点取消就什么都不改（设置页的开关会被 refresh 恢复到实际状态）。
    private func confirmTerminal(ttlSeconds: Double?, step: Int = 1) {
        let warnings: [(String, String)] = [
            (
                T("开启远程命令执行（1/3）"),
                T("打开后，所有已配对的设备都能在这台 Mac 上执行命令：读写整台机器的文件、访问网络、安装软件。")
            ),
            (
                T("开启远程命令执行（2/3）"),
                T("目录限制管不住命令内容：一条 cd ~ 就离开工程目录了，Bridge 拦不住。只在设备都可信时打开。")
            ),
            (
                T("开启远程命令执行（3/3）"),
                T("最后确认。用完请回菜单关掉，或改用「开启 1 小时」这类会自动关闭的方式。")
            ),
        ]
        let index = min(max(step, 1), warnings.count) - 1
        let confirm = NSAlert()
        confirm.alertStyle = .critical
        confirm.messageText = warnings[index].0
        confirm.informativeText = warnings[index].1
        confirm.addButton(withTitle: step >= warnings.count ? T("确认开启") : T("继续"))
        confirm.addButton(withTitle: T("取消"))
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else {
            Task { await refresh() }
            return
        }
        if step >= warnings.count {
            // 一定要把 ttl 带过去：菜单里的「开启 1 / 8 / 24 小时」就是靠它自动关闭，
            // 这里丢掉就成了「点了 1 小时，实际永久开启」。
            setDevtools(capability: "terminal", enabled: true, ttlSeconds: ttlSeconds, confirmed: true)
            return
        }
        confirmTerminal(ttlSeconds: ttlSeconds, step: step + 1)
    }

    @objc private func copyPairLink() {
        guard !pairLink.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairLink, forType: .string)
    }

    /// 默认 CIContext 在没有可用 GPU 的会话里可能渲染不出图，退到软件渲染再试一次，
    /// 否则邀请窗口会只剩一片空白。
    private func qrCGImage(_ output: CIImage) -> CGImage? {
        let space = CGColorSpaceCreateDeviceRGB()
        return CIContext().createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: space)
            ?? CIContext(options: [.useSoftwareRenderer: true])
                .createCGImage(output, from: output.extent, format: .RGBA8, colorSpace: space)
    }

    /// 邀请链接的二维码：手机相机扫一下就能直接打开配对页。放大时用最近邻插值，
    /// 否则模块边缘会被糊掉，扫码失败。
    private func makeQRImage(for text: String, points: CGFloat) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator"),
              let message = text.data(using: .utf8) else { return nil }
        filter.setValue(message, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage,
              let cgImage = qrCGImage(output) else { return nil }

        // 按 2x 出图，Retina 屏上才不会被系统插值。
        let pixels = Int(points * 2)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let graphics = NSGraphicsContext(bitmapImageRep: rep) else { return nil }

        // 静区（quiet zone）是二维码规范的一部分，四周留出空白才能被识别。
        let margin = CGFloat(pixels) * 0.08
        let side = CGFloat(pixels) - margin * 2

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        graphics.imageInterpolation = .none
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: pixels, height: pixels).fill()
        NSImage(cgImage: cgImage, size: output.extent.size)
            .draw(in: NSRect(x: margin, y: margin, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        rep.size = NSSize(width: points, height: points)
        let image = NSImage(size: NSSize(width: points, height: points))
        image.addRepresentation(rep)
        return image
    }

    /// The pairing page shows a confirm code derived from both keys. The bridge only
    /// learns it once the browser's handshake finishes, so this window keeps polling
    /// the admin snapshot and swaps the placeholder for the real code.
    private func showPairWindow(url: String) {
        closePairWindow()
        pairLink = url
        pairSawChannel = false
        pairOpenedAt = Date().timeIntervalSince1970 * 1000

        let width: CGFloat = 520
        let height: CGFloat = 520
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = T("邀请新设备")
        window.center()
        window.isReleasedWhenClosed = false

        let content = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        let qrSide: CGFloat = 200
        if let qr = makeQRImage(for: url, points: qrSide) {
            let qrView = NSImageView(image: qr)
            qrView.frame = NSRect(x: (width - qrSide) / 2, y: height - 24 - qrSide, width: qrSide, height: qrSide)
            qrView.imageScaling = .scaleProportionallyUpOrDown
            content.addSubview(qrView)
        }

        let hint = NSTextField(wrappingLabelWithString: T("用手机相机扫码打开配对页，或复制链接到浏览器。链接 5 分钟内有效；客户端显示的确认码要和下面一致，否则取消配对。"))
        hint.frame = NSRect(x: 20, y: 240, width: width - 40, height: 48)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor

        let urlField = NSTextField(labelWithString: url)
        urlField.frame = NSRect(x: 20, y: 210, width: width - 40, height: 20)
        urlField.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        urlField.lineBreakMode = .byTruncatingMiddle
        urlField.isSelectable = true
        urlField.toolTip = url

        let status = NSTextField(labelWithString: T("等待设备打开链接…"))
        status.frame = NSRect(x: 20, y: 182, width: width - 40, height: 20)
        status.font = .systemFont(ofSize: 13, weight: .medium)

        let code = NSTextField(labelWithString: "— — —")
        code.frame = NSRect(x: 20, y: 110, width: width - 40, height: 52)
        code.font = .monospacedDigitSystemFont(ofSize: 38, weight: .semibold)
        code.alignment = .center
        code.isSelectable = true

        let copy = NSButton(title: T("复制链接"), target: self, action: #selector(copyPairLink))
        copy.frame = NSRect(x: (width - 100) / 2, y: 64, width: 100, height: 24)
        copy.bezelStyle = .rounded

        for view in [hint, urlField, status, code, copy] { content.addSubview(view) }
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        pairWindow = window
        pairUrlLabel = urlField
        pairStatusLabel = status
        pairCodeLabel = code

        pairTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.pollPairing() }
        }
        Task { await pollPairing() }
    }

    private func pollPairing() async {
        guard let pairWindow, pairWindow.isVisible else {
            closePairWindow()
            return
        }
        do {
            let fresh = try await client.status()
            snapshot = fresh
            // 之前没配完的标签页可能在 Bridge 里留下旧配对通道，只认本窗口打开之后建立的，
            // 并在其中取最新的一条，避免窗口一直显示早已作废的确认码。
            let pairing = fresh.pairings?
                .filter { $0.since >= pairOpenedAt - 1000 }
                .max(by: { $0.since < $1.since })
            if let pairing {
                pairSawChannel = true
                if let code = pairing.code {
                    pairCodeLabel?.stringValue = code
                    pairCodeLabel?.textColor = .labelColor
                    pairStatusLabel?.stringValue = T("核对这个确认码与客户端显示的是否一致")
                } else {
                    pairCodeLabel?.stringValue = T("等待握手…")
                    pairStatusLabel?.stringValue = T("设备已连接，正在建立加密通道…")
                }
                return
            }
            guard pairSawChannel else { return }
            // The channel vanished; a new device means the pairing went through.
            let added = fresh.devices.count > pairDeviceCountBefore
            pairStatusLabel?.stringValue = added ? T("配对完成") : T("配对已取消或连接中断")
            pairCodeLabel?.stringValue = added ? T("已配对") : T("已结束")
            pairTimer?.invalidate()
            pairTimer = nil
            NSSound.beep()
            if added {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    Task { @MainActor in self?.closePairWindow() }
                }
            }
        } catch {
            pairStatusLabel?.stringValue = TF(T("Bridge 未响应：%@"), error.localizedDescription)
        }
    }

    private func closePairWindow() {
        pairTimer?.invalidate()
        pairTimer = nil
        pairWindow?.orderOut(nil)
        pairWindow?.close()
        pairWindow = nil
        pairCodeLabel = nil
        pairStatusLabel = nil
        pairUrlLabel = nil
    }

    @objc private func openWeb() {
        guard let raw = snapshot?.webUrl, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
        client.log(T("从菜单栏打开了远程页面"))
    }

    @objc private func openLog() {
        let log = AdminClient.stateDir.appendingPathComponent("bridge.log")
        if FileManager.default.fileExists(atPath: log.path) {
            NSWorkspace.shared.open(log)
        } else {
            alert(T("还没有日志"), TF(T("Bridge 启动后日志会写到：%@"), log.path))
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    /// 彻底删掉已作废的设备：中继那份设备清单和本地记录都会消失，操作日志一并清掉。
    @objc private func purgeRevokedDevices() {
        let revoked = snapshot?.devices.filter { $0.revokedAt != nil } ?? []
        guard !revoked.isEmpty else { return }
        let confirm = NSAlert()
        confirm.messageText = TF(T("删除全部 %d 个作废的设备？"), revoked.count)
        confirm.informativeText = T("会把它们从本机和中继的设备清单里彻底删掉（连同操作日志），无法恢复。证书本来就已经作废，删除只是清理列表。")
        confirm.alertStyle = .warning
        confirm.addButton(withTitle: T("删除"))
        confirm.addButton(withTitle: T("取消"))
        NSApp.activate(ignoringOtherApps: true)
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do {
                let result = try await client.purgeRevoked()
                await refresh()
                if !result.failed.isEmpty {
                    alert(T("部分设备删除失败"), result.failed.joined(separator: "\n"))
                }
            } catch {
                alert(T("删除失败"), error.localizedDescription)
            }
        }
    }

    // MARK: - 设定窗口

    /// 设置页的 5 个 Tab：状态 → 连接 → 托管 → 工具 → 日志。
    /// 顺序按用户排查问题的顺序排：先看桥在不在，再看连没连上，最后才是细项。
    private enum SettingsTab: Int, CaseIterable {
        case general, connection, hosted, tools, logs

        var title: String {
            switch self {
            case .general: return T("常规")
            case .connection: return T("连接")
            case .hosted: return T("托管")
            case .tools: return T("工具")
            case .logs: return T("日志")
            }
        }
    }

    @objc private func showSettings() {
        if let window = settingsWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            reloadSettingsData()
            return
        }
        // 640×540 是能放下最长一行说明、又不需要横向滚动的尺寸；太小会把卡片挤到滚动条下面。
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = appName + " " + T("设定")
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 560, height: 460)
        window.center()
        window.contentView = buildSettingsContent()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
        reloadSettingsData()
    }

    /// 打开设置页时拉一遍托管白名单、消息历史和目录授权状态。
    private func reloadSettingsData() {
        Task {
            await reprobeHostedDirs()
            await loadHostedConfig()
            await loadMessageHistory()
            renderSettings()
            renderMessageLog()
            watchDirAuth()
        }
    }

    /// 打开设定时复核一遍白名单：授权状态可能是上次签名身份留下的，并不可信。
    private func reprobeHostedDirs() async {
        guard reachable else { return }
        _ = try? await client.reprobeHostedDirs()
    }

    /// 可选中复制的值文本：等宽给路径/房间号，普通字体给地址。
    private func valueLabel(_ text: String, mono: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = mono ? .monospacedSystemFont(ofSize: 11.5, weight: .regular) : .systemFont(ofSize: 12.5)
        label.lineBreakMode = .byTruncatingMiddle
        label.isSelectable = true
        return label
    }

    /// 顶部一个居中的分段控件 + 下面是当前 Tab 的页面；页面本身各自带滚动视图。
    private func buildSettingsContent() -> NSView {
        let container = NSView()

        let segmented = NSSegmentedControl(
            labels: SettingsTab.allCases.map(\.title),
            trackingMode: .selectOne,
            target: self,
            action: #selector(selectSettingsTab(_:))
        )
        segmented.segmentStyle = .automatic
        segmented.selectedSegment = SettingsTab.general.rawValue
        segmented.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(segmented)

        var pages: [NSView] = []
        for tab in SettingsTab.allCases {
            let page = tab == .logs ? buildLogPage() : buildFormPage(tab)
            page.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: segmented.bottomAnchor, constant: 12),
                page.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                page.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            page.isHidden = tab != .general
            pages.append(page)
        }

        NSLayoutConstraint.activate([
            segmented.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            segmented.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
        ])

        settingsSegmented = segmented
        settingsPages = pages
        return container
    }

    @objc private func selectSettingsTab(_ sender: NSSegmentedControl) {
        let index = min(max(sender.selectedSegment, 0), settingsPages.count - 1)
        for (offset, page) in settingsPages.enumerated() {
            page.isHidden = offset != index
        }
        sender.selectedSegment = index
    }

    /// 表单页 = 滚动视图 + Flipped 文档视图 + 纵向 stack。
    /// 文档视图宽度钉在 clipView 上，卡片四边因此永远完整可见，不会被右侧裁掉。
    private func buildFormPage(_ tab: SettingsTab) -> NSView {
        let scroll = DynamicLayerScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // overlay 滚动条浮在内容上，不会挤占卡片宽度（否则右边框会被压住）。
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let content = FlippedView()
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = content

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        NSLayoutConstraint.activate([
            content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            // 左右各留 20pt：卡片描边离滚动条与窗口边缘都还有余地。
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])

        switch tab {
        case .general:
            buildGeneralSection(stack)
        case .connection:
            buildConnectionSection(stack)
        case .hosted:
            buildHostedSection(stack)
        case .tools:
            buildToolsSection(stack)
        case .logs:
            break
        }
        return scroll
    }

    // MARK: - 设定页的通用排版

    /// 把视图加进纵向 stack 并撑满一行宽度。
    /// 纵向 stack 只能按 leading/centerX/trailing 对齐，宽度得自己钉；不钉的话
    /// 卡片只会按内容收缩，右侧又会出现裁切。
    private func addFullWidth(_ view: NSView, to stack: NSStackView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    /// 一块卡片：标题排在卡片外，内容用纵向 stack 排，四边 16pt 内边距。
    /// 返回卡片内部的 stack，调用方往里加行。
    private func addSection(_ title: String?, to stack: NSStackView) -> NSStackView {
        if let title, !title.isEmpty {
            let label = NSTextField(labelWithString: title)
            label.font = .systemFont(ofSize: 11, weight: .semibold)
            label.textColor = .secondaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(label)
            stack.setCustomSpacing(8, after: label)
        }

        let card = DynamicCardView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.borderWidth = 1
        card.applyLayerColors = { view in
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                view.layer?.backgroundColor = self.cardBackground().cgColor
                view.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.55).cgColor
            }
        }

        let inner = NSStackView()
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 12
        inner.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
        addFullWidth(card, to: stack)
        // 卡片之后是下一节标题：6 + 8 = 14pt 的分节间距。
        stack.setCustomSpacing(6, after: card)
        return inner
    }

    /// 开关行：左侧「主标题 + 副标题」竖排，右侧开关垂直居中。
    @discardableResult
    private func addToggleRow(
        to stack: NSStackView,
        title: String,
        subtitle: String?,
        action: Selector
    ) -> NSSwitch {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.usesSingleLineMode = false
        titleLabel.lineBreakMode = .byWordWrapping
        titleLabel.maximumNumberOfLines = 0
        titleLabel.cell?.wraps = true
        titleLabel.cell?.isScrollable = false
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        // 长标题（德语/法语尤其长）不能按「一整行」上报固有宽度，否则会把窗口顶宽。
        titleLabel.preferredMaxLayoutWidth = 260

        let text = NSStackView()
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.translatesAutoresizingMaskIntoConstraints = false
        text.addArrangedSubview(titleLabel)
        if let subtitle, !subtitle.isEmpty {
            let detail = WrappingLabel(subtitle, size: 11, color: .secondaryLabelColor)
            detail.translatesAutoresizingMaskIntoConstraints = false
            text.addArrangedSubview(detail)
        }
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // 文字列得跟开关之间的可用宽度走：不再按固有宽度收缩，副标题才不会挤成窄条。
        for child in text.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: text.widthAnchor).isActive = true
        }

        let toggle = NSSwitch()
        toggle.translatesAutoresizingMaskIntoConstraints = false
        toggle.target = self
        toggle.action = action
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(text)
        row.addSubview(toggle)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: row.topAnchor),
            text.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            text.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            text.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -12),
            toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            toggle.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            toggle.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
        ])
        addFullWidth(row, to: stack)
        return toggle
    }

    /// 键值行：左侧固定 92pt 的说明（右对齐），右侧是可选中复制的值；右侧可再放一个按钮。
    private func addValueRow(
        to stack: NSStackView,
        caption: String,
        field: NSTextField,
        trailing: NSButton? = nil
    ) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let captionLabel = NSTextField(labelWithString: caption)
        captionLabel.font = .systemFont(ofSize: 12)
        captionLabel.textColor = .secondaryLabelColor
        captionLabel.alignment = .right
        captionLabel.lineBreakMode = .byClipping
        captionLabel.translatesAutoresizingMaskIntoConstraints = false
        captionLabel.setContentHuggingPriority(.required, for: .horizontal)

        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        row.addSubview(captionLabel)
        row.addSubview(field)
        var constraints: [NSLayoutConstraint] = [
            captionLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            captionLabel.widthAnchor.constraint(equalToConstant: 92),
            captionLabel.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: captionLabel.trailingAnchor, constant: 12),
            field.topAnchor.constraint(equalTo: row.topAnchor, constant: 1),
            field.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -1),
        ]
        if let trailing {
            trailing.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(trailing)
            constraints += [
                trailing.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                trailing.centerYAnchor.constraint(equalTo: field.centerYAnchor),
                trailing.widthAnchor.constraint(equalToConstant: 66),
                field.trailingAnchor.constraint(equalTo: trailing.leadingAnchor, constant: -12),
            ]
        } else {
            constraints.append(field.trailingAnchor.constraint(equalTo: row.trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        addFullWidth(row, to: stack)
    }

    /// 说明文字：整行宽度、自动换行、高度由内容撑开。
    private func addHintRow(to stack: NSStackView, _ text: String) {
        let label = WrappingLabel(text, size: 11.5, color: .secondaryLabelColor)
        addFullWidth(label, to: stack)
    }

    private func addSeparator(to stack: NSStackView) {
        let line = NSBox()
        line.boxType = .separator
        addFullWidth(line, to: stack)
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
    }

    /// 一排按钮：靠左排，不随卡片宽度拉伸。
    private func addButtonRow(to stack: NSStackView, _ buttons: [NSButton]) {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        var previous: NSView?
        var constraints: [NSLayoutConstraint] = []
        for button in buttons {
            button.translatesAutoresizingMaskIntoConstraints = false
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.font = .systemFont(ofSize: 11.5)
            button.setContentHuggingPriority(.required, for: .horizontal)
            row.addSubview(button)
            constraints.append(button.centerYAnchor.constraint(equalTo: row.centerYAnchor))
            constraints.append(button.topAnchor.constraint(equalTo: row.topAnchor, constant: 1))
            constraints.append(button.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -1))
            if let previous {
                constraints.append(button.leadingAnchor.constraint(equalTo: previous.trailingAnchor, constant: 8))
            } else {
                constraints.append(button.leadingAnchor.constraint(equalTo: row.leadingAnchor))
            }
            previous = button
        }
        if let last = previous {
            constraints.append(last.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        addFullWidth(row, to: stack)
    }

    // MARK: - 各 Tab 的内容

    private func buildGeneralSection(_ stack: NSStackView) {
        // 顶部状态：一个圆点 + 主机名/版本/中继状态。
        let statusRow = addSection(nil, to: stack)
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let dot = DynamicLayerView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.applyLayerColors = { view in
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                view.layer?.backgroundColor = self.settingsStatusColor.cgColor
            }
        }
        let label = NSTextField(labelWithString: "…")
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.addSubview(dot)
        row.addSubview(label)
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 1),
            dot.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            label.topAnchor.constraint(equalTo: row.topAnchor),
            label.bottomAnchor.constraint(equalTo: row.bottomAnchor),
        ])
        addFullWidth(row, to: statusRow)
        settingsStatusDot = dot
        settingsStatusLabel = label

        let general = addSection(T("通用"), to: stack)
        settingsPreventSleepSwitch = addToggleRow(
            to: general,
            title: T("阻止系统休眠"),
            subtitle: T("阻止整台 Mac 空闲睡眠，云端定时任务与远程会话不会因休眠中断；屏幕仍可照常熄灭。"),
            action: #selector(togglePreventSleep(_:))
        )
        addSeparator(to: general)

        settingsAutoUpdateSwitch = addToggleRow(
            to: general,
            title: T("自动更新（每 10 分钟检查，有新版本直接装）"),
            subtitle: T("有新版本直接下载替换并重启，正在配对时跳过；关掉后只在菜单手动检查。"),
            action: #selector(toggleAutoUpdate(_:))
        )
        if Updater.currentVersionIsPrerelease && !Updater.isPreviewInstall {
            addSeparator(to: general)
            settingsReleaseUpgradeSwitch = addToggleRow(
                to: general,
                title: T("允许升级到正式版（默认关，只升 rc）"),
                subtitle: TF(T("装在预览版 v%@：关着只升 rc；勾选后正式版也会提示并安装。"), Updater.currentVersion),
                action: #selector(toggleAllowReleaseUpgrade(_:))
            )
        }
        addSeparator(to: general)

        settingsMessageBubbleSwitch = addToggleRow(
            to: general,
            title: T("新消息气泡（网页发来消息时在状态图标下弹一下）"),
            subtitle: nil,
            action: #selector(toggleMessageBubble(_:))
        )
    }

    private func buildConnectionSection(_ stack: NSStackView) {
        let connection = addSection(T("连接"), to: stack)
        settingsRelayLabel = valueLabel("…")
        addValueRow(to: connection, caption: T("中继"), field: settingsRelayLabel!)
        addSeparator(to: connection)
        settingsRoomLabel = valueLabel("…", mono: true)
        addValueRow(to: connection, caption: T("房间号"), field: settingsRoomLabel!)
        addSeparator(to: connection)
        settingsStateDirLabel = valueLabel("…", mono: true)
        addValueRow(to: connection, caption: T("状态目录"), field: settingsStateDirLabel!)

        let port = addSection(T("管理端口"), to: stack)
        settingsPortLabel = valueLabel("…", mono: true)
        let portButton = NSButton(title: T("修改…"), target: self, action: #selector(changePort))
        portButton.bezelStyle = .rounded
        portButton.controlSize = .small
        portButton.font = .systemFont(ofSize: 11.5)
        addValueRow(to: port, caption: T("本机接口"), field: settingsPortLabel!, trailing: portButton)
        addHintRow(to: port, T("只监听本机回环地址（127.0.0.1）；网页、命令行和菜单栏都通过它操作 Bridge。"))
    }

    private func buildHostedSection(_ stack: NSStackView) {
        let hosted = addSection(T("托管会话"), to: stack)
        settingsBypassSwitch = addToggleRow(
            to: hosted,
            title: T("允许 bypassPermissions（跳过权限确认）"),
            subtitle: T("打开后网页可以给托管会话选 bypassPermissions，不再逐条询问权限。只在你信任远端操作时打开。"),
            action: #selector(toggleBypass(_:))
        )
        addSeparator(to: hosted)

        // 白名单只能在这台机器上改：远程设备连「加目录」的入口都没有。
        let dirsCaption = NSTextField(labelWithString: T("托管目录"))
        dirsCaption.font = .systemFont(ofSize: 13, weight: .medium)
        dirsCaption.translatesAutoresizingMaskIntoConstraints = false
        hosted.addArrangedSubview(dirsCaption)

        let dirsScroll = DynamicLayerScrollView()
        dirsScroll.translatesAutoresizingMaskIntoConstraints = false
        dirsScroll.hasVerticalScroller = true
        dirsScroll.autohidesScrollers = true
        dirsScroll.scrollerStyle = .overlay
        dirsScroll.borderType = .noBorder
        dirsScroll.drawsBackground = false
        dirsScroll.wantsLayer = true
        dirsScroll.layer?.cornerRadius = 8
        dirsScroll.layer?.borderWidth = 1
        dirsScroll.applyLayerColors = { view in
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                view.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.7).cgColor
                view.layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.25).cgColor
            }
        }
        dirsScroll.applyLayerColors?(dirsScroll)
        // 列表本身用 frame 排版（行的数量是动态的），高度固定成 4 行左右。
        let dirsDoc = FlippedView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        dirsDoc.autoresizingMask = [.width]
        dirsScroll.documentView = dirsDoc
        addFullWidth(dirsScroll, to: hosted)
        dirsScroll.heightAnchor.constraint(equalToConstant: 120).isActive = true
        settingsDirsDoc = dirsDoc
        settingsDirsScroll = dirsScroll

        let addDir = NSButton(title: T("添加目录…"), target: self, action: #selector(addHostedDir))
        let importDirs = NSButton(title: T("导入现有工程目录"), target: self, action: #selector(importHostedDirs))
        addButtonRow(to: hosted, [addDir, importDirs])
        settingsAddDirButton = addDir
        settingsImportDirsButton = importDirs

        addSeparator(to: hosted)
        settingsIdleLabel = valueLabel("…")
        addValueRow(to: hosted, caption: T("空闲超时"), field: settingsIdleLabel!)
    }

    private func buildToolsSection(_ stack: NSStackView) {
        let tools = addSection(T("远程工具"), to: stack)
        settingsFilesSwitch = addToggleRow(
            to: tools,
            title: T("文件浏览（只读，仅当前项目目录）"),
            subtitle: nil,
            action: #selector(toggleFiles(_:))
        )
        addSeparator(to: tools)
        settingsTerminalSwitch = addToggleRow(
            to: tools,
            title: T("命令执行（可写，可访问整台机器）"),
            subtitle: nil,
            action: #selector(toggleTerminal(_:))
        )
        addSeparator(to: tools)
        settingsExpiryReminderSwitch = addToggleRow(
            to: tools,
            title: T("到期前 30 分钟提醒"),
            subtitle: nil,
            action: #selector(toggleExpiryReminder(_:))
        )
        addHintRow(
            to: tools,
            T("开关立即生效；菜单里的「开启 1 / 8 / 24 小时」只是加个自动关闭的时限。勾选提醒后，自动关闭前 30 分钟会发一条系统通知。")
        )
    }

    /// 卡片的底色：浅色下用白，深色下比窗口背景亮一档，否则卡片和背景糊在一起只剩边框。
    private func cardBackground() -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(calibratedWhite: 0.16, alpha: 1)
                : NSColor.white
        }
    }

    /// 日志页：搜索框 + 计数 + 表格，全部 Auto Layout，窗口缩放时不破版。
    private func buildLogPage() -> NSView {
        let view = NSView()

        let search = NSSearchField()
        search.translatesAutoresizingMaskIntoConstraints = false
        search.placeholderString = T("按设备、工程、agent 或内容过滤")
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(filterMessages(_:))
        view.addSubview(search)
        settingsSearch = search

        let count = NSTextField(labelWithString: "")
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        count.translatesAutoresizingMaskIntoConstraints = false
        count.setContentHuggingPriority(.required, for: .horizontal)
        view.addSubview(count)
        settingsCountLabel = count

        let scroll = DynamicLayerScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.borderWidth = 1
        scroll.applyLayerColors = { view in
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                view.layer?.borderColor = NSColor.separatorColor.cgColor
            }
        }
        scroll.applyLayerColors?(scroll)

        let table = NSTableView()
        table.style = .plain
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 10, height: 2)
        table.usesAlternatingRowBackgroundColors = true
        table.allowsColumnResizing = true
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.autoresizingMask = [.width]
        table.dataSource = self
        table.delegate = self
        table.headerView = NSTableHeaderView()
        let columns: [(String, String, CGFloat)] = [
            ("time", T("时间"), 92),
            ("device", T("来自"), 128),
            ("project", T("工程"), 132),
            ("agent", "agent", 84),
            ("message", T("标题与正文"), 0),
        ]
        for (id, title, width) in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = title
            column.width = width
            column.minWidth = 56
            if id == "message" { column.resizingMask = .autoresizingMask }
            table.addTableColumn(column)
        }
        scroll.documentView = table
        view.addSubview(scroll)
        settingsTable = table

        let empty = NSTextField(labelWithString: T("还没有收到客户端发来的消息"))
        empty.font = .systemFont(ofSize: 12)
        empty.textColor = .tertiaryLabelColor
        empty.alignment = .center
        empty.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(empty)
        settingsEmptyLabel = empty

        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: view.topAnchor, constant: 18),
            search.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            search.trailingAnchor.constraint(equalTo: count.leadingAnchor, constant: -12),
            count.centerYAnchor.constraint(equalTo: search.centerYAnchor),
            count.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            count.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
            scroll.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -20),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            empty.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor),
            empty.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor),
        ])
        return view
    }
    private func loadHostedConfig() async {
        guard reachable else {
            hostedConfig = nil
            return
        }
        hostedConfig = try? await client.hostedConfig()
    }

    private func loadMessageHistory() async {
        guard reachable else { return }
        guard let history = try? await client.messages(since: 0) else { return }
        messageLog = history
        if let latest = history.map({ $0.at }).max() { lastMessageAt = max(lastMessageAt, latest) }
    }

    private func renderSettings() {
        guard let window = settingsWindow, window.isVisible else { return }
        let relayOnline = reachable && snapshot?.relayOnline == true
        // 只更新颜色属性并触发重画；cgColor 的解析交给 dot 自己在绘制时刻按外观做。
        settingsStatusColor =
            reachable ? (relayOnline ? .systemGreen : .systemOrange) : .systemRed
        settingsStatusDot?.needsDisplay = true
        if reachable, let snapshot {
            settingsStatusLabel?.stringValue =
                header(snapshot)
            settingsRelayLabel?.stringValue = bridge?.relayUrl ?? snapshot.webUrl
            settingsRoomLabel?.stringValue = snapshot.roomId
            settingsStateDirLabel?.stringValue = bridge?.stateDir ?? AdminClient.stateDir.path
            settingsFilesSwitch?.state = snapshot.devtools?.files?.enabled == true ? .on : .off
            settingsTerminalSwitch?.state = snapshot.devtools?.terminal?.enabled == true ? .on : .off
        } else {
            settingsStatusLabel?.stringValue = bridge?.initialized == true ? T("Bridge 未运行") : T("Bridge 尚未初始化")
            settingsRelayLabel?.stringValue = bridge?.relayUrl ?? "—"
            settingsRoomLabel?.stringValue = bridge?.roomId ?? "—"
            settingsStateDirLabel?.stringValue = bridge?.stateDir ?? AdminClient.stateDir.path
            settingsFilesSwitch?.state = .off
            settingsTerminalSwitch?.state = .off
        }
        settingsStateDirLabel?.toolTip = settingsStateDirLabel?.stringValue
        settingsFilesSwitch?.isEnabled = reachable
        settingsTerminalSwitch?.isEnabled = reachable
        settingsExpiryReminderSwitch?.state = expiryReminderEnabled ? .on : .off
        settingsMessageBubbleSwitch?.state = messageBubbleEnabled ? .on : .off
        settingsPreventSleepSwitch?.state = preventSystemSleep ? .on : .off
        settingsAutoUpdateSwitch?.state = autoUpdateEnabled ? .on : .off
        settingsReleaseUpgradeSwitch?.state = Updater.allowsReleaseUpgrade ? .on : .off

        settingsPortLabel?.stringValue =
            "127.0.0.1:\(AdminClient.port)" + (AdminClient.hasPortEnv ? T("（环境变量指定）") : "")

        if let hosted = hostedConfig {
            settingsBypassSwitch?.state = hosted.allowBypassPermissions ? .on : .off
            renderHostedDirs(hosted.dirs)
            settingsIdleLabel?.stringValue = TF(T("%d 分钟"), Int((hosted.idleTimeoutMs / 60_000).rounded()))
        } else {
            settingsBypassSwitch?.state = .off
            renderHostedDirs(nil)
            settingsIdleLabel?.stringValue = ""
        }
        settingsBypassSwitch?.isEnabled = reachable && hostedConfig != nil
        settingsAddDirButton?.isEnabled = reachable && hostedConfig != nil
        settingsImportDirsButton?.isEnabled = reachable && hostedConfig != nil
    }

    /// 日志 tab 的行：先按搜索词过滤，再按时间倒序。
    private func filteredMessages() -> [ReceivedMessage] {
        let rows = Array(messageLog.reversed())
        let needle = messageFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return rows }
        return rows.filter { message in
            [message.deviceName, message.project ?? "", message.agent ?? "", message.title ?? "", message.text]
                .joined(separator: " ")
                .lowercased()
                .contains(needle)
        }
    }

    private func renderMessageLog() {
        let rows = filteredMessages()
        settingsTable?.reloadData()
        settingsCountLabel?.stringValue = rows.isEmpty ? "" : TF(T("%d 条"), rows.count)
        settingsEmptyLabel?.isHidden = !rows.isEmpty
        settingsEmptyLabel?.stringValue = messageLog.isEmpty
            ? T("还没有收到客户端发来的消息")
            : T("没有匹配的消息")
    }

    @objc private func filterMessages(_ sender: NSSearchField) {
        messageFilter = sender.stringValue
        renderMessageLog()
    }

    @objc private func toggleBypass(_ sender: NSSwitch) {
        let enabled = sender.state == .on
        sender.isEnabled = false
        Task {
            do {
                hostedConfig = try await client.setHostedAllowBypass(enabled)
            } catch {
                alert(T("保存失败"), error.localizedDescription)
            }
            renderSettings()
        }
    }

    /// 托管目录列表：一行一个目录，右边是移除按钮；`nil` 表示还没读到。
    private func renderHostedDirs(_ dirs: [HostedDir]?) {
        guard let doc = settingsDirsDoc else { return }
        for sub in doc.subviews { sub.removeFromSuperview() }
        // 列表用 frame 排版：宽度取滚动区实际宽度，取不到时退回滚动视图宽度，
        // 避免首帧（尚未布局）把行宽算成 0。
        let clipWidth = doc.superview?.bounds.width ?? 0
        let width = clipWidth > 1 ? clipWidth : (settingsDirsScroll?.contentSize.width ?? 260)
        doc.frame.size.width = width
        let rowHeight: CGFloat = 30
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let dirs, !dirs.isEmpty else {
            let text = dirs == nil
                ? (reachable ? T("读取中…") : T("Bridge 未运行，无法读取"))
                : T("（还没有托管目录）")
            let empty = NSTextField(labelWithString: text)
            empty.font = .systemFont(ofSize: 11.5)
            empty.textColor = .tertiaryLabelColor
            empty.frame = NSRect(x: 14, y: 12, width: width - 28, height: 16)
            doc.addSubview(empty)
            doc.frame.size.height = max(doc.superview?.bounds.height ?? 96, 96)
            return
        }
        for (index, dir) in dirs.enumerated() {
            let top = CGFloat(index) * rowHeight
            let row = NSView(frame: NSRect(x: 0, y: top, width: width, height: rowHeight))
            let shown = dir.path.hasPrefix(home + "/") ? "~" + dir.path.dropFirst(home.count) : dir.path
            let name = NSTextField(labelWithString: shown)
            name.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            name.lineBreakMode = .byTruncatingMiddle
            name.toolTip = dir.path
            name.frame = NSRect(x: 14, y: 7, width: width - 250, height: 16)
            row.addSubview(name)

            // 授权状态比会话数重要：目录在系统层面读不了时，会话数量对用户没有意义。
            let factsText: String
            let factsColor: NSColor
            var factsTip: String?
            switch dir.auth {
            case "denied":
                factsText = T("未授权")
                factsColor = .systemRed
                factsTip = T("系统拒绝了这个目录：到「系统设置 → 隐私与安全性 → 文件与文件夹」勾上 AgentBridge，或点「+」重新添加一次来重新授权。")
            case "pending":
                factsText = T("确认中…")
                factsColor = .systemOrange
                factsTip = T("正在读一次这个目录来确认能不能访问。需要系统授权时会弹框，点「允许」即可。")
            case .some("unknown"):
                // 还没确认过（升级前的目录、手改 hosted.json 加进来的）：中性措辞，
                // 不能写成「未授权」——大部分目录根本不需要系统授权。
                factsText = T("待确认")
                factsColor = .tertiaryLabelColor
                factsTip = T("Bridge 还没读过这个目录。打开设定时会自动确认一次，也可以点「+」重新添加立即确认。")
            case .some("ok"), nil:
                factsText = dir.exists
                    ? (dir.sessionCount > 0 ? TF(T("%d 个会话"), dir.sessionCount) : "")
                    : T("目录已删除")
                factsColor = dir.exists ? .tertiaryLabelColor : .systemOrange
            default:
                factsText = dir.exists
                    ? (dir.sessionCount > 0 ? TF(T("%d 个会话"), dir.sessionCount) : "")
                    : T("目录已删除")
                factsColor = dir.exists ? .tertiaryLabelColor : .systemOrange
            }
            let facts = NSTextField(labelWithString: factsText)
            facts.font = .systemFont(ofSize: 11)
            facts.textColor = factsColor
            facts.toolTip = factsTip
            facts.alignment = .right
            facts.lineBreakMode = .byTruncatingTail
            facts.frame = NSRect(x: width - 236, y: 7, width: 166, height: 16)
            row.addSubview(facts)

            // 用系统设置里那种红色减号，比一个小方块按钮轻。
            let remove = NSButton(frame: NSRect(x: width - 44, y: 6, width: 18, height: 18))
            remove.isBordered = false
            remove.bezelStyle = .inline
            remove.image = NSImage(systemSymbolName: "minus.circle.fill", accessibilityDescription: T("移除"))
            remove.imagePosition = .imageOnly
            remove.contentTintColor = .systemRed
            remove.identifier = NSUserInterfaceItemIdentifier(dir.path)
            remove.toolTip = T("从托管白名单移除（已有会话不受影响）")
            remove.target = self
            remove.action = #selector(removeHostedDir(_:))
            row.addSubview(remove)

            if index < dirs.count - 1 {
                let rule = NSBox(frame: NSRect(x: 14, y: rowHeight - 1, width: width - 28, height: 1))
                rule.boxType = .separator
                row.addSubview(rule)
            }
            doc.addSubview(row)
        }
        doc.frame.size.height = max(CGFloat(dirs.count) * rowHeight + 2, 96)
    }

    /// 目录授权探测在 Bridge 侧异步进行（弹窗要等人点），这里轮询到没有 pending 为止。
    ///
    /// 原来只补刷 3/10/25 秒三次：一次加两个目录、或者探测真的等到 20 秒超时的情况会
    /// 停在「确认中…」不动。改成 2 秒一轮、最多 60 秒，期间不用人管。
    private func watchDirAuth() {
        settingsAuthTicks = 0
        pollDirAuth()
    }

    private func pollDirAuth() {
        settingsAuthTicks += 1
        guard settingsAuthTicks <= 30 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            guard (self.hostedConfig?.dirs ?? []).contains(where: { $0.auth == "pending" }) else { return }
            Task {
                await self.loadHostedConfig()
                self.renderSettings()
                self.pollDirAuth()
            }
        }
    }

    /// 把一个目录移出白名单；已有会话保留，只是不能再从这里新建。
    @objc private func removeHostedDir(_ sender: NSButton) {
        guard let path = sender.identifier?.rawValue, !path.isEmpty else { return }
        let remaining = (hostedConfig?.dirs ?? []).map(\.path).filter { $0 != path }
        guard remaining.count != (hostedConfig?.dirs.count ?? 0) else { return }
        Task {
            do {
                hostedConfig = try await client.setHostedDirs(remaining)
                renderSettings()
                // 白名单变了，网页的工程列表也得跟着刷新。
                snapshot = nil
                await refresh()
            } catch {
                alert(T("保存白名单失败"), error.localizedDescription)
                renderSettings()
            }
        }
    }

    /// 添加托管目录：只收这台机器上真实存在的目录，加进去后网页才能在那里建会话。
    @objc private func addHostedDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.prompt = T("加入白名单")
        panel.message = T("选中的目录会加入托管白名单：远程设备只能在这些目录里新建会话。")
        // 从已有白名单里挑一个当起点：面板一开就列 home 的话，桌面/文档/下载/外置磁盘
        // 会被逐个读一遍，系统就挨个弹授权。
        if let first = hostedConfig?.dirs.first?.path {
            panel.directoryURL = URL(fileURLWithPath: first, isDirectory: true)
        }
        guard panel.runModal() == .OK else { return }
        let picked = panel.urls.map { $0.resolvingSymlinksInPath().path }
        guard !picked.isEmpty else { return }
        applyHostedDirs(adding: picked)
    }

    /// 一键把桌面客户端已经索引到的工程目录加进白名单。
    @objc private func importHostedDirs() {
        settingsImportDirsButton?.isEnabled = false
        Task {
            defer { settingsImportDirsButton?.isEnabled = true }
            do {
                let found = try await client.projectDirs()
                guard !found.isEmpty else {
                    alert(T("没有找到工程目录"), T("桌面客户端里还没有索引到带目录的工程。"))
                    return
                }
                applyHostedDirs(adding: found)
            } catch {
                alert(T("读取工程目录失败"), error.localizedDescription)
            }
        }
    }

    /// 合并进现有白名单再整份写回；已经有的不重复加，一个都没多就不打扰。
    private func applyHostedDirs(adding more: [String]) {
        let existing = (hostedConfig?.dirs ?? []).map(\.path)
        var merged = existing
        for path in more where !merged.contains(path) { merged.append(path) }
        // 已在白名单里但还没授权（denied / pending / unknown）的目录要放行：重新添加一次
        // 是用户唯一能重新触发系统授权弹窗的动作。
        let reask = more.filter { path in
            guard let dir = hostedConfig?.dirs.first(where: { $0.path == path }) else { return false }
            return dir.auth != nil && dir.auth != "ok"
        }
        guard merged.count != existing.count || !reask.isEmpty else {
            alert(T("目录已在白名单里"), TF(T("这 %d 个目录都已经在托管白名单中。"), more.count))
            return
        }
        Task {
            do {
                hostedConfig = try await client.setHostedDirs(merged, probe: reask)
                renderSettings()
                // 白名单变了，网页的工程列表也得跟着刷新。
                snapshot = nil
                await refresh()
                // 授权探测是异步的：弹窗要等用户点过才有结果，隔一会儿再拉一次状态。
                watchDirAuth()
            } catch {
                alert(T("保存白名单失败"), error.localizedDescription)
                renderSettings()
            }
        }
    }

    @objc private func toggleFiles(_ sender: NSSwitch) {
        setDevtools(capability: "files", enabled: sender.state == .on, ttlSeconds: nil)
    }

    @objc private func toggleTerminal(_ sender: NSSwitch) {
        setDevtools(capability: "terminal", enabled: sender.state == .on, ttlSeconds: nil)
    }

    @objc private func toggleExpiryReminder(_ sender: NSSwitch) {
        expiryReminderEnabled = sender.state == .on
        if sender.state == .on { requestNotificationPermission() }
    }

    @objc private func toggleMessageBubble(_ sender: NSSwitch) {
        messageBubbleEnabled = sender.state == .on
        // 正在显示的那一个也一起收掉，否则开关看着像没生效。
        if sender.state == .off { dismissBubble() }
    }

    /// 电源断言失败（极少见：被企业策略或第三方电源管理工具拦）时把开关回退，
    /// 不能让界面显示「已开启」而实际没有保住。
    @objc private func togglePreventSleep(_ sender: NSSwitch) {
        let enabled = sender.state == .on
        preventSystemSleep = enabled
        guard !sleepAssertion.apply(enabled) else { return }
        preventSystemSleep = false
        sender.state = .off
        alert(T("无法阻止系统休眠"), T("系统拒绍了电源断言（IOPMAssertion）。可能被企业策略或其它电源管理工具限制。"))
    }

    /// 退出时一定要放掉断言，否则「阻止休眠」会跟着进程留在系统里。
    func applicationWillTerminate(_ notification: Notification) {
        sleepAssertion.release()
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// 远程工具快到点时提示一次；已经提醒过的按「能力 + 到期时间」记下来。
    private func checkDevtoolsExpiry() {
        guard expiryReminderEnabled, reachable, let devtools = snapshot?.devtools else { return }
        let now = Date().timeIntervalSince1970 * 1000
        let capabilities: [(String, DevtoolsCapabilityInfo?)] = [
            (T("文件浏览"), devtools.files),
            (T("命令执行"), devtools.terminal),
        ]
        for (label, capability) in capabilities {
            guard let capability, capability.enabled, let expiresAt = capability.expiresAt else { continue }
            let remaining = expiresAt - now
            guard remaining > 0, remaining <= expiryReminderLeadMs else { continue }
            let key = "\(label)-\(Int64(expiresAt))"
            guard !expiryReminded.contains(key) else { continue }
            expiryReminded.insert(key)
            notifyExpiring(label: label, minutes: max(1, Int((remaining / 60_000).rounded())))
        }
    }

    private func notifyExpiring(label: String, minutes: Int) {
        let content = UNMutableNotificationContent()
        content.title = T("远程工具即将关闭")
        content.body = TF(T("%@将在 %d 分钟后自动关闭；需要继续用就在菜单里重新开启。"), label, minutes)
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "devtools-expiry-\(label)-\(Int64(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - 新消息气泡

    /// 每两秒问一次 Bridge 有没有新消息；有新消息就在状态图标下面弹一下。
    private func pollMessages() async {
        guard reachable else { return }
        guard let fresh = try? await client.messages(since: lastMessageAt), !fresh.isEmpty else { return }
        if let latest = fresh.map({ $0.at }).max() { lastMessageAt = max(lastMessageAt, latest) }
        messageLog.append(contentsOf: fresh)
        if messageLog.count > 200 { messageLog.removeFirst(messageLog.count - 200) }
        renderMessageLog()
        // 消息总要进日志和 lastMessageAt；气泡只是提示，关掉不能把消息吞了。
        if messageBubbleEnabled, let latest = fresh.last { showMessageBubble(latest) }
    }

    private func showMessageBubble(_ message: ReceivedMessage) {
        dismissBubble()
        let width: CGFloat = 340
        let inset: CGFloat = 14
        let textWidth = width - inset * 2
        let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let bodyFont = NSFont.systemFont(ofSize: 12)

        let title = message.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTitle = !title.isEmpty
        let titleHeight: CGFloat = hasTitle ? 17 : 0

        let bounds = (message.text as NSString).boundingRect(
            with: NSSize(width: textWidth, height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: bodyFont]
        )
        let bodyHeight = min(ceil(bounds.height), 96)
        let metaHeight: CGFloat = 13
        let height = inset + titleHeight + (hasTitle ? 3 : 0) + metaHeight + 6 + bodyHeight + inset

        let content = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        content.material = .popover
        content.blendingMode = .behindWindow
        content.state = .active
        content.wantsLayer = true
        content.layer?.cornerRadius = 12
        content.layer?.borderWidth = 1
        content.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.6).cgColor
        content.layer?.masksToBounds = true

        var y = height - inset
        if hasTitle {
            y -= titleHeight
            let titleLabel = NSTextField(labelWithString: title)
            titleLabel.font = titleFont
            titleLabel.textColor = .labelColor
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.frame = NSRect(x: inset, y: y, width: textWidth, height: titleHeight)
            content.addSubview(titleLabel)
            y -= 3
        }

        var parts = [message.deviceName]
        if let project = message.project, !project.isEmpty { parts.append(project) }
        if let agent = message.agent, !agent.isEmpty { parts.append(agent) }
        y -= metaHeight
        let caption = NSTextField(labelWithString: parts.joined(separator: " · "))
        caption.font = .systemFont(ofSize: 10, weight: .medium)
        caption.textColor = .secondaryLabelColor
        caption.lineBreakMode = .byTruncatingTail
        caption.frame = NSRect(x: inset, y: y, width: textWidth, height: metaHeight)
        content.addSubview(caption)

        y -= 6 + bodyHeight
        let body = NSTextField(wrappingLabelWithString: message.text)
        body.font = bodyFont
        body.textColor = .secondaryLabelColor
        body.frame = NSRect(x: inset, y: y, width: textWidth, height: bodyHeight)
        content.addSubview(body)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = content
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .transient]

        // 贴在状态图标正下方；拿不到图标位置就退到屏幕右上角。
        if let host = statusItem.button?.window {
            window.setFrameOrigin(NSPoint(x: host.frame.maxX - width - 6, y: host.frame.minY - height - 6))
        } else if let screen = NSScreen.main {
            window.setFrameOrigin(NSPoint(
                x: screen.visibleFrame.maxX - width - 12,
                y: screen.visibleFrame.maxY - height - 12
            ))
        }
        window.alphaValue = 0
        window.orderFrontRegardless()

        bubbleWindow = window
        bubbleToken += 1
        let token = bubbleToken
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            window.animator().alphaValue = 1
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.2) { [weak self] in
            Task { @MainActor in
                guard let self, self.bubbleToken == token else { return }
                self.bubbleWindow = nil
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.6
                    window.animator().alphaValue = 0
                }, completionHandler: {
                    window.orderOut(nil)
                })
            }
        }
    }

    private func dismissBubble() {
        bubbleToken += 1
        bubbleWindow?.orderOut(nil)
        bubbleWindow = nil
    }

    // MARK: - Init / Bridge process

    @objc private func initBridge() {
        let defaults = UserDefaults.standard
        let relay = bridge?.relayUrl
            ?? defaults.string(forKey: "relayUrl")
            ?? "https://agent-bridge-preview.craftstead.app"

        let dialog = NSAlert()
        dialog.messageText = T("初始化") + " " + appName
        dialog.informativeText = T("选中继地址即可：房间号和凭据都在本机生成，中继只负责转发。")
        dialog.addButton(withTitle: T("初始化"))
        dialog.addButton(withTitle: T("取消"))

        let form = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 116))
        func field(_ row: Int, _ label: String, _ value: String) -> NSTextField {
            let y = 56 - row * 56
            let caption = NSTextField(labelWithString: label)
            caption.font = .systemFont(ofSize: 11)
            caption.textColor = .secondaryLabelColor
            caption.frame = NSRect(x: 0, y: y + 24, width: 360, height: 14)
            let input = NSTextField(frame: NSRect(x: 0, y: y, width: 360, height: 22))
            input.stringValue = value
            form.addSubview(caption)
            form.addSubview(input)
            return input
        }
        let relayField = field(0, T("中继地址"), relay)
        let nameField = field(1, T("本机名称"), Host.current().localizedName ?? "Mac")
        dialog.accessoryView = form

        NSApp.activate(ignoringOtherApps: true)
        guard dialog.runModal() == .alertFirstButtonReturn else { return }

        let relayValue = relayField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let nameValue = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relayValue.isEmpty else {
            alert(T("信息不完整"), T("中继地址必须填写。"))
            return
        }
        defaults.set(relayValue, forKey: "relayUrl")

        var args = ["init", "--relay", relayValue]
        if !nameValue.isEmpty { args += ["--name", nameValue] }
        guard let result = BridgeCLI.run(args, timeout: 30) else {
            alert(T("无法运行 Bridge"), T("找不到 node 或 apps/bridge/dist/main.js。"))
            return
        }
        guard result.code == 0 else {
            alert(T("初始化失败"), (result.error.isEmpty ? result.output : result.error).trimmingCharacters(in: .whitespacesAndNewlines))
            return
        }
        bridge = BridgeCLI.info()
        startBridge()
    }

    /// App 启动时如果已经初始化、Bridge 又没在跑，就直接拉起来，省得每次开机手动点。
    /// 端口被别的实例占着、找不到 node 或脚本时保持静默，交给菜单里的「启动 Bridge」人工处理。
    private func autoStartBridgeIfIdle() {
        guard !autoStartAttempted else { return }
        autoStartAttempted = true
        guard !reachable, bridge?.initialized == true, bridgeProcess == nil else { return }
        guard BridgeCLI.nodePath() != nil, BridgeCLI.scriptPath() != nil else { return }
        guard !BridgeCLI.adminPortBusy(AdminClient.port) else { return }
        startBridge()
    }

    @objc private func startBridge() {
        if BridgeCLI.adminPortBusy(AdminClient.port) {
            alert(
                T("已有 Bridge 在运行"),
                TF(T("127.0.0.1:%d 已被占用，通常是另一份状态目录的 Bridge（例如终端里用 AGENT_BRIDGE_HOME 启动的 preview 实例）。先停掉它，或在菜单「管理端口」里换一个端口。"), AdminClient.port)
            )
            Task { await refresh() }
            return
        }
        guard let node = BridgeCLI.nodePath() else {
            alert(T("找不到 node"), T("设置环境变量 AGENT_BRIDGE_NODE 指向 node 可执行文件。"))
            return
        }
        guard let script = BridgeCLI.scriptPath() else {
            alert(T("找不到 Bridge"), T("设置环境变量 AGENT_BRIDGE_BIN 指向 apps/bridge/dist/main.js。"))
            return
        }
        let stateDir = AdminClient.stateDir
        try? FileManager.default.createDirectory(
            at: stateDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // 目录已存在时 attributes 不生效，老版本留下的宽松权限要单独收紧。
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stateDir.path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = [script, "serve"]
        var environment = ProcessInfo.processInfo.environment
        environment["AGENT_BRIDGE_HOME"] = stateDir.path
        process.environment = environment

        let logPath = stateDir.appendingPathComponent("bridge.log")
        if !FileManager.default.fileExists(atPath: logPath.path) {
            FileManager.default.createFile(
                atPath: logPath.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }
        // 老版本留下的日志可能是 0644，打开前收紧一次。
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logPath.path)
        if let handle = try? FileHandle(forWritingTo: logPath) {
            handle.seekToEndOfFile()
            process.standardOutput = handle
            process.standardError = handle
        }
        do {
            try process.run()
        } catch {
            alert(T("启动失败"), error.localizedDescription)
            return
        }
        bridgeProcess = process
        let startedAt = Date()
        bridgeStartedAt = startedAt
        // A serve process that dies right away means it refused to start; surface why.
        DispatchQueue.global().async { [weak self] in
            process.waitUntilExit()
            let exitedFast = Date().timeIntervalSince(startedAt) < 5
            guard exitedFast, process.terminationStatus != 0 else { return }
            let tail = (try? String(contentsOf: logPath, encoding: .utf8))?
                .split(separator: "\n").suffix(6).joined(separator: "\n") ?? ""
            let code = process.terminationStatus
            Task { @MainActor in
                self?.bridgeProcess = nil
                self?.alert(T("Bridge 启动失败"), tail.isEmpty ? TF(T("进程已退出（代码 %d）"), code) : tail)
            }
        }
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refresh()
        }
    }

    @objc private func stopBridge() {
        guard let process = bridgeProcess, process.isRunning else { return }
        process.terminate()
        bridgeProcess = nil
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            await refresh()
        }
    }

    /// 端口按状态目录保存：preview 与生产的 Bridge 各用各的，可以同时运行。
    @objc private func changePort() {
        let current = AdminClient.port
        let dialog = NSAlert()
        dialog.messageText = T("管理端口")
        dialog.informativeText = T("本地管理接口只监听 127.0.0.1。preview 默认 47826，生产默认 47825；留空恢复按中继环境取默认值。保存后会重启菜单栏启动的 Bridge。")
        dialog.addButton(withTitle: T("保存"))
        dialog.addButton(withTitle: T("取消"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 22))
        field.stringValue = String(current)
        field.placeholderString = T("1024–65535，留空用默认")
        dialog.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        guard dialog.runModal() == .alertFirstButtonReturn else { return }

        if AdminClient.hasPortEnv {
            alert(T("环境变量优先"), T("当前设置了 AGENT_BRIDGE_ADMIN_PORT，菜单里保存的端口不会生效；删掉该环境变量并重开 App。"))
            return
        }

        let raw = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var target = current
        if raw.isEmpty {
            AdminClient.clearPort()
            target = AdminClient.defaultPort
        } else {
            guard let port = Int(raw), port >= 1024, port <= 65_535 else {
                alert(T("端口不合法"), T("请填 1024–65535 之间的整数，或留空恢复默认。"))
                return
            }
            do {
                try AdminClient.savePort(port)
            } catch {
                alert(T("保存端口失败"), error.localizedDescription)
                return
            }
            target = port
        }
        guard target != current else { return }

        // 只有菜单栏自己启动的进程才能代为重启；外部实例只保存设置并提示。
        guard bridgeProcess?.isRunning == true else {
            if reachable {
                alert(T("端口已保存"), TF(T("当前运行的 Bridge 不是菜单栏启动的，需要手动重启后才会监听 127.0.0.1:%d。"), target))
            } else {
                Task { await refresh() }
            }
            return
        }
        restartBridge()
    }

    private func restartBridge() {
        guard let process = bridgeProcess, process.isRunning else {
            startBridge()
            return
        }
        bridgeProcess = nil
        process.terminate()
        DispatchQueue.global().async { [weak self] in
            let deadline = Date().addingTimeInterval(5)
            while process.isRunning && Date() < deadline {
                usleep(50_000)
            }
            Task { @MainActor in
                // 端口文件已经改好，startBridge 会按新端口检查占用并启动。
                self?.startBridge()
            }
        }
    }

    private func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message.isEmpty ? T("（没有更多信息）") : message
        alert.alertStyle = .informational
        alert.addButton(withTitle: T("好"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - 日志表格

extension AppDelegate: NSTableViewDataSource, NSTableViewDelegate {
    private static let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredMessages().count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn else { return nil }
        let rows = filteredMessages()
        guard row >= 0, row < rows.count else { return nil }
        let message = rows[row]

        let identifier = NSUserInterfaceItemIdentifier("cell-\(column.identifier.rawValue)")
        let cell: NSTableCellView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView {
            cell = reused
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            let field = NSTextField(labelWithString: "")
            field.lineBreakMode = .byTruncatingTail
            field.autoresizingMask = [.width, .maxYMargin, .minYMargin]
            cell.addSubview(field)
            cell.textField = field
        }
        guard let field = cell.textField else { return cell }
        field.frame = NSRect(x: 2, y: 5, width: max(column.width - 6, 20), height: 16)

        switch column.identifier.rawValue {
        case "time":
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = Self.logTimeFormatter.string(from: Date(timeIntervalSince1970: message.at / 1000))
        case "device":
            field.font = .systemFont(ofSize: 12, weight: .medium)
            field.textColor = .labelColor
            field.stringValue = message.deviceName
        case "project":
            field.font = .systemFont(ofSize: 12)
            field.textColor = .labelColor
            field.stringValue = message.project ?? "—"
        case "agent":
            field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            field.textColor = .secondaryLabelColor
            field.stringValue = message.agent ?? "—"
        default:
            field.attributedStringValue = Self.messageSummary(message)
        }
        return cell
    }

    /// 消息列：有标题时标题在前，正文跟在后面；没有标题就只显示正文。
    private static func messageSummary(_ message: ReceivedMessage) -> NSAttributedString {
        let summary = NSMutableAttributedString()
        if let title = message.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            summary.append(NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                .foregroundColor: NSColor.labelColor,
            ]))
            summary.append(NSAttributedString(string: "  ", attributes: [.font: NSFont.systemFont(ofSize: 12)]))
        }
        summary.append(NSAttributedString(string: message.text, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]))
        return summary
    }
}

let app = NSApplication.shared

// `--dump` prints one status line and exits; used to verify the admin API
// without a GUI session.
if CommandLine.arguments.contains("--dump") {
    Task {
        _ = BridgeCLI.info() // 让端口默认值按中继环境取
        do {
            let snapshot = try await AdminClient().status()
            let devices = snapshot.devices.map { "\($0.name)(\($0.online ? T("在线") : T("离线")))" }
            print("ok relay=\(snapshot.relayOnline) connections=\(snapshot.connections.count) devices=\(devices.joined(separator: ","))")
            exit(0)
        } catch {
            print("fail \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            print("node=\(BridgeCLI.nodePath() ?? T("(未找到)"))")
            print("script=\(BridgeCLI.scriptPath() ?? T("(未找到)"))")
            if let info = BridgeCLI.info() {
                print("initialized=\(info.initialized) stateDir=\(info.stateDir)")
            } else {
                print(T("initialized=unknown（info 无法运行）"))
            }
            exit(1)
        }
    }
    RunLoop.main.run()
}

let delegate = AppDelegate()
app.delegate = delegate
app.run()
