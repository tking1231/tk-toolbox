#!/usr/bin/env bash
set -euo pipefail

CONFIG_DIR="$HOME/.gemini/config"
SCRIPTS_DIR="$CONFIG_DIR/scripts"
HOOKS_JSON="$CONFIG_DIR/hooks.json"

if [[ -f "$HOOKS_JSON" ]]; then
  /usr/bin/python3 - "$HOOKS_JSON" <<'PYEOF'
import json, pathlib, sys

hooks_path = pathlib.Path(sys.argv[1])
data = json.loads(hooks_path.read_text(encoding="utf-8"))
if isinstance(data, dict) and "keep-awake-while-running" in data:
    del data["keep-awake-while-running"]
    hooks_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PYEOF
fi

rm -f "$SCRIPTS_DIR/keep-awake-hook.py"
echo "✅ keep-awake Hook 已卸载。"
