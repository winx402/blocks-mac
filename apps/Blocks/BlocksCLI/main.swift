import BlocksCore
import Darwin
import Dispatch
import Foundation
import Security
#if BLOCKS_LOCAL_DEVELOPMENT
import AppKit
#endif

private final class LocalBrokerProbe: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var trusted = false
    func complete(_ result: Bool) {
        lock.lock(); trusted = result; lock.unlock()
        ready.signal()
    }
    func wait() -> Bool? {
        guard ready.wait(timeout: .now() + 2) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return trusted
    }
}

private func verifyBroker(_ proxy: BlocksActionBrokerClientXPCProtocol, connection: NSXPCConnection) -> Bool? {
    let probe = LocalBrokerProbe()
    proxy.probe?(withReply: {
        #if BLOCKS_LOCAL_DEVELOPMENT
        probe.complete(BlocksLocalBuildTrust.accepts(
            processIdentifier: connection.processIdentifier,
            userIdentifier: connection.effectiveUserIdentifier, role: "broker"
        ))
        #else
        // The pre-resume signing requirement authenticates each XPC message.
        probe.complete(connection.processIdentifier > 0 && connection.effectiveUserIdentifier == getuid())
        #endif
    })
    return probe.wait()
}

private func brokerConnectionRequirement() -> String? {
    #if BLOCKS_LOCAL_DEVELOPMENT
    return BlocksLocalBuildTrust.connectionRequirement(role: "broker")
    #else
    var own: SecCode?
    var staticCode: SecStaticCode?
    var information: CFDictionary?
    guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
          SecCodeCopyStaticCode(own, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
          let values = information as? [CFString: Any],
          let team = values[kSecCodeInfoTeamIdentifier] as? String,
          team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { return nil }
    return "anchor apple generic and identifier \"app.blocks.action-broker\" and certificate leaf[subject.OU] = \"\(team)\""
    #endif
}

// Keep encoding, generic action execution, and process termination in separate
// optimized functions. Issue #46 reports an Xcode 27 beta SimplifyCFG crash in
// an executeAction specialization. These no-inline boundaries reduce coupling
// to Never-returning tails; they are a workaround pending Xcode 27 validation.
struct CLIExecutionOutput {
    let data: Data?
    let exitCode: Int32
}

@inline(never)
func encodeCLIOutput<T: Encodable>(_ value: T, exitCode: Int32 = 0) -> CLIExecutionOutput {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    do {
        let data = try encoder.encode(value)
        return CLIExecutionOutput(data: data, exitCode: exitCode)
    } catch {
        return CLIExecutionOutput(data: nil, exitCode: 1)
    }
}

@inline(never)
func emit(_ output: CLIExecutionOutput) -> Never {
    if let data = output.data {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    } else {
        let message = cliText("Unable to encode output.", "无法编码输出。", "出力をエンコードできませんでした。")
        fputs("{\"ok\":false,\"error\":{\"code\":\"json_encode_failed\",\"message\":\"\(message)\"}}\n", stderr)
    }
    exit(output.exitCode)
}

@inline(never)
func emit<T: Encodable>(_ value: T, exitCode: Int32 = 0) -> Never {
    emit(encodeCLIOutput(value, exitCode: exitCode))
}


extension ActionBrokerError {
    func localizedForCLI(actionID: ActionID? = nil) -> Self {
        let localized = cliBrokerMessage(
            code: code, message: message,
            clipboardManagement: actionID == BlocksAction.clipboardManage.actionID
        )
        guard localized != message else { return self }
        return .init(category: category, code: code, message: localized, retryable: retryable, details: details)
    }
}

struct CLITerminalOutput<Result: Codable>: Encodable {
    let protocolVersion: Int
    let requestID: ActionRequestID
    let actionID: ActionID
    let status: ActionBrokerTerminalStatus
    let result: Result?
    let error: ActionBrokerError?

    init(_ response: ActionBrokerTerminalResponse<Result>) {
        protocolVersion = response.protocolVersion
        requestID = response.requestID
        actionID = response.actionID
        status = response.status
        result = response.result
        error = response.error?.localizedForCLI(actionID: actionID)
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestID = "request_id"
        case actionID = "action_id"
        case status, result, error
    }
}

// List output is another value-returning optimization boundary. Combining a
// cross-module optional-error comparison/ternary with generic Never emission
// generated unconditional brk instructions on Swift 6.3.3, in both outcomes.
// Keep status selection and encoding outside the process-terminating caller.
@inline(never)
func encodeActionListOutput(_ response: CLIActionListResponse) -> CLIExecutionOutput {
    let exitCode: Int32
    switch response.error {
    case .none: exitCode = 0
    case .some: exitCode = 1
    }
    let output = CLIActionListResponse(actions: response.actions, error: response.error?.localizedForCLI())
    return encodeCLIOutput(output, exitCode: exitCode)
}

struct ActionListOutput: Codable {
    let actions: [ActionDescriptor]
}

#if BLOCKS_LOCAL_DEVELOPMENT
/// The source-installed CLI never starts a LaunchAgent.  It first probes the
/// authenticated App socket so a submit has exactly one possible delivery.
/// Only an unavailable preflight can be retried after a verified App launch;
/// an action request is never replayed.
private func prepareLocalActionHost() throws {
    do {
        _ = try LocalActionTransport.request(operation: .probe, timeout: 2)
        return
    } catch let error as LocalActionTransport.Error {
        guard case .unavailable = error else { throw localTransportError(error) }
    }

    guard launchVerifiedLocalAppIfNeeded() else {
        throw BlocksCLITransportError.localAppUnavailable
    }

    for _ in 0..<20 {
        Thread.sleep(forTimeInterval: 0.1)
        do {
            _ = try LocalActionTransport.request(operation: .probe, timeout: 1)
            return
        } catch let error as LocalActionTransport.Error {
            guard case .unavailable = error else { throw localTransportError(error) }
        }
    }
    throw BlocksCLITransportError.localAppUnavailable
}

/// `open` is deliberately restricted to the manifest-pinned App executable.
/// If that evidence is absent, the CLI asks the user to open Blocks instead of
/// choosing an application by bundle identifier or a guessed path.
private func launchVerifiedLocalAppIfNeeded() -> Bool {
    guard let home = getpwuid(getuid())?.pointee.pw_dir else { return false }
    let appURL = URL(fileURLWithPath: String(cString: home), isDirectory: true)
        .appendingPathComponent("Applications/Blocks.app", isDirectory: true)
    let executableURL = appURL.appendingPathComponent("Contents/MacOS/Blocks", isDirectory: false)
    guard BlocksLocalBuildTrust.accepts(executableURL: executableURL, role: "app") else { return false }

    let alreadyRunning = NSRunningApplication
        .runningApplications(withBundleIdentifier: BlocksRuntimeIdentity.applicationBundleIdentifier)
        .contains { $0.bundleURL?.standardizedFileURL == appURL.standardizedFileURL }
    guard !alreadyRunning else { return true }

    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launch.arguments = ["-g", appURL.path]
    do {
        try launch.run()
        launch.waitUntilExit()
        return launch.terminationStatus == 0
    } catch {
        return false
    }
}

private func localTransportError(_ error: LocalActionTransport.Error) -> BlocksCLITransportError {
    switch error {
    case .unavailable: return .localAppUnavailable
    case .untrustedPeer: return .untrustedPeer
    case .timedOut: return .localTimedOut
    case .invalidFrame: return .localInvalidResponse
    }
}

private func localTimeoutResponse<Payload: Codable, Result: Codable>(
    request: ActionBrokerRequest<Payload>
) -> ActionBrokerTerminalResponse<Result> {
    .failed(
        requestID: request.requestID,
        actionID: request.actionID,
        error: ActionBrokerError(
            category: .timeout,
            code: "broker_response_timeout",
            message: cliText("The action broker did not return a terminal response before the deadline.", "操作代理未及时响应。", "アクションブローカーから時間内に応答がありませんでした。"),
            retryable: true
        )
    )
}
#endif

private final class ActionListReply: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var data: Data?
    func finish(response: CLIActionListResponse) {
        finish((try? JSONEncoder().encode(response)) ?? Data())
    }
    func finish(_ data: Data) {
        lock.lock()
        guard self.data == nil else { lock.unlock(); return }
        self.data = data
        lock.unlock()
        ready.signal()
    }
    func wait() -> CLIActionListResponse {
        guard ready.wait(timeout: .now() + 12) == .success else {
            return .init(error: ActionBrokerError(category: .availability, code: "broker_response_timeout",
                message: cliText("The action list request timed out.", "获取操作列表超时。", "アクション一覧の取得がタイムアウトしました。"), retryable: true))
        }
        lock.lock(); defer { lock.unlock() }
        return data.flatMap { try? JSONDecoder().decode(CLIActionListResponse.self, from: $0) }
            ?? .init(error: ActionBrokerError(category: .transport, code: "invalid_broker_response",
                message: cliText("The action broker returned an invalid action list.", "操作代理返回的操作列表无效。", "アクションブローカーから無効な一覧が返されました。"), retryable: false))
    }
}

private func liveActionList() -> CLIActionListResponse {
#if BLOCKS_LOCAL_DEVELOPMENT
    do {
        try prepareLocalActionHost()
        let data = try LocalActionTransport.request(operation: .list)
        return try JSONDecoder().decode(CLIActionListResponse.self, from: data)
    } catch let error as BlocksCLITransportError {
        return .init(error: error.brokerError)
    } catch let error as LocalActionTransport.Error {
        return .init(error: localTransportError(error).brokerError)
    } catch {
        return .init(error: BlocksCLITransportError.localInvalidResponse.brokerError)
    }
#else
    let result = ActionListReply()
    guard let requirement = brokerConnectionRequirement() else {
        return .init(error: ActionBrokerError(category: .availability, code: "local_identity_unavailable",
            message: cliText("The local CLI identity could not be verified.", "无法验证本地 CLI 的身份。", "ローカル CLI の識別情報を確認できませんでした。"), retryable: false))
    }
    let connection = NSXPCConnection(machServiceName: BlocksActionBrokerXPC.machServiceName)
    connection.setCodeSigningRequirement(requirement)
    connection.remoteObjectInterface = NSXPCInterface(with: BlocksActionBrokerClientXPCProtocol.self)
    connection.invalidationHandler = {
        result.finish(response: .init(error: BlocksCLITransportError.proxyUnavailable.brokerError))
    }
    connection.interruptionHandler = connection.invalidationHandler
    connection.resume()
    defer { connection.invalidate() }
    let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
        result.finish(response: .init(error: BlocksCLITransportError.proxyUnavailable.brokerError))
    } as? BlocksActionBrokerClientXPCProtocol
    guard let proxy, let trusted = verifyBroker(proxy, connection: connection) else {
        result.finish(response: .init(error: BlocksCLITransportError.proxyUnavailable.brokerError))
        return result.wait()
    }
    guard trusted else {
        result.finish(response: .init(error: BlocksCLITransportError.untrustedPeer.brokerError))
        return result.wait()
    }
    let invoked: Void? = proxy.listActions?(withReply: { result.finish($0) })
    if invoked == nil {
        result.finish(CLIActionListResponse.failure("upgrade_required", cliText("Restart or upgrade Blocks and its Action Broker to load module authorization.", "请重启或更新 Blocks 和操作代理以加载模块授权。", "モジュールの許可を読み込むには、Blocks とアクションブローカーを再起動または更新してください。")))
    }
    return result.wait()
#endif
}

struct HelpOutput: Codable {
    let usage: String
    let actions: [String]
}

func value(after flag: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else {
        return nil
    }
    return args[index + 1]
}

struct ScreenshotCLIParseError: Error {
    let code: String
    let message: String

    init(code: String = "invalid_arguments", message: String) {
        self.code = code
        self.message = message
    }
}

struct ActionCLIArguments<Request: Codable> {
    let request: Request
    let dryRun: Bool
    let outputPath: String?
    let allowOverwrite: Bool

    init(
        request: Request,
        dryRun: Bool,
        outputPath: String? = nil,
        allowOverwrite: Bool = false
    ) {
        self.request = request
        self.dryRun = dryRun
        self.outputPath = outputPath
        self.allowOverwrite = allowOverwrite
    }
}

struct ActionCLIDryRunResult<Request: Codable>: Codable {
    let dryRun: Bool
    let request: Request

    private enum CodingKeys: String, CodingKey {
        case dryRun = "dry_run"
        case request
    }
}

private func optionValue(after option: String, at index: Int, in args: [String]) throws -> String {
    guard args.indices.contains(index + 1), !args[index + 1].hasPrefix("--") else {
        throw ScreenshotCLIParseError(message: cliText("Missing value for \(option).", "\(option) 缺少值。", "\(option) の値を指定してください。"))
    }
    return args[index + 1]
}

private func rejectDuplicate(_ option: String, seen: inout Set<String>) throws {
    guard seen.insert(option).inserted else {
        throw ScreenshotCLIParseError(message: cliText("Duplicate option: \(option)", "选项重复：\(option)", "オプションが重複しています: \(option)"))
    }
}

private func parseLimit(_ value: String) throws -> Int {
    guard let limit = Int(value) else {
        throw ScreenshotHistoryActionValidationError.invalidLimit
    }
    return limit
}

func parseScreenshotArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotCaptureActionInput> {
    var interaction: ScreenshotCaptureInteraction?
    var kind: ScreenshotCaptureActionKind?
    var displayScope: ScreenshotCaptureActionDisplayScope?
    var copy: Bool?
    var outputPath: String?
    var format: ScreenshotCaptureFormat = .png
    var watermark: ScreenshotCaptureWatermarkSelection = .default
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--dry-run":
            dryRun = true
            index += 1
        case "--interactive":
            guard interaction == nil else {
                throw ScreenshotCLIParseError(message: cliText("Choose exactly one of --interactive or --no-editor.", "请选择 --interactive 或 --no-editor。", "--interactive または --no-editor のどちらか一方を指定してください。"))
            }
            interaction = .interactive
            index += 1
        case "--no-editor":
            guard interaction == nil else {
                throw ScreenshotCLIParseError(message: cliText("Choose exactly one of --interactive or --no-editor.", "请选择 --interactive 或 --no-editor。", "--interactive または --no-editor のどちらか一方を指定してください。"))
            }
            interaction = .noEditor
            index += 1
        case "--kind":
            let rawValue = try optionValue(after: option, at: index, in: args)
            guard let parsed = ScreenshotCaptureActionKind(rawValue: rawValue) else {
                throw ScreenshotCLIParseError(message: cliText("Invalid screenshot kind. Use smart, region, window, or display.", "截图类型无效。请使用 smart、region、window 或 display。", "スクリーンショットの種類が無効です。smart、region、window、display のいずれかを指定してください。"))
            }
            kind = parsed
            index += 2
        case "--display-scope":
            let rawValue = try optionValue(after: option, at: index, in: args)
            switch rawValue {
            case "current":
                displayScope = .current
            case "all":
                displayScope = .all
            default:
                guard let displayID = UInt32(rawValue), displayID > 0 else {
                    throw ScreenshotCLIParseError(message: cliText("Invalid display scope. Use current, all, or a positive display ID.", "显示器范围无效。请使用 current、all 或正整数显示器 ID。", "ディスプレイの範囲が無効です。current、all、または正のディスプレイ ID を指定してください。"))
                }
                displayScope = .displayID(displayID)
            }
            index += 2
        case "--copy":
            copy = true
            index += 1
        case "--output":
            outputPath = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--format":
            let rawValue = try optionValue(after: option, at: index, in: args)
            guard let parsed = ScreenshotCaptureFormat(rawValue: rawValue) else {
                throw ScreenshotCLIParseError(message: cliText("Invalid screenshot format. Use png or jpeg.", "截图格式无效。请使用 png 或 jpeg。", "スクリーンショット形式が無効です。png または jpeg を指定してください。"))
            }
            format = parsed
            index += 2
        case "--watermark":
            let rawValue = try optionValue(after: option, at: index, in: args)
            switch rawValue {
            case "default":
                watermark = .default
            case "none":
                watermark = .none
            default:
                guard let presetID = UUID(uuidString: rawValue) else {
                    throw ScreenshotCLIParseError(
                        message: cliText("Invalid watermark. Use default, none, or a preset UUID.", "水印无效。请使用 default、none 或预设 UUID。", "透かしの指定が無効です。default、none、またはプリセットの UUID を指定してください。")
                    )
                }
                watermark = .presetID(presetID)
            }
            index += 2
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown screenshot option: \(option)", "未知截图选项：\(option)", "不明なスクリーンショットオプション: \(option)"))
        }
    }

    guard let interaction else {
        throw ScreenshotCLIParseError(message: cliText("Choose exactly one of --interactive or --no-editor.", "请选择 --interactive 或 --no-editor。", "--interactive または --no-editor のどちらか一方を指定してください。"))
    }
    let resolvedKind: ScreenshotCaptureActionKind
    switch interaction {
    case .interactive:
        resolvedKind = kind ?? .smart
    case .noEditor:
        guard let kind else {
            throw ScreenshotCLIParseError(message: cliText("--no-editor requires --kind region|window|display.", "--no-editor 需要 --kind region|window|display。", "--no-editor には --kind region|window|display が必要です。"))
        }
        resolvedKind = kind
    }

    return ActionCLIArguments(
        request: try ScreenshotCaptureActionInput(
            kind: resolvedKind,
            interaction: interaction,
            displayScope: displayScope,
            copy: copy,
            outputPath: outputPath,
            format: format,
            watermark: watermark
        ),
        dryRun: dryRun,
        outputPath: outputPath,
        allowOverwrite: true
    )
}

func parseScrollingStatusArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotScrollingStatusActionInput> {
    var dryRun = false
    var seenOptions = Set<String>()

    for option in args {
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--dry-run":
            dryRun = true
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown scrolling status option: \(option)", "未知滚动截图状态选项：\(option)", "不明なスクロール撮影の状態オプション: \(option)"))
        }
    }
    return ActionCLIArguments(
        request: ScreenshotScrollingStatusActionInput(),
        dryRun: dryRun
    )
}

func parseScrollingFinishArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotScrollingFinishActionInput> {
    var sessionID: String?
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--session-id":
            sessionID = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--dry-run":
            dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown scrolling finish option: \(option)", "未知滚动截图完成选项：\(option)", "不明なスクロール撮影の完了オプション: \(option)"))
        }
    }
    return ActionCLIArguments(
        request: try ScreenshotScrollingFinishActionInput(sessionID: sessionID ?? ""),
        dryRun: dryRun
    )
}

func parseScrollingCancelArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotScrollingCancelActionInput> {
    var sessionID: String?
    var confirm = false
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--session-id":
            sessionID = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--confirm":
            confirm = true
            index += 1
        case "--dry-run":
            dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown scrolling cancel option: \(option)", "未知滚动截图取消选项：\(option)", "不明なスクロール撮影のキャンセルオプション: \(option)"))
        }
    }
    return ActionCLIArguments(
        request: try ScreenshotScrollingCancelActionInput(
            sessionID: sessionID ?? "",
            confirm: confirm
        ),
        dryRun: dryRun
    )
}

private struct HistoryPageCLIOptions {
    let cursor: String?
    let limit: Int
    let includeOCR: Bool
    let query: String?
    let dryRun: Bool
}

private func parseHistoryPageOptions(_ args: [String], requiresQuery: Bool) throws -> HistoryPageCLIOptions {
    var cursor: String?
    var limit = ScreenshotHistoryQueryActionInput.defaultLimit
    var includeOCR = false
    var query: String?
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--cursor":
            cursor = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--limit":
            limit = try parseLimit(optionValue(after: option, at: index, in: args))
            index += 2
        case "--include-ocr":
            includeOCR = true
            index += 1
        case "--query" where requiresQuery:
            query = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--dry-run":
            dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown history option: \(option)", "未知截图历史选项：\(option)", "不明な履歴オプション: \(option)"))
        }
    }
    if requiresQuery, query == nil {
        throw ScreenshotHistoryActionValidationError.invalidQuery
    }
    return HistoryPageCLIOptions(
        cursor: cursor,
        limit: limit,
        includeOCR: includeOCR,
        query: query,
        dryRun: dryRun
    )
}

func parseHistoryQueryArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotHistoryQueryActionInput> {
    let options = try parseHistoryPageOptions(args, requiresQuery: false)
    return ActionCLIArguments(
        request: try ScreenshotHistoryQueryActionInput(
            cursor: options.cursor,
            limit: options.limit,
            includeOCR: options.includeOCR
        ),
        dryRun: options.dryRun
    )
}

func parseHistorySearchArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotHistorySearchActionInput> {
    let options = try parseHistoryPageOptions(args, requiresQuery: true)
    return ActionCLIArguments(
        request: try ScreenshotHistorySearchActionInput(
            query: options.query ?? "",
            cursor: options.cursor,
            limit: options.limit,
            includeOCR: options.includeOCR
        ),
        dryRun: options.dryRun
    )
}

func parseOCRStatusArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotOCRStatusActionInput> {
    var recordIDs = [String]()
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        switch option {
        case "--record-id":
            recordIDs.append(try optionValue(after: option, at: index, in: args))
            index += 2
        case "--dry-run":
            try rejectDuplicate(option, seen: &seenOptions)
            dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown OCR status option: \(option)", "未知 OCR 状态选项：\(option)", "不明な OCR 状態オプション: \(option)"))
        }
    }
    return ActionCLIArguments(
        request: try ScreenshotOCRStatusActionInput(recordIDs: recordIDs),
        dryRun: dryRun
    )
}

func parseOCRRetryArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotOCRRetryActionInput> {
    var recordID: String?
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--record-id":
            recordID = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--dry-run":
            dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown OCR retry option: \(option)", "未知 OCR 重试选项：\(option)", "不明な OCR 再試行オプション: \(option)"))
        }
    }
    return ActionCLIArguments(
        request: try ScreenshotOCRRetryActionInput(recordID: recordID ?? ""),
        dryRun: dryRun
    )
}

func parseHistoryExportArguments(_ args: [String]) throws -> ActionCLIArguments<ScreenshotHistoryExportActionInput> {
    var recordID: String?
    var format: ScreenshotCaptureFormat = .png
    var outputPath: String?
    var allowOverwrite = false
    var dryRun = false
    var seenOptions = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        try rejectDuplicate(option, seen: &seenOptions)
        switch option {
        case "--record-id":
            recordID = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--format":
            let rawValue = try optionValue(after: option, at: index, in: args)
            guard let parsed = ScreenshotCaptureFormat(rawValue: rawValue) else {
                throw ScreenshotCLIParseError(code: "invalid_format", message: cliText("Invalid export format. Use png or jpeg.", "导出格式无效。请使用 png 或 jpeg。", "書き出し形式が無効です。png または jpeg を指定してください。"))
            }
            format = parsed
            index += 2
        case "--output":
            outputPath = try optionValue(after: option, at: index, in: args)
            index += 2
        case "--overwrite":
            allowOverwrite = true
            index += 1
        case "--dry-run":
            dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown history export option: \(option)", "未知历史导出选项：\(option)", "不明な履歴書き出しオプション: \(option)"))
        }
    }
    guard let outputPath, !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ScreenshotCLIParseError(message: cliText("History export requires --output PATH.", "导出截图需要 --output PATH。", "履歴の書き出しには --output PATH が必要です。"))
    }
    return ActionCLIArguments(
        request: try ScreenshotHistoryExportActionInput(recordID: recordID ?? "", format: format),
        dryRun: dryRun,
        outputPath: outputPath,
        allowOverwrite: allowOverwrite
    )
}

private enum OutputDestinationKind {
    case missing
    case regularFile(OutputDestinationIdentity)
}

private struct OutputDestinationIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let fileType: mode_t

    init(metadata: stat) {
        device = metadata.st_dev
        inode = metadata.st_ino
        fileType = metadata.st_mode & mode_t(S_IFMT)
    }
}

private struct PreparedOutputDestination {
    let url: URL
    let temporaryURL: URL
    let file: FileHandle
    let existingIdentity: OutputDestinationIdentity?
    private var isClosed = false

    init(
        url: URL,
        temporaryURL: URL,
        file: FileHandle,
        existingIdentity: OutputDestinationIdentity?
    ) {
        self.url = url
        self.temporaryURL = temporaryURL
        self.file = file
        self.existingIdentity = existingIdentity
    }

    mutating func finish(success: Bool) throws {
        guard !isClosed else { return }
        isClosed = true
        if success {
            do {
                try file.synchronize()
                try file.close()
                if let existingIdentity {
                    // This narrows, but cannot atomically close, the lstat-to-replace TOCTOU window.
                    try recheckOutputDestination(at: url.path, matches: existingIdentity)
                    _ = try FileManager.default.replaceItemAt(
                        url,
                        withItemAt: temporaryURL,
                        backupItemName: nil,
                        options: [.usingNewMetadataOnly]
                    )
                } else {
                    try FileManager.default.moveItem(at: temporaryURL, to: url)
                }
            } catch let error as ScreenshotCLIParseError {
                try? file.close()
                try? FileManager.default.removeItem(at: temporaryURL)
                throw error
            } catch {
                try? file.close()
                try? FileManager.default.removeItem(at: temporaryURL)
                throw ScreenshotCLIParseError(
                    code: "output_finalize_failed",
                    message: cliText("Unable to finalize output file.", "无法保存输出文件。", "出力ファイルを保存できませんでした。")
                )
            }
        } else {
            try? file.close()
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }
}

private func outputDestinationKind(at path: String) throws -> OutputDestinationKind {
    var metadata = stat()
    let result = path.withCString { lstat($0, &metadata) }
    if result == 0 {
        let kind = metadata.st_mode & mode_t(S_IFMT)
        if kind == mode_t(S_IFLNK) {
            throw ScreenshotCLIParseError(
                code: "output_symlink_rejected",
                message: cliText("Output destination must not be a symbolic link.", "输出路径不能是符号链接。", "出力先にシンボリックリンクは指定できません。")
            )
        }
        guard kind == mode_t(S_IFREG) else {
            throw ScreenshotCLIParseError(
                code: "output_not_regular_file",
                message: cliText("Output destination must be a regular file.", "输出路径必须指向普通文件。", "出力先には通常のファイルを指定してください。")
            )
        }
        return .regularFile(OutputDestinationIdentity(metadata: metadata))
    }
    guard errno == ENOENT else {
        throw ScreenshotCLIParseError(
            code: "output_unavailable",
            message: cliText("Unable to inspect output destination.", "无法检查输出路径。", "出力先を確認できませんでした。")
        )
    }
    return .missing
}

private func recheckOutputDestination(
    at path: String,
    matches expectedIdentity: OutputDestinationIdentity
) throws {
    var metadata = stat()
    let result = path.withCString { lstat($0, &metadata) }
    guard result == 0, OutputDestinationIdentity(metadata: metadata) == expectedIdentity else {
        throw ScreenshotCLIParseError(
            code: "output_destination_changed",
            message: cliText("Output destination changed before finalization.", "保存前输出路径发生了变化。", "保存前に出力先が変更されました。")
        )
    }
}

private func makeOutputOpenError() -> ScreenshotCLIParseError {
    switch errno {
    case ELOOP:
        ScreenshotCLIParseError(
            code: "output_symlink_rejected",
            message: cliText("Output destination must not be a symbolic link.", "输出路径不能是符号链接。", "出力先にシンボリックリンクは指定できません。")
        )
    case EEXIST:
        ScreenshotCLIParseError(
            code: "output_exists",
            message: cliText("Output destination already exists; pass --overwrite to replace it.", "输出文件已存在。使用 --overwrite 替换。", "出力ファイルがすでにあります。置き換えるには --overwrite を指定してください。")
        )
    case ENOENT, ENOTDIR:
        ScreenshotCLIParseError(
            code: "output_directory_unavailable",
            message: cliText("Output directory does not exist.", "输出目录不存在。", "出力先のディレクトリがありません。")
        )
    default:
        ScreenshotCLIParseError(
            code: "output_create_failed",
            message: cliText("Unable to create or open output destination.", "无法创建或打开输出文件。", "出力ファイルを作成または開くことができませんでした。")
        )
    }
}

private func prepareOutputDestination(
    path: String,
    allowOverwrite: Bool
) throws -> PreparedOutputDestination {
    let kind = try outputDestinationKind(at: path)
    let existingIdentity: OutputDestinationIdentity?
    switch kind {
    case .missing:
        existingIdentity = nil
    case let .regularFile(identity):
        existingIdentity = identity
    }
    if existingIdentity != nil, !allowOverwrite {
        throw ScreenshotCLIParseError(
            code: "output_exists",
            message: cliText("Output destination already exists; pass --overwrite to replace it.", "输出文件已存在。使用 --overwrite 替换。", "出力ファイルがすでにあります。置き換えるには --overwrite を指定してください。")
        )
    }

    let url = URL(fileURLWithPath: path)
    let temporaryURL = url.deletingLastPathComponent().appendingPathComponent(
        ".blocks-export-\(UUID().uuidString).tmp",
        isDirectory: false
    )
    let descriptor = temporaryURL.path.withCString {
        Darwin.open(
            $0,
            O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL,
            mode_t(S_IRUSR | S_IWUSR)
        )
    }
    guard descriptor >= 0 else {
        throw makeOutputOpenError()
    }
    if fchmod(descriptor, mode_t(S_IRUSR | S_IWUSR)) != 0 {
        Darwin.close(descriptor)
        try? FileManager.default.removeItem(at: temporaryURL)
        throw ScreenshotCLIParseError(
            code: "output_create_failed",
            message: cliText("Unable to secure output destination.", "无法安全打开输出路径。", "出力先を安全に開けませんでした。")
        )
    }
    return PreparedOutputDestination(
        url: url,
        temporaryURL: temporaryURL,
        file: FileHandle(fileDescriptor: descriptor, closeOnDealloc: false),
        existingIdentity: existingIdentity
    )
}

func emitActionFailure<Result: Codable>(
    actionID: ActionID,
    requestID: ActionRequestID,
    error: ActionBrokerError,
    resultType _: Result.Type,
    exitCode: Int32
) -> Never {
    emit(
        ActionBrokerTerminalResponse<Result>.failed(
            requestID: requestID,
            actionID: actionID,
            error: error
        ),
        exitCode: exitCode
    )
}

func emitArgumentFailure<Result: Codable>(
    actionID: ActionID,
    requestID: ActionRequestID,
    error: Error,
    resultType: Result.Type
) -> Never {
    let brokerError: ActionBrokerError
    switch error {
    case let error as ScreenshotCLIParseError:
        brokerError = ActionBrokerError(
            category: .invalidRequest,
            code: error.code,
            message: error.message,
            retryable: false
        )
    case let error as ScreenshotCaptureActionValidationError:
        brokerError = ActionBrokerError(
            category: .invalidRequest,
            code: "invalid_arguments",
            message: cliBrokerMessage(code: error.code, message: error.message),
            retryable: false,
            details: ["validation_code": .string(error.code)]
        )
    case let error as ScreenshotHistoryActionValidationError:
        brokerError = ActionBrokerError(
            category: .invalidRequest,
            code: error.code,
            message: cliBrokerMessage(code: error.code, message: error.message),
            retryable: false
        )
    case let error as ScreenshotScrollingActionValidationError:
        brokerError = ActionBrokerError(
            category: .invalidRequest,
            code: error.code,
            message: cliBrokerMessage(code: error.code, message: error.message),
            retryable: false
        )
    default:
        brokerError = ActionBrokerError(
            category: .invalidRequest,
            code: "invalid_arguments",
            message: cliText("Invalid screenshot arguments.", "截图参数无效。", "スクリーンショットの引数が無効です。"),
            retryable: false
        )
    }
    emitActionFailure(
        actionID: actionID,
        requestID: requestID,
        error: brokerError,
        resultType: resultType,
        exitCode: 2
    )
}

@inline(never)
func submitToBroker<Payload: Codable, Result: Codable>(
    _ request: ActionBrokerRequest<Payload>,
    outputFile: FileHandle?,
    timeout: TimeInterval,
    resultType _: Result.Type
) throws -> ActionBrokerTerminalResponse<Result> {
#if BLOCKS_LOCAL_DEVELOPMENT
    let requestData = try JSONEncoder().encode(request)
    try prepareLocalActionHost()
    do {
        let data = try LocalActionTransport.request(
            operation: .submit,
            payload: requestData,
            outputFile: outputFile,
            timeout: timeout
        )
        return try JSONDecoder().decode(ActionBrokerTerminalResponse<Result>.self, from: data)
    } catch let error as LocalActionTransport.Error {
        if case .timedOut = error {
            // Cancellation is a fresh authenticated connection and carries
            // only the UTF-8 request ID. Do not replay the timed-out submit:
            // a peer may have already accepted and started it.
            _ = try? LocalActionTransport.request(
                operation: .cancel,
                payload: Data(request.requestID.rawValue.utf8),
                timeout: 5
            )
            return localTimeoutResponse(request: request)
        }
        throw localTransportError(error)
    } catch {
        throw BlocksCLITransportError.localInvalidResponse
    }
#else
    let requestData = try JSONEncoder().encode(request)
    let connection = NSXPCConnection(machServiceName: BlocksActionBrokerXPC.machServiceName)
    guard let requirement = brokerConnectionRequirement() else {
        throw BlocksCLITransportError.localIdentityUnavailable
    }
    connection.setCodeSigningRequirement(requirement)
    connection.remoteObjectInterface = NSXPCInterface(with: BlocksActionBrokerClientXPCProtocol.self)

    let result = BrokerReplyBox<Result>()
    connection.invalidationHandler = {
        result.finish(.failure(ActionBrokerError(
            category: .availability,
            code: "broker_unavailable",
            message: BlocksCLITransportError.brokerUnavailableMessage,
            retryable: false
        )))
    }
    connection.interruptionHandler = connection.invalidationHandler
    connection.resume()

    let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
        result.finish(.failure(ActionBrokerError(
            category: .availability,
            code: "broker_unavailable",
            message: BlocksCLITransportError.brokerUnavailableMessage,
            retryable: false
        )))
    } as? BlocksActionBrokerClientXPCProtocol
    guard let proxy else {
        connection.invalidate()
        throw BlocksCLITransportError.proxyUnavailable
    }
    guard let trustedPeer = verifyBroker(proxy, connection: connection) else {
        connection.invalidate()
        throw BlocksCLITransportError.proxyUnavailable
    }
    guard trustedPeer else {
        connection.invalidate()
        throw BlocksCLITransportError.untrustedPeer
    }
    proxy.submit(requestData, outputFile: outputFile) { data in
        do {
            result.finish(.success(try JSONDecoder().decode(
                ActionBrokerTerminalResponse<Result>.self,
                from: data
            )))
        } catch {
            result.finish(.failure(ActionBrokerError(
                category: .transport,
                code: "invalid_broker_response",
                message: cliText("The action broker returned an invalid response.", "操作代理返回的响应无效。", "アクションブローカーから無効な応答が返されました。"),
                retryable: false
            )))
        }
    }

    let terminal = result.wait(
        requestID: request.requestID,
        actionID: request.actionID,
        timeout: timeout
    )
    if terminal.error?.code == "broker_response_timeout" {
        let cancellation = DispatchSemaphore(value: 0)
        proxy.cancel(request.requestID.rawValue) { _ in cancellation.signal() }
        _ = cancellation.wait(timeout: .now() + 5)
    }
    connection.invalidate()
    return terminal
#endif
}

private final class BrokerReplyBox<Result: Codable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var outcome: Swift.Result<ActionBrokerTerminalResponse<Result>, ActionBrokerError>?

    func finish(_ result: Swift.Result<ActionBrokerTerminalResponse<Result>, ActionBrokerError>) {
        condition.lock()
        guard outcome == nil else {
            condition.unlock()
            return
        }
        outcome = result
        condition.broadcast()
        condition.unlock()
    }

    func wait(
        requestID: ActionRequestID,
        actionID: ActionID,
        timeout: TimeInterval
    ) -> ActionBrokerTerminalResponse<Result> {
        condition.lock()
        let deadline = Date().addingTimeInterval(timeout)
        while outcome == nil, condition.wait(until: deadline) {}
        let result = outcome ?? .failure(ActionBrokerError(
            category: .transport,
            code: "broker_response_timeout",
            message: cliText("The action broker did not return a terminal response before the deadline.", "操作代理未及时响应。", "アクションブローカーから時間内に応答がありませんでした。"),
            retryable: true
        ))
        condition.unlock()
        switch result {
        case let .success(response):
            return response
        case let .failure(error):
            return .failed(requestID: requestID, actionID: actionID, error: error)
        }
    }
}

/// Typed setup failures before a broker terminal response exists. In
/// particular, a failed identity probe must not be presented as a disabled
/// integration: it can indicate a rejected or untrusted peer.
enum BlocksCLITransportError: Error {
    case proxyUnavailable
    case localIdentityUnavailable
    case untrustedPeer
    case localAppUnavailable
    case localTimedOut
    case localInvalidResponse

    // XPC failure does not reveal module authorization or establish that the
    // peer's signing identity was rejected. Keep both possibilities explicit.
    static let brokerUnavailableMessage = cliText(
        "Cannot reach BlocksActionBroker. Check CLI module access in Blocks and background items in System Settings. A connection failure does not establish that access is disabled. After a source upgrade, follow the migration instructions. Keep the current installation and don’t force quit the service.",
        "无法连接 BlocksActionBroker，授权状态未知。请检查 CLI 模块权限和系统后台项目。源码升级后请按迁移说明操作，保留当前安装，勿强制退出服务。",
        "BlocksActionBroker に接続できず、許可状態は不明です。CLI モジュールの許可とシステム設定のバックグラウンド項目を確認してください。ソース版の更新時は移行手順に従い、現在のアプリを残し、サービスを強制終了しないでください。"
    )

    var brokerError: ActionBrokerError {
        switch self {
        case .proxyUnavailable:
            return ActionBrokerError(
                category: .availability,
                code: "broker_unavailable",
                message: Self.brokerUnavailableMessage,
                retryable: false
            )
        case .localIdentityUnavailable:
            return ActionBrokerError(
                category: .permission,
                code: "cli_identity_unavailable",
                message: cliText("The Blocks CLI signing identity could not be verified.", "无法验证 Blocks CLI 的签名。", "Blocks CLI の署名を確認できませんでした。"),
                retryable: false
            )
        case .untrustedPeer:
            return ActionBrokerError(
                category: .permission,
                code: "broker_identity_untrusted",
                message: cliText("The BlocksActionBroker identity could not be verified.", "无法验证 BlocksActionBroker 的身份。", "BlocksActionBroker の識別情報を確認できませんでした。"),
                retryable: false
            )
        case .localAppUnavailable:
            return ActionBrokerError(
                category: .availability,
                code: "broker_unavailable",
                message: cliText("Unable to connect to the verified local Blocks App. Open Blocks and retry.", "无法连接已验证的本地 Blocks 应用。请打开 Blocks 后重试。", "検証済みのローカル Blocks に接続できませんでした。Blocks を開いて再試行してください。"),
                retryable: true
            )
        case .localTimedOut:
            return ActionBrokerError(
                category: .timeout,
                code: "broker_response_timeout",
                message: cliText("The local Blocks App did not return a terminal response before the deadline.", "本地 Blocks 应用未及时响应。", "ローカルの Blocks から時間内に応答がありませんでした。"),
                retryable: true
            )
        case .localInvalidResponse:
            return ActionBrokerError(
                category: .transport,
                code: "invalid_broker_response",
                message: cliText("The local Blocks App returned an invalid response.", "本地 Blocks 应用返回的响应无效。", "ローカルの Blocks から無効な応答が返されました。"),
                retryable: false
            )
        }
    }

    var exitCode: Int32 {
        switch self {
        case .proxyUnavailable, .localAppUnavailable: return 5
        case .localIdentityUnavailable, .untrustedPeer: return 4
        case .localTimedOut, .localInvalidResponse: return 1
        }
    }
}

// This non-generic owner keeps output setup/finalization and fallback cleanup
// outside every Payload/Result specialization. Finalization still precedes JSON
// encoding, and a failed action never publishes its temporary output file.
private final class ActionOutputDestination {
    private var destination: PreparedOutputDestination?

    @inline(never)
    init(path: String?, allowOverwrite: Bool) throws {
        if let path {
            destination = try prepareOutputDestination(path: path, allowOverwrite: allowOverwrite)
        }
    }

    var file: FileHandle? { destination?.file }

    @inline(never)
    func finish(success: Bool) throws {
        try destination?.finish(success: success)
    }

    deinit {
        try? destination?.finish(success: false)
    }
}

private struct CLIActionFailure {
    let error: ActionBrokerError
    let exitCode: Int32
}

@inline(never)
private func classifyActionFailure(_ error: Error) -> CLIActionFailure {
    if let error = error as? ScreenshotCLIParseError {
        return CLIActionFailure(error: ActionBrokerError(
            category: .invalidRequest,
            code: error.code,
            message: error.message,
            retryable: false
        ), exitCode: 2)
    }
    if let error = error as? BlocksCLITransportError {
        return CLIActionFailure(error: error.brokerError, exitCode: error.exitCode)
    }
    return CLIActionFailure(error: ActionBrokerError(
        category: .availability,
        code: "broker_unavailable",
        message: BlocksCLITransportError.brokerUnavailableMessage,
        retryable: false
    ), exitCode: 1)
}

@inline(never)
func executeAction<Payload: Codable, Result: Codable>(
    action: BlocksAction,
    requestID: ActionRequestID,
    arguments: ActionCLIArguments<Payload>,
    timeout: TimeInterval,
    resultType: Result.Type
) -> CLIExecutionOutput {
    let actionID = action.actionID
    if arguments.dryRun {
        return encodeCLIOutput(ActionBrokerTerminalResponse.completed(
            requestID: requestID,
            actionID: actionID,
            result: ActionCLIDryRunResult(dryRun: true, request: arguments.request)
        ))
    }

    do {
        let destination = try ActionOutputDestination(
            path: arguments.outputPath,
            allowOverwrite: arguments.allowOverwrite
        )
        let request = ActionBrokerRequest(
            requestID: requestID,
            actionID: actionID,
            payload: arguments.request
        )
        let response = try submitToBroker(
            request,
            outputFile: destination.file,
            timeout: timeout,
            resultType: resultType
        )
        try destination.finish(success: response.status == .completed)
        return encodeCLIOutput(CLITerminalOutput(response), exitCode: response.status == .completed ? 0 : 1)
    } catch {
        let failure = classifyActionFailure(error)
        return encodeCLIOutput(
            ActionBrokerTerminalResponse<Result>.failed(
                requestID: requestID,
                actionID: actionID,
                error: failure.error
            ),
            exitCode: failure.exitCode
        )
    }
}

// Clipboard management deliberately has a separate command path from the
// screenshot actions above. In particular, a management dry-run is evaluated
// by the broker against its database; it is never a CLI-side echo of input.
private struct ClipboardCLIInvocation {
    let input: ClipboardManagementActionInput
    let outputPath: String?
}

private struct ClipboardCLIOptions {
    var recordIDs: [String] = []
    var query: String?
    var pinboardID: String?
    var tag: String?
    var name: String?
    var filePath: String?
    var outputPath: String?
    var limit = 100
    var offset = 0
    var all = false
    var dryRun = false
    var confirmationToken: String?
}

private func clipboardOptionValue(
    _ option: String,
    _ index: Int,
    _ args: [String]
) throws -> String {
    let value = try optionValue(after: option, at: index, in: args)
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw ScreenshotCLIParseError(code: "invalid_arguments", message: cliText("\(option) must not be empty.", "\(option) 不能为空。", "\(option) に空の値は指定できません。"))
    }
    return value
}

private func parseClipboardOptions(
    _ args: [String],
    allowed: Set<String>
) throws -> ClipboardCLIOptions {
    var options = ClipboardCLIOptions()
    var seen = Set<String>()
    var recordIDs = Set<String>()
    var index = 0

    while index < args.count {
        let option = args[index]
        guard allowed.contains(option) else {
            throw ScreenshotCLIParseError(message: cliText("Unknown or unsupported clipboard option: \(option)", "未知或不支持的剪贴板选项：\(option)", "不明または未対応のクリップボードオプション: \(option)"))
        }
        switch option {
        case "--record-id":
            let value = try clipboardOptionValue(option, index, args)
            guard recordIDs.insert(value).inserted else {
                throw ScreenshotCLIParseError(code: "duplicate_record_id", message: cliText("Duplicate record ID.", "记录 ID 重复。", "レコード ID が重複しています。"))
            }
            guard options.recordIDs.count < ClipboardManagementLimits.maxRecords else {
                throw ScreenshotCLIParseError(code: "too_many_record_ids", message: cliText("At most 1000 record IDs are allowed.", "最多可指定 1000 个记录 ID。", "指定できるレコード ID は 1000 件までです。"))
            }
            options.recordIDs.append(value)
            index += 2
        case "--query":
            try rejectDuplicate(option, seen: &seen)
            options.query = try clipboardOptionValue(option, index, args)
            index += 2
        case "--pinboard-id":
            try rejectDuplicate(option, seen: &seen)
            options.pinboardID = try clipboardOptionValue(option, index, args)
            index += 2
        case "--tag":
            try rejectDuplicate(option, seen: &seen)
            options.tag = try clipboardOptionValue(option, index, args)
            index += 2
        case "--name":
            try rejectDuplicate(option, seen: &seen)
            options.name = try clipboardOptionValue(option, index, args)
            index += 2
        case "--file":
            try rejectDuplicate(option, seen: &seen)
            options.filePath = try clipboardOptionValue(option, index, args)
            index += 2
        case "--output":
            try rejectDuplicate(option, seen: &seen)
            options.outputPath = try clipboardOptionValue(option, index, args)
            index += 2
        case "--limit":
            try rejectDuplicate(option, seen: &seen)
            let value = try clipboardOptionValue(option, index, args)
            guard let parsed = Int(value), (1...ClipboardManagementLimits.maxRecords).contains(parsed) else {
                throw ScreenshotCLIParseError(code: "invalid_limit", message: cliText("--limit must be between 1 and 1000.", "--limit 必须介于 1 到 1000。", "--limit には 1〜1000 を指定してください。"))
            }
            options.limit = parsed
            index += 2
        case "--offset":
            try rejectDuplicate(option, seen: &seen)
            let value = try clipboardOptionValue(option, index, args)
            guard let parsed = Int(value), parsed >= 0 else {
                throw ScreenshotCLIParseError(code: "invalid_offset", message: cliText("--offset must be a non-negative integer.", "--offset 必须为非负整数。", "--offset には 0 以上の整数を指定してください。"))
            }
            options.offset = parsed
            index += 2
        case "--confirm":
            try rejectDuplicate(option, seen: &seen)
            options.confirmationToken = try clipboardOptionValue(option, index, args)
            index += 2
        case "--all":
            try rejectDuplicate(option, seen: &seen)
            options.all = true
            index += 1
        case "--dry-run":
            try rejectDuplicate(option, seen: &seen)
            options.dryRun = true
            index += 1
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown clipboard option: \(option)", "未知剪贴板选项：\(option)", "不明なクリップボードオプション: \(option)"))
        }
    }
    return options
}

private func clipboardImportDocument(at path: String) throws -> ClipboardImportDocument {
    let descriptor = path.withCString {
        Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    }
    guard descriptor >= 0 else {
        let code = errno == ELOOP ? "import_symlink_rejected" : "import_unavailable"
        throw ScreenshotCLIParseError(code: code, message: cliText("Unable to read import document safely.", "无法安全读取导入文件。", "読み込むファイルを安全に開けませんでした。"))
    }
    defer { Darwin.close(descriptor) }

    var metadata = stat()
    guard fstat(descriptor, &metadata) == 0 else {
        throw ScreenshotCLIParseError(code: "import_unavailable", message: cliText("Unable to inspect import document.", "无法检查导入文件。", "読み込むファイルを確認できませんでした。"))
    }
    guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
        throw ScreenshotCLIParseError(code: "import_not_regular_file", message: cliText("Import document must be a regular file.", "导入路径必须指向普通文件。", "読み込み元には通常のファイルを指定してください。"))
    }
    guard metadata.st_size >= 0, metadata.st_size <= off_t(ClipboardManagementLimits.maxDocumentBytes) else {
        throw ScreenshotCLIParseError(code: "document_too_large", message: cliText("Import document exceeds the 32 MiB limit.", "导入文件超过 32 MiB。", "読み込むファイルが 32 MiB を超えています。"))
    }

    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let count = buffer.withUnsafeMutableBytes { bytes in
            Darwin.read(descriptor, bytes.baseAddress, bytes.count)
        }
        if count == 0 { break }
        if count < 0 {
            if errno == EINTR { continue }
            throw ScreenshotCLIParseError(code: "import_unavailable", message: cliText("Unable to read import document safely.", "无法安全读取导入文件。", "読み込むファイルを安全に開けませんでした。"))
        }
        guard data.count <= ClipboardManagementLimits.maxDocumentBytes - count else {
            throw ScreenshotCLIParseError(code: "document_too_large", message: cliText("Import document exceeds the 32 MiB limit.", "导入文件超过 32 MiB。", "読み込むファイルが 32 MiB を超えています。"))
        }
        data.append(contentsOf: buffer.prefix(count))
    }
    do {
        return try ClipboardImportDocument.decode(data)
    } catch let error as ClipboardManagementError {
        throw ScreenshotCLIParseError(code: error.code, message: cliText("Import document is invalid.", "导入文件无效。", "読み込むファイルが無効です。"))
    } catch {
        throw ScreenshotCLIParseError(code: "invalid_document", message: cliText("Import document is invalid.", "导入文件无效。", "読み込むファイルが無効です。"))
    }
}

private func makeClipboardInput(
    operation: String,
    options: ClipboardCLIOptions,
    document: ClipboardImportDocument? = nil,
    forceDryRun: Bool? = nil
) -> ClipboardManagementActionInput {
    ClipboardManagementActionInput(
        operation: operation,
        document: document,
        dryRun: forceDryRun ?? options.dryRun,
        recordIDs: options.recordIDs,
        query: options.query,
        pinboardID: options.pinboardID,
        tag: options.tag,
        name: options.name,
        limit: options.limit,
        offset: options.offset,
        all: options.all,
        confirmationToken: options.confirmationToken
    )
}

private func requireRecordIDs(_ options: ClipboardCLIOptions, command: String) throws {
    guard !options.recordIDs.isEmpty else {
        throw ScreenshotCLIParseError(message: cliText("\(command) requires at least one --record-id ID.", "\(command) 至少需要一个 --record-id ID。", "\(command) には --record-id ID が 1 件以上必要です。"))
    }
}

private func requireSelector(_ options: ClipboardCLIOptions, command: String) throws {
    guard !options.recordIDs.isEmpty || options.pinboardID != nil || options.tag != nil || options.query != nil || options.all else {
        throw ScreenshotCLIParseError(message: cliText("\(command) requires a selector (--record-id, --pinboard-id, --tag, --query, or --all).", "\(command) 需要指定范围。请使用 --record-id、--pinboard-id、--tag、--query 或 --all。", "\(command) の対象を指定してください。--record-id、--pinboard-id、--tag、--query、--all のいずれかを使います。"))
    }
    if options.all, (!options.recordIDs.isEmpty || options.pinboardID != nil || options.tag != nil || options.query != nil) {
        throw ScreenshotCLIParseError(message: cliText("--all cannot be combined with another selector.", "--all 不能与其他范围选项同时使用。", "--all はほかの対象指定と併用できません。"))
    }
}

private func validateAllIsExclusive(_ options: ClipboardCLIOptions) throws {
    if options.all, (!options.recordIDs.isEmpty || options.pinboardID != nil || options.tag != nil || options.query != nil) {
        throw ScreenshotCLIParseError(message: cliText("--all cannot be combined with another selector.", "--all 不能与其他范围选项同时使用。", "--all はほかの対象指定と併用できません。"))
    }
}

private func parseClipboardInvocation(_ args: [String]) throws -> ClipboardCLIInvocation {
    guard let command = args.first else {
        throw ScreenshotCLIParseError(message: clipboardUsage)
    }
    let tail = Array(args.dropFirst())
    let selectorFlags: Set<String> = ["--record-id", "--pinboard-id", "--tag", "--query", "--all"]
    let paginationFlags: Set<String> = ["--limit", "--offset"]
    let dryRunFlags: Set<String> = ["--dry-run"]

    switch command {
    case "list":
        let options = try parseClipboardOptions(tail, allowed: selectorFlags.union(paginationFlags))
        try validateAllIsExclusive(options)
        return .init(input: makeClipboardInput(operation: "list", options: options), outputPath: nil)
    case "search":
        let options = try parseClipboardOptions(tail, allowed: ["--query", "--limit", "--offset"])
        guard options.query != nil else {
            throw ScreenshotCLIParseError(message: cliText("search requires --query QUERY.", "search 需要 --query QUERY。", "search には --query QUERY が必要です。"))
        }
        return .init(input: makeClipboardInput(operation: "search", options: options), outputPath: nil)
    case "show":
        let options = try parseClipboardOptions(tail, allowed: ["--record-id"])
        try requireRecordIDs(options, command: "show")
        return .init(input: makeClipboardInput(operation: "show", options: options), outputPath: nil)
    case "import":
        let options = try parseClipboardOptions(tail, allowed: ["--file", "--dry-run"])
        guard let filePath = options.filePath else {
            throw ScreenshotCLIParseError(message: cliText("import requires --file PATH.", "import 需要 --file PATH。", "import には --file PATH が必要です。"))
        }
        return .init(
            input: makeClipboardInput(operation: "import", options: options, document: try clipboardImportDocument(at: filePath)),
            outputPath: nil
        )
    case "export":
        let options = try parseClipboardOptions(tail, allowed: selectorFlags.union(dryRunFlags).union(["--output"]))
        try requireSelector(options, command: "export")
        try validateAllIsExclusive(options)
        guard let outputPath = options.outputPath else {
            throw ScreenshotCLIParseError(message: cliText("export requires --output PATH.", "export 需要 --output PATH。", "export には --output PATH が必要です。"))
        }
        return .init(input: makeClipboardInput(operation: "export", options: options), outputPath: outputPath)
    case "pin", "unpin":
        let options = try parseClipboardOptions(tail, allowed: ["--record-id", "--dry-run"])
        try requireRecordIDs(options, command: command)
        return .init(input: makeClipboardInput(operation: command, options: options), outputPath: nil)
    case "move":
        let options = try parseClipboardOptions(tail, allowed: ["--record-id", "--pinboard-id", "--dry-run"])
        try requireRecordIDs(options, command: command)
        guard options.pinboardID != nil else {
            throw ScreenshotCLIParseError(message: cliText("move requires --pinboard-id ID.", "move 需要 --pinboard-id ID。", "move には --pinboard-id ID が必要です。"))
        }
        return .init(input: makeClipboardInput(operation: "move", options: options), outputPath: nil)
    case "tag":
        guard let operation = tail.first, ["add", "remove"].contains(operation) else {
            throw ScreenshotCLIParseError(message: cliUsage("blocks clipboard tag add|remove --record-id ID [--record-id ID ...] --tag TAG [--dry-run]"))
        }
        let options = try parseClipboardOptions(Array(tail.dropFirst()), allowed: ["--record-id", "--tag", "--dry-run"])
        try requireRecordIDs(options, command: "tag \(operation)")
        guard options.tag != nil else {
            throw ScreenshotCLIParseError(message: cliText("tag \(operation) requires --tag TAG.", "tag \(operation) 需要 --tag TAG。", "tag \(operation) には --tag TAG が必要です。"))
        }
        return .init(input: makeClipboardInput(operation: "tag_\(operation)", options: options), outputPath: nil)
    case "pinboard":
        guard let operation = tail.first else {
            throw ScreenshotCLIParseError(message: cliUsage("blocks clipboard pinboard list|create|rename ..."))
        }
        let operationArgs = Array(tail.dropFirst())
        switch operation {
        case "list":
            let options = try parseClipboardOptions(operationArgs, allowed: [])
            return .init(input: makeClipboardInput(operation: "pinboard_list", options: options), outputPath: nil)
        case "create":
            let options = try parseClipboardOptions(operationArgs, allowed: ["--name", "--dry-run"])
            guard options.name != nil else {
                throw ScreenshotCLIParseError(message: cliText("pinboard create requires --name NAME.", "pinboard create 需要 --name NAME。", "pinboard create には --name NAME が必要です。"))
            }
            return .init(input: makeClipboardInput(operation: "pinboard_create", options: options), outputPath: nil)
        case "rename":
            let options = try parseClipboardOptions(operationArgs, allowed: ["--pinboard-id", "--name", "--dry-run"])
            guard options.pinboardID != nil, options.name != nil else {
                throw ScreenshotCLIParseError(message: cliText("pinboard rename requires --pinboard-id ID and --name NAME.", "pinboard rename 需要 --pinboard-id ID 和 --name NAME。", "pinboard rename には --pinboard-id ID と --name NAME が必要です。"))
            }
            return .init(input: makeClipboardInput(operation: "pinboard_rename", options: options), outputPath: nil)
        default:
            throw ScreenshotCLIParseError(message: cliText("Unknown pinboard command: \(operation). Use list, create, or rename.", "未知分组命令：\(operation)。请使用 list、create 或 rename。", "不明なピンボードコマンド: \(operation)。list、create、rename のいずれかを指定してください。"))
        }
    case "delete":
        let options = try parseClipboardOptions(tail, allowed: selectorFlags.union(paginationFlags).union(["--confirm", "--dry-run"]))
        try requireSelector(options, command: "delete")
        // Delete is always broker-previewed unless a previously issued token is
        // supplied. The CLI never manufactures a confirmation token.
        let preview = options.confirmationToken == nil || options.dryRun
        return .init(input: makeClipboardInput(operation: "delete", options: options, forceDryRun: preview), outputPath: nil)
    default:
        throw ScreenshotCLIParseError(message: cliText("Unknown clipboard command: \(command).\n\(clipboardUsage)", "未知剪贴板命令：\(command)。\n\(clipboardUsage)", "不明なクリップボードコマンド: \(command)\n\(clipboardUsage)"))
    }
}

private struct ClipboardManagementTerminalOutput: Codable {
    let protocolVersion: Int
    let requestID: ActionRequestID
    let actionID: ActionID
    let status: ActionBrokerTerminalStatus
    let result: ClipboardManagementResult?
    let error: ActionBrokerError?

    init(_ response: ActionBrokerTerminalResponse<ClipboardManagementResult>) {
        protocolVersion = response.protocolVersion
        requestID = response.requestID
        actionID = response.actionID
        status = response.status
        var terminalResult = response.result
        // Export documents are only written to the explicit destination and
        // never echoed alongside completion metadata. `show` remains a
        // deliberate, explicitly-record-scoped content read.
        if terminalResult?.operation == "export" {
            terminalResult?.document = nil
        }
        result = terminalResult
        error = response.error?.localizedForCLI(actionID: actionID)
    }

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestID = "request_id"
        case actionID = "action_id"
        case status, result, error
    }
}

private func stableClipboardJSON(_ document: ClipboardImportDocument) throws -> Data {
    try document.encoded()
}

private func emitClipboardArgumentFailure(
    requestID: ActionRequestID,
    error: Error
) -> Never {
    let brokerError: ActionBrokerError
    if let error = error as? ScreenshotCLIParseError {
        brokerError = .init(category: .invalidRequest, code: error.code, message: error.message, retryable: false)
    } else if let error = error as? ClipboardManagementError {
        brokerError = .init(category: .invalidRequest, code: error.code, message: cliText("Invalid clipboard management request.", "剪贴板管理请求无效。", "クリップボードの管理リクエストが無効です。"), retryable: false)
    } else {
        brokerError = .init(category: .invalidRequest, code: "invalid_arguments", message: cliText("Invalid clipboard management request.", "剪贴板管理请求无效。", "クリップボードの管理リクエストが無効です。"), retryable: false)
    }
    emitActionFailure(
        actionID: BlocksAction.clipboardManage.actionID,
        requestID: requestID,
        error: brokerError,
        resultType: ClipboardManagementResult.self,
        exitCode: 2
    )
}

private func runClipboardCLI(args: [String]) -> Never {
    let requestID = ActionRequestID.make()
    var destination: PreparedOutputDestination?
    do {
        let invocation = try parseClipboardInvocation(args)
        let request = ActionBrokerRequest(
            requestID: requestID,
            actionID: BlocksAction.clipboardManage.actionID,
            payload: invocation.input
        )
        let response = try submitToBroker(
            request,
            // Only screenshot exports pass an FD through XPC. Clipboard export
            // returns a typed document and this process writes it locally.
            outputFile: nil,
            timeout: 60,
            resultType: ClipboardManagementResult.self
        )

        if response.status == .completed,
           invocation.input.operation == "export",
           !invocation.input.dryRun {
            guard let path = invocation.outputPath,
                  let document = response.result?.document else {
                throw ScreenshotCLIParseError(code: "invalid_broker_response", message: cliText("The broker did not return an export document.", "操作代理未返回导出文件。", "ブローカーから書き出しファイルが返されませんでした。"))
            }
            do {
                destination = try prepareOutputDestination(path: path, allowOverwrite: false)
                try destination?.file.write(contentsOf: stableClipboardJSON(document))
                try destination?.finish(success: true)
                destination = nil
            } catch let error as ScreenshotCLIParseError {
                throw error
            } catch {
                try? destination?.finish(success: false)
                throw ScreenshotCLIParseError(
                    code: "output_write_failed",
                    message: cliText("Unable to write clipboard export.", "无法保存剪贴板导出文件。", "クリップボードの書き出しファイルを保存できませんでした。")
                )
            }
        }
        emit(ClipboardManagementTerminalOutput(response), exitCode: response.status == .completed ? 0 : 1)
    } catch let error as ScreenshotCLIParseError {
        try? destination?.finish(success: false)
        emitClipboardArgumentFailure(requestID: requestID, error: error)
    } catch let error as BlocksCLITransportError {
        try? destination?.finish(success: false)
        emitActionFailure(
            actionID: BlocksAction.clipboardManage.actionID,
            requestID: requestID,
            error: error.brokerError,
            resultType: ClipboardManagementResult.self,
            exitCode: error.exitCode
        )
    } catch {
        try? destination?.finish(success: false)
        emitActionFailure(
            actionID: BlocksAction.clipboardManage.actionID,
            requestID: requestID,
            error: ActionBrokerError(
                category: .availability,
                code: "broker_unavailable",
                message: BlocksCLITransportError.brokerUnavailableMessage,
                retryable: false
            ),
            resultType: ClipboardManagementResult.self,
            exitCode: 1
        )
    }
}

private let clipboardUsage = """
\(cliText("Clipboard", "剪贴板", "クリップボード"))
  blocks clipboard list [--pinboard-id ID] [--tag TAG] [--query QUERY] [--all] [--limit 1...1000] [--offset N]
  blocks clipboard search --query QUERY [--limit 1...1000] [--offset N]
  blocks clipboard show --record-id ID [--record-id ID ...]
  blocks clipboard import --file PATH [--dry-run]
  blocks clipboard export (--record-id ID [--record-id ID ...] | --pinboard-id ID | --tag TAG | --query QUERY | --all) --output PATH [--dry-run]
  blocks clipboard pin|unpin --record-id ID [--record-id ID ...] [--dry-run]
  blocks clipboard move --record-id ID [--record-id ID ...] --pinboard-id ID [--dry-run]
  blocks clipboard tag add|remove --record-id ID [--record-id ID ...] --tag TAG [--dry-run]
  blocks clipboard pinboard list
  blocks clipboard pinboard create --name NAME [--dry-run]
  blocks clipboard pinboard rename --pinboard-id ID --name NAME [--dry-run]
  blocks clipboard delete (--record-id ID [--record-id ID ...] | --pinboard-id ID | --tag TAG | --query QUERY | --all) [--confirm TOKEN] [--dry-run]

\(cliText("Also available through", "也可运行", "同じ操作を実行")): blocks run blocks.clipboard.manage OP ...
"""

private let usage = """
\(cliText("Commands", "命令", "コマンド"))
blocks list | blocks run ACTION [options] | blocks clipboard COMMAND ... | blocks privacy subjects|policy|action ... | blocks plugin COMMAND ... | blocks translation-source COMMAND ... | blocks feedback COMMAND ... | blocks device --help
\(cliText("capture", "截屏", "撮影")): blocks run blocks.screenshot.capture [--dry-run] (--interactive [--kind smart] | --no-editor --kind region|window|display) [--display-scope current|all|DISPLAY_ID] [--copy] [--output PATH] [--format png|jpeg] [--watermark default|none|PRESET_UUID]
\(cliText("history", "截图历史", "履歴")): blocks run blocks.screenshot.history.query [--cursor CURSOR] [--limit 1...100] [--include-ocr] [--dry-run]
\(cliText("search", "搜索历史", "履歴の検索")): blocks run blocks.screenshot.history.search --query QUERY [--cursor CURSOR] [--limit 1...100] [--include-ocr] [--dry-run]
\(cliText("ocr", "OCR", "OCR")): blocks run blocks.screenshot.ocr.status --record-id ID [--record-id ID ...] [--dry-run] | blocks run blocks.screenshot.ocr.retry --record-id ID [--dry-run]
\(cliText("export", "导出", "書き出し")): blocks run blocks.screenshot.history.export --record-id ID --output PATH [--format png|jpeg] [--overwrite] [--dry-run]
\(cliText("scrolling", "滚动截图", "スクロール撮影")): blocks run blocks.screenshot.scrolling.status [--dry-run] | blocks run blocks.screenshot.scrolling.finish --session-id ID [--dry-run] | blocks run blocks.screenshot.scrolling.cancel --session-id ID --confirm [--dry-run]
\(cliText("translation sources", "翻译源", "翻訳ソース")): blocks translation-source --help
\(cliText("clipboard", "剪贴板", "クリップボード")): blocks clipboard --help
\(cliText("feedback", "反馈", "フィードバック")): blocks feedback --help
\(cliText("plugins", "插件", "プラグイン")): blocks plugin --help
"""

let args = Array(CommandLine.arguments.dropFirst())

if args.isEmpty || args == ["--help"] || args == ["help"] {
    emit(HelpOutput(
        usage: usage,
        actions: ActionRegistry.actions.map(\.actionID.rawValue) + [
            "privacy.subjects.list",
            "privacy.subjects.resolve",
            "privacy.policy.get",
            "privacy.policy.set",
            "privacy.action.blocked",
        ]
    ))
}

switch args.first {
case "device":
    DeviceCLI.run(Array(args.dropFirst()))

case "source-upgrade":
    let sourceUpgradeOutput = SourceUpgradeCLI.run(args: Array(args.dropFirst()))
    emit(sourceUpgradeOutput)

case "feedback":
    let feedbackArguments = Array(args.dropFirst())
    if feedbackArguments.isEmpty || feedbackArguments == ["--help"] || feedbackArguments == ["help"] {
        emit(HelpOutput(usage: feedbackUsage, actions: ["feedback.doctor", "feedback.list", "feedback.preview", "feedback.submit", "feedback.create"]))
    }
    let (feedbackOutput, feedbackExitCode) = FeedbackCLI.run(args: feedbackArguments)
    emit(feedbackOutput, exitCode: feedbackExitCode)

case "list":
    let actionList = liveActionList()
    let output = encodeActionListOutput(actionList)
    emit(output)

case "clipboard":
    let clipboardArguments = Array(args.dropFirst())
    if clipboardArguments.isEmpty
        || clipboardArguments == ["--help"]
        || clipboardArguments == ["help"] {
        emit(HelpOutput(
            usage: clipboardUsage,
            actions: [BlocksAction.clipboardManage.rawValue]
        ))
    }
    runClipboardCLI(args: clipboardArguments)

case "privacy":
    let (envelope, exitCode) = PrivacyCLIService.run(args: Array(args.dropFirst()))
    emit(envelope, exitCode: exitCode)

case "translation-source":
    let translationArguments = Array(args.dropFirst())
    if translationArguments.isEmpty
        || translationArguments == ["--help"]
        || translationArguments == ["help"] {
        emit(HelpOutput(
            usage: translationSourceUsage,
            actions: [
                BlocksAction.translationSourceManage.rawValue
            ]
        ))
    }
    runTranslationSourceCLI(args: translationArguments)

case "plugin":
    let pluginArguments = Array(args.dropFirst())
    if pluginArguments.isEmpty
        || pluginArguments == ["--help"]
        || pluginArguments == ["help"] {
        emit(HelpOutput(
            usage: pluginUsage,
            actions: [BlocksAction.pluginManage.rawValue]
        ))
    }
    runPluginCLI(args: pluginArguments)

case "run":
    guard args.count >= 2 else {
        emit(ActionEnvelope(
            ok: false,
            action: "unknown",
            result: [String: JSONValue](),
            error: ActionError(code: "missing_action", message: cliUsage("blocks run <action> [options]"))
        ), exitCode: 2)
    }
    let rawAction = args[1]
    guard let action = BlocksAction(rawValue: rawAction) else {
        emit(ActionEnvelope(
            ok: false,
            action: rawAction,
            result: [String: JSONValue](),
            error: ActionError(code: "unknown_action", message: cliText("Unknown action.", "未知操作。", "不明なアクションです。"))
        ), exitCode: 1)
    }

    let requestID = ActionRequestID.make()
    let actionArguments = Array(args.dropFirst(2))
    switch action {
    case .screenshotCapture:
        do {
            let parsed = try parseScreenshotArguments(actionArguments)
            let timeout: TimeInterval = parsed.request.interaction == .interactive ? 600 : 90
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: parsed,
                timeout: timeout,
                resultType: ScreenshotCaptureActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotCaptureActionResult.self
            )
        }
    case .screenshotHistoryQuery:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseHistoryQueryArguments(actionArguments),
                timeout: 90,
                resultType: ScreenshotHistoryPageActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotHistoryPageActionResult.self
            )
        }
    case .screenshotHistorySearch:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseHistorySearchArguments(actionArguments),
                timeout: 90,
                resultType: ScreenshotHistoryPageActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotHistoryPageActionResult.self
            )
        }
    case .screenshotOCRStatus:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseOCRStatusArguments(actionArguments),
                timeout: 90,
                resultType: ScreenshotOCRStatusActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotOCRStatusActionResult.self
            )
        }
    case .screenshotOCRRetry:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseOCRRetryArguments(actionArguments),
                timeout: 90,
                resultType: ScreenshotOCRRetryActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotOCRRetryActionResult.self
            )
        }
    case .screenshotHistoryExport:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseHistoryExportArguments(actionArguments),
                timeout: 90,
                resultType: ScreenshotHistoryExportActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotHistoryExportActionResult.self
            )
        }
    case .screenshotScrollingStatus:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseScrollingStatusArguments(actionArguments),
                timeout: 30,
                resultType: ScreenshotScrollingStatusActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotScrollingStatusActionResult.self
            )
        }
    case .screenshotScrollingFinish:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseScrollingFinishArguments(actionArguments),
                timeout: 90,
                resultType: ScreenshotScrollingFinishActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotScrollingFinishActionResult.self
            )
        }
    case .screenshotScrollingCancel:
        do {
            emit(executeAction(
                action: action,
                requestID: requestID,
                arguments: try parseScrollingCancelArguments(actionArguments),
                timeout: 30,
                resultType: ScreenshotScrollingCancelActionResult.self
            ))
        } catch {
            emitArgumentFailure(
                actionID: action.actionID,
                requestID: requestID,
                error: error,
                resultType: ScreenshotScrollingCancelActionResult.self
            )
        }
    case .translationSourceManage:
        emitActionFailure(
            actionID: action.actionID,
            requestID: requestID,
            error: ActionBrokerError(
                category: .invalidRequest,
                code: "use_translation_source_command",
                message:
                    cliText("Use `blocks translation-source --help` for translation source management.", "运行 `blocks translation-source --help` 查看翻译源管理命令。", "翻訳ソースの管理コマンドは `blocks translation-source --help` で確認できます。"),
                retryable: false
            ),
            resultType:
                TranslationSourceManagementActionResult.self,
            exitCode: 2
        )
    case .pluginManage:
        emitActionFailure(
            actionID: action.actionID,
            requestID: requestID,
            error: ActionBrokerError(
                category: .invalidRequest,
                code: "use_plugin_command",
                message: cliText("Use `blocks plugin --help` for plugin management.", "运行 `blocks plugin --help` 查看插件管理命令。", "プラグインの管理コマンドは `blocks plugin --help` で確認できます。"),
                retryable: false
            ),
            resultType: PluginDevelopmentActionResult.self,
            exitCode: 2
        )
    case .clipboardManage:
        runClipboardCLI(args: actionArguments)
    }

default:
    emit(ActionEnvelope(
        ok: false,
        action: "unknown",
        result: [String: JSONValue](),
        error: ActionError(code: "unknown_command", message: cliText("Unknown command.", "未知命令。", "不明なコマンドです。"))
    ), exitCode: 2)
}
