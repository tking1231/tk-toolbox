#!/usr/bin/env python3
"""
iCloud 单向干净备份引擎
特性：
- 严格单向只读扫描本地目录，绝不反向修改本地源文件
- 静默冷静期（定时默认 180 秒，手动可缩短）：跳过正在写入的活跃文件，防止半截文件上云
- 自动过滤开发/AI/Office 临时垃圾（node_modules, .venv, ~$*, *.tmp 等）
- 元数据比对（大小 + 修改时间，2 秒容差），绝不触发 iCloud 已优化（dataless）云端文件回下
- 防误删后悔药：本地修改或删除的旧版本，自动转存至云端 `_历史归档/YYYY-MM-DD/` 保留 30 天
- 文件锁防并发重入，支持 --dry-run 预演与 macOS 原生完成通知
"""

import argparse
import datetime
import fcntl
import fnmatch
import os
import shutil
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

HOME = Path.home()
CONFIG_FILE = HOME / ".config" / "icloud-backup" / "sources.txt"
STATE_DIR = HOME / ".local" / "state" / "icloud-backup"
LOG_FILE = STATE_DIR / "backup.log"
LOCK_FILE = STATE_DIR / "backup.lock"

ICLOUD_ROOT = HOME / "Library" / "Mobile Documents" / "com~apple~CloudDocs"
_ENV_BACKUP_ROOT = os.environ.get("ICLOUD_BACKUP_ROOT", "").strip()
BACKUP_ROOT = (
    Path(os.path.expanduser(_ENV_BACKUP_ROOT))
    if _ENV_BACKUP_ROOT
    else (ICLOUD_ROOT / "MacBackup")
)
ARCHIVE_RETENTION_DAYS = 30
MTIME_TOLERANCE_SEC = 2.0
SF_DATALESS = 0x40000000
EVICT_MIN_AGE_SEC = 600  # 拷入云盘目录超过 10 分钟后才尝试移除本地下载项，给足后台上传时间

EXCLUDED_DIRS = {
    "node_modules",
    ".venv",
    "venv",
    "__pycache__",
    ".git",
    ".pytest_cache",
    ".mypy_cache",
    ".ruff_cache",
    ".cache",
    ".Spotlight-V100",
    ".Trashes",
    ".fseventsd",
    ".TemporaryItems",
    "~$*",
}

EXCLUDED_FILE_PATTERNS = [
    ".DS_Store",
    ".localized",
    "~$*",
    "*.tmp",
    "*.temp",
    "*.part",
    "*.crdownload",
    "*.download",
    "*.pyc",
    "*.pyo",
    "._*",
    "Thumbs.db",
    "desktop.ini",
]


def norm_rel(path_str: str) -> str:
    """统一为 NFC 规范化路径，避免 macOS NFD/NFC 编码差异导致误判"""
    return unicodedata.normalize("NFC", path_str)


def is_excluded_dir(name: str) -> bool:
    for pat in EXCLUDED_DIRS:
        if fnmatch.fnmatch(name, pat):
            return True
    return False


def is_excluded_file(name: str) -> bool:
    for pat in EXCLUDED_FILE_PATTERNS:
        if fnmatch.fnmatch(name, pat):
            return True
    return False


class Logger:
    def __init__(self, log_path: Path, echo: bool = True):
        self.log_path = log_path
        self.echo = echo
        log_path.parent.mkdir(parents=True, exist_ok=True)

    def log(self, msg: str):
        ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
        line = f"[{ts}] {msg}"
        if self.echo:
            print(line, flush=True)
        with open(self.log_path, "a", encoding="utf-8") as f:
            f.write(line + "\n")

    def trim(self, max_lines: int = 2000):
        try:
            if not self.log_path.exists():
                return
            lines = self.log_path.read_text(encoding="utf-8", errors="replace").splitlines()
            if len(lines) > max_lines:
                self.log_path.write_text("\n".join(lines[-max_lines:]) + "\n", encoding="utf-8")
        except Exception:
            pass


def notify(title: str, subtitle: str, message: str):
    """发送 macOS 原生静默通知（失败不影响主流程）"""
    try:
        esc = lambda s: s.replace("\\", "\\\\").replace('"', '\\"')
        script = f'display notification "{esc(message)}" with title "{esc(title)}" subtitle "{esc(subtitle)}"'
        subprocess.run(["osascript", "-e", script], capture_output=True, timeout=5)
    except Exception:
        pass


def load_sources(config_path: Path) -> list[Path]:
    if not config_path.exists():
        raise FileNotFoundError(f"找不到备份配置文件: {config_path}")
    sources = []
    for raw in config_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        p = Path(os.path.expanduser(line)).resolve()
        sources.append(p)
    return sources


def scan_tree(root: Path, apply_excludes: bool = True, must_be_readable: bool = False) -> dict[str, tuple[Path, os.stat_result]]:
    """只读 lstat 扫描目录，不打开任何文件内容（零触发 iCloud dataless 回下）
    若 must_be_readable=True，遇到任何权限错误（如 macOS TCC 拦截）立即抛出异常，绝不静默当成空目录！
    """
    result: dict[str, tuple[Path, os.stat_result]] = {}
    if not root.exists():
        return result
    if must_be_readable:
        os.listdir(root)

    walk_errors: list[OSError] = []

    def on_walk_error(err: OSError):
        walk_errors.append(err)

    root_str = str(root)
    for cur_dir, dirnames, filenames in os.walk(root_str, followlinks=False, onerror=on_walk_error):
        if apply_excludes:
            dirnames[:] = [d for d in dirnames if not is_excluded_dir(d)]
        for fn in filenames:
            if apply_excludes and is_excluded_file(fn):
                continue
            fp = os.path.join(cur_dir, fn)
            try:
                st = os.lstat(fp)
            except OSError:
                continue
            if os.path.islink(fp) or not os.path.isfile(fp):
                continue
            rel = norm_rel(os.path.relpath(fp, root_str))
            result[rel] = (Path(fp), st)

    if must_be_readable and walk_errors:
        raise PermissionError(f"扫描目录权限受限（共 {len(walk_errors)} 处错误，首个：{walk_errors[0]}）")
    return result


def copy_file_clean(src: Path, dst: Path, src_stat: os.stat_result):
    """干净拷贝单个文件到目标位置并严格对齐 mtime"""
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    os.utime(dst, (src_stat.st_atime, src_stat.st_mtime))


def archive_existing(dst_file: Path, archive_base: Path, rel: str, dry_run: bool) -> Path:
    """将目标端旧版本/已删文件移入 _历史归档/日期/目录名/..."""
    target = archive_base / rel
    if target.exists():
        stamp = datetime.datetime.now().strftime("%H%M%S")
        target = target.with_name(f"{target.stem}_{stamp}{target.suffix}")
    if not dry_run:
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.move(str(dst_file), str(target))
    return target


def remove_empty_dirs(root: Path):
    """清理目标端因删除文件后遗留的空子目录（保留根目录本身）"""
    if not root.exists():
        return
    for cur_dir, _, _ in os.walk(str(root), topdown=False):
        p = Path(cur_dir)
        if p == root:
            continue
        try:
            entries = [e for e in os.listdir(p) if e != ".DS_Store"]
            if not entries:
                ds = p / ".DS_Store"
                if ds.exists():
                    ds.unlink(missing_ok=True)
                p.rmdir()
        except OSError:
            pass


def prune_old_archives(archive_root: Path, retention_days: int, dry_run: bool, logger: Logger) -> int:
    """清理超过 retention_days 天的日期归档目录"""
    if not archive_root.exists():
        return 0
    cutoff = datetime.date.today() - datetime.timedelta(days=retention_days)
    removed = 0
    for child in sorted(archive_root.iterdir()):
        if not child.is_dir():
            continue
        try:
            folder_date = datetime.date.fromisoformat(child.name[:10])
        except ValueError:
            continue
        if folder_date < cutoff:
            logger.log(f"清理过期历史归档（>{retention_days}天）: {child.name}")
            if not dry_run:
                shutil.rmtree(child, ignore_errors=True)
            removed += 1
    return removed


def sync_one_source(
    src_root: Path,
    dst_root: Path,
    archive_base: Path,
    cooldown_sec: int,
    dry_run: bool,
    logger: Logger,
) -> dict:
    stats = {
        "name": src_root.name,
        "added": 0,
        "updated": 0,
        "archived_deleted": 0,
        "skipped_active": 0,
        "unchanged": 0,
        "bytes_copied": 0,
        "errors": 0,
    }

    if not src_root.exists():
        logger.log(f"⚠️ 跳过不存在的源目录: {src_root}")
        return stats

    if not dry_run:
        dst_root.mkdir(parents=True, exist_ok=True)

    now = time.time()
    src_map = scan_tree(src_root, apply_excludes=True, must_be_readable=True)
    dst_map = scan_tree(dst_root, apply_excludes=True, must_be_readable=dst_root.exists())

    protected_active = set()
    for rel, (src_fp, src_st) in sorted(src_map.items()):
        age = now - src_st.st_mtime
        if cooldown_sec > 0 and age < cooldown_sec:
            stats["skipped_active"] += 1
            protected_active.add(rel)
            logger.log(f"⏳ [冷静期跳过] {src_root.name}/{rel} (距上次修改 {int(age)}s < {cooldown_sec}s)")
            continue

        if rel not in dst_map:
            try:
                if not dry_run:
                    copy_file_clean(src_fp, dst_root / rel, src_st)
                stats["added"] += 1
                stats["bytes_copied"] += src_st.st_size
            except Exception as e:
                stats["errors"] += 1
                logger.log(f"❌ 新增拷贝失败 {src_root.name}/{rel}: {e}")
        else:
            dst_fp, dst_st = dst_map[rel]
            same_size = src_st.st_size == dst_st.st_size
            same_mtime = abs(src_st.st_mtime - dst_st.st_mtime) <= MTIME_TOLERANCE_SEC
            if same_size and same_mtime:
                stats["unchanged"] += 1
            else:
                try:
                    archive_existing(dst_fp, archive_base, rel, dry_run)
                    if not dry_run:
                        copy_file_clean(src_fp, dst_root / rel, src_st)
                    stats["updated"] += 1
                    stats["bytes_copied"] += src_st.st_size
                except Exception as e:
                    stats["errors"] += 1
                    logger.log(f"❌ 更新拷贝失败 {src_root.name}/{rel}: {e}")

    for rel, (dst_fp, _) in sorted(dst_map.items()):
        if rel in src_map or rel in protected_active:
            continue
        try:
            archive_existing(dst_fp, archive_base, rel, dry_run)
            stats["archived_deleted"] += 1
        except Exception as e:
            stats["errors"] += 1
            logger.log(f"❌ 归档已删文件失败 {src_root.name}/{rel}: {e}")

    if not dry_run:
        remove_empty_dirs(dst_root)

    return stats


def evict_uploaded_files(root: Path, min_age_sec: int, logger: Logger) -> tuple[int, int]:
    """对 iCloud 云盘中已拷入超过 min_age_sec 且仍占本地空间的备份文件执行目录级 brctl evict（移除下载项）。
    macOS FileProvider 底层会自动保护尚未上传完成的文件，避免丢失未传完的数据。
    """
    if not root.exists():
        return 0, 0

    def count_local_files() -> tuple[int, int]:
        now = time.time()
        all_local = 0
        eligible = 0
        for cur_dir, _, filenames in os.walk(str(root), followlinks=False):
            for fn in filenames:
                if fn in (".DS_Store", ".localized"):
                    continue
                fp = os.path.join(cur_dir, fn)
                try:
                    st = os.lstat(fp)
                except OSError:
                    continue
                if os.path.islink(fp) or not os.path.isfile(fp):
                    continue
                if getattr(st, "st_flags", 0) & SF_DATALESS:
                    continue
                all_local += 1
                if now - st.st_ctime >= min_age_sec:
                    eligible += 1
        return all_local, eligible

    before_local, eligible = count_local_files()
    if eligible == 0:
        return 0, before_local

    try:
        subprocess.run(["/usr/bin/brctl", "evict", str(root)], capture_output=True, timeout=30)
    except Exception as e:
        logger.log(f"⚠️ brctl evict 调用提示: {e}")

    after_local, _ = count_local_files()
    evicted = max(0, before_local - after_local)
    if evicted > 0:
        logger.log(f"☁️ 移除本地下载项: 已释放 {evicted} 个文件（云端完整保留），暂留本地/待上传 {after_local} 个")
    return evicted, after_local


def fmt_bytes(n: int) -> str:
    v = float(n)
    for unit in ["B", "KB", "MB", "GB", "TB"]:
        if v < 1024:
            return f"{v:.1f} {unit}"
        v /= 1024
    return f"{v:.1f} PB"


def main():
    parser = argparse.ArgumentParser(description="iCloud 单向干净备份工具")
    parser.add_argument("--config", type=Path, default=CONFIG_FILE, help="源目录清单路径")
    parser.add_argument("--backup-root", type=Path, default=BACKUP_ROOT, help="备份目标根目录")
    parser.add_argument("--cooldown", type=int, default=180, help="活跃文件冷静期秒数（默认 180 秒）")
    parser.add_argument("--dry-run", action="store_true", help="仅预演扫描，不实际读写文件")
    parser.add_argument("--no-notify", action="store_true", help="不弹 macOS 系统通知")
    parser.add_argument("--no-evict", action="store_true", help="不自动移除云盘备份文件的本地下载项")
    parser.add_argument("--evict-min-age", type=int, default=EVICT_MIN_AGE_SEC, help="文件拷入云盘后满多少秒才移除本地下载项（默认 600 秒）")
    parser.add_argument("--trigger", default="auto", help="触发方式标记（auto/manual/scheduled）")
    parser.add_argument("--consume-mode-file", action="store_true", help="读取并消费 launchd 写入的触发模式文件")
    args = parser.parse_args()

    STATE_DIR.mkdir(parents=True, exist_ok=True)
    mode_file = STATE_DIR / "pending_mode"
    if args.consume_mode_file and mode_file.exists():
        try:
            mode_val = mode_file.read_text(encoding="utf-8").strip()
            mode_file.unlink(missing_ok=True)
            if mode_val in ("scheduled", "daily-1200"):
                args.trigger = mode_val
                args.cooldown = 180
        except Exception:
            pass
    logger = Logger(LOG_FILE, echo=True)

    lock_fh = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        logger.log("ℹ️ 已有另一个备份进程正在运行，本次自动退出避免重复执行。")
        return 0

    t0 = time.time()
    mode_tag = "[预演 DRY-RUN] " if args.dry_run else ""
    logger.log(f"========== {mode_tag}开始 iCloud 备份 (trigger={args.trigger}, cooldown={args.cooldown}s) ==========")

    try:
        is_icloud_target = os.path.abspath(args.backup_root).startswith(os.path.abspath(ICLOUD_ROOT) + os.sep)
        if is_icloud_target and not ICLOUD_ROOT.exists():
            raise RuntimeError(f"iCloud 云盘根目录不存在: {ICLOUD_ROOT}")

        sources = load_sources(args.config)
        if not sources:
            logger.log("⚠️ 源目录清单为空，退出。")
            return 0

        today_str = datetime.date.today().strftime("%Y-%m-%d")
        archive_root = args.backup_root / "_历史归档"
        totals = {"added": 0, "updated": 0, "archived_deleted": 0, "skipped_active": 0, "unchanged": 0, "bytes_copied": 0, "errors": 0}

        for src in sources:
            dst = args.backup_root / src.name
            arch = archive_root / today_str / src.name
            st = sync_one_source(src, dst, arch, args.cooldown, args.dry_run, logger)
            logger.log(
                f"  目录 [{st['name']}]: 新增 {st['added']}, 更新 {st['updated']}, "
                f"归档已删 {st['archived_deleted']}, 未变 {st['unchanged']}, "
                f"冷静跳过 {st['skipped_active']}, 复制 {fmt_bytes(st['bytes_copied'])}, 错误 {st['errors']}"
            )
            for k in totals:
                totals[k] += st[k]

        pruned = prune_old_archives(archive_root, ARCHIVE_RETENTION_DAYS, args.dry_run, logger)
        evicted_cnt = 0
        if not args.dry_run and not args.no_evict and is_icloud_target:
            evicted_cnt, _ = evict_uploaded_files(args.backup_root, args.evict_min_age, logger)
        elapsed = time.time() - t0
        summary = (
            f"完成({elapsed:.1f}s): 新增 {totals['added']} / 更新 {totals['updated']} / "
            f"归档已删 {totals['archived_deleted']} / 未变 {totals['unchanged']} / "
            f"跳过活跃 {totals['skipped_active']} / 传输 {fmt_bytes(totals['bytes_copied'])}"
        )
        if evicted_cnt:
            summary += f" / 释放本地占位 {evicted_cnt}"
        if pruned:
            summary += f" / 清理过期归档 {pruned}"
        if totals["errors"]:
            summary += f" / ⚠️错误 {totals['errors']}"
        logger.log(f"========== {mode_tag}{summary} ==========")
        logger.trim()

        if not args.no_notify and not args.dry_run:
            if totals["errors"]:
                notify("iCloud 备份（有异常）", "请查看备份日志", summary)
            elif totals["added"] + totals["updated"] + totals["archived_deleted"] == 0:
                notify("iCloud 备份完成", "已是最新，无需上传", f"共校验 {totals['unchanged']} 个文件（用时 {elapsed:.1f}s）")
            else:
                notify("iCloud 备份完成", f"传输 {fmt_bytes(totals['bytes_copied'])}", f"新增 {totals['added']} · 更新 {totals['updated']} · 归档 {totals['archived_deleted']}")

        return 1 if totals["errors"] else 0

    except Exception as e:
        logger.log(f"❌ 备份异常终止: {e}")
        if not args.no_notify and not args.dry_run:
            notify("iCloud 备份失败", "发生异常", str(e))
        return 2
    finally:
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
            lock_fh.close()
        except Exception:
            pass


if __name__ == "__main__":
    sys.exit(main())
