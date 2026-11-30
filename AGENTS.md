# 项目协作约定

- 功能修改、问题修复或性能优化完成并通过相应验证后，自动提交并推送到当前工作分支的远程分支，无需再次询问。默认远程为 `origin`（`git@github.com:hifeiwenchao/star-raft.git`），当前主分支为 `main`。这是用户明确授权的持续偏好。
- 提交信息遵循全局 `git-commit-message` 技能，采用 `feature:`、`fix:`、`refactor:` 前缀和中文说明。
- 推送前检查差异与忽略规则，不提交构建产物、缓存、运行会话、证书或私钥；不使用强制推送覆盖远程历史。
- 使用 Python 环境或运行 Python 开发命令前，读取 `~/.codex/skills/python-conda-env/SKILL.md`，优先复用 Conda `star-raft` 环境。
- 产品说明、构建步骤和功能边界见 `README.md`；验证记录见 `docs/VERIFICATION.md`。
