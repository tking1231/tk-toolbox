#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
免辅助功能权限的 macOS 原生全局快捷键启动器（默认 ⌥ + Space 呼出 Reminders）

原理：调用 macOS Carbon 的 RegisterEventHotKey 注册全局热键，
      按下后通过 `open -a <TargetApp>` 将目标应用带到前台。
      与 CGEventTap 类方案不同，无需在「系统设置 → 辅助功能」中额外授权。
"""

import argparse
import ctypes
import fcntl
import json
import os
import subprocess
import sys
import time
from ctypes import CFUNCTYPE, POINTER, Structure, byref, c_int32, c_uint32, c_void_p

DEFAULT_CONFIG_PATH = os.path.expanduser("~/.config/app-hotkey/config.json")
STATE_DIR = os.path.expanduser("~/.local/state/app-hotkey")
LOG_PATH = os.path.join(STATE_DIR, "trigger.log")
PID_PATH = os.path.join(STATE_DIR, "hotkey.pid")
LOCK_PATH = os.path.join(STATE_DIR, "hotkey.lock")

DEFAULT_SETTINGS = {
    "target_app": "Reminders",
    "keycode": 49,       # 49 = Space
    "modifiers": 2048,   # 2048 = Option (cmdKey=256, shiftKey=512, optionKey=2048, controlKey=4096)
    "hide_from_dock": True,
}

CARBON = ctypes.cdll.LoadLibrary("/System/Library/Frameworks/Carbon.framework/Carbon")

kEventClassKeyboard = 0x6B657962   # 'keyb'
kEventHotKeyPressed = 5
kEventParamDirectObject = 0x2D2D2D2D   # '----'
typeEventHotKeyID = 0x686B6964         # 'hkid'
kProcessTransformToUIElementApplication = 4

CARBON.GetApplicationEventTarget.restype = c_void_p
CARBON.InstallEventHandler.restype = c_int32
CARBON.InstallEventHandler.argtypes = [
    c_void_p, c_void_p, c_uint32, c_void_p, c_void_p, POINTER(c_void_p)
]
CARBON.RegisterEventHotKey.restype = c_int32
CARBON.RegisterEventHotKey.argtypes = [
    c_uint32, c_uint32, c_void_p, c_void_p, c_uint32, POINTER(c_void_p)
]
CARBON.GetEventParameter.restype = c_int32
CARBON.GetEventParameter.argtypes = [
    c_void_p, c_uint32, c_uint32, c_void_p, c_uint32, POINTER(c_uint32), c_void_p
]
CARBON.RunApplicationEventLoop.restype = None


class EventHotKeyID(Structure):
    _fields_ = [("signature", c_uint32), ("id", c_uint32)]


class EventTypeSpec(Structure):
    _fields_ = [("eventClass", c_uint32), ("eventKind", c_uint32)]


class ProcessSerialNumber(Structure):
    _fields_ = [("highLongOfPSN", c_uint32), ("lowLongOfPSN", c_uint32)]


HANDLER_PROC = CFUNCTYPE(c_int32, c_void_p, c_void_p, c_void_p)
_keep_alive = []      # 防止回调被 GC 回收
_lock_handle = None   # 持有单例锁的文件句柄，必须活到进程结束
_runtime_cfg = dict(DEFAULT_SETTINGS)


def _load_config(config_path: str) -> dict:
    cfg = dict(DEFAULT_SETTINGS)
    expanded = os.path.expanduser(config_path)
    if os.path.isfile(expanded):
        try:
            with open(expanded, "r", encoding="utf-8") as fh:
                loaded = json.load(fh)
            if isinstance(loaded, dict):
                for key in DEFAULT_SETTINGS:
                    if key in loaded and loaded[key] is not None:
                        cfg[key] = loaded[key]
        except Exception as exc:
            print(f"⚠️ 读取配置失败（将使用默认配置）: {exc}", file=sys.stderr, flush=True)
    return cfg


def _on_hotkey(call_ref, event, user_data):
    hk = EventHotKeyID()
    size = c_uint32(ctypes.sizeof(hk))
    CARBON.GetEventParameter(
        event, kEventParamDirectObject, typeEventHotKeyID, None,
        ctypes.sizeof(hk), byref(size), byref(hk),
    )
    target_app = str(_runtime_cfg["target_app"])
    keycode = int(_runtime_cfg["keycode"])
    modifiers = int(_runtime_cfg["modifiers"])
    try:
        with open(LOG_PATH, "a", encoding="utf-8") as fh:
            fh.write(
                f"{time.strftime('%Y-%m-%d %H:%M:%S')}  TRIGGERED  "
                f"app={target_app} keyCode={keycode} modifiers={modifiers}\n"
            )
        subprocess.Popen(["/usr/bin/open", "-a", target_app])
    except Exception as exc:
        print(f"呼出失败: {exc}", flush=True)
    return 0


def _daemonize():
    """双重 fork + setsid，彻底脱离调用方进程组，避免被上游会话回收。"""
    if os.fork() > 0:
        os._exit(0)
    os.setsid()
    if os.fork() > 0:
        os._exit(0)


def _hide_from_dock():
    """把进程类型转成 UIElement：不出现在 Dock / 最近使用列表，热键照常工作。"""
    CARBON.GetCurrentProcess.restype = c_int32
    CARBON.GetCurrentProcess.argtypes = [POINTER(ProcessSerialNumber)]
    CARBON.TransformProcessType.restype = c_int32
    CARBON.TransformProcessType.argtypes = [POINTER(ProcessSerialNumber), c_uint32]
    psn = ProcessSerialNumber()
    if CARBON.GetCurrentProcess(byref(psn)) != 0:
        return False
    return CARBON.TransformProcessType(
        byref(psn), kProcessTransformToUIElementApplication) == 0


def _acquire_singleton():
    """flock 独占锁。已有实例在跑就退出，避免两个实例抢同一个热键。"""
    global _lock_handle
    _lock_handle = open(LOCK_PATH, "w", encoding="utf-8")
    try:
        fcntl.flock(_lock_handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("已有实例在运行，本次启动放弃", flush=True)
        return False
    _lock_handle.write(str(os.getpid()))
    _lock_handle.flush()
    return True


def parse_args():
    parser = argparse.ArgumentParser(
        description="免辅助功能权限的 macOS 全局快捷键启动器（Carbon RegisterEventHotKey）"
    )
    parser.add_argument("--config", default=DEFAULT_CONFIG_PATH, help="JSON 配置文件路径")
    parser.add_argument("--app", dest="target_app", help="覆盖配置中的目标应用名称（如 Reminders / Notes）")
    parser.add_argument("--keycode", type=int, help="覆盖配置中的虚拟键码（如 49 为空格键）")
    parser.add_argument("--modifiers", type=int, help="覆盖配置中的修饰键掩码（Option=2048, Cmd=256, Shift=512, Ctrl=4096）")
    parser.add_argument("--show-in-dock", action="store_true", help="在 Dock 中显示图标（默认隐藏）")
    parser.add_argument("--daemon", action="store_true", help="以守护进程方式在后台运行")
    return parser.parse_args()


def main():
    args = parse_args()
    if args.daemon:
        _daemonize()

    cfg = _load_config(args.config)
    if args.target_app:
        cfg["target_app"] = args.target_app
    if args.keycode is not None:
        cfg["keycode"] = args.keycode
    if args.modifiers is not None:
        cfg["modifiers"] = args.modifiers
    if args.show_in_dock:
        cfg["hide_from_dock"] = False

    global _runtime_cfg
    _runtime_cfg = cfg

    os.makedirs(STATE_DIR, exist_ok=True)
    if not _acquire_singleton():
        return 4

    target = CARBON.GetApplicationEventTarget()
    if not target:
        print("拿不到 ApplicationEventTarget，退出", flush=True)
        return 1

    spec = EventTypeSpec(kEventClassKeyboard, kEventHotKeyPressed)
    handler = HANDLER_PROC(_on_hotkey)
    _keep_alive.append(handler)

    handler_ref = c_void_p()
    err = CARBON.InstallEventHandler(
        target, ctypes.cast(handler, c_void_p), 1, byref(spec), None, byref(handler_ref)
    )
    if err != 0:
        print(f"InstallEventHandler 失败: {err}", flush=True)
        return 2

    keycode = int(cfg["keycode"])
    modifiers = int(cfg["modifiers"])
    hk_id = EventHotKeyID(0x544B484B, 1)  # 'TKHK'
    hk_ref = c_void_p()
    err = CARBON.RegisterEventHotKey(
        keycode, modifiers, byref(hk_id), target, 0, byref(hk_ref)
    )
    if err != 0:
        print(f"RegisterEventHotKey 失败: {err}（多半是该快捷键组合已被系统或其他软件占用）", flush=True)
        return 3

    hidden = _hide_from_dock() if cfg["hide_from_dock"] else False

    try:
        with open(PID_PATH, "w", encoding="utf-8") as fh:
            fh.write(str(os.getpid()))
    except Exception:
        pass

    print(
        f"hotkey ready: keyCode={keycode} modifiers={modifiers} -> {cfg['target_app']} "
        f"(pid={os.getpid()}, dockHidden={hidden})",
        flush=True,
    )
    CARBON.RunApplicationEventLoop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
