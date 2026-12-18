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

## 设置：按 provider 分组，只存 token

**仓库地址不写进设置**：一律从 `origin` 远程解析（scheme / host / 端口 / 项目路径全在里面），
origin 属于哪个平台就按哪个平台走。设置里只有「当前用哪个 provider」、GitHub 的认证方式和每组一个 token：

| 设置项 | 默认值 | 说明 |
| --- | --- | --- |
| `pull_requests/provider` | `github` | **全局**，只决定当前用哪个 provider。没显式选过就按 origin 推断 |
| `pull_requests/github/auth` | `token` | GitHub 认证方式：`gh` = 走 `gh` CLI；`token` = 走 REST + token |
| `pull_requests/github/token` | 空 | GitHub token（仅 `token` 模式用）。留空读 `GITHUB_TOKEN` |
| `pull_requests/gitlab/token` | 空 | GitLab token。留空读 `GITLAB_TOKEN` |

### GitHub 的两种认证方式

- **gh CLI**：所有 GitHub 请求都改走 `gh`（`gh pr list` / `gh pr view` / `gh pr merge` / `gh repo view` 等），
  自动带上 `-R owner/repo`（从 `origin` 解析）。需要本机已 `gh auth login`，插件不读 token。
- **token**：和以前一样走 REST `/repos/{owner}/{repo}/...`，token 取设置或 `GITHUB_TOKEN`。

默认 `token`，没装 gh 的机器不受影响；GitLab 没有这个选项，永远只显示 Token 行。

**没有仓库地址 / host / 默认分支字段**：

- 仓库路径、主机与端口全部来自 `origin`；origin 所属平台与当前 provider 不一致时视为未配置。
- 默认分支一律自动解析：先问 API 的 `default_branch`，失败退回
  `git symbolic-ref --short refs/remotes/origin/HEAD`，再退回 `git remote show origin` 的
  `HEAD branch:` 行。只在 tooltip 里使用，不提供手填。

### 设置窗口 = 配置组切换器

工具栏最右的**齿轮**打开设置窗口。窗口尺寸按内容自动计算（宽取表单最小宽度，高取各行之和），
再夹到屏幕可用区域与编辑器窗口的 90% 之内，所以窄窗口也不会裁切。

窗口按 provider 显示两到三行：**Provider 下拉**、GitHub 专有的**认证方式下拉**、**Token 输入**，放在同一个
`GridContainer`（2 列）里：左列是标签（`alignment = 0` 左对齐），右列是下拉与输入框，列宽一致、左右对齐。
认证方式选 `gh CLI` 时 Token 行整行隐藏，选 `token` 时显示；切到 GitLab 时该下拉隐藏、只留 Token 行。
token 那一行的标签 `Token` 本身就是链接按钮，点它打开当前 provider 的 token 创建页
（GitHub `/settings/tokens`，GitLab `/-/user_settings/personal_access_tokens`），不再另占一行。
不显示解析摘要（生效 provider、仓库、主机、默认分支、token 状态、另一组是否已配置）。

**没有「保存 / 取消」按钮，改了就生效**：

- 顶部 **Provider 下拉就是配置组切换器**：一选中就写回 `pull_requests/provider`、重建客户端并重拉列表；
- **认证方式下拉**同理：写回 `pull_requests/github/auth`、立刻同步 Token 行显隐、重建客户端并重拉列表；
- token 输入在 `text_changed` / `focus_exited` 时写回 `pull_requests/<provider>/token`（同一帧的逐字输入合并成一次），
  随即重建客户端；逐字输入时只重建、不回填输入框（否则光标会被顶回开头），失焦后再重拉一次列表；
  另一组的键一个字都不动；
- 关窗口只是收起，不回滚也不写盘（写盘已经发生在每次改动时）。
- 自动和手动刷新时弹出模态进度条，显示当前阶段与耗时。取消刷新会忽略迟到的结果，已发出的只读请求可能仍在后台完成。行详情仍异步补齐。确认切换分支后，下载和检出等步骤在后台执行，期间锁定编辑器，不中断工作区写入。

### 切到 GitLab

1. 把 `origin` 指向 GitLab 仓库（`git remote set-url origin https://<自建域名>:<端口>/<group>/<project>.git`）；
2. 点齿轮，把 **Provider** 下拉切成 `gitlab`——面板立刻按 GitLab 组重建（不保存也会立刻切）；
3. 填 token，或只设环境变量 `GITLAB_TOKEN`；
4. 列表立刻按新配置重拉，走 `/api/v4/projects/<URL 编码的路径>/merge_requests`。

也可以在 **编辑器 → 编辑器设置** 里直接改 `pull_requests/gitlab/token`，面板会立刻跟上。

### 旧键清理

早期版本用过 `pull_requests/<provider>/{repo,host,project_path,default_branch}`。插件启动时直接删掉这些键；
仓库改由 origin 决定，旧值不再迁移。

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

- `pr_provider.gd`：纯静态的配置解析——从 origin URL 推断 provider / host（保留端口，如
  `developer.coconut.is:3737`）/ 项目路径，合并 EditorSettings 里的 token 与环境变量，并提供默认分支的两条 git 兜底解析。
  host 与项目路径没有设置项，也不可覆盖：只用 origin 推导值。
- `pr_api_base.gd`：`@tool` 的 Node，负责 HTTPRequest 请求、token 头、错误文案、统一字段。
  请求走 `HTTPRequest` 的异步信号（`use_threads` 只让底层传输在线程里跑），
  等待与回调都在编辑器主线程，不阻塞编辑器，也不会让工作线程碰场景树。
- `github_api.gd` / `gitlab_api.gd`：两个 provider 的 URL 与字段映射，
  输出同一套字段（`number` / `head_branch` / `base_branch` / `draft` / `mergeable` …），UI 不区分 provider。
- `github_gh_api.gd`：继承 `github_api.gd`，只覆写「怎么发请求」与「怎么把 `gh --json` 的字段映射成同一套字段」，
  所以 gh CLI 模式与 REST 模式对 UI 完全等价。
- `pull_requests_panel.gd`：列表、确认框、破坏性 git 流程、设置窗口与 EditorSettings 同步。
- 原有 @tool 安全模式保留：`_still_alive()`、`_busy`、刷新 token 防竞态、破坏性操作确认框。

## 只有一个 Dock

- `plugin.gd` 里 `layout_key` 固定为 `PullRequestsDock`、`global = true`，面板是同一个实例；
  切 provider 只是给它换数据源（重建 API 客户端后重拉列表），不会新建 Dock 或面板。
- `_enter_tree()` 会先 `_prune_stale_docks()`：遍历编辑器控件树，把 layout_key 相同、
  或标题相同且装着 `PullRequestsPanel` 的旧 Dock 先 `remove_dock()` 再释放，然后才注册自己的。
  这样插件被反复停用/启用、脚本热重载都不会堆出第二个 Dock。
- 和别的插件（例如 zeus 里的 GitLab 版）同时启用时会出现两个 Dock，那是两个不同插件各自的 Dock；
  同一时间只应启用一个，或把另一个从 `editor_plugins.enabled` 里去掉。

## 许可证

如需分发，请自行补一个 `LICENSE` 文件。
