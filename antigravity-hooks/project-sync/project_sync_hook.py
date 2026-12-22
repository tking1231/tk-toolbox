#!/usr/bin/env python3
"""Antigravity 跨窗口对话同步 + 多窗口/WPS 文件防撞与自动备份引擎（跨平台 Windows/macOS 适配版）。"""

import argparse
from contextlib import contextmanager
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.parse

IS_WIN = os.name == "nt"

if IS_WIN:
    import ctypes
    import msvcrt
else:
    import fcntl

DB_PATH = Path.home() / ".gemini" / "antigravity" / "conversation_summaries.db"
BRAIN_DIR = Path.home() / ".gemini" / "antigravity" / "brain"

LOCK_TTL_SECONDS = 180
MAX_UNDO_PER_FILE = 15
MAX_UNDO_WS_BYTES = 300 * 1024 * 1024
SCHEMA_VER = 5
MAX_PEERS_INJECT = 5
MAX_INJECT_CHARS = 3200
CTX_REMIND_THRESHOLD = 256000


def configure_stdio_utf8() -> None:
    """强制标准输入输出使用 UTF-8，避免中文 Windows 控制台 GBK 报错或乱码。"""
    for stream in (sys.stdin, sys.stdout, sys.stderr):
        try:
            if hasattr(stream, "reconfigure"):
                stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


def uri_to_local_path(raw: str) -> str:
    """将 file:// URI（含 Windows file:///C:/... 与 UNC 路径）转为本地路径。"""
    s = str(raw or "").strip()
    if not s:
        return ""
    if s.lower().startswith("file://"):
        parsed = urllib.parse.urlparse(s)
        path_part = urllib.parse.unquote(parsed.path or "")
        netloc = urllib.parse.unquote(parsed.netloc or "")
        if IS_WIN:
            if netloc and netloc.lower() != "localhost":
                s = f"\\\\{netloc}{path_part.replace('/', os.sep)}"
            else:
                # Windows 下 file:///C:/foo -> parsed.path 为 /C:/foo
                if len(path_part) >= 3 and path_part[0] == "/" and path_part[2] == ":":
                    path_part = path_part[1:]
                s = path_part.replace("/", os.sep)
        else:
            s = path_part
    return s


def norm_path_key(raw: str) -> str:
    """返回跨函数一致的标准化路径键（Windows 上统一 realpath + normcase）。"""
    local = uri_to_local_path(raw)
    if not local:
        return ""
    try:
        rp = os.path.realpath(local)
    except OSError:
        rp = local
    return os.path.normcase(rp) if IS_WIN else rp


def _build_excluded_roots() -> set:
    candidates = [
        os.path.expanduser("~"),
        os.path.expanduser("~/Desktop"),
        os.path.expanduser("~/Downloads"),
        os.path.expanduser("~/Documents"),
        tempfile.gettempdir(),
    ]
    if IS_WIN:
        if os.path.exists(r"D:\Documents"):
            candidates.append(r"D:\Documents")
    else:
        candidates.extend(
            [
                "/tmp",
                "/private/tmp",
                "/",
            ]
        )
    out = set()
    for p in candidates:
        nk = norm_path_key(p)
        if nk:
            out.add(nk)
    return out


EXCLUDED_ROOTS = _build_excluded_roots()

EDIT_TOOL_NAMES = {
    "write_file",
    "edit_file",
    "write_to_file",
    "replace_file_content",
    "multi_replace_file_content",
}

OFFICE_EXTS = {
    ".docx",
    ".doc",
    ".xlsx",
    ".xls",
    ".pptx",
    ".ppt",
    ".wps",
    ".et",
    ".dps",
}

DOC_SCAN_EXTS = OFFICE_EXTS | {".pdf", ".md", ".json", ".csv", ".txt"}

SKIP_SCAN_DIRS = {
    ".git",
    "node_modules",
    ".venv",
    "__pycache__",
    "99-历史封版",
    "04-里程碑封版",
}

HELPER_PROCESS_NAMES = {
    "wpslaunchhelper",
    "wpsfindermenu",
    "wpscloudsvr",
    "wpscloudsvr.exe",
    "wpscenter.exe",
    "wpsnotify.exe",
    "wpsupdate",
    "wpsupdate.exe",
    "ksolaunch.exe",
    "quicklook",
    "qlmanage",
    "quicklookuiservice",
}

if IS_WIN:
    ACTIVE_OFFICE_PROCESSES = {
        "wps.exe",
        "et.exe",
        "wpp.exe",
        "wpsoffice.exe",
        "winword.exe",
        "excel.exe",
        "powerpnt.exe",
        "soffice.bin",
        "soffice.exe",
    }
else:
    ACTIVE_OFFICE_PROCESSES = (
        "wpsoffice",
        "microsoft word",
        "microsoft excel",
        "microsoft powerpoint",
        "soffice",
        "libreoffice",
    )

CMD_WRITE_RE = re.compile(
    r"(?:>>?|(?<!\S)(?:python3?|py|perl|ruby|node|powershell|pwsh|mv|cp|rm|tee|touch|soffice|libreoffice|set-content|out-file|add-content|copy-item|move-item|remove-item|del|copy|move|ren)\b|\bsed\s+-i)",
    re.IGNORECASE,
)

SCRIPT_EXTS = {".py", ".sh", ".zsh", ".bash", ".js", ".mjs", ".ts", ".ps1", ".bat", ".cmd"}

SCRIPT_WRITE_RE = re.compile(
    r"(?:\.save\s*\(|\.write(?:_text|_bytes|lines)?\s*\(|open\s*\([^)]*[\"'][wxa+]|ZipFile\s*\([^)]*[\"'][wa]|to_excel|to_csv|to_parquet|shutil\.(?:copy|move|rmtree)|os\.(?:replace|rename|remove|unlink)|\.unlink\s*\(|soffice|libreoffice|>>?|\bsed\s+-i|\b(?:mv|cp|rm)\s+|set-content|out-file|add-content|copy-item|move-item|remove-item)",
    re.IGNORECASE,
)

INLINE_OR_DIRECT_WRITE_RE = re.compile(
    r"(?:>>?|(?<!\S)(?:mv|cp|rm|tee|touch|soffice|libreoffice|set-content|out-file|add-content|copy-item|move-item|remove-item)\b|\bsed\s+-i|(?<!\S)-(?:c|e)\b)",
    re.IGNORECASE,
)


def _ensure_dir_private(path: Path) -> None:
    if IS_WIN:
        path.mkdir(parents=True, exist_ok=True)
    else:
        path.mkdir(parents=True, mode=0o700, exist_ok=True)
        try:
            os.chmod(path, 0o700)
        except OSError:
            pass


def get_state_root() -> Path:
    env_dir = os.environ.get("AGY_SYNC_STATE_DIR", "").strip()
    if env_dir:
        root = Path(env_dir)
    elif IS_WIN:
        local_app = os.environ.get("LOCALAPPDATA") or str(Path.home() / "AppData" / "Local")
        root = Path(local_app) / "agy-project-sync"
    else:
        root = Path.home() / "Library" / "Application Support" / "agy-project-sync"
    _ensure_dir_private(root)
    return root


def get_ws_state_dir(real_ws: str) -> Path:
    ws_key = norm_path_key(real_ws) or real_ws
    ws_hash = hashlib.sha256(ws_key.encode("utf-8")).hexdigest()[:16]
    ws_dir = get_state_root() / ws_hash
    _ensure_dir_private(ws_dir)
    return ws_dir


@contextmanager
def file_lock(lock_path: Path):
    _ensure_dir_private(lock_path.parent)
    if IS_WIN:
        f = open(str(lock_path), "a+b")
        locked = False
        try:
            f.seek(0, os.SEEK_END)
            if f.tell() == 0:
                f.write(b"0")
                f.flush()
            deadline = time.monotonic() + 8.0
            while True:
                try:
                    f.seek(0)
                    msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)
                    locked = True
                    break
                except OSError:
                    if time.monotonic() >= deadline:
                        raise
                    time.sleep(0.05)
            yield
        finally:
            if locked:
                try:
                    f.seek(0)
                    msvcrt.locking(f.fileno(), msvcrt.LK_UNLCK, 1)
                except OSError:
                    pass
            try:
                f.close()
            except OSError:
                pass
    else:
        fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            finally:
                os.close(fd)


def read_json(path: Path, default):
    try:
        if path.exists():
            data = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(data, type(default)):
                return data
    except Exception:
        pass
    return json.loads(json.dumps(default))


def write_json_atomic(path: Path, data) -> None:
    _ensure_dir_private(path.parent)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            dir=str(path.parent),
            prefix=f".{path.stem}.",
            suffix=".tmp",
            delete=False,
            encoding="utf-8",
        ) as tf:
            tmp_path = tf.name
            json.dump(data, tf, ensure_ascii=False, indent=2)
            tf.flush()
        if not IS_WIN:
            os.chmod(tmp_path, 0o600)
        last_err = None
        for attempt in range(5):
            try:
                os.replace(tmp_path, str(path))
                last_err = None
                break
            except PermissionError as exc:
                last_err = exc
                time.sleep(0.03 * (attempt + 1))
        if last_err is not None:
            raise last_err
    except Exception:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def resolve_workspace(payload: dict) -> str:
    ws_list = payload.get("workspacePaths")
    raw = ""
    if isinstance(ws_list, list) and ws_list:
        raw = str(ws_list[0] or "").strip()
    if not raw:
        raw = str(payload.get("cwd") or "").strip()
    if not raw:
        return ""
    local = uri_to_local_path(raw)
    if not local:
        return ""
    try:
        return os.path.realpath(local)
    except OSError:
        return ""


def get_config_path() -> Path:
    return get_state_root() / "config.json"


def load_config() -> dict:
    cfg = read_json(get_config_path(), {"muted_dirs": [], "muted_recursive_dirs": []})
    if not isinstance(cfg.get("muted_dirs"), list):
        cfg["muted_dirs"] = []
    if not isinstance(cfg.get("muted_recursive_dirs"), list):
        cfg["muted_recursive_dirs"] = []
    return cfg


def is_excluded_workspace(real_ws: str) -> bool:
    ws_key = norm_path_key(real_ws)
    if not ws_key or ws_key in EXCLUDED_ROOTS:
        return True
    try:
        p_ws = Path(ws_key)
        if p_ws.parent == p_ws:
            return True
    except Exception:
        pass
    cfg = load_config()
    for p in cfg.get("muted_dirs", []):
        pk = norm_path_key(str(p))
        if pk and ws_key == pk:
            return True
    for p in cfg.get("muted_recursive_dirs", []):
        mp = norm_path_key(str(p))
        if mp:
            try:
                if os.path.commonpath([ws_key, mp]) == mp:
                    return True
            except ValueError:
                pass
    return False


def parse_workspace_uris(raw_uris: str) -> list:
    if not raw_uris:
        return []
    out = []
    try:
        items = json.loads(raw_uris)
        if not isinstance(items, list):
            return []
    except Exception:
        return []
    for item in items:
        nk = norm_path_key(str(item or ""))
        if nk:
            out.append(nk)
    return out


def parse_iso_ts(raw_ts: str) -> float:
    if not raw_ts:
        return 0.0
    try:
        s = raw_ts.strip().replace("Z", "+00:00")
        return datetime.fromisoformat(s).timestamp()
    except Exception:
        return 0.0


def open_db_readonly():
    db_uri = DB_PATH.resolve().as_uri()
    try:
        conn = sqlite3.connect(f"{db_uri}?mode=ro", uri=True, timeout=1.0)
        conn.execute("SELECT 1 FROM sqlite_master LIMIT 1")
        return conn
    except sqlite3.OperationalError:
        return sqlite3.connect(f"{db_uri}?mode=ro&immutable=1", uri=True, timeout=1.0)


def fetch_side_conversation_ids() -> set:
    if not DB_PATH.exists():
        return set()
    conn = None
    try:
        conn = open_db_readonly()
        cur = conn.cursor()
        ids = set()
        try:
            cur.execute("SELECT conversation_id FROM conversation_parents")
            for (cid,) in cur.fetchall():
                if cid:
                    ids.add(cid)
        except sqlite3.OperationalError:
            pass
        cur.execute(
            "SELECT conversation_id FROM conversation_summaries WHERE nesting_depth > 0 OR (parent_conversation_id != '' AND parent_conversation_id IS NOT NULL)"
        )
        for (cid,) in cur.fetchall():
            if cid:
                ids.add(cid)
        return ids
    except Exception:
        return set()
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def query_workspace_conversations(real_ws: str, current_cid: str) -> tuple:
    """返回 (主对话行列表, current_cid 是否为子代理或 By the way 侧边会话)。"""
    if not DB_PATH.exists():
        return [], False
    conn = None
    try:
        conn = open_db_readonly()
        cur = conn.cursor()
        is_subagent = False
        if current_cid:
            try:
                cur.execute(
                    "SELECT parent_id FROM conversation_parents WHERE conversation_id = ?",
                    (current_cid,),
                )
                if cur.fetchone():
                    return [], True
            except sqlite3.OperationalError:
                pass
            cur.execute(
                "SELECT nesting_depth, parent_conversation_id FROM conversation_summaries WHERE conversation_id = ?",
                (current_cid,),
            )
            row = cur.fetchone()
            if row and ((row[0] or 0) > 0 or bool(row[1])):
                is_subagent = True
                return [], True

        ws_key = norm_path_key(real_ws)
        ws_name = os.path.basename(real_ws.rstrip("/\\"))
        like_pat_enc = f"%{urllib.parse.quote(ws_name)}%" if ws_name else "%"
        like_pat_raw = f"%{ws_name}%" if ws_name else "%"
        try:
            cur.execute(
                """
                SELECT conversation_id, title, last_modified_time, workspace_uris
                FROM conversation_summaries
                WHERE nesting_depth = 0
                  AND (parent_conversation_id = '' OR parent_conversation_id IS NULL)
                  AND conversation_id NOT IN (SELECT conversation_id FROM conversation_parents)
                  AND (workspace_uris LIKE ? OR workspace_uris LIKE ?)
                ORDER BY last_modified_time DESC
                LIMIT 40
                """,
                (like_pat_enc, like_pat_raw),
            )
        except sqlite3.OperationalError:
            cur.execute(
                """
                SELECT conversation_id, title, last_modified_time, workspace_uris
                FROM conversation_summaries
                WHERE nesting_depth = 0
                  AND (parent_conversation_id = '' OR parent_conversation_id IS NULL)
                  AND (workspace_uris LIKE ? OR workspace_uris LIKE ?)
                ORDER BY last_modified_time DESC
                LIMIT 40
                """,
                (like_pat_enc, like_pat_raw),
            )
        matched = []
        for cid, title, mod_time, uris_raw in cur.fetchall():
            if ws_key in parse_workspace_uris(uris_raw):
                matched.append((cid, title or "", mod_time or ""))
                if len(matched) >= 8:
                    break
        return matched, is_subagent
    except Exception:
        return [], False
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def clean_text(text: str, strip_md: bool = False) -> str:
    if not text:
        return ""
    if strip_md:
        text = re.sub(r"^\s*#{1,6}\s*", "", text, flags=re.MULTILINE)
        text = re.sub(r"^\s*[-=*]{3,}\s*$", " ", text, flags=re.MULTILINE)
        text = text.replace("\\$", "$").replace("**", "").replace("__", "").replace("`", "")
    text = re.sub(r"\s+", " ", text).strip()
    return text


def shorten(text: str, limit: int) -> str:
    if len(text) <= limit:
        return text
    return text[: max(1, limit - 1)] + "…"


def is_within_workspace(path_str: str, real_ws: str, base_cwd: str = "") -> str:
    if not path_str:
        return ""
    try:
        local = uri_to_local_path(path_str)
        p = Path(os.path.expanduser(local))
        if not p.is_absolute():
            p = Path(base_cwd or real_ws) / p
        rp = os.path.realpath(str(p))
        rp_key = norm_path_key(rp)
        ws_key = norm_path_key(real_ws)
        if os.path.commonpath([rp_key, ws_key]) == ws_key:
            return rp
    except (ValueError, OSError):
        pass
    return ""


def read_transcript_lines(tpath: Path) -> list:
    size = tpath.stat().st_size
    if size <= 1572864:
        return tpath.read_text(encoding="utf-8", errors="ignore").splitlines()
    with tpath.open("rb") as f:
        head = f.read(65536).decode("utf-8", errors="ignore").splitlines()
        f.seek(max(0, size - 307200))
        tail_raw = f.read().decode("utf-8", errors="ignore")
    tail = tail_raw.splitlines()
    if len(tail) > 1:
        tail = tail[1:]
    return head + tail


SPOKEN_FILLER_RES = (
    re.compile(
        r"^(?:嗯+|诶+|呃+|哦+|啊+|好吧|好的|可以的?可以的?|对对对|算了吧|不是的|对了|首先|另外|其实|然后|那么|那个|就是)[，,、：:。\s]+"
    ),
    re.compile(
        r"^(?:我想问一下|我问你一个问题|我先在?有个疑问|我有个问题|我想知道|你帮我(?:看|查|统计|改|整理|写|算)一下|你可以查看这个项目的会话内容|你看你是否能够做到|我就是这个意思|我们在这个对话里面|我们继续在这个聊天里面继续|你这样|你先帮我|再帮我)[，,、：:。\s]*"
    ),
    re.compile(
        r"^(?:那就是|因为我现在|我现在考虑清楚了|你来教我|先给我看下?)[，,、：:。\s]*"
    ),
)


def strip_spoken_fillers(text: str) -> str:
    """剥离语音口语常见开场垫词，保留实质问题；若剥完太短则回退原句。"""
    if not text:
        return ""
    cur = text
    for _ in range(3):
        prev = cur
        for pat in SPOKEN_FILLER_RES:
            cur = pat.sub("", cur).strip()
        if cur == prev:
            break
    real_len = len(re.sub(r"[\s，。！？,.!?、：:]+", "", cur))
    return cur if real_len >= 8 else text


def clean_user_prompt(text: str) -> str:
    if not text:
        return ""
    s = re.sub(r"@\[[^\]]+\]\s*", "", text)
    s = clean_text(s, strip_md=False)
    return strip_spoken_fillers(s)


def extract_user_topics(user_msgs: list) -> str:
    cleaned = [clean_user_prompt(m) for m in user_msgs if clean_user_prompt(m)]
    if not cleaned:
        return ""
    if len(cleaned) <= 2:
        selected = cleaned
    else:
        substantive = [
            m for m in cleaned if len(re.sub(r"[\s，。！？,.!?、：:]+", "", m)) > 8
        ]
        pool = substantive if substantive else cleaned
        if len(pool) <= 5:
            selected = pool
        else:
            n = len(pool)
            mid1 = max(1, n // 3)
            mid2 = min(n - 3, max(mid1 + 1, (2 * n) // 3))
            idxs = []
            for idx in (0, mid1, mid2, n - 2, n - 1):
                if 0 <= idx < n and idx not in idxs:
                    idxs.append(idx)
            selected = [pool[i] for i in idxs]
    parts = [f"{i + 1}){shorten(s, 65)}" for i, s in enumerate(selected)]
    return shorten(" → ".join(parts), 320)


def strip_md_inline(text: str) -> str:
    s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    s = s.replace("\\$", "$").replace("**", "").replace("__", "").replace("`", "")
    return re.sub(r"\s+", " ", s).strip()


def extract_reply_keypoints(raw_reply: str, max_chars: int = 540) -> str:
    if not raw_reply:
        return ""
    text = re.sub(r"```[\s\S]*?```", "\n", raw_reply)
    lines = text.splitlines()
    filtered = []
    for ln in lines:
        s = ln.strip()
        if not s:
            filtered.append("")
            continue
        if s.startswith("|") and s.count("|") >= 2:
            continue
        if re.match(r"^[-=*_]{3,}$", s):
            continue
        filtered.append(ln)

    raw_headings = []
    for ln in filtered:
        m = re.match(r"^\s*(#{1,4})\s+(.+)$", ln)
        if m:
            raw_headings.append(len(m.group(1)))
    min_level = min(raw_headings) if raw_headings else 3
    split_max_level = min_level if raw_headings.count(min_level) >= 2 else 4

    sections = []
    cur_title = ""
    cur_body = []
    for ln in filtered:
        m = re.match(r"^\s*(#{1,4})\s+(.+)$", ln)
        if m and len(m.group(1)) <= split_max_level:
            if cur_title:
                sections.append((cur_title, cur_body))
            cur_title = strip_md_inline(m.group(2))
            cur_body = []
        elif cur_title:
            s = strip_md_inline(ln)
            if s:
                cur_body.append(s)
    if cur_title:
        sections.append((cur_title, cur_body))

    blocks = []
    if len(sections) >= 2:
        for title, body in sections[:4]:
            picked = ""
            cleaned_body = [
                re.sub(r"^(?:[-*•]\s*|[0-9]+[.、]\s*)", "", b).strip()
                for b in body
            ]
            cleaned_body = [b for b in cleaned_body if b]
            for idx_b, b_clean in enumerate(cleaned_body):
                is_kw = any(k in b_clean for k in ("结论", "主推", "扣的是", "保留", "总计", "已用", "可用", "绰绰有余", "关键"))
                if is_kw or not picked:
                    picked = b_clean
                    if picked.endswith(("：", ":")) and idx_b + 1 < len(cleaned_body):
                        picked = f"{picked} {cleaned_body[idx_b + 1]}"
                    if is_kw:
                        break
            t_short = shorten(title, 26)
            if picked:
                blocks.append(f"【{t_short}】{shorten(picked, 95)}")
            else:
                blocks.append(f"【{t_short}】")
        out = "；".join(blocks)
        return shorten(out, max_chars)

    bullets = []
    for ln in filtered:
        s = ln.strip()
        if re.match(r"^[1-9]\d*[.、]\s+", s) or re.match(r"^[-*•]\s+\*\*", s):
            b = strip_md_inline(s)
            if b:
                bullets.append(shorten(b, 100))
                if len(bullets) >= 4:
                    break
    if len(bullets) >= 2:
        return shorten("；".join(bullets), max_chars)

    plain = strip_md_inline(" ".join(x.strip() for x in filtered if x.strip()))
    trimmed = re.sub(
        r"^(?:这三个问题问得非常到位[^。]*。|[^。]{0,30}我直接给你[^：:]*[：:]\s*)",
        "",
        plain,
    ).strip()
    return shorten(trimmed or plain, max_chars)


def extract_transcript_summary(tpath: Path, db_title: str, real_ws: str, db_mod_time: str = "") -> dict:
    user_msgs = []
    turn_pairs = []
    raw_last_reply = ""
    files_touched = []
    seen_files = set()

    if tpath.exists():
        try:
            lines = read_transcript_lines(tpath)
        except Exception:
            lines = []
        for ln in lines:
            if not ln.strip():
                continue
            try:
                obj = json.loads(ln)
            except Exception:
                continue
            stype = obj.get("type", "")
            if stype == "USER_INPUT" and obj.get("source") == "USER_EXPLICIT":
                content = str(obj.get("content") or "")
                if "<USER_REQUEST>" in content:
                    content = content.split("<USER_REQUEST>", 1)[1].split("</USER_REQUEST>", 1)[0]
                elif "<ADDITIONAL_METADATA>" in content:
                    content = content.split("<ADDITIONAL_METADATA>", 1)[0]
                msg = clean_text(content, strip_md=False)
                if msg:
                    user_msgs.append(msg)
                    turn_pairs.append(
                        {
                            "turn": len(user_msgs),
                            "q": shorten(clean_user_prompt(msg), 120),
                            "a": "",
                        }
                    )
            elif stype == "PLANNER_RESPONSE":
                content = str(obj.get("content") or "").strip()
                tcalls = obj.get("tool_calls") or []
                if content and not tcalls:
                    raw_last_reply = content
                    if turn_pairs:
                        turn_pairs[-1]["a"] = extract_reply_keypoints(content, max_chars=300)
                for tc in tcalls:
                    name = tc.get("name", "")
                    if name in EDIT_TOOL_NAMES:
                        args = tc.get("args") or {}
                        raw_p = str(args.get("Path") or args.get("TargetFile") or args.get("path") or "").strip('"')
                        rp = is_within_workspace(raw_p, real_ws)
                        if rp:
                            rel = os.path.relpath(rp, real_ws)
                            rel_key = os.path.normcase(rel) if IS_WIN else rel
                            if rel_key not in seen_files:
                                seen_files.add(rel_key)
                                files_touched.append(rel)

    try:
        ts = tpath.stat().st_mtime if tpath.exists() else parse_iso_ts(db_mod_time)
    except OSError:
        ts = parse_iso_ts(db_mod_time)
    if ts <= 0:
        ts = time.time()

    first_user = user_msgs[0] if user_msgs else ""
    last_user = user_msgs[-1] if user_msgs else ""
    topics = extract_user_topics(user_msgs)
    key_points = extract_reply_keypoints(raw_last_reply, max_chars=540)
    last_reply = clean_text(raw_last_reply, strip_md=True)
    title = clean_text(db_title) or shorten(clean_user_prompt(first_user), 28) or "未命名对话"
    updated_at = datetime.fromtimestamp(ts).strftime("%m-%d %H:%M")

    return {
        "schema_ver": SCHEMA_VER,
        "title": shorten(title, 45),
        "turn_count": len(user_msgs),
        "topics": topics,
        "key_points": key_points,
        "recent_turns": turn_pairs[-6:],
        "last_user": shorten(clean_user_prompt(last_user), 140),
        "last_reply": shorten(last_reply, 320),
        "files_touched": files_touched[:5],
        "updated_at": updated_at,
        "updated_ts": ts,
        "transcript_path": str(tpath),
    }


def summary_signature(entry: dict) -> tuple:
    return (
        int(entry.get("schema_ver", 1)),
        entry.get("title", ""),
        entry.get("topics", ""),
        entry.get("key_points", ""),
        entry.get("last_user", ""),
        entry.get("last_reply", ""),
        tuple(entry.get("files_touched") or []),
    )


def sync_workspace_from_db(ws_dir: Path, real_ws: str, current_cid: str) -> None:
    rows, _ = query_workspace_conversations(real_ws, current_cid)
    side_ids = fetch_side_conversation_ids()
    digest_path = ws_dir / "digest.json"
    with file_lock(ws_dir / "digest.lock"):
        data = read_json(digest_path, {"conversations": {}, "seen_by": {}})
        convs = data.setdefault("conversations", {})
        changed = False
        for sid in list(convs.keys()):
            if sid in side_ids:
                convs.pop(sid, None)
                changed = True
        for cid, db_title, mod_time in rows:
            tpath = BRAIN_DIR / cid / ".system_generated" / "logs" / "transcript.jsonl"
            try:
                file_ts = tpath.stat().st_mtime if tpath.exists() else parse_iso_ts(mod_time)
            except OSError:
                file_ts = parse_iso_ts(mod_time)
            prev = convs.get(cid)
            if (
                prev
                and int(prev.get("schema_ver", 1)) >= SCHEMA_VER
                and file_ts <= float(prev.get("updated_ts", 0.0)) + 1.0
            ):
                continue
            summary = extract_transcript_summary(tpath, db_title, real_ws, mod_time)
            rev = int(prev.get("digest_rev", 0)) if prev else 0
            if not prev or summary_signature(summary) != summary_signature(prev):
                rev += 1
            summary["digest_rev"] = max(1, rev)
            convs[cid] = summary
            changed = True
        if changed:
            write_json_atomic(digest_path, data)


def build_peer_inject_message(peers: list) -> str:
    header = "[同项目其他对话最新同步]"
    std_prefix = str(BRAIN_DIR) + os.sep
    std_suffix = os.sep + os.path.join(".system_generated", "logs", "transcript.jsonl")

    def compact_record_ref(peer_cid: str, tpath: str) -> tuple:
        """若记录位于标准 BRAIN_DIR 下，返回短 id 省掉重复绝对路径；否则保留原路径。"""
        if not tpath:
            return "", False
        expected = f"{std_prefix}{peer_cid}{std_suffix}" if peer_cid else ""
        if expected and tpath == expected:
            return f"  id: {peer_cid}", True
        if tpath.startswith(std_prefix) and tpath.endswith(std_suffix):
            mid = tpath[len(std_prefix) : -len(std_suffix)]
            if mid and os.sep not in mid and "/" not in mid and "\\" not in mid:
                return f"  id: {mid}", True
        return f"  记录: {tpath}", False

    has_std_ref = any(compact_record_ref(cid, item.get("transcript_path", ""))[1] for cid, item, _ in peers)
    if has_std_ref:
        footer = (
            f"（本机自动同步；追问参数/原话时用 read_file 读 "
            f"{std_prefix}<id>{std_suffix}）"
        )
    else:
        footer = "（本机自动同步；追问参数/原话时再用 read_file 读记录）"

    n_peers = max(1, len(peers))
    budget = MAX_INJECT_CHARS - len(header) - len(footer) - (n_peers + 1)
    per_budget = max(460, budget // n_peers)
    title_limit = 45 if n_peers == 1 else 36

    def render_block(peer_cid: str, item: dict, missed_turns: int, block_budget: int, t_limit: int, with_turns: bool = True) -> str:
        title = shorten(item.get("title") or "对话", t_limit)
        turns = int(item.get("turn_count") or 0)
        files = item.get("files_touched") or []
        f_str = f" 改:{','.join(os.path.basename(f) for f in files[:2])}" if (with_turns and files) else ""
        tpath = item.get("transcript_path", "")
        rec_line, _ = compact_record_ref(peer_cid, tpath)
        recent = item.get("recent_turns") or []

        if missed_turns == 1:
            t_str = f"{item.get('updated_at', '')}，第{turns}轮更新" if (with_turns and turns) else f"{item.get('updated_at', '')} 更新"
            head_line = f"•《{title}》({t_str}){f_str}"
            new_q = item.get("last_user") or ""
            new_a = item.get("key_points") or item.get("last_reply") or ""
            overhead = len(head_line) + (1 + len(rec_line) if rec_line else 0)
            if new_q:
                overhead += 7
            if new_a:
                overhead += 7
            avail = max(120, min(420, block_budget - overhead))
            q_budget = min(len(new_q), 120, max(40, int(avail * 0.32))) if new_q else 0
            q_txt = shorten(new_q, q_budget) if new_q else ""
            a_budget = min(280, max(60, avail - len(q_txt))) if new_a else 0
            a_txt = shorten(new_a, a_budget) if new_a else ""
            parts = [head_line]
            if q_txt:
                parts.append(f"  新问: {q_txt}")
            if a_txt:
                parts.append(f"  新答: {a_txt}")
            if rec_line:
                parts.append(rec_line)
            return "\n".join(parts)

        if 2 <= missed_turns <= 3 and recent:
            missed_slice = recent[-missed_turns:]
            t_range = f"第{missed_slice[0]['turn']}~{missed_slice[-1]['turn']}轮"
            head_line = f"•《{title}》({item.get('updated_at', '')}，新增{len(missed_slice)}轮:{t_range}){f_str}"
            overhead = len(head_line) + (1 + len(rec_line) if rec_line else 0)
            avail = max(180, block_budget - overhead)
            per_round = max(72, (avail - len(missed_slice)) // len(missed_slice))
            parts = [head_line]
            for rt in missed_slice:
                prefix = f"  [第{rt.get('turn')}轮] "
                r_avail = max(48, per_round - len(prefix))
                q_s = rt.get("q") or ""
                a_s = rt.get("a") or ""
                if q_s and a_s:
                    q_b = min(len(q_s), 90, max(28, int(r_avail * 0.38)))
                    a_b = max(32, r_avail - q_b - 5)
                    parts.append(f"{prefix}问:{shorten(q_s, q_b)} → 答:{shorten(a_s, a_b)}")
                elif q_s:
                    parts.append(f"{prefix}问:{shorten(q_s, r_avail - 2)}")
                elif a_s:
                    parts.append(f"{prefix}答:{shorten(a_s, r_avail - 2)}")
            if rec_line:
                parts.append(rec_line)
            return "\n".join(parts)

        if missed_turns > 3 and recent:
            head_line = f"•《{title}》({item.get('updated_at', '')}，新增{missed_turns}轮，现共{turns}轮){f_str}"
            overhead = len(head_line) + (1 + len(rec_line) if rec_line else 0)
            avail = max(240, block_budget - overhead)
            trail_slice = recent[-min(len(recent), missed_turns, 6) :]
            trail_raw = " → ".join(f"{rt['turn']}){shorten(rt.get('q') or '', 40)}" for rt in trail_slice if rt.get("q"))
            trail_budget = min(len(trail_raw), max(90, int(avail * 0.25))) if trail_raw else 0
            trail_line = f"  新增脉络: {shorten(trail_raw, trail_budget)}" if trail_raw else ""

            latest_slice = recent[-3:]
            rem_avail = max(140, avail - (len(trail_line) + 1 if trail_line else 0))
            per_round = max(72, (rem_avail - len(latest_slice)) // len(latest_slice))
            parts = [head_line]
            if trail_line:
                parts.append(trail_line)
            for rt in latest_slice:
                prefix = f"  [第{rt.get('turn')}轮] "
                r_avail = max(48, per_round - len(prefix))
                q_s = rt.get("q") or ""
                a_s = rt.get("a") or ""
                if q_s and a_s:
                    q_b = min(len(q_s), 90, max(28, int(r_avail * 0.38)))
                    a_b = max(32, r_avail - q_b - 5)
                    parts.append(f"{prefix}问:{shorten(q_s, q_b)} → 答:{shorten(a_s, a_b)}")
                elif q_s:
                    parts.append(f"{prefix}问:{shorten(q_s, r_avail - 2)}")
            if rec_line:
                parts.append(rec_line)
            return "\n".join(parts)

        t_str = f"{item.get('updated_at', '')}，共{turns}轮" if (with_turns and turns) else item.get("updated_at", "")
        head_line = f"•《{title}》({t_str}){f_str}"

        topics = item.get("topics") or item.get("last_user") or ""
        kp = item.get("key_points") or item.get("last_reply") or ""

        overhead = len(head_line) + (1 + len(rec_line) if rec_line else 0)
        if topics:
            overhead += 7
        if kp:
            overhead += 7

        content_avail = max(120, block_budget - overhead)
        if topics:
            min_kp = 80 if kp else 0
            max_topic = max(60, content_avail - min_kp)
            topic_budget = min(len(topics), max(130, int(content_avail * 0.50)), max_topic)
            topic_txt = shorten(topics, topic_budget)
        else:
            topic_txt = ""

        kp_cap = 300 if n_peers == 1 else 260
        kp_budget = min(kp_cap, max(50, content_avail - len(topic_txt))) if kp else 0
        kp_txt = shorten(kp, kp_budget) if kp else ""

        parts = [head_line]
        if topic_txt:
            parts.append(f"  主线: {topic_txt}")
        if kp_txt:
            parts.append(f"  结论: {kp_txt}")
        if rec_line:
            parts.append(rec_line)
        return "\n".join(parts)

    blocks = [render_block(cid, item, missed_turns, per_budget, title_limit, with_turns=True) for cid, item, missed_turns in peers]
    msg = f"{header}\n" + "\n".join(blocks) + f"\n{footer}"
    if len(msg) > MAX_INJECT_CHARS:
        tight_budget = max(320, budget // n_peers)
        tight_blocks = [render_block(cid, item, missed_turns, tight_budget, 24, with_turns=False) for cid, item, missed_turns in peers]
        msg = f"{header}\n" + "\n".join(tight_blocks) + f"\n{footer}"
    return msg


def is_forked_side_transcript(tpath: Path, payload: dict = None) -> bool:
    """零竞态识别 By the way / 支线会话：
    普通主对话（即使 /compact 后）transcript 首行 step_index 恒为 0；
    所有支线会话均从父会话某一步分叉，首行 step_index 恒 > 0（不依赖 SQLite WAL 落盘时机）。
    """
    try:
        if tpath and tpath.exists():
            with tpath.open("r", encoding="utf-8", errors="ignore") as f:
                for ln in f:
                    if ln.strip():
                        obj = json.loads(ln)
                        return int(obj.get("step_index") or 0) > 0
        elif payload is not None:
            if int(payload.get("initialNumSteps") or 0) > 2:
                return True
    except Exception:
        pass
    return False


def parse_seen_entry(raw_val) -> tuple:
    if isinstance(raw_val, dict):
        return int(raw_val.get("rev", 0)), int(raw_val.get("turn", 0))
    return int(raw_val or 0), 0


def is_side_or_subagent_conversation(current_cid: str) -> bool:
    if not current_cid or not DB_PATH.exists():
        return False
    conn = None
    try:
        conn = open_db_readonly()
        cur = conn.cursor()
        try:
            cur.execute(
                "SELECT parent_id FROM conversation_parents WHERE conversation_id = ?",
                (current_cid,),
            )
            if cur.fetchone():
                return True
        except sqlite3.OperationalError:
            pass
        cur.execute(
            "SELECT nesting_depth, parent_conversation_id FROM conversation_summaries WHERE conversation_id = ?",
            (current_cid,),
        )
        row = cur.fetchone()
        if row and ((row[0] or 0) > 0 or bool(row[1])):
            return True
        return False
    except Exception:
        return False
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def inspect_transcript_context(tpath: Path) -> tuple:
    """从 transcript.jsonl 尾部快速解析 (最新有效上下文 token 数, 最新 USER_INPUT step_index)。
    若最新节点之前刚出现 CHECKPOINT（压缩检查点）且尚无新的 PLANNER_RESPONSE，返回上下文为 0 避免误报。
    """
    if not tpath.exists() or not tpath.is_file():
        return 0, -1
    compact_tp = tpath.parent / "transcript.jsonl"
    if tpath.name == "transcript_full.jsonl" and compact_tp.exists():
        tpath = compact_tp
    try:
        size = tpath.stat().st_size
        if size <= 524288:
            lines = tpath.read_text(encoding="utf-8", errors="ignore").splitlines()
        else:
            with tpath.open("rb") as f:
                f.seek(max(0, size - 524288))
                raw = f.read().decode("utf-8", errors="ignore")
            lines = raw.splitlines()
            if len(lines) > 1:
                lines = lines[1:]
    except OSError:
        return 0, -1

    latest_ctx = -1
    latest_user_step_idx = -1
    saw_checkpoint_before_planner = False

    for line in reversed(lines):
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if not isinstance(obj, dict):
            continue
        stype = str(obj.get("type") or "")
        if latest_user_step_idx < 0 and stype == "USER_INPUT":
            idx_val = obj.get("step_index")
            if isinstance(idx_val, int):
                latest_user_step_idx = idx_val
        if latest_ctx < 0 and not saw_checkpoint_before_planner:
            if stype == "CHECKPOINT":
                saw_checkpoint_before_planner = True
                latest_ctx = 0
            elif stype == "PLANNER_RESPONSE":
                in_tok = int(obj.get("input_tokens") or 0)
                cache_tok = int(obj.get("cache_read_tokens") or 0)
                total = in_tok + cache_tok
                if total > 0:
                    latest_ctx = total
        if latest_user_step_idx >= 0 and (latest_ctx >= 0 or saw_checkpoint_before_planner):
            break

    return max(0, latest_ctx), latest_user_step_idx


def build_ctx_remind_message(payload: dict, current_cid: str, tpath: Path) -> str:
    """超过设定上下文阈值（默认 256K）时，按“用户每发一句话提醒一次、同轮多工具不刷屏”策略生成末尾提醒。"""
    cfg = load_config()
    try:
        threshold = int(cfg.get("ctx_remind_threshold", CTX_REMIND_THRESHOLD))
    except (TypeError, ValueError):
        threshold = CTX_REMIND_THRESHOLD
    if threshold <= 0:
        return ""

    last_user_input = str(payload.get("lastUserInput") or "").lstrip()
    if last_user_input.startswith("/compact"):
        return ""

    latest_ctx, latest_user_step_idx = inspect_transcript_context(tpath)
    if latest_ctx < threshold:
        return ""

    if latest_user_step_idx >= 0:
        turn_key = f"u:{latest_user_step_idx}"
    else:
        digest = hashlib.md5(last_user_input.encode("utf-8", errors="ignore")).hexdigest()[:8]
        turn_key = f"i:{payload.get('initialNumSteps', -1)}:{digest}"

    state_root = get_state_root()
    state_path = state_root / "ctx_remind_state.json"
    with file_lock(state_root / "ctx_remind.lock"):
        state = read_json(state_path, {})
        prev = state.get(current_cid)
        if isinstance(prev, dict) and prev.get("last_turn_key") == turn_key:
            return ""
        state[current_cid] = {
            "last_turn_key": turn_key,
            "ctx": latest_ctx,
            "ts": time.time(),
        }
        if len(state) > 200:
            ranked = sorted(
                state.items(),
                key=lambda kv: float(kv[1].get("ts", 0.0)) if isinstance(kv[1], dict) else 0.0,
                reverse=True,
            )
            state = dict(ranked[:200])
        write_json_atomic(state_path, state)

    ctx_k = latest_ctx / 1000.0
    thr_k = threshold // 1000
    return (
        f"[上下文水位提醒] 当前会话上下文已达 {ctx_k:.1f}K（超过 {thr_k}K 阈值）。"
        f"请在本轮最终回复的最末尾，单独附上一句简洁提醒，告知用户当前上下文已达 {ctx_k:.1f}K（超过 {thr_k}K），"
        f"建议趁缓存还热时直接发 `/compact` 或 `/compact <下一句需求>` 压缩瘦身。"
    )


def handle_pre_invocation(payload: dict) -> dict:
    real_ws = resolve_workspace(payload)
    current_cid = str(payload.get("conversationId") or "").strip()
    if not current_cid:
        return {}

    raw_tp = str(payload.get("transcriptPath") or "").strip()
    tpath = Path(uri_to_local_path(raw_tp)) if raw_tp else (BRAIN_DIR / current_cid / ".system_generated" / "logs" / "transcript.jsonl")
    if is_forked_side_transcript(tpath, payload):
        return {}

    if is_side_or_subagent_conversation(current_cid):
        return {}

    inject_steps = []

    if real_ws and not is_excluded_workspace(real_ws):
        ws_dir = get_ws_state_dir(real_ws)
        sync_workspace_from_db(ws_dir, real_ws, current_cid)

        digest_path = ws_dir / "digest.json"
        with file_lock(ws_dir / "digest.lock"):
            data = read_json(digest_path, {"conversations": {}, "seen_by": {}})
            convs = data.get("conversations", {})
            is_known_conv = current_cid in data.get("seen_by", {}) or current_cid in data.get("context_seen_by", {})
            seen_map = data.setdefault("seen_by", {}).setdefault(current_cid, {})
            ctx_seen_map = data.setdefault("context_seen_by", {})
            digest_dirty = False

            unseen = []
            for peer_cid, item in convs.items():
                if peer_cid == current_cid:
                    continue
                rev = int(item.get("digest_rev", 1))
                prev_rev, prev_turn = parse_seen_entry(seen_map.get(peer_cid, 0))
                if rev > prev_rev:
                    cur_turn = int(item.get("turn_count") or 0)
                    if prev_rev == 0:
                        missed_turns = 0
                    elif prev_turn > 0 and cur_turn > prev_turn:
                        missed_turns = cur_turn - prev_turn
                    else:
                        missed_turns = 1
                    unseen.append((peer_cid, item, missed_turns))

            if unseen:
                unseen.sort(key=lambda kv: float(kv[1].get("updated_ts", 0.0)), reverse=True)
                selected = unseen[:MAX_PEERS_INJECT]
                for peer_cid, item, _ in unseen:
                    seen_map[peer_cid] = {
                        "rev": int(item.get("digest_rev", 1)),
                        "turn": int(item.get("turn_count") or 0),
                    }
                digest_dirty = True
                peer_msg = build_peer_inject_message(selected)
                if peer_msg:
                    inject_steps.append({"systemMessage": {"systemMessage": peer_msg}})

            # 检测项目统一共识文件（.agents/rules/project-context.md）是否刚被隔壁会话更新
            ctx_file = Path(real_ws) / ".agents" / "rules" / "project-context.md"
            if ctx_file.exists() and ctx_file.is_file():
                try:
                    cur_ctx_ns = int(ctx_file.stat().st_mtime_ns)
                    prev_ctx_ns = int(ctx_seen_map.get(current_cid, 0) or 0)
                    if cur_ctx_ns > prev_ctx_ns:
                        ctx_seen_map[current_cid] = cur_ctx_ns
                        digest_dirty = True
                        # 仅提醒已开着的老会话；全新会话会自动加载规则，自己刚改的也不自提醒
                        is_brand_new = (not is_known_conv) and int(payload.get("initialNumSteps") or 0) <= 2
                        fps = read_json(ws_dir / "fingerprints.json", {})
                        fp_entry = fps.get(norm_path_key(str(ctx_file))) or {}
                        edited_by_self = str(fp_entry.get("by_cid") or "") == current_cid
                        if not is_brand_new and not edited_by_self:
                            upd_str = datetime.fromtimestamp(cur_ctx_ns / 1e9).strftime("%m-%d %H:%M")
                            ctx_notice = (
                                f"[项目共识已更新] 隔壁会话刚更新了项目统一规则 "
                                f".agents/rules/project-context.md（{upd_str}）。"
                                f"若本轮任务涉及最新口径、多窗口分工或在线表写权限，请先用 read_file 对齐最新内容。"
                            )
                            inject_steps.append({"systemMessage": {"systemMessage": ctx_notice}})
                except OSError:
                    pass

            if digest_dirty:
                write_json_atomic(digest_path, data)

    ctx_msg = build_ctx_remind_message(payload, current_cid, tpath)
    if ctx_msg:
        inject_steps.append({"systemMessage": {"systemMessage": ctx_msg}})

    return {"injectSteps": inject_steps} if inject_steps else {}


def scan_workspace_doc_targets(real_ws: str, cmd: str) -> list:
    targets = []
    cmd_cmp = cmd.replace("\\", "/").lower() if IS_WIN else cmd
    ws_trimmed = real_ws.rstrip("/\\")
    base_depth = ws_trimmed.count(os.sep)
    for root, dirs, files in os.walk(real_ws):
        depth = root.rstrip("/\\").count(os.sep) - base_depth
        dirs[:] = [d for d in dirs if d not in SKIP_SCAN_DIRS and not d.startswith(".")]
        if depth >= 3:
            dirs[:] = []
        for fn in files:
            if fn.startswith(".~") or fn.startswith("~$"):
                continue
            ext = os.path.splitext(fn)[1].lower()
            if ext not in DOC_SCAN_EXTS:
                continue
            abs_p = os.path.realpath(os.path.join(root, fn))
            rel_p = os.path.relpath(abs_p, real_ws)
            if IS_WIN:
                abs_cmp = abs_p.replace("\\", "/").lower()
                rel_cmp = rel_p.replace("\\", "/").lower()
                fn_cmp = fn.lower()
                matched = abs_cmp in cmd_cmp or rel_cmp in cmd_cmp or fn_cmp in cmd_cmp
            else:
                matched = abs_p in cmd_cmp or rel_p in cmd_cmp or fn in cmd_cmp
            if matched:
                targets.append(abs_p)
                if len(targets) >= 10:
                    return targets
    return targets


def extract_referenced_script_texts(cmd: str, cwd: str) -> tuple:
    """扫描命令行引用的本地脚本文件，返回 (是否引用了脚本, 含写入特征的脚本正文列表)。"""
    try:
        tokens = shlex.split(cmd, posix=(not IS_WIN))
    except Exception:
        tokens = re.findall(r'"([^"]+)"|\'([^\']+)\'|(\S+)', cmd)
        tokens = [next(x for x in t if x) for t in tokens]

    found_any = False
    write_texts = []
    seen = set()
    for tok in tokens:
        cleaned = tok.strip().strip("\"'(),;")
        if not cleaned or cleaned.startswith("-"):
            continue
        ext = os.path.splitext(cleaned)[1].lower()
        if ext not in SCRIPT_EXTS:
            continue
        try:
            p = Path(os.path.expanduser(cleaned))
            if not p.is_absolute():
                p = Path(cwd) / p
            rp = os.path.realpath(str(p))
            rp_key = norm_path_key(rp)
        except Exception:
            continue
        if rp_key in seen or not os.path.isfile(rp):
            continue
        seen.add(rp_key)
        found_any = True
        try:
            if os.path.getsize(rp) > 262144:
                continue
            text = Path(rp).read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        if SCRIPT_WRITE_RE.search(text):
            write_texts.append(text)
            if len(write_texts) >= 3:
                break
    return found_any, write_texts


def scan_external_office_paths(search_blob: str, real_ws: str) -> list:
    """从命令行或脚本正文中提取工作区之外、真实存在的 Office 文档绝对路径（仅用于 WPS/Office 锁防撞）。"""
    if not search_blob:
        return []
    office_ext_re = re.compile(
        r"\.(?:pptx|ppt|xlsx|xls|xlsm|docx|doc|wps|et|dps)$", re.IGNORECASE
    )
    win_abs_re = re.compile(r"^[A-Za-z]:[/\\]")

    # 收集引号内片段（支持含空格/中文的路径）以及按空白切分的裸 token
    raw_cands = []
    for m in re.finditer(r'"([^"\r\n]+)"|\'([^\'\r\n]+)\'', search_blob):
        val = (m.group(1) or m.group(2) or "").strip()
        if val:
            raw_cands.append(val)
    for tok in re.split(r"\s+", search_blob):
        cleaned = tok.strip().strip("\"'(),;[]")
        if cleaned:
            raw_cands.append(cleaned)

    def _normalize_abs(raw_s: str) -> str:
        s = raw_s.strip()
        if s.lower().startswith("file://"):
            s = uri_to_local_path(s)
        if IS_WIN and "\\\\" in s:
            s = s.replace("\\\\", "\\")
        if s.startswith("~/") or s.startswith("~\\"):
            s = os.path.expanduser(s)
        return s

    def _is_abs_str(s: str) -> bool:
        return s.startswith("/") or bool(win_abs_re.match(s))

    def _in_ws(rp: str) -> bool:
        if not real_ws:
            return False
        return bool(is_within_workspace(rp, real_ws, real_ws))

    results = []
    seen = set()
    ext_dirs = []
    seen_dirs = set()
    rel_office_names = []

    for item in raw_cands:
        s = _normalize_abs(item)
        if not s:
            continue
        if _is_abs_str(s):
            if office_ext_re.search(s):
                try:
                    rp = os.path.realpath(s)
                except Exception:
                    continue
                bn = os.path.basename(rp)
                if bn.startswith(".~") or bn.startswith("~$"):
                    continue
                if _in_ws(rp):
                    continue
                rk = norm_path_key(rp)
                if rk not in seen and os.path.isfile(rp):
                    seen.add(rk)
                    results.append(rp)
                    if len(results) >= 10:
                        return results
            else:
                try:
                    if os.path.isdir(s):
                        rd = os.path.realpath(s)
                        dk = norm_path_key(rd)
                        if dk not in seen_dirs and not _in_ws(rd):
                            seen_dirs.add(dk)
                            ext_dirs.append(rd)
                except OSError:
                    pass
        elif office_ext_re.search(s) and "/" not in s and "\\" not in s:
            if not (s.startswith(".~") or s.startswith("~$")):
                rel_office_names.append(s)

    # 兜底支持脚本里 DIR + 文件名（如 os.path.join(BASE_DIR, "xxx.pptx")）的拼接写法
    if ext_dirs and rel_office_names and len(results) < 10:
        for d in ext_dirs[:8]:
            for fn in rel_office_names[:16]:
                cand = os.path.join(d, fn)
                try:
                    if os.path.isfile(cand):
                        rp = os.path.realpath(cand)
                        if _in_ws(rp):
                            continue
                        rk = norm_path_key(rp)
                        if rk not in seen:
                            seen.add(rk)
                            results.append(rp)
                            if len(results) >= 10:
                                return results
                except OSError:
                    continue

    return results


def extract_external_office_targets(payload: dict, real_ws: str) -> list:
    """提取工作区之外、可能被本次写入触碰的真实 Office 文档绝对路径。"""
    tc = payload.get("toolCall") or {}
    tname = str(tc.get("name") or "")
    args = tc.get("args") or {}
    cwd = uri_to_local_path(str(payload.get("cwd") or "")) or real_ws

    if tname in EDIT_TOOL_NAMES:
        raw_p = str(args.get("Path") or args.get("TargetFile") or args.get("path") or "").strip()
        if not raw_p:
            return []
        if real_ws and is_within_workspace(raw_p, real_ws, cwd):
            return []
        try:
            p = Path(os.path.expanduser(raw_p))
            if not p.is_absolute() and cwd:
                p = Path(cwd) / p
            if p.suffix.lower() in OFFICE_EXTS and p.is_file():
                rp = os.path.realpath(str(p))
                if not (os.path.basename(rp).startswith(".~") or os.path.basename(rp).startswith("~$")):
                    return [rp]
        except Exception:
            return []
        return []

    if tname == "run_command":
        cmd = str(args.get("CommandLine") or args.get("command") or "")
        if not cmd or not CMD_WRITE_RE.search(cmd):
            return []
        found_script, write_texts = extract_referenced_script_texts(cmd, cwd)
        if found_script and not write_texts and not INLINE_OR_DIRECT_WRITE_RE.search(cmd):
            return []
        search_blob = "\n".join([cmd] + write_texts) if write_texts else cmd
        return scan_external_office_paths(search_blob, real_ws)

    return []


def extract_target_files(payload: dict, real_ws: str) -> list:
    tc = payload.get("toolCall") or {}
    tname = str(tc.get("name") or "")
    args = tc.get("args") or {}
    cwd = uri_to_local_path(str(payload.get("cwd") or "")) or real_ws

    if tname in EDIT_TOOL_NAMES:
        raw_p = str(args.get("Path") or args.get("TargetFile") or args.get("path") or "").strip()
        rp = is_within_workspace(raw_p, real_ws, cwd)
        return [rp] if rp else []

    if tname == "run_command":
        cmd = str(args.get("CommandLine") or args.get("command") or "")
        if not cmd or not CMD_WRITE_RE.search(cmd):
            return []
        found_script, write_texts = extract_referenced_script_texts(cmd, cwd)
        if found_script and not write_texts and not INLINE_OR_DIRECT_WRITE_RE.search(cmd):
            return []
        search_blob = "\n".join([cmd] + write_texts) if write_texts else cmd
        return scan_workspace_doc_targets(real_ws, search_blob)

    return []


def get_boot_time() -> float:
    if IS_WIN:
        try:
            kernel32 = ctypes.windll.kernel32
            kernel32.GetTickCount64.restype = ctypes.c_uint64
            uptime_ms = kernel32.GetTickCount64()
            return time.time() - (uptime_ms / 1000.0)
        except Exception:
            return 0.0
    try:
        res = subprocess.run(
            ["/usr/sbin/sysctl", "-n", "kern.boottime"],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        m = re.search(r"sec\s*=\s*(\d+)", res.stdout or "")
        if m:
            return float(m.group(1))
    except Exception:
        pass
    return 0.0


def is_windows_file_in_use(target_path: Path) -> bool:
    """Windows 原生文件占用探测：尝试独占读打开，触发共享/锁冲突即视为被占用。"""
    if not IS_WIN or not target_path.exists() or not target_path.is_file():
        return False
    try:
        kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        GENERIC_READ = 0x80000000
        OPEN_EXISTING = 3
        FILE_ATTRIBUTE_NORMAL = 0x80
        INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
        kernel32.CreateFileW.restype = ctypes.c_void_p
        kernel32.CreateFileW.argtypes = [
            ctypes.c_wchar_p,
            ctypes.c_uint32,
            ctypes.c_uint32,
            ctypes.c_void_p,
            ctypes.c_uint32,
            ctypes.c_uint32,
            ctypes.c_void_p,
        ]
        handle = kernel32.CreateFileW(
            str(target_path),
            GENERIC_READ,
            0,  # dwShareMode=0 拒绝一切外部已打开共享句柄
            None,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL,
            None,
        )
        if handle == INVALID_HANDLE_VALUE or handle is None:
            err = ctypes.get_last_error()
            return err in (32, 33)  # ERROR_SHARING_VIOLATION / ERROR_LOCK_VIOLATION
        kernel32.CloseHandle(ctypes.c_void_p(handle))
    except Exception:
        pass
    return False


def has_active_office_gui() -> bool:
    if IS_WIN:
        try:
            flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
            res = subprocess.run(
                ["tasklist", "/FO", "CSV", "/NH"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="ignore",
                timeout=2.0,
                creationflags=flags,
                check=False,
            )
            for line in (res.stdout or "").splitlines():
                line = line.strip()
                if not line:
                    continue
                img = line.split('","', 1)[0].strip('"').lower()
                if not img or img in HELPER_PROCESS_NAMES:
                    continue
                if img in ACTIVE_OFFICE_PROCESSES:
                    return True
        except Exception:
            pass
        return False

    try:
        res = subprocess.run(
            ["/bin/ps", "-eo", "comm"],
            capture_output=True,
            text=True,
            timeout=1.5,
            check=False,
        )
        for line in (res.stdout or "").splitlines():
            comm = os.path.basename(line.strip()).lower()
            if not comm or any(h in comm for h in HELPER_PROCESS_NAMES):
                continue
            if any(app in comm for app in ACTIVE_OFFICE_PROCESSES):
                return True
    except Exception:
        pass
    return False


def find_active_office_lock(target_path: Path) -> bool:
    ext = target_path.suffix.lower()
    if ext not in OFFICE_EXTS:
        return False
    if IS_WIN and is_windows_file_in_use(target_path):
        return True
    name = target_path.name
    candidates = [
        target_path.parent / f".~{name}",
        target_path.parent / f"~${name}",
        target_path.parent / f".~lock.{name}#",
    ]
    if len(name) > 2:
        candidates.append(target_path.parent / f"~${name[2:]}")

    fresh_locks = []
    boot_ts = get_boot_time()
    for cand in candidates:
        try:
            if cand.exists():
                mtime = cand.stat().st_mtime
                if boot_ts <= 0 or mtime >= boot_ts:
                    fresh_locks.append(cand)
        except OSError:
            pass

    if not fresh_locks:
        return False
    return has_active_office_gui()


def file_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def save_undo_backup(ws_dir: Path, target_path: Path, real_ws: str, tag: str = "auto") -> str:
    if not target_path.exists() or not target_path.is_file():
        return ""
    undo_dir = ws_dir / "undo"
    _ensure_dir_private(undo_dir)
    sha = file_sha256(target_path)
    abs_p = os.path.realpath(str(target_path))
    abs_key = norm_path_key(abs_p)
    rel_p = os.path.relpath(abs_p, real_ws)

    with file_lock(ws_dir / "undo.lock"):
        idx_path = undo_dir / "index.json"
        items = read_json(idx_path, [])
        same_file = [x for x in items if norm_path_key(str(x.get("abs_path", ""))) == abs_key]
        if same_file and same_file[-1].get("sha256") == sha:
            return str(same_file[-1].get("id") or "")

        ts_str = datetime.now().strftime("%Y%m%d_%H%M%S")
        safe_name = re.sub(r"[^\w.\u4e00-\u9fff-]", "_", target_path.name)[:60]
        bid = f"{tag}_{ts_str}_{sha[:8]}_{safe_name}"
        bpath = undo_dir / bid
        shutil.copy2(str(target_path), str(bpath))
        size = bpath.stat().st_size

        items.append(
            {
                "id": bid,
                "abs_path": abs_p,
                "rel_path": rel_p,
                "sha256": sha,
                "size": size,
                "tag": tag,
                "created_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
            }
        )

        per_file_ids = [x for x in items if norm_path_key(str(x.get("abs_path", ""))) == abs_key]
        if len(per_file_ids) > MAX_UNDO_PER_FILE:
            drop_set = {x["id"] for x in per_file_ids[: len(per_file_ids) - MAX_UNDO_PER_FILE]}
            kept = []
            for x in items:
                if x["id"] in drop_set:
                    try:
                        (undo_dir / x["id"]).unlink(missing_ok=True)
                    except OSError:
                        pass
                else:
                    kept.append(x)
            items = kept

        total_size = sum(int(x.get("size", 0)) for x in items)
        while total_size > MAX_UNDO_WS_BYTES and len(items) > 1:
            oldest = items.pop(0)
            total_size -= int(oldest.get("size", 0))
            try:
                (undo_dir / oldest["id"]).unlink(missing_ok=True)
            except OSError:
                pass

        write_json_atomic(idx_path, items)
        return bid


def get_conv_title(ws_dir: Path, cid: str) -> str:
    data = read_json(ws_dir / "digest.json", {"conversations": {}, "seen_by": {}})
    info = data.get("conversations", {}).get(cid)
    if info and info.get("title"):
        return str(info["title"])
    return cid[:8]


def handle_pre_tool_use(payload: dict) -> dict:
    real_ws = resolve_workspace(payload)
    save_hotkey = "Ctrl+S" if IS_WIN else "Cmd+S"

    # 先拦截工作区外正被 WPS/Office 占用的文档（如跨目录脚本修改外部 PPT/Excel）
    for ext_p in extract_external_office_targets(payload, real_ws or ""):
        tp = Path(ext_p)
        if find_active_office_lock(tp):
            return {
                "decision": "deny",
                "reason": f"检测到《{tp.name}》正被 WPS/Office 打开，请先提醒用户切回软件按 {save_hotkey} 保存并关闭该窗口，关闭后再继续修改。",
            }

    if not real_ws:
        return {"decision": "allow"}
    targets = extract_target_files(payload, real_ws)
    if not targets:
        return {"decision": "allow"}

    current_cid = str(payload.get("conversationId") or "unknown").strip()
    tc = payload.get("toolCall") or {}
    tname = str(tc.get("name") or "")
    args = tc.get("args") or {}
    ws_dir = get_ws_state_dir(real_ws)
    now = time.time()

    with file_lock(ws_dir / "locks.lock"):
        locks = read_json(ws_dir / "locks.json", {})
        locks = {k: v for k, v in locks.items() if float(v.get("expires_at", 0.0)) > now}

        for abs_p in targets:
            lock_key = norm_path_key(abs_p)
            holder = locks.get(lock_key) or locks.get(abs_p)
            if holder and holder.get("cid") != current_cid:
                peer_title = holder.get("title") or str(holder.get("cid", ""))[:8]
                write_json_atomic(ws_dir / "locks.json", locks)
                return {
                    "decision": "deny",
                    "reason": f"文件《{os.path.basename(abs_p)}》当前正被同项目另一个对话（{peer_title}）修改中，为防互相覆盖已暂停写入。请稍候再试或提醒用户确认。",
                }

        for abs_p in targets:
            tp = Path(abs_p)
            if find_active_office_lock(tp):
                write_json_atomic(ws_dir / "locks.json", locks)
                return {
                    "decision": "deny",
                    "reason": f"检测到《{tp.name}》正被 WPS/Office 打开，请先提醒用户切回软件按 {save_hotkey} 保存并关闭该窗口，关闭后再继续修改。",
                }

            if tp.exists() and tp.is_file():
                cur_sha = file_sha256(tp)
                fp_key = norm_path_key(abs_p)
                with file_lock(ws_dir / "fp.lock"):
                    fps = read_json(ws_dir / "fingerprints.json", {})
                prev_fp = fps.get(fp_key) or fps.get(abs_p)
                if prev_fp and prev_fp.get("sha256") and prev_fp["sha256"] != cur_sha:
                    save_undo_backup(ws_dir, tp, real_ws, tag="manual")
                    if tname == "write_file" and bool(args.get("Overwrite")):
                        write_json_atomic(ws_dir / "locks.json", locks)
                        return {
                            "decision": "deny",
                            "reason": f"检测到《{tp.name}》刚刚被用户手动改过（或被隔壁对话更新过），已自动备份当前版本。请先用 read_file 读取最新内容，再基于最新版增量修改，不要直接整文件覆盖。",
                        }
                save_undo_backup(ws_dir, tp, real_ws, tag="auto")

        my_title = get_conv_title(ws_dir, current_cid)
        for abs_p in targets:
            lock_key = norm_path_key(abs_p)
            locks[lock_key] = {
                "cid": current_cid,
                "title": my_title,
                "acquired_at": now,
                "expires_at": now + LOCK_TTL_SECONDS,
            }
        write_json_atomic(ws_dir / "locks.json", locks)

    return {"decision": "allow"}


def handle_post_tool_use(payload: dict) -> dict:
    real_ws = resolve_workspace(payload)
    if not real_ws:
        return {}
    current_cid = str(payload.get("conversationId") or "unknown").strip()
    targets = extract_target_files(payload, real_ws)
    if not targets:
        return {}

    ws_dir = get_ws_state_dir(real_ws)
    target_keys = {norm_path_key(t) for t in targets} | set(targets)
    with file_lock(ws_dir / "locks.lock"):
        locks = read_json(ws_dir / "locks.json", {})
        new_locks = {
            k: v
            for k, v in locks.items()
            if not (v.get("cid") == current_cid and (k in target_keys or norm_path_key(k) in target_keys))
        }
        write_json_atomic(ws_dir / "locks.json", new_locks)

    with file_lock(ws_dir / "fp.lock"):
        fps = read_json(ws_dir / "fingerprints.json", {})
        now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        for abs_p in targets:
            tp = Path(abs_p)
            if tp.exists() and tp.is_file():
                try:
                    st = tp.stat()
                    fps[norm_path_key(abs_p)] = {
                        "sha256": file_sha256(tp),
                        "mtime_ns": st.st_mtime_ns,
                        "size": st.st_size,
                        "by_cid": current_cid,
                        "updated_at": now_str,
                    }
                except OSError:
                    pass
        write_json_atomic(ws_dir / "fingerprints.json", fps)

    return {}


def handle_stop(payload: dict) -> dict:
    real_ws = resolve_workspace(payload)
    current_cid = str(payload.get("conversationId") or "").strip()
    if real_ws and current_cid:
        ws_dir = get_ws_state_dir(real_ws)
        with file_lock(ws_dir / "locks.lock"):
            locks = read_json(ws_dir / "locks.json", {})
            new_locks = {k: v for k, v in locks.items() if v.get("cid") != current_cid}
            if len(new_locks) != len(locks):
                write_json_atomic(ws_dir / "locks.json", new_locks)

        if not is_excluded_workspace(real_ws):
            raw_tp = str(payload.get("transcriptPath") or "").strip()
            tpath = Path(uri_to_local_path(raw_tp)) if raw_tp else (BRAIN_DIR / current_cid / ".system_generated" / "logs" / "transcript.jsonl")
            compact_tp = tpath.parent / "transcript.jsonl"
            if tpath.name == "transcript_full.jsonl" and compact_tp.exists():
                tpath = compact_tp
            if not is_forked_side_transcript(tpath, payload):
                rows, is_sub = query_workspace_conversations(real_ws, current_cid)
                if not is_sub and tpath.exists():
                    db_title = ""
                    for r_cid, r_title, _ in rows:
                        if r_cid == current_cid and r_title:
                            db_title = r_title
                            break
                    summary = extract_transcript_summary(tpath, db_title, real_ws)
                    with file_lock(ws_dir / "digest.lock"):
                        data = read_json(ws_dir / "digest.json", {"conversations": {}, "seen_by": {}})
                        convs = data.setdefault("conversations", {})
                        prev = convs.get(current_cid)
                        if prev and prev.get("title") and not db_title and summary["title"] == "未命名对话":
                            summary["title"] = prev["title"]
                        rev = int(prev.get("digest_rev", 0)) if prev else 0
                        if not prev or summary_signature(summary) != summary_signature(prev):
                            rev += 1
                        summary["digest_rev"] = max(1, rev)
                        convs[current_cid] = summary
                        write_json_atomic(ws_dir / "digest.json", data)

    return {"decision": "allow"}


def run_hook() -> int:
    event = ""
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw) if raw and raw.strip() else {}
        if not isinstance(payload, dict):
            payload = {}
        event = str(payload.get("hookEventName") or "")

        if event == "PreInvocation":
            out = handle_pre_invocation(payload)
        elif event == "PreToolUse":
            out = handle_pre_tool_use(payload)
        elif event == "PostToolUse":
            out = handle_post_tool_use(payload)
        elif event == "Stop":
            out = handle_stop(payload)
        else:
            out = {}
        print(json.dumps(out, ensure_ascii=False), flush=True)
    except Exception:
        if event in ("PreToolUse", "Stop"):
            print(json.dumps({"decision": "allow"}), flush=True)
        else:
            print("{}", flush=True)
    return 0


def cmd_status(real_ws: str) -> int:
    ws_dir = get_ws_state_dir(real_ws)
    sync_workspace_from_db(ws_dir, real_ws, "")
    digest = read_json(ws_dir / "digest.json", {"conversations": {}, "seen_by": {}})
    locks = read_json(ws_dir / "locks.json", {})
    undo_items = read_json(ws_dir / "undo" / "index.json", [])
    now = time.time()
    active_locks = {k: v for k, v in locks.items() if float(v.get("expires_at", 0.0)) > now}

    print(f"工作区: {real_ws}")
    print(f"状态目录: {ws_dir}")
    print(f"已收录主对话: {len(digest.get('conversations', {}))} 个")
    for cid, info in sorted(
        digest.get("conversations", {}).items(),
        key=lambda kv: float(kv[1].get("updated_ts", 0.0)),
        reverse=True,
    ):
        print(f"  - [{info.get('updated_at', '')}] {info.get('title', cid[:8])} (id={cid[:8]}): {info.get('last_reply') or info.get('last_user')}")
    print(f"当前活跃文件锁: {len(active_locks)} 个")
    for k, v in active_locks.items():
        print(f"  - {os.path.basename(k)} -> {v.get('title')} ({v.get('cid', '')[:8]})")
    print(f"可用后悔药备份: {len(undo_items)} 份")
    return 0


def cmd_overview(real_ws: str) -> int:
    """面向多会话协同（开工拆线 / 半路拉齐 / 全盘进度汇总 / 目录体检）的只读全盘快照。"""
    ws_path = Path(real_ws)
    ws_dir = get_ws_state_dir(real_ws)
    sync_workspace_from_db(ws_dir, real_ws, "")
    digest = read_json(ws_dir / "digest.json", {"conversations": {}, "seen_by": {}})
    locks = read_json(ws_dir / "locks.json", {})
    now = time.time()
    active_locks = {k: v for k, v in locks.items() if float(v.get("expires_at", 0.0)) > now}

    ctx_file = ws_path / ".agents" / "rules" / "project-context.md"
    readme_file = ws_path / "项目说明.md"

    print(f"=== 项目协同全盘扫描 ===")
    print(f"工作区: {real_ws}")
    if ctx_file.exists():
        st = ctx_file.stat()
        print(f"项目共识规则 (.agents/rules/project-context.md): 已存在（更新于 {datetime.fromtimestamp(st.st_mtime).strftime('%Y-%m-%d %H:%M')}，{st.st_size} bytes）")
    else:
        print("项目共识规则 (.agents/rules/project-context.md): 尚未建立")
    if readme_file.exists():
        st = readme_file.stat()
        print(f"项目全景手册 (项目说明.md): 已存在（更新于 {datetime.fromtimestamp(st.st_mtime).strftime('%Y-%m-%d %H:%M')}，{st.st_size} bytes）")
    else:
        print("项目全景手册 (项目说明.md): 无")
    print(f"活跃文件锁: {len(active_locks)} 个")
    for k, v in active_locks.items():
        print(f"  - {os.path.basename(k)} -> {v.get('title')} ({v.get('cid', '')[:8]})")

    convs = sorted(
        digest.get("conversations", {}).items(),
        key=lambda kv: float(kv[1].get("updated_ts", 0.0)),
        reverse=True,
    )
    print(f"\n=== 已有主会话（共 {len(convs)} 个，按最近活跃排序） ===")
    if not convs:
        print("  （暂无已收录的历史主会话）")
    for idx, (cid, info) in enumerate(convs, 1):
        title = info.get("title") or cid[:8]
        updated = info.get("updated_at") or ""
        turns = int(info.get("turn_count") or 0)
        files = info.get("files_touched") or []
        topics = info.get("topics") or info.get("last_user") or ""
        kp = info.get("key_points") or info.get("last_reply") or ""
        tpath = info.get("transcript_path") or ""
        print(f"{idx}. 《{title}》 [{updated}｜共{turns}轮｜id={cid[:8]}]")
        if files:
            print(f"   改动文件: {', '.join(files[:8])}")
        if topics:
            print(f"   主线: {shorten(topics, 240)}")
        if kp:
            print(f"   最新结论: {shorten(kp, 260)}")
        if tpath:
            print(f"   记录: {tpath}")

    print(f"\n=== 根目录结构体检（仅顶层可见项） ===")
    dirs = []
    files_top = []
    hidden_misc = []
    if ws_path.exists() and ws_path.is_dir():
        for item in sorted(ws_path.iterdir(), key=lambda p: (not p.is_dir(), p.name)):
            name = item.name
            if name in (".DS_Store", "Thumbs.db", "desktop.ini"):
                continue
            try:
                st = item.stat()
                mstr = datetime.fromtimestamp(st.st_mtime).strftime("%Y-%m-%d %H:%M")
                sz = st.st_size
            except OSError:
                mstr = "?"
                sz = 0
            if name.startswith("."):
                hidden_misc.append(f"{name}{'/' if item.is_dir() else ''} ({mstr})")
            elif item.is_dir():
                try:
                    cnt = sum(1 for x in item.iterdir() if x.name not in (".DS_Store", "Thumbs.db"))
                except OSError:
                    cnt = -1
                dirs.append(f"  [目录] {name}/ （{cnt} 项｜更新 {mstr}）")
            else:
                kb = sz / 1024.0
                sz_str = f"{kb / 1024.0:.1f} MB" if kb >= 1024 else f"{kb:.0f} KB"
                files_top.append(f"  [文件] {name} （{sz_str}｜更新 {mstr}）")
    print(f"子目录 ({len(dirs)} 个):")
    for line in dirs:
        print(line)
    print(f"根目录散落文件 ({len(files_top)} 个):")
    for line in files_top:
        print(line)
    if hidden_misc:
        print(f"隐藏项: {', '.join(hidden_misc)}")
    return 0


def cmd_undo_list(real_ws: str, file_filter: str = "") -> int:
    ws_dir = get_ws_state_dir(real_ws)
    items = read_json(ws_dir / "undo" / "index.json", [])
    if file_filter:
        ff = file_filter.lower() if IS_WIN else file_filter
        items = [
            x
            for x in items
            if ff in (str(x.get("rel_path", "")).lower() if IS_WIN else str(x.get("rel_path", "")))
        ]
    if not items:
        print("暂无可恢复的自动备份。")
        return 0
    for x in reversed(items[-20:]):
        print(f"{x.get('id')} | {x.get('created_at')} | {x.get('rel_path')} | {x.get('tag')} | {x.get('size')} bytes")
    return 0


def cmd_restore(real_ws: str, backup_id: str) -> int:
    ws_dir = get_ws_state_dir(real_ws)
    idx_path = ws_dir / "undo" / "index.json"
    items = read_json(idx_path, [])
    match = None
    for x in reversed(items):
        if x.get("id") == backup_id or backup_id in str(x.get("id", "")):
            match = x
            break
    if not match:
        print(f"未找到备份: {backup_id}", file=sys.stderr)
        return 1
    bpath = ws_dir / "undo" / match["id"]
    if not bpath.exists():
        print(f"备份文件缺失: {bpath}", file=sys.stderr)
        return 1
    target = Path(match["abs_path"])
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        save_undo_backup(ws_dir, target, real_ws, tag="pre_restore")
    shutil.copy2(str(bpath), str(target))
    with file_lock(ws_dir / "fp.lock"):
        fps = read_json(ws_dir / "fingerprints.json", {})
        st = target.stat()
        fps[norm_path_key(str(target))] = {
            "sha256": file_sha256(target),
            "mtime_ns": st.st_mtime_ns,
            "size": st.st_size,
            "by_cid": "restore",
            "updated_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        }
        write_json_atomic(ws_dir / "fingerprints.json", fps)
    print(f"已恢复: {match.get('rel_path')} <- {match.get('id')}")
    return 0


def cmd_milestone(real_ws: str, name: str, files: list) -> int:
    safe_label = re.sub(r"[/\\:*?\"<>|]", "_", name.strip()) or "里程碑"
    stamp = datetime.now().strftime("%Y-%m-%d_%H%M")
    dest_root = Path(real_ws) / "99-历史封版" / f"{stamp}_{safe_label}"
    dest_root.mkdir(parents=True, exist_ok=True)
    copied = 0
    if files:
        for f in files:
            rp = is_within_workspace(f, real_ws, real_ws)
            if rp and os.path.exists(rp):
                rel = os.path.relpath(rp, real_ws)
                dst = dest_root / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                if os.path.isdir(rp):
                    shutil.copytree(rp, str(dst), dirs_exist_ok=True)
                else:
                    shutil.copy2(rp, str(dst))
                copied += 1
    else:
        for item in Path(real_ws).iterdir():
            if item.name.startswith(".") or item.name in SKIP_SCAN_DIRS or item.name in ("AI后台", "_AI工作台"):
                continue
            dst = dest_root / item.name
            if item.is_dir():
                shutil.copytree(str(item), str(dst), dirs_exist_ok=True)
            else:
                shutil.copy2(str(item), str(dst))
            copied += 1
    print(f"已封版至: {dest_root}（共 {copied} 项）")
    return 0


def cmd_clear_locks(real_ws: str) -> int:
    ws_dir = get_ws_state_dir(real_ws)
    with file_lock(ws_dir / "locks.lock"):
        write_json_atomic(ws_dir / "locks.json", {})
    print("已清空当前工作区全部活跃锁。")
    return 0


def cmd_clean_undo(real_ws: str) -> int:
    ws_dir = get_ws_state_dir(real_ws)
    undo_dir = ws_dir / "undo"
    if not undo_dir.exists():
        print("当前项目没有可清理的自动后悔药备份。")
        return 0
    removed = 0
    freed = 0
    with file_lock(ws_dir / "undo.lock"):
        for item in undo_dir.iterdir():
            if item.name == "index.json":
                continue
            try:
                if item.is_file():
                    freed += item.stat().st_size
                    item.unlink(missing_ok=True)
                    removed += 1
            except OSError:
                pass
        write_json_atomic(undo_dir / "index.json", [])
    mb = freed / (1024 * 1024)
    print(f"已清空当前项目自动后悔药（共清理 {removed} 份，释放 {mb:.2f} MB）。")
    return 0


def cmd_mute(real_ws: str, recursive: bool = False) -> int:
    cfg_path = get_config_path()
    ws_key = norm_path_key(real_ws)
    with file_lock(get_state_root() / "config.lock"):
        cfg = load_config()
        key = "muted_recursive_dirs" if recursive else "muted_dirs"
        other_key = "muted_dirs" if recursive else "muted_recursive_dirs"
        cfg[other_key] = [p for p in cfg[other_key] if norm_path_key(str(p)) != ws_key]
        existing = {norm_path_key(str(p)) for p in cfg[key]}
        if ws_key not in existing:
            cfg[key].append(real_ws)
        write_json_atomic(cfg_path, cfg)
    scope = "及其全部子目录" if recursive else "本体（不影响其下子项目目录）"
    print(f"已跳过跨对话同步: {real_ws}（范围：{scope}）")
    return 0


def cmd_unmute(real_ws: str) -> int:
    cfg_path = get_config_path()
    ws_key = norm_path_key(real_ws)
    with file_lock(get_state_root() / "config.lock"):
        cfg = load_config()
        cfg["muted_dirs"] = [p for p in cfg["muted_dirs"] if norm_path_key(str(p)) != ws_key]
        cfg["muted_recursive_dirs"] = [
            p for p in cfg["muted_recursive_dirs"] if norm_path_key(str(p)) != ws_key
        ]
        write_json_atomic(cfg_path, cfg)
    print(f"已恢复跨对话同步: {real_ws}")
    return 0


def cmd_list_muted() -> int:
    cfg = load_config()
    print("【内置跳过根目录本体（不影响下级子项目）】")
    for p in sorted(EXCLUDED_ROOTS):
        print(f"  - {p}")
    print("【自定义跳过目录本体（不影响下级子项目）】")
    for p in cfg.get("muted_dirs", []):
        print(f"  - {p}")
    if not cfg.get("muted_dirs"):
        print("  （无）")
    print("【自定义整树跳过目录（含子目录）】")
    for p in cfg.get("muted_recursive_dirs", []):
        print(f"  - {p}")
    if not cfg.get("muted_recursive_dirs"):
        print("  （无）")
    return 0


def main() -> int:
    configure_stdio_utf8()
    if len(sys.argv) <= 1:
        return run_hook()

    parser = argparse.ArgumentParser(description="project-sync-hook CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)
    for cname in ("status", "overview", "undo-list", "restore", "clean-undo", "milestone", "clear-locks", "mute", "unmute", "list-muted"):
        p = sub.add_parser(cname)
        if cname != "list-muted":
            p.add_argument("--dir", default=".")
        if cname == "undo-list":
            p.add_argument("--file", default="")
        elif cname == "restore":
            p.add_argument("--id", required=True)
        elif cname == "milestone":
            p.add_argument("--name", required=True)
            p.add_argument("--files", nargs="*", default=[])
        elif cname == "mute":
            p.add_argument("--recursive", action="store_true")

    args = parser.parse_args()
    if args.cmd == "list-muted":
        return cmd_list_muted()
    real_ws = os.path.realpath(uri_to_local_path(args.dir))
    if args.cmd == "status":
        return cmd_status(real_ws)
    if args.cmd == "overview":
        return cmd_overview(real_ws)
    if args.cmd == "undo-list":
        return cmd_undo_list(real_ws, args.file)
    if args.cmd == "restore":
        return cmd_restore(real_ws, args.id)
    if args.cmd == "clean-undo":
        return cmd_clean_undo(real_ws)
    if args.cmd == "milestone":
        return cmd_milestone(real_ws, args.name, args.files)
    if args.cmd == "clear-locks":
        return cmd_clear_locks(real_ws)
    if args.cmd == "mute":
        return cmd_mute(real_ws, args.recursive)
    if args.cmd == "unmute":
        return cmd_unmute(real_ws)
    return 0


if __name__ == "__main__":
    sys.exit(main())
