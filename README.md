# moui-sync

`moui-mbt/moui-sync` 是 GitHub 到 GitCode 的同步控制仓：GitHub Actions 定期把 `github.com/moui-mbt` 的仓库 refs 镜像到 `gitcode.com/moui-mbt`，并校验结果。同名的 GitCode `moui-mbt/moui-sync` 仓库保存这份控制仓的镜像与清单。

## 架构

- **运行位置**：GitHub Actions（本仓 `.github/workflows/sync.yml`）。
- **同步范围**：每个仓库的全部 branches、tags 和对应 commits。
- **目标仓库**：GitCode 组织 `moui-mbt` 下各自的独立仓库；缺失时由工作流通过 GitCode API 自动创建。
- **令牌**：GitCode PAT 仅存放在本 GitHub 仓库的 Actions secret `GITCODE_SYNC_TOKEN`，不写入仓库、清单或日志。
- **为什么不在 GitCode 上跑**：GitCode Action 的 `ATOMGIT_TOKEN` 只能访问当前仓库，探针跨仓 push 返回 `403 You are not allowed to push code to this project`；GitCode 的个人 token 不能直接写入其 Actions 密钥，因此由 GitHub Actions 持有 owner 的 PAT 并推送目标仓。

## 仓库清单

清单由 `mirrors.json` 维护；工作流也会读取 GitHub 组织的公开仓库列表，发现清单外的新仓库时自动推断 GitCode 路径并同步。

| GitHub `moui-mbt/` | GitCode `moui-mbt/` | 说明 |
| --- | --- | --- |
| `.github` | `dotgithub` | GitCode 规范化路径为 `dotgithub` |
| `deepseek-harness-desktop` | `deepseek-harness-desktop` | GitHub 源仓 archived，仍镜像 |
| `mo_creative` | `mo_creative` | |
| `mo_nexus` | `mo_nexus` | |
| `momark` | `momark` | |
| `mooffice` | `mooffice` | |
| `mospace` | `mospace` | |
| `moui_3d` | `moui_3d` | |
| `moui_example` | `moui_example` | |
| `moui_sun` | `moui_sun` | |
| `moui_tui` | `moui_tui` | |
| `moui_wgpu` | `moui_wgpu` | |
| `moui-sync` | `moui-sync` | 控制仓自身 |

## 同步机制

1. 读取 `mirrors.json`，并用 GitHub API 发现组织仓库。
2. 通过 GitCode API 确认目标仓存在；缺失时创建公开、未初始化的代码仓。
3. 只 fetch `refs/heads/*` 与 `refs/tags/*`，不使用 `refs/pull/*`。
4. 用 `git push --mirror --force` 更新 GitCode：GitHub 不存在的分支/标签会从镜像仓删除。
5. 用 `git ls-remote` 对比每个目标仓的 heads/tags 与源仓 refs；不一致即失败。

**不迁移**：Issues、Pull Requests/Merge Requests、Wiki、Releases、Stars、Fork、Webhook 与仓库设置。GitHub 归档状态也不会在 GitCode 复刻。

## 运行

自动运行：

```text
cron: 23 */6 * * *  (UTC；北京时间 03:23、09:23、15:23、21:23)
```

手动运行：

```bash
gh workflow run sync.yml -R moui-mbt/moui-sync
```

运行状态与审计：

- GitHub Actions：`https://github.com/moui-mbt/moui-sync/actions/workflows/sync.yml`
- 每次运行上传 `sync-report-<run_id>` artifact（`summary.md`、`status.json`），并在 job summary 输出逐仓结果。
- 本地执行脚本需设置 `GITCODE_SYNC_TOKEN`，例如从本机保存的 PAT 文件注入，不要把明文写进命令参数或仓库。

## 已知限制

- GitCode 默认分支需保持与 GitHub 一致；当前 13 个源仓均为 `main`，脚本不会修改默认分支设置。
- GitCode Git LFS 对象不会随普通 git refs 镜像；需要时另行同步 LFS。
- GitHub 组织 API 单页最多 100 个仓库；超过时需补分页。
- GitHub 组织的公开仓库列表使用匿名 API 发现，若被限流则回退到 `mirrors.json` 清单。

## 当前状态

**2026-12-19 首次同步通过**：workflow run `50482597660`（`workflow_dispatch`）在 4m16s 内完成；GitHub 公开仓库发现返回 13 个仓库，GitCode 逐仓写入并校验全部 `OK`。

| GitHub `moui-mbt/` | GitCode `moui-mbt/` | Branches | Tags | 结果 |
| --- | --- | ---: | ---: | --- |
| `.github` | `dotgithub` | 1 | 0 | OK |
| `deepseek-harness-desktop` | `deepseek-harness-desktop` | 1 | 1 | OK |
| `mo_creative` | `mo_creative` | 52 | 2 | OK |
| `mo_nexus` | `mo_nexus` | 7 | 0 | OK |
| `momark` | `momark` | 2 | 2 | OK |
| `mooffice` | `mooffice` | 1 | 0 | OK |
| `mospace` | `mospace` | 1 | 0 | OK |
| `moui_3d` | `moui_3d` | 1 | 0 | OK |
| `moui_example` | `moui_example` | 1 | 0 | OK |
| `moui_sun` | `moui_sun` | 3 | 1 | OK |
| `moui_tui` | `moui_tui` | 3 | 0 | OK |
| `moui_wgpu` | `moui_wgpu` | 1 | 1 | OK |
| `moui-sync` | `moui-sync` | 1 | 0 | OK |

独立复核：逐仓用 `git ls-remote --heads --tags` 对比 GitHub 与 GitCode，13/13 refs 集合一致。首次运行产物为 artifact `sync-report-50482597660`（`results.jsonl`、`status.json`、`summary.md`）。
