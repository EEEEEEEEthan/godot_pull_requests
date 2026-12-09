# Pull Requests

一个 **Godot 4.8** 编辑器插件：左下角 Dock 里列出打开的 GitHub Pull Request（或 GitLab Merge Request），
支持在浏览器打开、合并、关闭、Ready/草稿切换，以及把本地分支对齐到 PR head。

远端读写全部走 REST API + token，**不依赖 `gh` CLI**；本地分支操作仍然只用 `git`。

## 功能

- **列 PR / MR** —— Dock 固定放在左下（`DOCK_SLOT_LEFT_BR`）。
- **标题是链接** —— 点击在浏览器打开；没有 URL 时退化成普通标签。
- **合并 / 关闭** —— 每行都有，确认后才执行。合并方式取自仓库设置
  （GitHub `allow_merge_commit` / `allow_squash_merge` / `allow_rebase_merge`，
  GitLab `squash_option` / `merge_method`），优先 merge > squash > rebase。草稿与冲突的 PR/MR 不能合并。
- **Ready 开关** —— GitHub 用 GraphQL 的 `convertPullRequestToDraft` / `markPullRequestReadyForReview`；
  GitLab 改标题前缀（`Draft:` / `WIP:` 等）。失败会还原开关。
- **切到默认分支** —— 工具栏第二个按钮（房子图标）。默认分支**不再写死 master**：
  先读仓库 API 的 `default_branch`，失败时退回
  `git symbolic-ref --short refs/remotes/origin/HEAD`，再退回 `git remote show origin` 的 `HEAD branch:` 行。
  tooltip 显示真实分支名（例如「切换到默认分支 main，并对齐 origin/main」）。
- **分支下拉** —— 列出全部本地与远程分支（`git for-each-ref`），切换前二次确认。
- **checkout PR head** —— 确认后 `git fetch origin pull/<n>/head`（GitLab 是 `refs/merge-requests/<n>/head`），
  再 `git reset --hard` + `git clean -fd`，最后 `git checkout -B <分支> FETCH_HEAD`。**破坏性操作**，会丢弃未提交改动。

## 依赖

- Godot **4.8+**（用到 `EditorDock` 与 `HTTPRequest.use_threads`）
- `git` 在 `PATH` 里
- 一个名为 `origin` 的远程（provider 与仓库路径都从它的 URL 推断）
- 可选：GitHub / GitLab token（没有也能读公开仓库的列表与详情，但合并、关闭、Ready 切换需要）
- **不需要 `gh`**

## 安装

### 作为 git submodule（推荐）

```bash
git submodule add https://github.com/EEEEEEEEthan/godot_pull_requests.git addons/godot_pull_requests
```

### 或者直接复制目录

1. 把本目录复制为 `res://addons/godot_pull_requests`
2. 打开 **项目 → 项目设置 → 插件**，启用 **Pull Requests**

## 设置：默认 GitHub，需要时显式切到 GitLab

四项设置都登记在 **编辑器设置**（`pull_requests/*`），同时也能在插件工具栏的**齿轮按钮**打开的设置窗口里改；
两边**双向同步**，改任一处都立即生效。

| 设置项 | 默认值 | 说明 |
| --- | --- | --- |
| `pull_requests/provider` | `github` | `github` 或 `gitlab`。**默认就是 github**，只有显式选成 `gitlab` 才会走 GitLab API |
| `pull_requests/host` | 空 | API 主机。留空时：GitHub 用 `https://api.github.com`（自定义主机自动补 `/api/v3`），GitLab 用 origin 的站点地址 |
| `pull_requests/project_path` | 空 | GitHub 是 `owner/repo`，GitLab 是 `group/sub/project`。留空则从 origin 推断 |
| `pull_requests/default_branch` | 空 | 手写默认分支（如 `release/2.0`）则优先于 API 推断；留空则自动解析 |
| `pull_requests/token` | 空 | token。留空时读环境变量 `GITHUB_TOKEN` / `GITLAB_TOKEN` |

### 切到 GitLab

1. 点 Dock 工具栏最右的**齿轮**，把 **Provider** 下拉切成 `gitlab`；
2. `API host` 留空（用 origin 的站点，例如 `https://gitlab.example.com`），或手填自建地址；
3. 填 `项目路径`（如 `ethan/zues`）和 token（也可以只设环境变量 `GITLAB_TOKEN`）；
4. **保存并刷新**。列表会改走 `/api/v4/projects/<URL 编码的路径>/merge_requests`。

也可以在 **编辑器 → 编辑器设置** 里搜 `pull_requests/provider` 直接把值改成 `gitlab`，面板会立刻跟上。

### token

- GitHub：classic token 勾 `repo`，fine-grained token 给 Contents / Pull requests 读写。
  请求头是 `Authorization: Bearer <token>` + `Accept: application/vnd.github+json`。
- GitLab：personal access token 勾 `api`。请求头是 `PRIVATE-TOKEN: <token>`。
- token 只存在编辑器设置里（或环境变量里），仓库里不含任何 token。

截图（GitHub 列表、设置窗口的 provider 下拉、切到 GitLab 后的设置与列表）见 PR 描述。

## 使用

1. 打开 **Pull Requests** Dock。
2. 顶部：刷新、切到默认分支、分支下拉、设置。
3. 点 **刷新** 拉列表（GitHub `GET /repos/{owner}/{repo}/pulls`，GitLab `GET /projects/:id/merge_requests`）。
4. 点标题打开浏览器；**合并** / **关闭** 都要二次确认。
5. **Ready** 开关切换草稿状态；行首的下载图标把本地分支对齐到该 PR/MR 的 head。

**警告**：切分支与对齐 PR head 都是破坏性的，会 `reset --hard` + `clean -fd`。先提交或 stash。

## 实现要点

- `pr_provider.gd`：纯静态的配置解析——从 origin URL 推断 provider / host / 项目路径，
  合并 EditorSettings、环境变量，并提供默认分支的两条 git 兜底解析。
- `pr_api_base.gd`：`@tool` 的 Node，负责 HTTPRequest 请求、token 头、错误文案、统一字段。
  请求走 `HTTPRequest` 的异步信号（`use_threads` 只让底层传输在线程里跑），
  等待与回调都在编辑器主线程，不阻塞编辑器，也不会让工作线程碰场景树。
- `github_api.gd` / `gitlab_api.gd`：两个 provider 的 URL 与字段映射，
  输出同一套字段（`number` / `head_branch` / `base_branch` / `draft` / `mergeable` …），UI 不区分 provider。
- `pull_requests_panel.gd`：列表、确认框、破坏性 git 流程、设置窗口与 EditorSettings 同步。
- 原有 @tool 安全模式保留：`_still_alive()`、`_busy`、刷新 token 防竞态、破坏性操作确认框。

## 许可证

如需分发，请自行补一个 `LICENSE` 文件。
