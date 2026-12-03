#!/usr/bin/env bash
set -euo pipefail

CONFIG_DIR="$HOME/.gemini/config"
SCRIPTS_DIR="$CONFIG_DIR/scripts"
SKILL_DIR="$CONFIG_DIR/skills/project-ops"
HOOKS_JSON="$CONFIG_DIR/hooks.json"

if [[ -f "$HOOKS_JSON" ]]; then
  /usr/bin/python3 - "$HOOKS_JSON" <<'PYEOF'
import json, pathlib, sys

hooks_path = pathlib.Path(sys.argv[1])
data = json.loads(hooks_path.read_text(encoding="utf-8"))
if isinstance(data, dict) and "project-sync-guard" in data:
    del data["project-sync-guard"]
    hooks_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PYEOF
fi

rm -f "$SCRIPTS_DIR/project-sync-hook.py"
rm -rf "$SKILL_DIR"

echo "✅ project-sync Hook 与 Skill 已卸载。"
echo "ℹ️ 本地历史备份与状态目录 ~/Library/Application Support/agy-project-sync/ 已保留（如需清空可手动删除）。"
