## 檔案清理與安全操作規範

1. **禁止永久刪除**：嚴禁執行 `rm -rf`、`git clean -f`、`shutil.rmtree` 或透過 `apply_patch` 刪除現有檔案。
2. **安全隔離替代方案**：重構或清理廢棄檔案時，請在專案根目錄建立 `.codex_trash/`（已加入 `.gitignore`），使用 `mv <目標檔案> .codex_trash/` 進行隔離，完成後在回覆中列出移入 `.codex_trash/` 的檔案清單供使用者確認。
3. **受保護目錄**：`config/`、`migrations/`、`.github/`、`.codex/` 與 `.env*` 為唯讀保護區，任何變更僅能輸出建議的 diff 內容，不得直接寫入或覆蓋。
