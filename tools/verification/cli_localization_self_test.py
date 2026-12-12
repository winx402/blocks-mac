#!/usr/bin/env python3
"""Verify three terminal languages against a built CLI, without app or account I/O."""

import argparse
import json
import os
import pathlib
import subprocess


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=pathlib.Path)
    cli = parser.parse_args().cli.resolve()
    base_env = os.environ.copy()
    for name in ("LC_ALL", "LC_MESSAGES", "LANG"):
        base_env.pop(name, None)

    def run(arguments: list[str], expected_exit: int, **locale: str) -> dict:
        result = subprocess.run(
            [str(cli), *arguments],
            capture_output=True, text=True, encoding="utf-8", timeout=10,
            env={**base_env, **locale},
        )
        assert result.returncode == expected_exit, (arguments, locale, result)
        assert result.stderr == "", (arguments, locale, result.stderr)
        assert result.stdout.endswith("\n"), result.stdout
        return json.loads(result.stdout)

    languages = {
        "en_US.UTF-8": ("Commands", "Clipboard", "Translation sources", "Blocks plugins", "Usage: ", "Unknown command."),
        "zh_Hans_CN.UTF-8": ("命令", "剪贴板", "翻译源", "Blocks 插件", "用法：", "未知命令。"),
        "ja_JP.UTF-8": ("コマンド", "クリップボード", "翻訳ソース", "Blocks プラグイン", "使い方: ", "不明なコマンドです。"),
    }
    english_help = run(["--help"], 0, LC_ALL="en_US.UTF-8")
    for locale, (top, clipboard, translation, plugin, usage_prefix, unknown) in languages.items():
        environment = {"LC_ALL": locale}
        help_output = run(["--help"], 0, **environment)
        assert help_output.keys() == english_help.keys()
        assert help_output["actions"] == english_help["actions"]
        assert help_output["usage"].startswith(top + "\n")
        for command, title in (
            ("clipboard", clipboard),
            ("translation-source", translation),
            ("plugin", plugin),
        ):
            command_help = run([command, "--help"], 0, **environment)
            assert command_help["usage"].startswith(title + "\n")
        feedback = run(["feedback", "--help"], 0, **environment)
        assert "https://github.com/winx402/blocks-mac" in feedback["usage"]
        assert "--dry-run | --confirm" in feedback["usage"]
        privacy = run(["privacy"], 2, **environment)
        assert privacy["error"] == {
            "code": "missing_privacy_command",
            "message": usage_prefix + "blocks privacy subjects|policy|action ...",
        }
        unknown_command = run(["__blocks_locale_fixture__"], 2, **environment)
        assert unknown_command["error"] == {"code": "unknown_command", "message": unknown}

        # These paths stop before making broker requests or touching stored data.
        for args, exit_code, code in (
            (["run", "blocks.screenshot.capture", "--no-editor", "--kind", "window", "--display-scope", "all", "--dry-run"], 2, "invalid_arguments"),
            (["clipboard", "search"], 2, "invalid_arguments"),
            (["translation-source", "remove", "fixture"], 2, "confirmation_required"),
            (["plugin", "logs", "clear", "fixture"], 3, "confirmation_required"),
            (["feedback", "submit", "--latest"], 2, "confirmation_required"),
        ):
            output = run(args, exit_code, **environment)
            diagnostic = output["error"] if "error" in output else output["diagnostics"][0]
            assert diagnostic["code"] == code, (args, diagnostic)
            message = diagnostic["message"]
            assert message.isascii() == (locale == "en_US.UTF-8"), (args, message)
        external = "__raw_选項_テスト__"
        unknown_option = run(["run", "blocks.screenshot.capture", "--" + external], 2, **environment)
        assert "--" + external in unknown_option["error"]["message"]
        dry_run = run(["run", "blocks.screenshot.capture", "--no-editor", "--kind", "window", "--dry-run"], 0, **environment)
        assert dry_run["status"] == "completed"
        assert dry_run["result"]["dry_run"] is True
        assert dry_run["result"]["request"]["kind"] == "window"

    for locale, expected in (
        ({"LC_ALL": "ja_JP.UTF-8", "LC_MESSAGES": "zh_CN", "LANG": "en_US"}, "コマンド"),
        ({"LC_ALL": "", "LC_MESSAGES": "zh-TW", "LANG": "ja_JP"}, "命令"),
        ({"LANG": "ja_JP"}, "コマンド"),
        ({"LC_ALL": "C.UTF-8", "LC_MESSAGES": "zh_CN"}, "Commands"),
        ({"LC_ALL": "POSIX", "LANG": "ja_JP"}, "Commands"),
        ({"LC_ALL": "fr_FR.UTF-8", "LANG": "ja_JP"}, "Commands"),
    ):
        assert run(["--help"], 0, **locale)["usage"].startswith(expected + "\n")

    print("CLI localization checks passed (three languages and locale precedence; no broker).")


if __name__ == "__main__":
    main()
