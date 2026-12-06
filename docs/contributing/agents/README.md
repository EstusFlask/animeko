# Animeko 分支与开发指南

本指南适用于 Animeko fork 的 `main`。Git 远端 `origin` 是 fork，`upstream` 是 `open-ani/animeko`。

## 分支职责

| 分支 | 职责 |
| --- | --- |
| `main` | fork 的日常开发基线。同步 `upstream/main`，集成 fork 最新的应用功能、bug 修复和相关测试。应用运行所需的依赖和项目配置随相应功能一起维护。 |
| `codex/ci-cd` | fork 的构建和发布分支。从 `main` 同步应用变更，在这里维护 runner、构建依赖准备、打包、发布和 CI 专用验证。需要构建 fork 时使用这个分支。 |
| 功能、验证与 PR 分支 | 每个分支承载一项新功能、一个修复或一项验证。更新已有 PR 时沿用它的源分支。准备上游 PR 时以目标分支为基线，通常是 `upstream/main`。 |

## 硬性限制

- **按职责写入分支。** `main` 只接收上游变更、应用变更及必要的依赖和测试，以及仅在 fork `main` 维护的 agent 文档。fork 专用 runner、依赖准备、打包、发布和 CI 验证由 `codex/ci-cd` 承载。应用代码与 fork CI 改动必须分提交。向构建分支同步时，只选取应用提交。
- **本指南只提交到 `origin/main`。** 本指南和 `AGENTS.md` 中的入口必须作为独立文档提交。向任何其他分支同步时，选取该分支需要的提交。跨分支同步前检查候选提交及其文件改动，排除含本指南或入口变更的提交。
- **PR 以实际目标分支为基线。** 更新已有 PR 之前，先核对 GitHub 上的目标分支和源分支。PR 只允许出现任务范围内的代码、测试、文档和必需依赖。fork 发布配置、个人工作流、实验产物和相邻功能分别留在各自分支。依赖其他 PR 时，明确记录依赖与纳入范围。
- **发现越界就暂停提交或推送。** 先把越界改动从本次提交或 PR 差异中移出，保留用户已有改动。如需重写已推送的分支历史来修复范围，先取得用户授权。

## 功能与修复

1. **定位工作。** 用 `git status --short --branch` 检查当前分支和现有改动。查看相关[贡献指南](../README.md)和[子系统文档](../code/)，找出正常入口、受影响平台和现有测试。独立开发或试验使用专用分支。
2. **实现和验证。** 修 bug 时先确认触发条件和预期行为，尽可能复现，再修根因并用针对性测试覆盖。新功能复用已有模块和入口，按受影响平台验证正常流程及相关边界。记录实际跑过的检查和仍待验证的场景。必要验证失败或缺失时，报告阻塞项，保持草稿或待验证状态。
3. **同步产品代码。** 将验证后的应用代码、必要依赖和测试集成到 `main`。需要构建 fork 时，将相关应用提交同步到 `codex/ci-cd`，并从该分支触发构建或发布。
4. **交接远端构建。** 确认推送成功且 GitHub Actions 已触发对应构建后，提供运行链接并结束任务。用户负责查看构建结果，并在失败时反馈。只有用户明确要求跟进时，才等待构建完成或领取产物。

## 提交和推送前检查

**提交前**执行 `git diff --cached --name-status`、`git diff --cached` 和 `git diff --cached --check`。确认暂存的每处改动属于同一任务，且空白检查通过。

**推送前**用实际目标分支替换下列命令中的 `BASE`。PR 使用 GitHub 上的目标分支，普通分支同步使用目标远端分支。

```sh
git log --oneline BASE..HEAD
git diff --name-status BASE...HEAD
git diff --check BASE...HEAD
git diff BASE...HEAD
```

确认每个提交和文件均符合目标分支职责。检查范围不符或命令失败时，先修正再推送。PR 说明写清行为变化、验证结果和仍待验证的范围。

**目标是 `origin/main` 以外的分支时**，额外检查 README 路径和 `AGENTS.md` 入口。前两条检查目标文件树，后两条检查本次带入的提交历史。四条输出都必须为空。`git grep` 找不到匹配时返回 `1`。

```sh
git ls-tree --name-only HEAD -- docs/contributing/agents/README.md
git grep -F 'docs/contributing/agents/README.md' HEAD -- AGENTS.md
git log --full-history --oneline BASE..HEAD -- docs/contributing/agents/README.md
git log --full-history -m --oneline -S'docs/contributing/agents/README.md' BASE..HEAD -- AGENTS.md
```
