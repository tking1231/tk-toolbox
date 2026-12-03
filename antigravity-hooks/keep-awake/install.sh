#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_DIR="$HOME/.gemini/config"
SCRIPTS_DIR="$CONFIG_DIR/scripts"
HOOKS_JSON="$CONFIG_DIR/hooks.json"

mkdir -p "$SCRIPTS_DIR"
cp "$SCRIPT_DIR/keep_awake_hook.py" "$SCRIPTS_DIR/keep-awake-hook.py"
chmod 755 "$SCRIPTS_DIR/keep-awake-hook.py"

/usr/bin/python3 - "$HOOKS_JSON" <<'PYEOF'
import json, pathlib, sys

hooks_path = pathlib.Path(sys.argv[1])
if hooks_path.exists():
    data = json.loads(hooks_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        data = {}
else:
    data = {}

data["keep-awake-while-running"] = {
    "enabled": True,
    "PreInvocation": [
        {
            "type": "command",
            "command": "/usr/bin/python3 ./scripts/keep-awake-hook.py",
            "timeout": 5,
        }
    ],
    "Stop": [
        {
            "type": "command",
            "command": "/usr/bin/python3 ./scripts/keep-awake-hook.py",
            "timeout": 5,
        }
    ],
}

hooks_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PYEOF

echo "✅ keep-awake Hook 已安装并注册到 $HOOKS_JSON"
