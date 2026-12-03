#!/usr/bin/env python3
"""Antigravity 全局生命周期 Hook：仅在 Agent 执行任务期间防止系统空闲休眠。"""

import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Optional

# 单次续期超时时间（秒）：防止应用异常退出导致防休眠断言永久残留
TIMEOUT_SECONDS = 3600
# 按当前用户隔离存放各会话 PID 的临时状态目录
STATE_DIR = Path(f"/tmp/antigravity-caffeinate-{os.getuid()}")


def sanitize_conversation_id(raw_id: object) -> str:
    """将 conversationId 过滤为安全的文件名片段。"""
    if not raw_id:
        return "default"
    cleaned = re.sub(r"[^A-Za-z0-9_-]", "", str(raw_id))[:80]
    return cleaned or "default"


def ensure_state_dir(state_dir: Path) -> None:
    """确保状态目录存在并具备 0o700 私有权限。"""
    state_dir.mkdir(parents=True, mode=0o700, exist_ok=True)
    try:
        os.chmod(state_dir, 0o700)
    except OSError:
        pass


def read_pid(pid_file: Path) -> Optional[int]:
    """从 PID 文件读取正整数进程号，读取或解析失败时返回 None。"""
    try:
        content = pid_file.read_text(encoding="utf-8").strip()
        pid = int(content)
        return pid if pid > 0 else None
    except (OSError, ValueError):
        return None


def is_caffeinate_pid(pid: int) -> bool:
    """校验 PID 存活且确认为 caffeinate 进程，避免 PID 复用造成误杀。"""
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False

    try:
        result = subprocess.run(
            ["/bin/ps", "-p", str(pid), "-o", "comm="],
            capture_output=True,
            text=True,
            timeout=2,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False

    if result.returncode != 0:
        return False
    comm = result.stdout.strip()
    return comm.endswith("caffeinate")


def stop_pid(pid: Optional[int]) -> None:
    """安全终止指定的 caffeinate 进程。"""
    if pid is None or not is_caffeinate_pid(pid):
        return
    try:
        os.kill(pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError, OSError):
        pass


def cleanup_stale_pids(state_dir: Path) -> None:
    """清理状态目录中已失效的陈旧 .pid 文件。"""
    try:
        for pid_file in state_dir.glob("*.pid"):
            pid = read_pid(pid_file)
            if pid is None or not is_caffeinate_pid(pid):
                try:
                    pid_file.unlink(missing_ok=True)
                except OSError:
                    pass
    except OSError:
        pass


def write_pid_atomic(pid_file: Path, pid: int) -> None:
    """通过同目录临时文件原子替换写入 PID，防止并发或半截写入。"""
    tmp_path: Optional[str] = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            dir=pid_file.parent,
            prefix=f".{pid_file.stem}.",
            suffix=".tmp",
            delete=False,
            encoding="utf-8",
        ) as tmp_file:
            tmp_path = tmp_file.name
            tmp_file.write(f"{pid}\n")
            tmp_file.flush()
        os.replace(tmp_path, pid_file)
    except Exception:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def start_or_renew(pid_file: Path) -> None:
    """先启动新的 caffeinate 再停止旧进程，保证防系统休眠断言无缝续期。"""
    ensure_state_dir(pid_file.parent)
    old_pid = read_pid(pid_file)

    # 使用 -i 仅防止系统空闲休眠（允许屏幕保护与熄屏）；
    # 脱离标准流与会话组，确保 Hook 脚本立刻返回不阻塞。
    proc = subprocess.Popen(
        ["/usr/bin/caffeinate", "-i", "-t", str(TIMEOUT_SECONDS)],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )
    write_pid_atomic(pid_file, proc.pid)

    if old_pid is not None and old_pid != proc.pid:
        stop_pid(old_pid)


def parse_payload() -> dict:
    """从 stdin 解析 Hook 传入的 JSON 数据，异常时返回空字典。"""
    try:
        raw = sys.stdin.read()
        if not raw or not raw.strip():
            return {}
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def main() -> int:
    """Hook 主入口：根据生命周期事件启动/续期或释放 caffeinate。"""
    payload = parse_payload()
    event = payload.get("hookEventName", "")
    is_stop = event == "Stop"

    try:
        conv_id = sanitize_conversation_id(payload.get("conversationId"))
        pid_file = STATE_DIR / f"{conv_id}.pid"

        if event == "PreInvocation":
            start_or_renew(pid_file)
            cleanup_stale_pids(STATE_DIR)
            print("{}", flush=True)
        elif is_stop:
            fully_idle = payload.get("fullyIdle", True)
            reason = payload.get("terminationReason", "")
            # 若仍有后台任务或子 Agent 运行且非用户取消/出错，继续保持防休眠
            if fully_idle is False and reason not in ("USER_CANCELED", "ERROR"):
                start_or_renew(pid_file)
            else:
                old_pid = read_pid(pid_file)
                stop_pid(old_pid)
                try:
                    pid_file.unlink(missing_ok=True)
                except OSError:
                    pass
                cleanup_stale_pids(STATE_DIR)
            print(json.dumps({"decision": "allow"}), flush=True)
        else:
            print("{}", flush=True)
    except Exception:
        fallback = {"decision": "allow"} if is_stop else {}
        print(json.dumps(fallback), flush=True)

    return 0


if __name__ == "__main__":
    sys.exit(main())
