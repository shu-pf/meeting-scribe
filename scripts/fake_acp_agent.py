#!/usr/bin/env python3
"""MeetingScribe の ACP 要約確認用フェイクエージェント（Python 3 標準ライブラリのみ）。"""

from __future__ import annotations

import argparse
import json
import os
import select
import subprocess
import sys
import time


def send(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def read_line(timeout: float | None = None) -> str | None:
    if timeout is not None:
        ready, _, _ = select.select([sys.stdin], [], [], timeout)
        if not ready:
            return None
    line = sys.stdin.readline()
    if not line:
        return None
    return line


def wait_for_response(expected_id: int) -> dict:
    while True:
        line = read_line(timeout=10.0)
        if line is None:
            raise RuntimeError(f"timed out waiting for response id={expected_id}")
        msg = json.loads(line)
        if msg.get("id") == expected_id:
            return msg


def append_record(path: str | None, record: dict) -> None:
    if not path:
        return
    with open(path, "a", encoding="utf-8") as f:
        f.write(json.dumps(record, ensure_ascii=False) + "\n")


def spawn_grandchild_if_requested(grandchild_pid_file: str | None) -> None:
    if not grandchild_pid_file:
        return
    # 親と同じプロセスグループで孫プロセスを起動し、グループ停止で一緒に終了することを検証する。
    proc = subprocess.Popen(
        ["sleep", "60"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    with open(grandchild_pid_file, "w", encoding="utf-8") as f:
        f.write(str(proc.pid))


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--mode",
        default="normal",
        choices=[
            "normal",
            "permission-and-fs",
            "permission-reject-always",
            "unexpected-cancel",
            "config-options",
            "invalid-model",
            "empty",
            "crash",
            "rpc-error",
            "model-unsupported",
            "slow-cancel",
            "hang-init",
            "record-prompts",
            "verbose-partial",
            "eof-after-init",
        ],
    )
    parser.add_argument("--record-file", default=None)
    parser.add_argument("--cancel-marker", default=None)
    parser.add_argument("--pid-file", default=None)
    parser.add_argument("--grandchild-pid-file", default=None)
    args = parser.parse_args()

    if args.pid_file:
        with open(args.pid_file, "w", encoding="utf-8") as f:
            f.write(str(os.getpid()))

    spawn_grandchild_if_requested(args.grandchild_pid_file)

    session_counter = 0

    while True:
        raw_line = read_line()
        if raw_line is None:
            return 0
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        msg = json.loads(raw_line)
        msg_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}

        if method == "initialize":
            if args.mode == "hang-init":
                # 応答せずに待機してタイムアウト・親キャンセルを検証する。
                time.sleep(30.0)
                return 0
            caps = params.get("clientCapabilities") or {}
            fs_caps = caps.get("fs") or {}
            if (
                params.get("protocolVersion") != 1
                or fs_caps.get("readTextFile") is not False
                or fs_caps.get("writeTextFile") is not False
                or caps.get("terminal") is not False
            ):
                send(
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {
                            "code": -32602,
                            "message": "unexpected initialize capabilities",
                        },
                    }
                )
                continue
            send(
                {
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "result": {
                        "protocolVersion": 1,
                        "agentInfo": {
                            "name": "FakeACPAgent",
                            "version": "1.2.3",
                        },
                    },
                }
            )
            if args.mode == "eof-after-init":
                sys.stderr.write("closed immediately after initialize\n")
                sys.stderr.flush()
                return 7
            continue

        if method == "session/new":
            cwd = params.get("cwd")
            mcp_servers = params.get("mcpServers")
            if not cwd or not os.path.isdir(cwd) or os.listdir(cwd) or mcp_servers != []:
                send(
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {
                            "code": -32602,
                            "message": "cwd must be an empty isolated directory and mcpServers must be []",
                        },
                    }
                )
                continue
            session_counter += 1
            session_id = f"ses_{session_counter}"
            result: dict = {"sessionId": session_id}
            if args.mode == "config-options":
                result["configOptions"] = [
                    {
                        "id": "model",
                        "category": "model",
                        "name": "Model",
                    }
                ]
            send({"jsonrpc": "2.0", "id": msg_id, "result": result})
            continue

        if method in ("session/set_model", "session/set_config_option"):
            if args.mode == "model-unsupported":
                send(
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {
                            "code": -32601,
                            "message": "Method not found",
                        },
                    }
                )
            elif args.mode == "invalid-model":
                send(
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {
                            "code": -32002,
                            "message": "Unknown model identifier",
                        },
                    }
                )
            else:
                append_record(
                    args.record_file,
                    {
                        "event": method,
                        "configId": params.get("configId"),
                        "modelId": params.get("modelId") or params.get("value"),
                    },
                )
                send({"jsonrpc": "2.0", "id": msg_id, "result": {}})
            continue

        if method == "session/cancel":
            if args.cancel_marker:
                with open(args.cancel_marker, "w", encoding="utf-8") as f:
                    f.write("cancelled")
            continue

        if method == "session/prompt":
            session_id = params.get("sessionId", "ses_1")
            prompt_blocks = params.get("prompt") or []
            prompt_text = "".join(
                block.get("text", "")
                for block in prompt_blocks
                if isinstance(block, dict) and block.get("type") == "text"
            )

            if args.mode == "crash":
                sys.stderr.write("simulated agent fatal error\n")
                sys.stderr.flush()
                return 42

            if args.mode == "rpc-error":
                send(
                    {
                        "jsonrpc": "2.0",
                        "id": msg_id,
                        "error": {
                            "code": -32000,
                            "message": "simulated upstream rate limit",
                        },
                    }
                )
                continue

            if args.mode == "empty":
                send(
                    {
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": session_id,
                            "update": {
                                "sessionUpdate": "agent_thought_chunk",
                                "content": {"type": "text", "text": "内部思考のみ"},
                            },
                        },
                    }
                )
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"stopReason": "end_turn"}})
                continue

            if args.mode == "unexpected-cancel":
                send(
                    {
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": session_id,
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": {"type": "text", "text": "途中の前置きテキストだけ"},
                            },
                        },
                    }
                )
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"stopReason": "cancelled"}})
                continue

            if args.mode == "slow-cancel":
                deadline = time.monotonic() + 15.0
                while time.monotonic() < deadline:
                    incoming = read_line(timeout=0.05)
                    if incoming is None:
                        continue
                    incoming = incoming.strip()
                    if not incoming:
                        continue
                    cancel_msg = json.loads(incoming)
                    if cancel_msg.get("method") == "session/cancel":
                        if args.cancel_marker:
                            with open(args.cancel_marker, "w", encoding="utf-8") as f:
                                f.write("cancelled")
                        send(
                            {
                                "jsonrpc": "2.0",
                                "id": msg_id,
                                "result": {"stopReason": "cancelled"},
                            }
                        )
                        return 0
                send({"jsonrpc": "2.0", "id": msg_id, "result": {"stopReason": "end_turn"}})
                return 0

            if args.mode in ("permission-and-fs", "permission-reject-always"):
                if args.mode == "permission-and-fs":
                    options = [
                        {"optionId": "allow_once", "kind": "allow_once", "name": "Allow"},
                        {"optionId": "reject_once", "kind": "reject_once", "name": "Reject Once"},
                        {"optionId": "reject_always", "kind": "reject_always", "name": "Reject Always"},
                    ]
                    expected_option_id = "reject_once"
                else:
                    options = [
                        {"optionId": "allow_once", "kind": "allow_once", "name": "Allow"},
                        {"optionId": "reject_always", "kind": "reject_always", "name": "Reject Always"},
                    ]
                    expected_option_id = "reject_always"

                send(
                    {
                        "jsonrpc": "2.0",
                        "id": 901,
                        "method": "session/request_permission",
                        "params": {
                            "sessionId": session_id,
                            "toolCall": {"title": "Run shell command"},
                            "options": options,
                        },
                    }
                )
                perm_resp = wait_for_response(901)
                outcome = (perm_resp.get("result") or {}).get("outcome") or {}
                # ACP 実エージェントと同様、outcome == "cancelled" を受けたらターン全体を中断する。
                if outcome.get("outcome") == "cancelled":
                    send({"jsonrpc": "2.0", "id": msg_id, "result": {"stopReason": "cancelled"}})
                    continue
                if outcome.get("outcome") != "selected" or outcome.get("optionId") != expected_option_id:
                    send(
                        {
                            "jsonrpc": "2.0",
                            "id": msg_id,
                            "error": {
                                "code": -32010,
                                "message": f"expected selected/{expected_option_id}, got {perm_resp}",
                            },
                        }
                    )
                    continue

                if args.mode == "permission-and-fs":
                    send(
                        {
                            "jsonrpc": "2.0",
                            "id": 902,
                            "method": "fs/read_text_file",
                            "params": {"sessionId": session_id, "path": "/etc/hosts"},
                        }
                    )
                    fs_resp = wait_for_response(902)
                    if (fs_resp.get("error") or {}).get("code") != -32601:
                        send(
                            {
                                "jsonrpc": "2.0",
                                "id": msg_id,
                                "error": {
                                    "code": -32011,
                                    "message": f"expected -32601 for fs/read_text_file, got {fs_resp}",
                                },
                            }
                        )
                        continue

                    send(
                        {
                            "jsonrpc": "2.0",
                            "id": 903,
                            "method": "terminal/create",
                            "params": {"sessionId": session_id, "command": "echo hi"},
                        }
                    )
                    term_resp = wait_for_response(903)
                    if (term_resp.get("error") or {}).get("code") != -32601:
                        send(
                            {
                                "jsonrpc": "2.0",
                                "id": msg_id,
                                "error": {
                                    "code": -32012,
                                    "message": f"expected -32601 for terminal/create, got {term_resp}",
                                },
                            }
                        )
                        continue

            if args.mode == "record-prompts":
                is_partial = "文字起こし部分" in prompt_text
                is_consolidation = "部分要約" in prompt_text and "グループ" in prompt_text
                stage = "partial" if is_partial else ("consolidation" if is_consolidation else "final")
                append_record(
                    args.record_file,
                    {
                        "event": "session/prompt",
                        "stage": stage,
                        "utf8Bytes": len(prompt_text.encode("utf-8")),
                    },
                )
                if stage in ("partial", "consolidation"):
                    chunks = ["議論された内容の要点を整理しました。参加者はスケジュールと課題を確認しました。"]
                else:
                    chunks = [
                        "長時間会議の定例報告\n\n",
                        "会議全体の概要として、長文の分割要約を統合しました。\n",
                        "1. 進捗と課題\n各部分で共有された内容を一貫して整理しています。",
                    ]
            elif args.mode == "verbose-partial":
                is_partial = "文字起こし部分" in prompt_text
                is_consolidation = "部分要約" in prompt_text and "グループ" in prompt_text
                stage = "partial" if is_partial else ("consolidation" if is_consolidation else "final")
                append_record(args.record_file, {"stage": stage})
                if stage in ("partial", "consolidation"):
                    # 意図的に長大な部分要約を返し、consolidate が無限ループせず収束/終了することを検証する。
                    chunks = ["要点" * 800]
                else:
                    chunks = ["収束確認の会議\n\n統合の上限保護により正常完了しました。"]
            else:
                chunks = [
                    "リリース計画の定例\n\n",
                    "来週のリリースに向けた確認事項を共有しました。\n",
                    "1. 検証スケジュール\n金曜日までに検証を完了する方針を確認しました。",
                ]

            send(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": session_id,
                        "update": {
                            "sessionUpdate": "agent_thought_chunk",
                            "content": {
                                "type": "text",
                                "text": "LEAKED_THOUGHT_SHOULD_NOT_APPEAR",
                            },
                        },
                    },
                }
            )
            send(
                {
                    "jsonrpc": "2.0",
                    "method": "session/update",
                    "params": {
                        "sessionId": session_id,
                        "update": {
                            "sessionUpdate": "tool_call",
                            "content": {
                                "type": "text",
                                "text": "LEAKED_TOOL_CALL_SHOULD_NOT_APPEAR",
                            },
                        },
                    },
                }
            )
            for chunk in chunks:
                send(
                    {
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": {
                            "sessionId": session_id,
                            "update": {
                                "sessionUpdate": "agent_message_chunk",
                                "content": {"type": "text", "text": chunk},
                            },
                        },
                    }
                )
            send({"jsonrpc": "2.0", "id": msg_id, "result": {"stopReason": "end_turn"}})
            continue

        if msg_id is not None:
            send(
                {
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "error": {"code": -32601, "message": f"unknown method: {method}"},
                }
            )


if __name__ == "__main__":
    sys.exit(main())
