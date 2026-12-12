import Foundation

enum CLILanguage {
    case english
    case chinese
    case japanese

    static let current = resolve(
        environment: ProcessInfo.processInfo.environment,
        preferredLanguages: Locale.preferredLanguages
    )

    static func resolve(environment: [String: String], preferredLanguages: [String]) -> Self {
        for key in ["LC_ALL", "LC_MESSAGES", "LANG"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return language(for: value)
            }
        }
        return preferredLanguages.first.map(language(for:)) ?? .english
    }

    private static func language(for locale: String) -> Self {
        let code = locale.lowercased().prefix { !"_-@.".contains($0) }
        switch code {
        case "zh": return .chinese
        case "ja": return .japanese
        default: return .english
        }
    }

    func text(_ english: String, _ chinese: String, _ japanese: String) -> String {
        switch self {
        case .english: return english
        case .chinese: return chinese
        case .japanese: return japanese
        }
    }
}

func cliText(_ english: String, _ chinese: String, _ japanese: String) -> String {
    CLILanguage.current.text(english, chinese, japanese)
}

func cliUsage(_ syntax: String) -> String {
    cliText("Usage: ", "用法：", "使い方: ") + syntax
}


// Match the host's stable code and exact source text. A plugin or a system
// error can supply its own message, even alongside a familiar error code.
func cliBrokerMessage(code: String, message: String, clipboardManagement: Bool = false) -> String {
    if clipboardManagement, message == "Clipboard management failed (\(code))." {
        return cliText(message, "剪贴板操作失败（\(code)）。", "クリップボードの操作が失敗しました（\(code)）。")
    }
    switch (code, message) {
    case ("application_update_preparing", "Blocks is preparing to update."):
        return cliText(message, "Blocks 正在准备更新。", "Blocks は更新の準備中です。")
    case ("application_update_preparing", "Blocks is preparing to update. Retry after it restarts."):
        return cliText(message, "Blocks 正在准备更新。重启后请重试。", "Blocks は更新の準備中です。再起動後に再試行してください。")
    case ("integration_disabled", "CLI integration is disabled."):
        return cliText(message, "CLI 集成已关闭。", "CLI 連携が無効です。")
    case ("module_policy_unavailable", "Module authorization is unavailable."):
        return cliText(message, "无法读取模块授权。", "モジュールの許可を読み込めませんでした。")
    case ("module_disabled", "Enable this CLI module in Blocks settings."):
        return cliText(message, "请在 Blocks 设置中启用此 CLI 模块。", "Blocks の設定でこの CLI モジュールを有効にしてください。")
    case ("upgrade_required", "Restart or upgrade Blocks to load its module authorization policy."):
        return cliText(message, "请重启或更新 Blocks 以加载模块授权。", "モジュールの許可を読み込むには、Blocks を再起動または更新してください。")
    case ("app_host_unavailable", "Blocks did not register its action host."):
        return cliText(message, "Blocks 未注册操作宿主。", "Blocks のアクションホストが登録されていません。")
    case ("app_host_unavailable", "Blocks did not register its action host within 8 seconds."):
        return cliText(message, "Blocks 未能在 8 秒内注册操作宿主。", "Blocks のアクションホストが 8 秒以内に登録されませんでした。")
    case ("app_host_unavailable", "The screenshot action host is unavailable."):
        return cliText(message, "截图操作暂不可用。", "スクリーンショットの操作を利用できません。")
    case ("app_host_connection_failed", "The Blocks action host is unavailable."):
        return cliText(message, "无法连接 Blocks 操作宿主。", "Blocks のアクションホストに接続できませんでした。")
    case ("app_host_proxy_unavailable", "The Blocks action host is unavailable."):
        return cliText(message, "无法连接 Blocks 操作宿主。", "Blocks のアクションホストに接続できませんでした。")
    case ("app_host_proxy_unavailable", "The Blocks action host proxy is unavailable."):
        return cliText(message, "Blocks 操作宿主的代理暂不可用。", "Blocks のアクションホストのプロキシを利用できません。")
    case ("invalid_request", "The action request could not be decoded."):
        return cliText(message, "无法读取操作请求。", "アクションのリクエストを読み込めませんでした。")
    case ("invalid_request", "The capture request could not be decoded."):
        return cliText(message, "无法读取截图请求。", "撮影リクエストを読み込めませんでした。")
    case ("unsupported_action", "The requested action is not registered."):
        return cliText(message, "此操作未注册。", "指定されたアクションは登録されていません。")
    case ("action_in_progress", "Another screenshot session is already active."):
        return cliText(message, "另一个截图任务正在进行。", "別のスクリーンショット撮影が進行中です。")
    case ("user_cancelled", "The screenshot session was cancelled."):
        return cliText(message, "截图已取消。", "スクリーンショット撮影をキャンセルしました。")
    case ("request_cancelled", "The screenshot request was cancelled."):
        return cliText(message, "截图请求已取消。", "撮影リクエストをキャンセルしました。")
    case ("request_cancelled", "The action request was cancelled."):
        return cliText(message, "操作请求已取消。", "アクションのリクエストをキャンセルしました。")
    case ("feature_disabled", "Screenshot capture is disabled in Blocks settings."):
        return cliText(message, "Blocks 设置中已关闭截图功能。", "Blocks の設定でスクリーンショット撮影が無効になっています。")
    case ("capture_failed", "The screenshot capture failed."):
        return cliText(message, "截图失败。", "スクリーンショットの撮影に失敗しました。")
    case ("action_mismatch", "The request payload does not match the action."):
        return cliText(message, "请求内容与操作不匹配。", "リクエストの内容がアクションと一致しません。")
    case ("full_content_requires_visible_window", "Open a Blocks window, then retry and confirm the requested clipboard scope."):
        return cliText(message, "请打开 Blocks 窗口，重试并确认此次访问的剪贴板范围。", "Blocks のウインドウを開いて再試行し、クリップボードへのアクセス範囲を確認してください。")
    case ("action_failed", "The action failed."):
        return cliText(message, "操作失败。", "アクションが失敗しました。")
    case ("request_too_large", "The action request exceeds the size limit."):
        return cliText(message, "操作请求超过大小限制。", "アクションのリクエストがサイズ上限を超えています。")
    case ("duplicate_request_id", "An action request with this request ID is already running."):
        return cliText(message, "此请求 ID 对应的操作正在进行。", "このリクエスト ID のアクションはすでに実行中です。")
    case ("confirmation_required", "This operation requires explicit confirmation."):
        return cliText(message, "此操作需要明确确认。", "この操作には明示的な確認が必要です。")
    case ("confirmation_hash_mismatch", "The package hash does not match the reviewed hash."):
        return cliText(message, "插件包的哈希值与已检查的值不一致。", "パッケージのハッシュが確認時の値と一致しません。")
    case ("plugin_storage_unavailable", "Translation source storage is unavailable."):
        return cliText(message, "无法访问翻译源存储。", "翻訳ソースの保存領域を利用できません。")
    case ("plugin_storage_unavailable", "The plugin metadata storage is unavailable."):
        return cliText(message, "无法访问插件元数据。", "プラグインのメタデータを利用できません。")
    case ("sensitive_configuration_requires_secret_command", "Sensitive fields must be written with translation-source secret set --stdin."):
        return cliText(message, "请使用 translation-source secret set --stdin 写入敏感字段。", "機密フィールドは translation-source secret set --stdin で設定してください。")
    case ("maximum_enabled_sources_reached", "At most four translation sources can be enabled."):
        return cliText(message, "最多可启用 4 个翻译源。", "有効にできる翻訳ソースは 4 件までです。")
    case ("invalid_source_order", "The order must contain every enabled translation source exactly once."):
        return cliText(message, "每个已启用的翻译源必须在顺序中出现一次。", "有効な翻訳ソースを順序に 1 回ずつ含めてください。")
    case ("plugin_operation_in_progress", "Another plugin operation is already in progress."):
        return cliText(message, "另一个插件操作正在进行。", "別のプラグイン操作が進行中です。")
    case ("plugin_installation_missing", "The pending plugin installation no longer exists."):
        return cliText(message, "待安装的插件已不存在。", "インストール待ちのプラグインが見つかりません。")
    case ("plugin_package_changed", "The plugin package changed after review. Review it again before installation."):
        return cliText(message, "插件包在检查后发生了变化。请重新检查再安装。", "確認後にプラグインパッケージが変わりました。インストール前に再確認してください。")
    case ("plugin_root_is_symbolic_link", "The managed plugin directory cannot be a symbolic link."):
        return cliText(message, "插件管理目录不能是符号链接。", "プラグイン管理用ディレクトリにシンボリックリンクは指定できません。")
    case ("plugin_package_missing", "The installed plugin package is missing."):
        return cliText(message, "找不到已安装的插件包。", "インストール済みのプラグインパッケージが見つかりません。")
    case ("plugin_path_invalid", "The installed plugin path escapes the managed plugin directory."):
        return cliText(message, "已安装插件的路径不在插件管理目录内。", "インストール済みプラグインのパスが管理ディレクトリの外を指しています。")
    case ("plugin_validation_required", "Run a successful connection test for the current plugin configuration before enabling it."):
        return cliText(message, "请先用当前插件配置通过连接测试，再启用插件。", "現在のプラグイン設定で接続テストが成功してから有効にしてください。")
    case ("plugin_external_unavailable", "This distribution channel only permits built-in plugin packages."):
        return cliText(message, "此发行渠道只允许使用内置插件包。", "この配布チャネルでは組み込みのプラグインパッケージのみ利用できます。")
    case ("invalid_cursor", "The cursor is invalid for this query."):
        return cliText(message, "此查询的游标无效。", "この検索のカーソルが無効です。")
    case ("repository_unavailable", "Screenshot history is unavailable."):
        return cliText(message, "无法读取截图历史。", "スクリーンショット履歴を読み込めませんでした。")
    case ("record_not_found", "The screenshot record was not found."):
        return cliText(message, "找不到截图记录。", "スクリーンショットのレコードが見つかりません。")
    case ("not_image", "The requested record is not an image."):
        return cliText(message, "指定的记录不是图像。", "指定されたレコードは画像ではありません。")
    case ("ocr_locked", "OCR is locked by a user edit."):
        return cliText(message, "用户编辑已锁定 OCR 结果。", "ユーザーによる編集で OCR の結果がロックされています。")
    case ("already_running", "OCR is already running for this screenshot."):
        return cliText(message, "此截图正在进行 OCR。", "このスクリーンショットの OCR はすでに進行中です。")
    case ("retry_rejected", "OCR retry could not be queued."):
        return cliText(message, "无法安排 OCR 重试。", "OCR の再試行をキューに追加できませんでした。")
    case ("output_file_required", "An output file is required."):
        return cliText(message, "请指定输出文件。", "出力ファイルを指定してください。")
    case ("export_failed", "The screenshot could not be exported."):
        return cliText(message, "无法导出截图。", "スクリーンショットを書き出せませんでした。")
    case ("interactive_requires_smart", "Interactive capture only accepts smart kind."):
        return cliText(message, "--interactive 仅支持 --kind smart。", "--interactive では --kind smart のみ指定できます。")
    case ("no_editor_requires_explicit_kind", "No-editor capture requires region, window, or display kind."):
        return cliText(message, "使用 --no-editor 时，请指定 --kind region、window 或 display。", "--no-editor には --kind region、window、display のいずれかを指定してください。")
    case ("display_scope_requires_display", "Display scope is only valid for display capture."):
        return cliText(message, "--display-scope 仅适用于 --kind display。", "--display-scope は --kind display と併用してください。")
    case ("output_path_is_empty", "Output path must not be empty."):
        return cliText(message, "输出路径不能为空。", "出力パスに空の値は指定できません。")
    case ("invalid_cursor", "Cursor must be a non-empty opaque value."):
        return cliText(message, "游标不能为空。请使用上次返回的值。", "前回返された空でないカーソルを指定してください。")
    case ("invalid_limit", "Limit must be between 1 and 100."):
        return cliText(message, "数量上限必须介于 1 到 100。", "件数の上限には 1〜100 を指定してください。")
    case ("invalid_query", "Search query must not be empty."):
        return cliText(message, "搜索词不能为空。", "検索語を入力してください。")
    case ("record_ids_required", "At least one record ID is required."):
        return cliText(message, "请至少指定一个记录 ID。", "レコード ID を 1 件以上指定してください。")
    case ("invalid_record_id", "Record ID must not be empty."):
        return cliText(message, "记录 ID 不能为空。", "レコード ID に空の値は指定できません。")
    case ("session_id_required", "A scrolling screenshot session ID is required."):
        return cliText(message, "请指定滚动截图会话 ID。", "スクロール撮影のセッション ID を指定してください。")
    case ("cancellation_confirmation_required", "Scrolling screenshot cancellation requires confirm=true."):
        return cliText(message, "取消滚动截图需要 confirm=true。", "スクロール撮影をキャンセルするには confirm=true が必要です。")
    default:
        return message
    }
}
