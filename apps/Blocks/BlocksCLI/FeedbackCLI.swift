import BlocksCore
import Darwin
import Foundation

let feedbackUsage = """
blocks feedback doctor
blocks feedback list
blocks feedback preview (--latest | --id UUID)
blocks feedback submit (--latest | --id UUID) --confirm
blocks feedback create --title TITLE --body-file PATH (--dry-run | --confirm)
\(cliText(
    "Output is JSON. Preview and --dry-run send nothing. Submission creates a public issue at https://github.com/winx402/blocks-mac using your existing gh account. The app and broker are optional.",
    "输出为 JSON。预览和 --dry-run 不会发送内容。提交会用当前 gh 账号在 https://github.com/winx402/blocks-mac 创建公开 Issue。无需启动应用或操作代理。",
    "出力は JSON です。プレビューと --dry-run では内容を送信しません。送信すると現在の gh アカウントで https://github.com/winx402/blocks-mac に公開 Issue を作成します。アプリやブローカーの起動は不要です。"
))
"""

enum FeedbackCLI {
    static func run(args: [String], service: FeedbackService = FeedbackService()) -> (ActionEnvelope<[String: JSONValue]>, Int32) {
        let action = "feedback.\(args.first ?? "help")"
        do {
            guard let command = args.first else { throw FeedbackFailure("invalid_arguments") }
            let options = try parse(Array(args.dropFirst()))
            let result: [String: JSONValue]
            switch command {
            case "doctor":
                try requireKeys(options, allowed: [])
                result = ["doctor": try json(service.doctor()), "consent": try json(service.store.consent())]
            case "list":
                try requireKeys(options, allowed: [])
                result = ["reports": try json(service.store.list())]
            case "preview":
                try requireKeys(options, allowed: ["--latest", "--id"])
                result = ["preview": try json(service.preview(id: selection(options)))]
            case "submit":
                try requireKeys(options, allowed: ["--latest", "--id", "--confirm"])
                let id = try selection(options)
                guard options["--confirm"] != nil else { throw FeedbackFailure("confirmation_required") }
                result = ["issue_url": .string(try service.submit(id: id)), "repository": .string(FeedbackPolicy.repository)]
            case "create":
                try requireKeys(options, allowed: ["--title", "--body-file", "--dry-run", "--confirm"])
                guard options["--dry-run"] == nil || options["--confirm"] == nil else { throw FeedbackFailure("invalid_arguments") }
                guard options["--dry-run"] != nil || options["--confirm"] != nil else { throw FeedbackFailure("confirmation_required") }
                guard let title = options["--title"], let path = options["--body-file"] else { throw FeedbackFailure("invalid_arguments") }
                let body = try readBody(path)
                try FeedbackCredentialGuard.validate(title: title, body: body)
                if options["--dry-run"] != nil {
                    result = ["preview": try json(service.manualPreview(title: title, body: body)), "dry_run": .bool(true)]
                } else {
                    result = ["issue_url": .string(try service.create(title: title, body: body)), "repository": .string(FeedbackPolicy.repository)]
                }
            default: throw FeedbackFailure("invalid_arguments")
            }
            return (ActionEnvelope(ok: true, action: action, result: result, error: nil), 0)
        } catch let error as FeedbackFailure {
            return (ActionEnvelope(ok: false, action: action, result: [:],
                                   error: ActionError(code: error.code, message: message(error.code))),
                    ["invalid_arguments", "confirmation_required", "credential_detected", "invalid_content"].contains(error.code) ? 2 : 1)
        } catch {
            return (ActionEnvelope(ok: false, action: action, result: [:],
                                   error: ActionError(code: "feedback_unavailable", message: cliText("Feedback is unavailable. Try again later.", "反馈暂不可用，请稍后重试。", "しばらくしてから再試行してください。"))), 1)
        }
    }

    private static func parse(_ args: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        var index = 0
        while index < args.count {
            let key = args[index]
            guard result[key] == nil else { throw FeedbackFailure("invalid_arguments") }
            if ["--latest", "--confirm", "--dry-run"].contains(key) {
                result[key] = "true"
                index += 1
            } else if ["--id", "--title", "--body-file"].contains(key), index + 1 < args.count,
                      !args[index + 1].hasPrefix("--") {
                result[key] = args[index + 1]
                index += 2
            } else { throw FeedbackFailure("invalid_arguments") }
        }
        return result
    }
    private static func requireKeys(_ options: [String: String], allowed: Set<String>) throws {
        guard Set(options.keys).isSubset(of: allowed) else { throw FeedbackFailure("invalid_arguments") }
    }
    private static func selection(_ options: [String: String]) throws -> UUID? {
        guard (options["--latest"] != nil) != (options["--id"] != nil) else { throw FeedbackFailure("invalid_arguments") }
        if let value = options["--id"] {
            guard let id = UUID(uuidString: value) else { throw FeedbackFailure("invalid_arguments") }
            return id
        }
        return nil
    }
    private static func json<T: Encodable>(_ value: T) throws -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value))
    }
    private static func readBody(_ path: String) throws -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FeedbackFailure("body_file_unavailable") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= 60_000 else { throw FeedbackFailure("invalid_content") }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(fd, &buffer, buffer.count)
            guard count >= 0 else { throw FeedbackFailure("body_file_unavailable") }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
            guard data.count <= 60_000 else { throw FeedbackFailure("invalid_content") }
        }
        guard let body = String(data: data, encoding: .utf8) else { throw FeedbackFailure("invalid_content") }
        return body
    }
    private static func message(_ code: String) -> String {
        switch code {
        case "confirmation_required": return cliText("This creates a public GitHub issue. Preview first, then supply --confirm.", "此操作会创建公开的 GitHub Issue。请先预览，再加上 --confirm。", "公開 GitHub Issue を作成します。プレビューを確認してから --confirm を指定してください。")
        case "credential_detected": return cliText("Explicit credential content was detected; remove it before previewing or submitting.", "检测到凭证。请删除后再预览或提交。", "認証情報が含まれています。削除してからプレビューまたは送信してください。")
        case "gh_missing": return cliText("Install GitHub CLI and sign in before submitting.", "请先安装 GitHub CLI 并登录，再提交。", "送信するには、GitHub CLI をインストールしてログインしてください。")
        case "authentication_required": return cliText("Check your GitHub sign-in with gh auth status.", "需要通过 gh 登录 github.com。请运行 gh auth status 检查。", "gh で github.com にログインしてください。状態は gh auth status で確認できます。")
        case "submission_unknown": return cliText("Submission unconfirmed. Retrying checks for an existing issue first.", "上次提交结果未知。重试前会检查是否已创建 Issue。", "前回の送信結果は不明です。再試行の前に既存の Issue を確認します。")
        case "account_changed": return cliText("The gh account changed. Automatic submission is paused until you consent again.", "gh 账号已变更。再次授权前，自动提交已暂停。", "gh のアカウントが変更されました。再度許可するまで自動送信は停止します。")
        case "invalid_arguments": return cliText("Check the arguments with blocks feedback --help.", "请用 blocks feedback --help 查看参数。", "blocks feedback --help で引数を確認してください。")
        case "invalid_content": return cliText("Check the title (required, up to 256 bytes) and body (up to 60,000 UTF-8 bytes).", "请检查标题（必填，最多 256 字节）和正文（UTF-8，最多 60,000 字节）。", "タイトルは必須で 256 バイト以内、本文は UTF-8 で 60,000 バイト以内です。")
        case "body_file_unavailable": return cliText("Check the file passed to --body-file.", "请检查 --body-file 指定的文件。", "--body-file で指定したファイルを確認してください。")
        case "report_not_found": return cliText("Report not found. Run blocks feedback list.", "找不到报告，请运行 blocks feedback list。", "レポートが見つかりません。blocks feedback list を実行してください。")
        case "submission_busy": return cliText("Another submission is in progress. Try again later.", "另一份反馈正在提交，请稍后重试。", "別の送信中です。しばらくしてから再試行してください。")
        case "reconciliation_unavailable": return cliText("Can’t check the previous submission. Try again later.", "暂时无法核实上次提交结果，请稍后重试。", "前回の送信結果を確認できません。後で再試行してください。")
        case "store_invalid", "store_unsafe", "store_unavailable":
            return cliText("Can’t safely access local feedback records. Check storage.", "无法安全访问本地反馈记录，请检查存储状态。", "フィードバック記録にアクセスできません。保存先を確認してください。")
        case "gh_timeout", "gh_failed", "gh_unavailable", "gh_response_too_large":
            return cliText("GitHub CLI failed. Check connectivity and gh auth status.", "GitHub CLI 请求失败，请检查网络和 gh auth status。", "GitHub CLI が失敗しました。接続と gh auth status を確認してください。")
        default: return cliText("Feedback request failed. Try again later.", "反馈请求未完成，请稍后重试。", "フィードバックの処理に失敗しました。後で再試行してください。")
        }
    }
}
