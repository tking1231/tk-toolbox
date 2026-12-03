#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_DIR="$HOME/.gemini/config"
SCRIPTS_DIR="$CONFIG_DIR/scripts"
SKILL_DIR="$CONFIG_DIR/skills/project-ops"
HOOKS_JSON="$CONFIG_DIR/hooks.json"

mkdir -p "$SCRIPTS_DIR" "$SKILL_DIR"
cp "$SCRIPT_DIR/project_sync_hook.py" "$SCRIPTS_DIR/project-sync-hook.py"
chmod 755 "$SCRIPTS_DIR/project-sync-hook.py"
cp "$SCRIPT_DIR/skill/SKILL.md" "$SKILL_DIR/SKILL.md"

/usr/bin/python3 - "$HOOKS_JSON" <<'PYEOF'
import json, pathlib, sys

hooks_path = pathlib.Path(sys.argv[1])
if hooks_path.exists():
    data = json.loads(hooks_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        data = {}
else:
    data = {}

data["project-sync-guard"] = {
    "enabled": True,
    "PreInvocation": [
        {
            "type": "command",
            "command": "/usr/bin/python3 ./scripts/project-sync-hook.py",
            "timeout": 5,
        }
    ],
    "PreToolUse": [
        {
            "matcher": "write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content",
            "hooks": [
                {
                    "type": "command",
                    "command": "/usr/bin/python3 ./scripts/project-sync-hook.py",
                    "timeout": 5,
                }
            ],
        },
        {
            "matcher": "run_command",
            "hooks": [
                {
                    "type": "command",
                    "command": "/usr/bin/python3 ./scripts/project-sync-hook.py",
                    "timeout": 5,
                }
            ],
        },
    ],
    "PostToolUse": [
        {
            "matcher": "write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content|run_command",
            "hooks": [
                {
                    "type": "command",
                    "command": "/usr/bin/python3 ./scripts/project-sync-hook.py",
                    "timeout": 5,
                }
            ],
        }
    ],
    "Stop": [
        {
            "type": "command",
            "command": "/usr/bin/python3 ./scripts/project-sync-hook.py",
            "timeout": 5,
        }
    ],
}

hooks_path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
PYEOF

echo "✅ project-sync Hook 与配套 Skill 已安装并注册到 $HOOKS_JSON"
