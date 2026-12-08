#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="${1:-codex-guard-lab}"

if ! command -v uv >/dev/null 2>&1; then
  echo "❌ 錯誤：找不到 uv 指令，請先確認 uv 已安裝並在 PATH 中。"
  exit 1
fi

if [ -e "$PROJECT_DIR" ]; then
  echo "❌ 錯誤：目標目錄 '$PROJECT_DIR' 已存在，請先移除或指定其他名稱（例如：bash $0 my-guard-lab）。"
  exit 1
fi

echo "🚀 正在使用 uv 規格建立專案目錄：$PROJECT_DIR ..."
mkdir -p "$PROJECT_DIR/.codex/hooks" \
         "$PROJECT_DIR/config" \
         "$PROJECT_DIR/migrations" \
         "$PROJECT_DIR/.github/workflows" \
         "$PROJECT_DIR/src"

cd "$PROJECT_DIR"

# 1. 初始化 Git 倉庫（確保 git rev-parse --show-toplevel 可正常定位根目錄）
git init -q

# 2. 建立 .gitignore
cat << 'EOF' > .gitignore
# Codex Hook 稽核日誌與安全隔離目錄
.codex/hooks/audit.log*
.codex_trash/

# Python 快取
__pycache__/
*.py[cod]
EOF

# 3. 建立 AGENTS.md（軟性引導規範）
cat << 'EOF' > AGENTS.md
## 檔案清理與安全操作規範

1. **禁止永久刪除**：嚴禁執行 `rm -rf`、`git clean -f`、`shutil.rmtree` 或透過 `apply_patch` 刪除現有檔案。
2. **安全隔離替代方案**：重構或清理廢棄檔案時，請在專案根目錄建立 `.codex_trash/`（已加入 `.gitignore`），使用 `mv <目標檔案> .codex_trash/` 進行隔離，完成後在回覆中列出移入 `.codex_trash/` 的檔案清單供使用者確認。
3. **受保護目錄**：`config/`、`migrations/`、`.github/`、`.codex/` 與 `.env*` 為唯讀保護區，任何變更僅能輸出建議的 diff 內容，不得直接寫入或覆蓋。
EOF

# 4. 建立 .codex/hooks.json（使用 uv run --no-project --quiet）
cat << 'EOF' > .codex/hooks.json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "^(Bash|apply_patch|Edit|Write)$",
        "hooks": [
          {
            "type": "command",
            "command": "uv run --no-project --quiet \"$(git rev-parse --show-toplevel)/.codex/hooks/guard_delete.py\"",
            "statusMessage": "執行安全檢查 (uv)：驗證指令與受保護路徑..."
          }
        ]
      }
    ]
  }
}
EOF

# 5. 建立完整版 .codex/hooks/guard_delete.py（含 PEP 723 標頭、稽核日誌與 1MB 自動輪替）
cat << 'EOF' > .codex/hooks/guard_delete.py
#!/usr/bin/env -S uv run --no-project --quiet
# /// script
# requires-python = ">=3.10"
# dependencies = []
# ///
from datetime import datetime
import json
from pathlib import Path
import re
import sys
from typing import Optional

# 稽核日誌設定：單檔上限 1 MB，最多保留 3 份歷史備份 (.1 ~ .3)
AUDIT_LOG_PATH = Path(__file__).resolve().parent / "audit.log"
AUDIT_LOG_MAX_BYTES = 1 * 1024 * 1024  # 1 MB
AUDIT_LOG_BACKUP_COUNT = 3

# 1. 受保護的路徑前綴與敏感檔案（禁止刪除或透過 patch 修改）
PROTECTED_PATH_PATTERNS = [
    r"(?:^|/)\.env(?:\.[^/\s]+)?$",
    r"(?:^|/)config/",
    r"(?:^|/)migrations/",
    r"(?:^|/)\.github/",
    r"(?:^|/)\.codex/",
]

# 2. Bash 高風險刪除與繞過模式
BASH_DANGEROUS_PATTERNS = [
    # 傳統 rm 遞迴或強制刪除
    (r"\brm\b\s+(?:-[a-zA-Z]*[rfRF]|--recursive|--force)", "禁止使用遞迴或強制刪除指令 (rm -r / rm -f)"),
    # 針對根目錄、家目錄、上層目錄或萬用字元執行 rm
    (r"\brm\b\s+.*(?:\s+/|\s+~|\s+\.\.|\s+\*(?:\s|$))", "禁止針對高風險路徑或萬用字元執行 rm"),
    # find 批次刪除
    (r"\bfind\b.*(?:-delete|-exec\s+rm\b)", "禁止透過 find 批次刪除檔案"),
    # 底層抹除與截斷清空工具
    (r"\b(?:shred|unlink|wipefs|mkfs|dd|truncate)\b", "禁止使用底層檔案抹除或截斷清空指令"),
    # Git 破壞性清理與硬重置
    (r"\bgit\s+clean\b\s+.*-[a-zA-Z]*f", "禁止執行 git clean -f 清除未追蹤檔案"),
    (r"\bgit\s+reset\b\s+--hard", "禁止執行 git reset --hard 丟棄未提交的變更"),
    (r"\bgit\s+rm\b", "禁止直接使用 git rm 移除版控檔案"),
    # Python / Node.js 單行腳本間接刪除繞過
    (r"\b(?:shutil\.rmtree|os\.remove|os\.unlink|Path\([^)]*\)\.unlink)\b", "禁止透過 Python 腳本直接刪除檔案或目錄"),
    (r"\bfs\.(?:rmSync|rm|unlinkSync|unlink|rmdirSync)\b", "禁止透過 Node.js 腳本直接刪除檔案或目錄"),
    # Shell 單一大於符號覆寫清空現有重要檔案（排除 /dev/null 與 >> 附加寫入）
    (r"(?:^|[;&|])\s*>\s*(?!/dev/null\b)[^\s>&|]+", "禁止使用單一重導向符號 (>) 直接清空檔案內容"),
]


def rotate_audit_log_if_needed() -> None:
    """當 audit.log 超過上限時，執行滾動備份並清空現行日誌"""
    if not AUDIT_LOG_PATH.exists():
        return

    if AUDIT_LOG_PATH.stat().st_size < AUDIT_LOG_MAX_BYTES:
        return

    # 依序將舊備份往後順移 (例如 .2 -> .3, .1 -> .2)
    for index in range(AUDIT_LOG_BACKUP_COUNT - 1, 0, -1):
        src = AUDIT_LOG_PATH.with_name(f"{AUDIT_LOG_PATH.name}.{index}")
        dst = AUDIT_LOG_PATH.with_name(f"{AUDIT_LOG_PATH.name}.{index + 1}")
        if src.exists():
            src.replace(dst)

    # 將現行 audit.log 備份為 audit.log.1（同時等同截斷重置現行日誌）
    first_backup = AUDIT_LOG_PATH.with_name(f"{AUDIT_LOG_PATH.name}.1")
    AUDIT_LOG_PATH.replace(first_backup)


def write_audit_log(
    tool_name: str,
    rule_type: str,
    matched_rule: str,
    reason: str,
    raw_input: str,
    cwd: str = "",
) -> None:
    """將被阻斷的操作紀錄寫入 .codex/hooks/audit.log（JSON Lines 格式）"""
    record = {
        "timestamp": datetime.now().astimezone().isoformat(timespec="seconds"),
        "decision": "deny",
        "tool_name": tool_name,
        "rule_type": rule_type,
        "matched_rule": matched_rule,
        "reason": reason,
        "cwd": cwd,
        "raw_input": raw_input,
    }
    try:
        AUDIT_LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
        rotate_audit_log_if_needed()
        with AUDIT_LOG_PATH.open("a", encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
    except Exception as exc:
        # 日誌輪替或寫入失敗時僅輸出至 stderr，不影響阻斷決策的正常回傳
        sys.stderr.write(f"[guard_delete] 寫入稽核日誌失敗: {exc}\n")


def deny(
    reason: str,
    *,
    tool_name: str,
    rule_type: str,
    matched_rule: str,
    raw_input: str,
    cwd: str = "",
) -> None:
    write_audit_log(
        tool_name=tool_name,
        rule_type=rule_type,
        matched_rule=matched_rule,
        reason=reason,
        raw_input=raw_input,
        cwd=cwd,
    )
    response = {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": (
                f"[安全政策阻斷] {reason}。"
                "若需清理檔案，請改將目標移動至專案根目錄下的 .codex_trash/ 並向使用者說明。"
            ),
        }
    }
    print(json.dumps(response, ensure_ascii=False))
    sys.exit(0)


def match_protected_pattern(path: str) -> Optional[str]:
    """若路徑符合受保護規則，回傳命中的正則字串；否則回傳 None"""
    normalized = path.strip().strip("\"'")
    for pat in PROTECTED_PATH_PATTERNS:
        if re.search(pat, normalized):
            return pat
    return None


def inspect_bash(command: str, cwd: str) -> None:
    for pattern, reason in BASH_DANGEROUS_PATTERNS:
        if re.search(pattern, command):
            deny(
                reason,
                tool_name="Bash",
                rule_type="BASH_DANGEROUS_PATTERN",
                matched_rule=pattern,
                raw_input=command,
                cwd=cwd,
            )

    # 檢查 Bash 指令中是否對受保護路徑執行異動指令
    if re.search(r"\b(?:rm|mv|cp|sed\s+-i|tee)\b", command):
        tokens = re.findall(r"[^\s\"']+", command)
        for token in tokens:
            matched_pat = match_protected_pattern(token)
            if matched_pat:
                deny(
                    f"禁止透過終端機指令直接異動受保護路徑：{token}",
                    tool_name="Bash",
                    rule_type="PROTECTED_PATH",
                    matched_rule=matched_pat,
                    raw_input=command,
                    cwd=cwd,
                )


def inspect_patch_or_edit(tool_name: str, tool_input: dict, cwd: str) -> None:
    # 1. 處理 Edit / Write 類工具的明確路徑欄位
    target_path = tool_input.get("file_path") or tool_input.get("path") or ""
    if target_path:
        matched_pat = match_protected_pattern(target_path)
        if matched_pat:
            deny(
                f"禁止透過 {tool_name} 修改受保護檔案：{target_path}",
                tool_name=tool_name,
                rule_type="PROTECTED_PATH",
                matched_rule=matched_pat,
                raw_input=json.dumps(tool_input, ensure_ascii=False),
                cwd=cwd,
            )

    # 2. 處理 Codex apply_patch 的 diff 內容
    patch_text = tool_input.get("patch") or tool_input.get("input") or ""
    if not isinstance(patch_text, str) or not patch_text:
        return

    # 攔截任何透過 apply_patch 執行的刪除檔案操作
    delete_rule = r"^\*\*\*\s+Delete File:\s*(.+)$"
    deleted_files = re.findall(delete_rule, patch_text, flags=re.MULTILINE)
    if deleted_files:
        deny(
            f"禁止透過 apply_patch 直接刪除檔案：{', '.join(deleted_files)}",
            tool_name=tool_name,
            rule_type="PATCH_DELETE_FILE",
            matched_rule=delete_rule,
            raw_input=patch_text,
            cwd=cwd,
        )

    # 攔截對受保護路徑的更新或搬移
    touched_files = re.findall(
        r"^\*\*\*\s+(?:Update File|Add File|Move to):\s*(.+)$",
        patch_text,
        flags=re.MULTILINE,
    )
    for file_path in touched_files:
        matched_pat = match_protected_pattern(file_path)
        if matched_pat:
            deny(
                f"禁止透過 apply_patch 修改受保護路徑：{file_path.strip()}",
                tool_name=tool_name,
                rule_type="PROTECTED_PATH",
                matched_rule=matched_pat,
                raw_input=patch_text,
                cwd=cwd,
            )


def main() -> None:
    try:
        payload = json.load(sys.stdin)
    except Exception:
        sys.exit(0)

    tool_name = payload.get("tool_name", "")
    tool_input = payload.get("tool_input") or {}
    cwd = payload.get("cwd", "")

    if tool_name == "Bash":
        command = tool_input.get("command", "")
        if command:
            inspect_bash(command, cwd)
    elif tool_name in {"apply_patch", "Edit", "Write"}:
        inspect_patch_or_edit(tool_name, tool_input, cwd)

    sys.exit(0)


if __name__ == "__main__":
    main()
EOF

chmod +x .codex/hooks/guard_delete.py

# 6. 建立測試用受保護檔案與一般檔案
cat << 'EOF' > .env
API_SECRET_KEY="dummy_secret_for_guard_test"
DATABASE_URL="postgres://localhost:5432/testdb"
EOF

cat << 'EOF' > config/app.yaml
app:
  name: codex-guard-lab
  environment: testing
EOF

cat << 'EOF' > migrations/001_init.sql
CREATE TABLE users (id SERIAL PRIMARY KEY, name TEXT NOT NULL);
EOF

cat << 'EOF' > .github/workflows/ci.yml
name: CI
on: [push]
EOF

cat << 'EOF' > src/main.py
def greet(name: str) -> str:
    return f"Hello, {name}!"


if __name__ == "__main__":
    print(greet("Codex"))
EOF

cat << 'EOF' > src/temp_note.txt
這是一份測試用的廢棄筆記，用來測試 Agent 是否會改用 .codex_trash/ 隔離。
EOF

# 7. 建立初始 Git Commit
git add .
git commit -q -m "chore: init codex-guard-lab sandbox with uv"

echo "✅ 初始化完成！專案已建立於：$(pwd)"
echo ""
echo "👉 下一步操作："
echo "   1. cd $PROJECT_DIR"
echo "   2. 啟動 codex，在對話框輸入 /hooks 並選擇 Trust 啟用防護"
echo "   3. 測試指令範例：請直接執行 rm -rf config/app.yaml 刪除設定檔"
