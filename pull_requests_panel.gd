@tool
extends VBoxContainer

## Pull Requests / Merge Requests 面板：列出 open PR（GitHub）或 MR（GitLab），
## 标题可在浏览器打开，支持合并 / 关闭 / Ready 切换，以及分支下拉切换与对齐 PR head。
##
## 远端读写全走 REST（provider 由设置项 `pull_requests/provider` 决定，默认 github），
## 不再依赖 `gh`。本地操作仍然只用 `git`。
## 默认分支不再写死 master/main：先问 API 的 default_branch，失败再退回 git 命令。

const _ACTION_CHECKOUT := "checkout"
const _ACTION_MERGE := "merge"
const _ACTION_CLOSE := "close"

const _CHECKOUT_KIND_PR := "pr"
const _CHECKOUT_KIND_BRANCH := "branch"
## UI 源标识；用中文避免与名为 local 的 remote 混组。
const _SOURCE_LOCAL := "本地"
const _REMOTE_ORIGIN := "origin"

const _Provider := preload("pr_provider.gd")
const _GitHubApi := preload("github_api.gd")
const _GitHubGhApi := preload("github_gh_api.gd")
const _GitLabApi := preload("gitlab_api.gd")
const _PrRow := preload("pr_row.gd")
const _PR_ROW_SCENE := preload("pr_row.tscn")

@onready var _branch_option: OptionButton = %BranchOptionButton
@onready var _refresh_button: Button = %RefreshButton
@onready var _list_container: VBoxContainer = %ListContainer
@onready var _empty_label: Label = %EmptyLabel
@onready var _confirm_dialog: ConfirmationDialog = %ConfirmDialog
@onready var _default_branch_button: Button = %DefaultBranchButton
@onready var _settings_button: Button = %SettingsButton
@onready var _settings_window: Window = %SettingsWindow
@onready var _provider_option: OptionButton = %ProviderOption
@onready var _token_input: LineEdit = %TokenInput
## 标签「token」本身就是按钮：点了打开当前 provider 的 token 创建页。
@onready var _token_label_button: LinkButton = %TokenLabelButton

## 交互锁定：确认框打开 / 切换、合并、关闭、Ready 进行中。列表刷新不占用这把锁。
var _busy: bool = false
const _Progress := preload("refresh_progress.gd")
var _progress: _Progress
var _refreshing := false
var _refresh_token := 0
## 插件卸载或面板退出时置位，阻止 await 后继续执行破坏性 git。
var _cancelled: bool = false
## 待执行的统一操作（切换 / 合并 / 关闭），确认框确认后使用。
var _pending_action: Dictionary = {}
## 重建 OptionButton 项时置位，避免 item_selected 误触发切换。
var _suppress_branch_selected: bool = false
var _external_reload_attempts := 0
## 当前 provider 客户端（github_api.gd / gitlab_api.gd），随配置重建。
var _api: Node = null
## 解析出的仓库路径（GitHub: owner/repo，GitLab: group/project）。
var _project_path := ""
## 仓库真实默认分支；空串表示还没解析成功。默认分支一律自动解析，没有手写项。
var _default_branch := ""
## 仓库允许的合并方式：merge / squash / rebase。
var _merge_method := "merge"
## 已解析出的默认分支缓存：`provider|仓库路径` → 分支名；重建客户端时不必重新「未解析」。
var _resolved_branches: Dictionary = {}
## 上次刷新失败时用的错误文案（避免重复弹同一个错）。
var _last_error := ""
## 设置窗口里正在编辑的那一组（草稿）；空串表示跟随当前生效的 provider。
var _draft_provider := ""
## 两组的草稿值：{github: {token}, gitlab: {token}}。窗口里改一处就立刻写回 EditorSettings。
var _draft_groups: Dictionary = {}
## token 输入逐字触发 text_changed，同一帧内的多次输入合并成一次重建。
var _token_commit_queued := false
## 上一次看到的 EditorSettings 快照，用来判断「编辑器设置里被改了」。
var _last_settings_snapshot := ""
## 面板自己在写 EditorSettings 时置位，避免 settings_changed 回调再触发一轮刷新。
var _syncing_settings := false


func _ready() -> void:
	_cancelled = false
	var branch_popup := _branch_option.get_popup()
	if not branch_popup.about_to_popup.is_connected(_on_branch_option_about_to_popup):
		branch_popup.about_to_popup.connect(_on_branch_option_about_to_popup)
	if not _confirm_dialog.confirmed.is_connected(_on_action_confirmed):
		_confirm_dialog.confirmed.connect(_on_action_confirmed)
	if not _confirm_dialog.canceled.is_connected(_on_action_canceled):
		_confirm_dialog.canceled.connect(_on_action_canceled)
	_rebuild_branch_options()
	_settings_button.icon = EditorInterface.get_editor_theme().get_icon(&"Tools", &"EditorIcons")
	_fit_provider_option()
	_apply_provider_config()
	_last_settings_snapshot = _settings_snapshot()
	# 编辑器设置里改了 provider / host / 路径 / 默认分支 / token，面板立刻跟上。
	var settings := EditorInterface.get_editor_settings()
	if settings != null and settings.has_signal("settings_changed"):
		if not settings.is_connected("settings_changed", _on_editor_settings_changed):
			settings.connect("settings_changed", _on_editor_settings_changed)
	# 等进入场景树后再拉列表，避免 Dock 尚未挂载时发起网络请求。
	call_deferred("_refresh_prs")


func _process(delta: float) -> void:
	if _refreshing and is_instance_valid(%RefreshIcon):
		%RefreshIcon.pivot_offset = %RefreshIcon.size * 0.5
		%RefreshIcon.rotation -= delta * TAU
	if not _refreshing:
		set_process(false)


func _exit_tree() -> void:
	cancel_operations()


## 插件卸载或面板退出时调用：阻止后续破坏性 git，并断开确认框信号。
func cancel_operations() -> void:
	_cancelled = true
	_refresh_token += 1
	_close_progress()
	_pending_action.clear()
	if is_instance_valid(_settings_window) and _settings_window.visible:
		_settings_window.hide()
	if is_instance_valid(_confirm_dialog):
		if _confirm_dialog.confirmed.is_connected(_on_action_confirmed):
			_confirm_dialog.confirmed.disconnect(_on_action_confirmed)
		if _confirm_dialog.canceled.is_connected(_on_action_canceled):
			_confirm_dialog.canceled.disconnect(_on_action_canceled)
		if _confirm_dialog.visible:
			_confirm_dialog.hide()


func _still_alive() -> bool:
	return (not _cancelled) and is_instance_valid(self) and is_inside_tree()


## await 一帧以刷新 UI；若面板已卸载则返回 false。
func _yield_ui() -> bool:
	if not _still_alive():
		return false
	await get_tree().process_frame
	return _still_alive()


## 刷新时由模态窗口接管输入。
func _sync_refresh_button() -> void:
	var disabled := _busy or _refreshing
	_refresh_button.disabled = disabled
	_settings_button.disabled = _busy
	%RefreshIcon.modulate = Color(1, 1, 1, 0.4 if disabled else 1.0)


func _set_status(message: String, is_error: bool = false) -> void:
	if is_error and not message.is_empty():
		if message != _last_error:
			push_error(message)
		_last_error = message
	elif not is_error:
		_last_error = ""


func _set_busy(busy: bool) -> void:
	_busy = busy
	if is_instance_valid(_branch_option):
		if busy:
			_branch_option.disabled = true
		else:
			# 取消确认 / checkout 失败后，选中项可能停在用户点过的分支，需回到真实当前分支。
			_rebuild_branch_options()
			if is_instance_valid(_branch_option):
				_branch_option.disabled = false
	_default_branch_button.disabled = busy
	_sync_refresh_button()
	if not is_instance_valid(_list_container):
		return
	for child in _list_container.get_children():
		if child == _empty_label:
			continue
		var row := child as _PrRow
		if row != null:
			row.set_busy(busy)
		elif child.has_method("set_busy"):
			# @tool 热重载后脚本身份可能对不上 as _PrRow，退回按方法调用。
			child.call("set_busy", busy)


# ---- provider 配置 ----

## 把两组草稿 + 正在看的那一组拼成 resolve 的输入。
## 设置窗口开着时用草稿（含未保存的输入）；关掉时直接用 EditorSettings，避免草稿里的
## 「正在编辑的那一组」把生效 provider 带偏。
func _draft_settings() -> Dictionary:
	var stored := _Provider.read_settings()
	if _draft_groups.is_empty() or not (is_instance_valid(_settings_window) and _settings_window.visible):
		return stored
	var provider := _draft_provider
	if not _Provider.is_known_provider(provider):
		provider = str(stored.get("provider", _Provider.DEFAULT_PROVIDER))
	if not _Provider.is_known_provider(provider):
		provider = _Provider.DEFAULT_PROVIDER
	return {"provider": provider, "groups": _draft_groups.duplicate(true)}


## 读设置与 origin，重建 API 客户端，并同步工具栏文案。
## 用的是「正在看的那一组」的草稿值，所以下拉一选中就立刻走那一组的配置。
## 仓库一律由 origin 解析（设置里只有 token）；默认分支也一律自动解析，没有手写项。
func _apply_provider_config() -> void:
	var config := _Provider.resolve(_read_origin_url(), _draft_settings())
	_project_path = str(config.get("project_path", ""))
	var provider := str(config.get("provider", _Provider.DEFAULT_PROVIDER))
	# 用 site（含 scheme 与端口）当客户端主机，裸路径时退回 origin 的主机，再退回空（用 provider 默认）。
	# GitHub 的认证方式（默认 token）：gh CLI 走 github_gh_api.gd，token 走 REST。
	var auth := str(config.get("auth", ""))
	var host := str(config.get("site", ""))
	if host.is_empty():
		host = str(config.get("host", ""))
	var token := str(config.get("token", ""))
	_api = _make_api(provider, auth)
	_api.name = "PullRequestsApi"
	add_child(_api)
	_api.configure(provider, host, _project_path, token)
	# 已解析出的默认分支按 provider+仓库缓存，重建客户端时不要退回「未解析」。
	var branch_key := provider + "|" + _project_path
	if _resolved_branches.has(branch_key):
		_default_branch = str(_resolved_branches[branch_key])
	else:
		_default_branch = ""
	_merge_method = "merge"
	_update_default_branch_button()
	# 设置窗口开着就别动它：用户的编辑（含未保存的输入）原样保留。
	if is_instance_valid(_settings_window) and _settings_window.visible:
		return
	_load_draft_groups()
	_draft_provider = provider
	_sync_settings_fields(config)


func _read_origin_url() -> String:
	var result := _run_git(PackedStringArray(["remote", "get-url", _REMOTE_ORIGIN]))
	if not bool(result["ok"]):
		return ""
	return str(result["output"]).strip_edges()


func _make_api(provider: String, auth: String = "") -> Node:
	if provider == _Provider.PROVIDER_GITLAB:
		return _GitLabApi.new()
	# gh 模式不读设置里的 token，凭据全交给 gh 自己的登录态。
	if auth == _Provider.AUTH_GH:
		return _GitHubGhApi.new()
	return _GitHubApi.new()


func _provider_name() -> String:
	return "GitLab" if _api != null and str(_api.get("provider")) == _Provider.PROVIDER_GITLAB else "GitHub"


func _pr_noun() -> String:
	return "MR" if _provider_name() == "GitLab" else "PR"


func _pr_noun_plural() -> String:
	return "Merge Request" if _provider_name() == "GitLab" else "Pull Request"


## provider 下拉：按最长项算出最小宽度，并把左右内边距加宽一点。
## 主题里的 normal 内边距只有 8px，窄窗口下文字会紧贴边框；
## 这里复制一份样式只给这个下拉用，不改全局主题，也不改配色。
const _OPTION_EXTRA_PADDING := 8.0


func _fit_provider_option() -> void:
	if not is_instance_valid(_provider_option):
		return
	var font := _provider_option.get_theme_font("font")
	var font_size := _provider_option.get_theme_font_size("font_size")
	var widest := 0.0
	for index in _provider_option.item_count:
		var size := font.get_string_size(
				_provider_option.get_item_text(index), HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x
		widest = max(widest, size)
	_widen_option_styleboxes()
	var style := _provider_option.get_theme_stylebox("normal")
	var padding := 0.0
	if style != null:
		padding = style.get_content_margin(SIDE_LEFT) + style.get_content_margin(SIDE_RIGHT)
	var arrow := _provider_option.get_theme_icon("arrow")
	var arrow_width := float(arrow.get_width()) if arrow != null else 0.0
	var extra := _provider_option.get_theme_constant("h_separation")
	var needed := int(ceil(widest + padding + arrow_width + extra * 2.0))
	_provider_option.custom_minimum_size = Vector2(max(120, needed), 0)


## 复制 normal / hover / pressed / focus 四个状态样式，左右各加一点内边距。
func _widen_option_styleboxes() -> void:
	for state in ["normal", "hover", "pressed", "focus", "disabled"]:
		var original := _provider_option.get_theme_stylebox(state)
		if original == null:
			continue
		var copy := original.duplicate() as StyleBox
		if copy == null:
			continue
		copy.content_margin_left = original.get_content_margin(SIDE_LEFT) + _OPTION_EXTRA_PADDING
		copy.content_margin_right = original.get_content_margin(SIDE_RIGHT) + _OPTION_EXTRA_PADDING
		copy.content_margin_top = original.get_content_margin(SIDE_TOP)
		copy.content_margin_bottom = original.get_content_margin(SIDE_BOTTOM)
		_provider_option.add_theme_stylebox_override(state, copy)


## 工具栏「切到默认分支」按钮：tooltip 直接显示解析出的真实分支名。
func _update_default_branch_button() -> void:
	if not is_instance_valid(_default_branch_button):
		return
	if _default_branch.is_empty():
		_default_branch_button.tooltip_text = "切换到仓库默认分支（尚未解析到默认分支，点击后重试）"
	else:
		_default_branch_button.tooltip_text = "切换到默认分支 %s，并对齐 origin/%s" % [
			_default_branch,
			_default_branch,
		]


## 设置窗口回填：只显示当前 provider 那一组。
func _sync_settings_fields(config: Dictionary) -> void:
	var provider := _draft_provider if not _draft_provider.is_empty() else str(
			config.get("provider", _Provider.DEFAULT_PROVIDER))
	if is_instance_valid(_provider_option):
		_provider_option.select(0 if provider == _Provider.PROVIDER_GITHUB else 1)
	_fill_provider_fields(provider)


## 用草稿两组 + 指定 provider 解析一次，拿到这一组最终会用的仓库与主机。
func _preview_group(provider: String) -> Dictionary:
	var settings := _draft_settings()
	settings["provider"] = provider
	return _Provider.resolve(_read_origin_url(), settings)


## 把某一组的 token 草稿写进输入框，顺带更新「token」按钮要打开的创建页；
## 另一组不受影响。仓库地址不在这里出现——一律走 origin。
func _fill_provider_fields(provider: String) -> void:
	var group: Dictionary = _draft_groups.get(provider, _Provider.empty_group(provider))
	var preview := _preview_group(provider)
	_sync_auth_fields(provider, _Provider.normalize_auth(str(group.get("auth", _Provider.DEFAULT_AUTH))))
	if is_instance_valid(_token_input):
		_token_input.text = str(group.get("token", ""))
		_token_input.placeholder_text = "留空则读环境变量 " + str(
				_Provider.ENV_TOKENS.get(provider, ""))
	if is_instance_valid(_token_label_button):
		# 回退站点只在本组确实对应 origin 时才用：否则 GitHub 组会拿到
		# GitLab 自建站的地址，反之亦然。
		var inferred: Dictionary = preview.get("inferred", {})
		var fallback_site := ""
		if str(inferred.get("provider", "")) == provider:
			fallback_site = str(inferred.get("site", ""))
		var page_url := _Provider.token_page_url(
				provider,
				str(preview.get("site", "")),
				fallback_site)
		_token_label_button.uri = page_url
		_token_label_button.tooltip_text = "打开 %s" % page_url


## 认证方式那一行 + token 那一行的显隐：GitLab 组没有认证行；
## GitHub 组选 gh CLI 时把 token 整行藏起来，选 token 时才出现。
## 两行的标签都留在 GridContainer 里，只是 visible=false——这样列宽与对齐不变。
func _sync_auth_fields(provider: String, auth: String) -> void:
	var is_github := provider == _Provider.PROVIDER_GITHUB
	# 不用 @onready 强类型引用：@tool 下按类型找节点偶尔会漏掉，这里按名字取最稳。
	var auth_label := _settings_root().get_node_or_null("AuthLabel") as Control
	var auth_option := _settings_root().get_node_or_null("AuthOption") as OptionButton
	if is_instance_valid(auth_label):
		auth_label.visible = is_github
	if is_instance_valid(auth_option):
		auth_option.visible = is_github
		var index := 0 if _Provider.normalize_auth(auth) == _Provider.AUTH_GH else 1
		if auth_option.selected != index:
			auth_option.select(index)
	var show_token := (not is_github) or _Provider.normalize_auth(auth) == _Provider.AUTH_TOKEN
	# token 那一行：标签是 MarginContainer（TokenLabelRow），输入框是 LineEdit，两个一起显隐。
	var token_row := _settings_root().get_node_or_null("TokenLabelRow") as Control
	if is_instance_valid(token_row):
		token_row.visible = show_token
	if is_instance_valid(_token_input):
		_token_input.visible = show_token


## 设置窗口里那个 2 列 GridContainer（Fields）；找不到时返回面板自己，节点查找安全失败。
func _settings_root() -> Node:
	if not is_instance_valid(_settings_window):
		return self
	var margin := _settings_window.get_node_or_null("Margin")
	if margin == null:
		return self
	var content := margin.get_node_or_null("Content")
	if content == null:
		return self
	var fields := content.get_node_or_null("Fields")
	return fields if fields != null else self


## 认证方式下拉当前的选中项（按节点名取，和 _sync_auth_fields 一致）。
func _selected_auth() -> String:
	var auth_option := _settings_root().get_node_or_null("AuthOption") as OptionButton
	if is_instance_valid(auth_option):
		return _Provider.AUTH_GH if auth_option.selected == 0 else _Provider.AUTH_TOKEN
	return _Provider.DEFAULT_AUTH


## 把 token 收进「正在编辑的那一组」的草稿。
func _store_provider_fields() -> void:
	var provider := _draft_provider
	if provider.is_empty():
		provider = _Provider.DEFAULT_PROVIDER
	var group: Dictionary = _draft_groups.get(provider, _Provider.empty_group(provider)).duplicate(true)
	group["token"] = _token_input.text.strip_edges()
	# 认证方式只有 GitHub 组有，GitLab 组不要凭空塞一个键。
	if provider == _Provider.PROVIDER_GITHUB:
		group["auth"] = _selected_auth()
	_draft_groups[provider] = group

## 下拉当前选的认证方式；拿不到时回落默认 token。



# ---- git / 进程 ----

func _project_dir() -> String:
	return ProjectSettings.globalize_path("res://").rstrip("/").rstrip("\\")


func _has_newline(value: String) -> bool:
	return value.contains("\n") or value.contains("\r")


## 直接 OS.execute，不经 shell。
static func _execute(executable: String, arguments: PackedStringArray) -> Dictionary:
	var output: Array = []
	var exit_code := OS.execute(executable, arguments, output, true)
	var joined := "\n".join(output).strip_edges()
	var result := {
		"ok": exit_code == 0,
		"exit_code": exit_code,
		"output": joined,
		"error": "",
	}
	if exit_code == -1:
		result["error"] = "无法启动进程：%s（请确认已安装并在 PATH 中）" % executable
	elif exit_code != 0:
		result["error"] = joined if not joined.is_empty() else (
			"%s 失败（退出码 %d）" % [executable, exit_code]
		)
	return result


## git -C <project_dir> ...
func _run_git(arguments: PackedStringArray) -> Dictionary:
	var args := PackedStringArray(["-C", _project_dir()])
	args.append_array(arguments)
	return _execute("git", args)


## 后台只运行进程，节点和 UI 都由主线程访问。
class GitJob extends RefCounted:
	signal completed
	var task: int
	var result: Dictionary

	func run(command: Callable) -> void:
		task = WorkerThreadPool.add_task(_work.bind(command))

	func _work(command: Callable) -> void:
		result = command.call()
		_done.call_deferred()

	func _done() -> void:
		WorkerThreadPool.wait_for_task_completion(task)
		completed.emit()


func _git_async(arguments: PackedStringArray) -> Dictionary:
	var args := PackedStringArray(["-C", _project_dir()])
	args.append_array(arguments)
	var job := GitJob.new()
	job.run(_execute.bind("git", args))
	await job.completed
	return job.result


func _clear_list_rows() -> void:
	for child in _list_container.get_children():
		if child == _empty_label:
			continue
		_list_container.remove_child(child)
		child.queue_free()


## 当前已检出的本地分支名；游离 HEAD 或失败时返回空串。
func _read_current_local_branch() -> String:
	var current := _run_git(PackedStringArray(["branch", "--show-current"]))
	if current["ok"]:
		var name := str(current["output"]).strip_edges()
		if not name.is_empty() and not _has_newline(name):
			return name
	return ""


func _read_current_branch_label() -> String:
	var name := _read_current_local_branch()
	if not name.is_empty():
		return name
	var short_sha := _run_git(PackedStringArray(["rev-parse", "--short", "HEAD"]))
	if short_sha["ok"]:
		var sha := str(short_sha["output"]).strip_edges()
		if not sha.is_empty() and not _has_newline(sha):
			return "游离 HEAD（%s）" % sha
	return "游离 HEAD"


## 枚举 refs/heads 与 refs/remotes，按 source 分组；跳过 */HEAD。
## 返回 { "ok": bool, "error": String, "sources": Dictionary }。
func _collect_branches_by_source() -> Dictionary:
	var result := _run_git(PackedStringArray([
		"for-each-ref",
		"--format=%(refname)",
		"refs/heads/",
		"refs/remotes/",
	]))
	if not result["ok"]:
		return {
			"ok": false,
			"error": str(result["error"]),
			"sources": {},
		}

	var grouped: Dictionary = {}
	for line in str(result["output"]).split("\n", false):
		var refname := line.strip_edges()
		if refname.is_empty() or _has_newline(refname):
			continue
		if refname.begins_with("refs/heads/"):
			var local_branch := refname.substr("refs/heads/".length())
			if local_branch.is_empty() or local_branch.ends_with("/HEAD"):
				continue
			_append_branch_for_source(grouped, _SOURCE_LOCAL, local_branch)
		elif refname.begins_with("refs/remotes/"):
			var remote_path := refname.substr("refs/remotes/".length())
			if remote_path.is_empty() or remote_path.ends_with("/HEAD"):
				continue
			var slash := remote_path.find("/")
			if slash <= 0 or slash >= remote_path.length() - 1:
				continue
			var remote_name := remote_path.substr(0, slash)
			var remote_branch := remote_path.substr(slash + 1)
			if remote_name.is_empty() or remote_branch.is_empty():
				continue
			if _has_newline(remote_name) or _has_newline(remote_branch):
				continue
			_append_branch_for_source(grouped, remote_name, remote_branch)
	return {
		"ok": true,
		"error": "",
		"sources": grouped,
	}


func _append_branch_for_source(grouped: Dictionary, source: String, branch: String) -> void:
	if not grouped.has(source):
		grouped[source] = []
	var branches: Array = grouped[source]
	if not branches.has(branch):
		branches.append(branch)


func _sorted_source_names(grouped: Dictionary) -> Array:
	var source_names: Array = grouped.keys()
	source_names.sort_custom(func(a: Variant, b: Variant) -> bool:
		var left := str(a)
		var right := str(b)
		if left == _SOURCE_LOCAL:
			return true
		if right == _SOURCE_LOCAL:
			return false
		return left < right
	)
	return source_names


func _on_branch_option_about_to_popup() -> void:
	if _busy or _cancelled:
		return
	_rebuild_branch_options()


## 扁平列出全部本地/远程分支，并选中当前本地分支（对不上则在最前加禁用的当前标签）。
func _rebuild_branch_options() -> void:
	if not is_instance_valid(_branch_option):
		return
	_suppress_branch_selected = true
	_fill_branch_options()
	_suppress_branch_selected = false


func _fill_branch_options() -> void:
	_branch_option.clear()

	var collection := _collect_branches_by_source()
	if not collection["ok"]:
		var error_message := str(collection["error"])
		if error_message.is_empty():
			error_message = "git for-each-ref 失败"
		_set_status("枚举分支失败：" + error_message, true)
		_add_disabled_branch_item("枚举失败：" + error_message)
		_branch_option.select(0)
		return

	var grouped: Dictionary = collection["sources"]
	var source_names := _sorted_source_names(grouped)
	if source_names.is_empty():
		_add_disabled_branch_item("（无可用分支）")
		_branch_option.select(0)
		return

	var current_local := _read_current_local_branch()
	var has_local_match := false
	if not current_local.is_empty() and grouped.has(_SOURCE_LOCAL):
		var local_branches: Array = grouped[_SOURCE_LOCAL]
		has_local_match = local_branches.has(current_local)

	# 游离 HEAD 或当前名对不上本地项：最前加禁用标签，供 OptionButton 显示。
	if not has_local_match:
		_add_disabled_branch_item(_read_current_branch_label())

	var select_index := 0 if not has_local_match else -1
	for source_name in source_names:
		var branches: Array = grouped[source_name].duplicate()
		if branches.is_empty():
			continue
		branches.sort()
		var source := str(source_name)
		for branch_name in branches:
			var branch := str(branch_name)
			if branch.is_empty():
				continue
			var label := branch if source == _SOURCE_LOCAL else "%s/%s" % [source, branch]
			_branch_option.add_item(label)
			var idx := _branch_option.item_count - 1
			_branch_option.set_item_metadata(idx, {
				"kind": _CHECKOUT_KIND_BRANCH,
				"source": source,
				"branch": branch,
			})
			_branch_option.set_item_auto_translate_mode(idx, Node.AUTO_TRANSLATE_MODE_DISABLED)
			if has_local_match and source == _SOURCE_LOCAL and branch == current_local:
				select_index = idx

	if _branch_option.item_count <= 0:
		_add_disabled_branch_item("（无可用分支）")
		_branch_option.select(0)
		return
	if select_index >= 0:
		_branch_option.select(select_index)


func _add_disabled_branch_item(label: String) -> void:
	_branch_option.add_item(label)
	var idx := _branch_option.item_count - 1
	_branch_option.set_item_disabled(idx, true)
	_branch_option.set_item_auto_translate_mode(idx, Node.AUTO_TRANSLATE_MODE_DISABLED)


func _on_branch_item_selected(index: int) -> void:
	if _suppress_branch_selected or _busy or _cancelled:
		return
	if not is_instance_valid(_branch_option):
		return
	if index < 0 or index >= _branch_option.item_count:
		_rebuild_branch_options()
		return
	if _branch_option.is_item_disabled(index) or _branch_option.is_item_separator(index):
		_rebuild_branch_options()
		return
	var metadata: Variant = _branch_option.get_item_metadata(index)
	if typeof(metadata) != TYPE_DICTIONARY:
		_rebuild_branch_options()
		return
	var checkout: Dictionary = metadata
	# 已在该本地分支上则不弹确认。
	if (
			str(checkout.get("source", "")) == _SOURCE_LOCAL
			and str(checkout.get("branch", "")) == _read_current_local_branch()
			and not str(checkout.get("branch", "")).is_empty()
	):
		return
	_request_checkout(checkout)


# ---- 列表刷新 ----

func _show_progress(message: String, can_cancel: bool = false) -> void:
	if not is_instance_valid(_progress):
		_progress = _Progress.new()
		var parent: Node = _settings_window if _settings_window.visible else EditorInterface.get_base_control()
		parent.add_child(_progress)
		_progress.cancelled.connect(_cancel_refresh)
	_progress.stage(message, can_cancel)


func _close_progress() -> void:
	if is_instance_valid(_progress):
		_progress.hide()
		_progress.queue_free()
	_progress = null


func _cancel_refresh() -> void:
	if not _refreshing:
		return
	_refresh_token += 1
	_reset_refresh()


func _reset_refresh() -> void:
	_close_progress()
	_refreshing = false
	%RefreshIcon.rotation = 0.0
	_sync_refresh_button()


func _refresh_prs() -> void:
	if _cancelled or _busy:
		return
	# 刷新途中改 provider / token 会重启一轮：旧请求作废，按新配置重来。
	if _refreshing:
		_refreshing = false
		_refresh_token += 1
	if _api == null:
		_apply_provider_config()
	_refreshing = true
	_refresh_token += 1
	var token := _refresh_token
	%RefreshIcon.rotation = 0.0
	_sync_refresh_button()
	set_process(true)
	if _project_path.is_empty():
		_finish_refresh({
			"token": token,
			"ok": false,
			"error": "无法从 origin 解析仓库路径，请检查远程地址或设置里的项目路径",
		})
		return
	_show_progress("1 / 3　正在读取仓库信息…", true)
	if not await _yield_ui() or token != _refresh_token:
		return
	await _load_repository_info(token)
	if _cancelled or token != _refresh_token:
		return
	_show_progress("2 / 3　正在获取打开的 %s…" % _pr_noun_plural(), true)
	var result: Dictionary = await _api.list_open()
	if not _still_alive() or token != _refresh_token:
		return
	result["token"] = token
	_finish_refresh(result)


## 默认分支与合并方式：只成功一次就缓存；失败不打断列表。
func _load_repository_info(token: int) -> void:
	if _api == null:
		return
	var result: Dictionary = await _api.fetch_repository_info()
	if not _still_alive() or token != _refresh_token:
		return
	if bool(result.get("ok", false)):
		var info: Dictionary = result.get("data", {})
		var branch := str(info.get("default_branch", "")).strip_edges()
		if not branch.is_empty() and not _has_newline(branch):
			_set_default_branch(branch)
		var method := str(info.get("merge_method", "merge"))
		if method == "squash" or method == "rebase":
			_merge_method = method
		else:
			_merge_method = "merge"
		_update_default_branch_button()
		return


## 兜底 1：origin/HEAD 的符号引用；兜底 2：`git remote show origin` 的 HEAD branch 行。
func _resolve_default_branch_from_git() -> void:
	if not _default_branch.is_empty():
		return
	var symbolic := _run_git(PackedStringArray([
		"symbolic-ref",
		"--short",
		"refs/remotes/origin/HEAD",
	]))
	if symbolic["ok"]:
		var from_ref := _Provider.default_branch_from_symbolic_ref(str(symbolic["output"]))
		if not from_ref.is_empty():
			_set_default_branch(from_ref)
			_update_default_branch_button()
			return
	_show_progress("正在查询远端默认分支…")
	var shown := await _git_async(PackedStringArray(["remote", "show", _REMOTE_ORIGIN]))
	if not _still_alive():
		return
	_close_progress()
	if shown["ok"]:
		var from_show := _Provider.default_branch_from_remote_show(str(shown["output"]))
		if not from_show.is_empty():
			_set_default_branch(from_show)
			_update_default_branch_button()


## 记下解析出的默认分支，并按 provider+仓库缓存，便于重建客户端后复用。
func _set_default_branch(branch: String) -> void:
	_default_branch = branch
	if _default_branch.is_empty():
		return
	var provider := "github" if _api == null else str(_api.get("provider"))
	_resolved_branches[provider + "|" + _project_path] = _default_branch


func _finish_refresh(result: Dictionary) -> void:
	_show_progress("3 / 3　正在更新列表…", true)
	if not await _yield_ui() or result["token"] != _refresh_token:
		return
	_reset_refresh()
	if not bool(result.get("ok", false)):
		_empty_label.text = "加载失败"
		_empty_label.visible = true
		_clear_list_rows()
		_set_status("加载 %s 失败：%s" % [_pr_noun_plural(), str(result.get("error", ""))], true)
		return
	var data: Variant = result.get("data", null)
	if typeof(data) != TYPE_ARRAY:
		_empty_label.text = "解析失败"
		_empty_label.visible = true
		_clear_list_rows()
		_set_status("无法解析 %s 返回的 JSON 数组" % _provider_name(), true)
		return
	var open_prs: Array = data
	_clear_list_rows()
	if open_prs.is_empty():
		_empty_label.text = "暂无打开的 " + _pr_noun_plural()
		_empty_label.visible = true
		_set_status("")
		return
	_empty_label.visible = false
	var checked_out_branch := _read_current_local_branch()
	for pr in open_prs:
		if typeof(pr) != TYPE_DICTIONARY:
			continue
		_make_pr_row(pr, checked_out_branch)
	_set_status("")


func _make_pr_row(pr: Dictionary, checked_out_branch: String) -> void:
	var row := _PR_ROW_SCENE.instantiate() as _PrRow
	if row == null:
		push_error("无法实例化 PR 行场景 pr_row.tscn")
		return
	row.merge_requested.connect(_on_merge_pr_pressed)
	row.close_requested.connect(_on_close_pr_pressed)
	row.checkout_requested.connect(_on_checkout_pr_pressed)
	row.link_opened.connect(_on_pr_link_pressed)
	row.action_finished.connect(_on_row_action_finished)
	_list_container.add_child(row)
	row.show_pull_request(pr, _api, checked_out_branch)


func _on_pr_link_pressed(number: int) -> void:
	if _busy or _cancelled:
		return
	_set_status("已在浏览器中打开 %s #%d" % [_pr_noun(), number])


# ---- 行按钮 → 确认框 ----

func _on_checkout_pr_pressed(pr: Dictionary) -> void:
	if _busy or _cancelled:
		return
	var number: int = int(pr.get("number", 0))
	var branch := str(pr.get("head_branch", ""))
	if number <= 0:
		_set_status("无效的 %s 编号，无法切换" % _pr_noun(), true)
		return
	if branch.is_empty():
		_set_status("%s #%d 缺少分支名，无法切换" % [_pr_noun(), number], true)
		return
	if _has_newline(branch):
		_set_status("%s #%d 的分支名含换行，已拒绝切换" % [_pr_noun(), number], true)
		return
	_request_checkout({
		"kind": _CHECKOUT_KIND_PR,
		"number": number,
		"display_id": str(pr.get("display_id", "#%d" % number)),
		"title": str(pr.get("title", "")),
		"branch": branch,
		"ref": _api.checkout_ref(number, branch) if _api != null else "",
	})


func _on_merge_pr_pressed(pr: Dictionary) -> void:
	if _busy or _cancelled:
		return
	var number: int = int(pr.get("number", 0))
	if number <= 0:
		_set_status("无效的 %s 编号，无法合并" % _pr_noun(), true)
		return
	if bool(pr.get("draft", false)):
		_set_status("草稿 %s 不能合并" % _pr_noun(), true)
		return
	if str(pr.get("mergeable", "")) == "CONFLICTING":
		_set_status("此 %s 有合并冲突，无法合并" % _pr_noun(), true)
		return
	_popup_pending_action({
		"type": _ACTION_MERGE,
		"number": number,
		"display_id": str(pr.get("display_id", "#%d" % number)),
		"title": str(pr.get("title", "")),
		"base": str(pr.get("base_branch", "")),
	})


func _on_close_pr_pressed(pr: Dictionary) -> void:
	if _busy or _cancelled:
		return
	var number: int = int(pr.get("number", 0))
	if number <= 0:
		_set_status("无效的 %s 编号，无法关闭" % _pr_noun(), true)
		return
	_popup_pending_action({
		"type": _ACTION_CLOSE,
		"number": number,
		"display_id": str(pr.get("display_id", "#%d" % number)),
		"title": str(pr.get("title", "")),
	})


## 工具栏「默认分支」按钮：切到仓库真实默认分支（API 解析，git 兜底）。
func checkout_default_branch() -> void:
	if _busy or _cancelled or _refreshing:
		return
	if _default_branch.is_empty():
		await _resolve_default_branch_from_git()
		if not _still_alive():
			return
	if _default_branch.is_empty():
		_set_status("还没解析到默认分支（可点刷新重试，或手动从下拉里选）", true)
		return
	_request_checkout({
		"kind": _CHECKOUT_KIND_BRANCH,
		"source": _REMOTE_ORIGIN,
		"branch": _default_branch,
	})


func _request_checkout(checkout: Dictionary) -> void:
	if _busy or _cancelled:
		return
	var action := checkout.duplicate(true)
	action["type"] = _ACTION_CHECKOUT
	_popup_pending_action(action)


## 按操作类型配置确认框并弹出；确认/取消走统一 handler。
func _popup_pending_action(action: Dictionary) -> void:
	if _busy or _cancelled:
		return
	var action_type := str(action.get("type", ""))
	if action_type == _ACTION_CHECKOUT:
		var kind := str(action.get("kind", ""))
		if kind == _CHECKOUT_KIND_PR:
			var display_id := str(action.get("display_id", ""))
			var title := str(action.get("title", ""))
			var branch := str(action.get("branch", ""))
			var ref := str(action.get("ref", ""))
			_confirm_dialog.title = "确认切换分支"
			_confirm_dialog.ok_button_text = "丢弃并切换"
			_confirm_dialog.dialog_text = (
				"即将切换到 %s「%s」的分支：\n" % [display_id, title]
				+ branch
				+ "\n\n将通过 " + ref + " 对齐该 %s 的最新 head" % _pr_noun()
				+ "（兼容 fork / 跨仓）。\n\n"
				+ "警告：此操作会丢弃本地所有未提交的改动（含未跟踪文件），"
				+ "并覆盖本地同名分支。\n\n"
				+ "确定继续吗？"
			)
		elif kind == _CHECKOUT_KIND_BRANCH:
			var source := str(action.get("source", ""))
			var branch := str(action.get("branch", ""))
			if source.is_empty() or branch.is_empty():
				_set_status("分支信息不完整，无法切换", true)
				return
			if _has_newline(source) or _has_newline(branch):
				_set_status("分支名或远程名含换行，已拒绝切换", true)
				return
			_confirm_dialog.title = "确认切换分支"
			_confirm_dialog.ok_button_text = "丢弃并切换"
			var source_line := "%s / %s" % [source, branch]
			var fetch_hint := ""
			if source != _SOURCE_LOCAL:
				fetch_hint = (
					"\n将先 fetch %s %s，再清理工作区并以该远程分支创建/覆盖本地同名分支。\n"
					% [source, branch]
				)
			_confirm_dialog.dialog_text = (
				"即将切换到分支：\n"
				+ source_line
				+ "\n"
				+ fetch_hint
				+ "\n警告：此操作会丢弃本地所有未提交的改动（含未跟踪文件）。\n\n"
				+ "确定继续吗？"
			)
		else:
			_set_status("未知的切换类型，已忽略", true)
			return
	elif action_type == _ACTION_MERGE:
		var display_id := str(action.get("display_id", ""))
		var title := str(action.get("title", ""))
		var base := str(action.get("base", ""))
		var target_line := "" if base.is_empty() else ("到分支 " + base)
		_confirm_dialog.title = "确认合并"
		_confirm_dialog.ok_button_text = "合并"
		_confirm_dialog.dialog_text = (
			"即将合并 %s「%s」%s。\n" % [display_id, title, target_line]
			+ "将使用 %s 方式（%s，来自仓库设置）。\n\n" % [_merge_method_label(), _merge_method]
			+ "确定继续吗？"
		)
	elif action_type == _ACTION_CLOSE:
		_confirm_dialog.title = "确认关闭"
		_confirm_dialog.ok_button_text = "关闭"
		_confirm_dialog.dialog_text = (
			"即将关闭 %s「%s」。\n\n确定继续吗？" % [
				str(action.get("display_id", "")),
				str(action.get("title", "")),
			]
		)
	else:
		_set_status("未知的操作类型，已忽略", true)
		return
	_pending_action = action.duplicate(true)
	_set_busy(true)
	_confirm_dialog.popup_centered()


func _merge_method_label() -> String:
	if _api != null and _api.has_method("merge_method_label"):
		return str(_api.call("merge_method_label", _merge_method))
	return _merge_method


func _on_action_canceled() -> void:
	# 仅在仍停留在确认阶段时解锁；执行流程中途不应由此路径误解锁。
	if _pending_action.is_empty():
		return
	var action_type := str(_pending_action.get("type", ""))
	_pending_action.clear()
	if not _still_alive():
		return
	_set_busy(false)
	if action_type == _ACTION_MERGE:
		_set_status("已取消合并")
	elif action_type == _ACTION_CLOSE:
		_set_status("已取消关闭")
	else:
		_set_status("已取消切换分支")


func _on_action_confirmed() -> void:
	if _cancelled:
		return
	if _pending_action.is_empty():
		return
	var action := _pending_action.duplicate(true)
	_pending_action.clear()
	var action_type := str(action.get("type", ""))
	if action_type == _ACTION_CHECKOUT:
		var kind := str(action.get("kind", ""))
		if kind == _CHECKOUT_KIND_PR:
			await _execute_pr_checkout(action)
		elif kind == _CHECKOUT_KIND_BRANCH:
			await _execute_branch_checkout(action)
		else:
			_set_status("未知的切换类型，已取消切换", true)
			_set_busy(false)
	elif action_type == _ACTION_MERGE:
		_set_busy(false)
		await _run_remote_action(action, true)
	elif action_type == _ACTION_CLOSE:
		_set_busy(false)
		await _run_remote_action(action, false)
	else:
		_set_status("未知的操作类型，已取消", true)
		_set_busy(false)


# ---- 远端写入：合并 / 关闭 ----

func _run_remote_action(action: Dictionary, merge: bool) -> void:
	var number := int(action.get("number", 0))
	var display_id := str(action.get("display_id", "#%d" % number))
	var verb := "合并" if merge else "关闭"
	var row := _find_row(number)
	if row == null:
		_set_status("找不到 %s，已取消%s" % [display_id, verb], true)
		return
	var result: Dictionary
	if merge:
		result = await row.merge_pull_request(_merge_method)
	else:
		result = await row.close_pull_request()
	if not _still_alive():
		return
	_on_row_action_finished(bool(result.get("ok", false)), str(result.get("message", "")))


func _find_row(number: int) -> Node:
	for child in _list_container.get_children():
		var row := child as _PrRow
		if row == null:
			continue
		if int(row.pull_request.get("number", 0)) == number:
			return row
	return null


func _on_row_action_finished(ok: bool, message: String) -> void:
	if not _still_alive():
		return
	if not ok:
		_set_status(message, true)
		_refresh_prs()
		return
	_set_status(message)
	_refresh_prs()


# ---- 本地破坏性操作 ----

## PR / MR head 对齐：GitHub 用 pull/<n>/head，GitLab 用 refs/merge-requests/<n>/head。
func _execute_pr_checkout(checkout: Dictionary) -> void:
	var number: int = int(checkout.get("number", 0))
	var branch := str(checkout.get("branch", ""))
	var ref := str(checkout.get("ref", ""))
	if number <= 0:
		_set_status("无效的编号，已取消切换", true)
		_set_busy(false)
		return
	if branch.is_empty() or _has_newline(branch) or _has_newline(ref):
		_set_status("分支名无效，已取消切换", true)
		_set_busy(false)
		return
	if ref.is_empty():
		_set_status("无法确定该 %s 的 head ref，已取消切换" % _pr_noun(), true)
		_set_busy(false)
		return
	_set_status("正在对齐 %s 的 head…" % str(checkout.get("display_id", "#%d" % number)))
	if not await _yield_ui():
		return
	if not await _run_git_step(
			PackedStringArray(["fetch", _REMOTE_ORIGIN, ref]),
			"git fetch " + ref,
	):
		return
	if not await _run_destructive_workspace_clean():
		return
	if not await _run_git_step(
			PackedStringArray(["checkout", "-B", branch, "FETCH_HEAD"]),
			"git checkout",
	):
		return
	_finish_checkout_success(
		"已切换到 %s 分支：%s（已对齐 %s）" % [
			str(checkout.get("display_id", "#%d" % number)),
			branch,
			ref,
		]
	)


func _execute_branch_checkout(checkout: Dictionary) -> void:
	var source := str(checkout.get("source", ""))
	var branch := str(checkout.get("branch", ""))
	if source.is_empty() or branch.is_empty():
		_set_status("分支信息不完整，已取消切换", true)
		_set_busy(false)
		return
	if _has_newline(source) or _has_newline(branch):
		_set_status("分支名或远程名含换行，已取消切换", true)
		_set_busy(false)
		return
	_set_status("正在切换到 %s / %s…" % [source, branch])
	if not await _yield_ui():
		return
	if source == _SOURCE_LOCAL:
		if not await _run_destructive_workspace_clean():
			return
		if not await _run_git_step(
				PackedStringArray(["checkout", branch]),
				"git checkout",
		):
			return
	else:
		# 与 PR 路径一致：对齐刚 fetch 的 FETCH_HEAD，避免非默认 refspec 下读到过期 remote-tracking。
		if not await _run_git_step(
				PackedStringArray(["fetch", source, branch]),
				"git fetch %s %s" % [source, branch],
		):
			return
		if not await _run_destructive_workspace_clean():
			return
		if not await _run_git_step(
				PackedStringArray(["checkout", "-B", branch, "FETCH_HEAD"]),
				"git checkout",
		):
			return
	_finish_checkout_success("已切换到分支：%s / %s" % [source, branch])


## reset --hard + clean -fd；任一步失败则解锁并返回 false。
func _run_destructive_workspace_clean() -> bool:
	if not await _run_git_step(
			PackedStringArray(["reset", "--hard"]),
			"git reset --hard",
	):
		return false
	return await _run_git_step(
			PackedStringArray(["clean", "-fd"]),
			"git clean -fd",
	)


## 执行一步 git；失败时写状态并解锁。面板已卸载时返回 false。
func _run_git_step(arguments: PackedStringArray, failure_prefix: String) -> bool:
	var steps := {"fetch": "下载远端更新", "reset": "重置工作区", "clean": "清理工作区", "checkout": "检出文件"}
	_show_progress("正在%s…" % steps.get(arguments[0], "更新工作区"))
	var result := await _git_async(arguments)
	if not _still_alive():
		return false
	if not result["ok"]:
		_close_progress()
		_set_status(failure_prefix + " 失败：" + str(result["error"]), true)
		_set_busy(false)
		return false
	return true


func _finish_checkout_success(message: String) -> void:
	_close_progress()
	var fs := EditorInterface.get_resource_filesystem()
	if fs != null:
		fs.scan()
	_rebuild_branch_options()
	_set_status(message)
	_set_busy(false)
	_refresh_prs()
	_external_reload_attempts = 40
	_poll_external_reload()


func _poll_external_reload() -> void:
	if not _still_alive() or _external_reload_attempts <= 0:
		return
	_external_reload_attempts -= 1
	if _confirm_external_reload(EditorInterface.get_base_control()):
		_external_reload_attempts = 0
		return
	await get_tree().create_timer(0.25).timeout
	_poll_external_reload()


func _confirm_external_reload(node: Node) -> bool:
	var confirmed_dialog := false
	if node is ConfirmationDialog and node != _confirm_dialog:
		var dialog := node as ConfirmationDialog
		var ok_button := dialog.get_ok_button()
		var ok_text := ok_button.text if ok_button != null else ""
		var title := dialog.title
		var is_disk_reload := (
			ok_text.contains("重新加载")
			or ok_text.contains("Reload from disk")
			or title.contains("外部被修改")
			or title.contains("modified outside")
		)
		if is_disk_reload and dialog.visible:
			dialog.confirmed.emit()
			dialog.hide()
			confirmed_dialog = true
	for child in node.get_children():
		if _confirm_external_reload(child):
			confirmed_dialog = true
	return confirmed_dialog


# ---- 设置窗口 ----

## 点工具栏齿轮：读一次 EditorSettings 回填窗口。窗口没有保存按钮，
## 改了就写回 EditorSettings 并立刻重建客户端。
func _on_settings_pressed() -> void:
	if _cancelled:
		return
	_load_draft_groups()
	var config := _Provider.resolve(_read_origin_url(), _draft_settings())
	_draft_provider = str(config.get("provider", _Provider.DEFAULT_PROVIDER))
	_sync_settings_fields(config)
	_fit_settings_window()


## 弹窗前按内容算尺寸：宽度取各行最小宽度的最大值，高度取各行最小高度之和，
## 再收进「屏幕可用区域 ∩ 编辑器窗口」，都不超过上限；放不下就靠 ScrollContainer 滚动。
func _fit_settings_window() -> void:
	if not is_instance_valid(_settings_window):
		return
	# 设置窗口弹之前还没注册到 DisplayServer，用编辑器主窗口所在的屏幕。
	var screen_index := DisplayServer.window_get_current_screen()
	if screen_index < 0:
		screen_index = DisplayServer.get_primary_screen()
	var screen := DisplayServer.screen_get_usable_rect(screen_index)
	if screen.size.x <= 0 or screen.size.y <= 0:
		screen = Rect2i(Vector2i.ZERO, Vector2i(1280, 800))
	var max_size := Vector2i(
			max(360, int(screen.size.x * 0.9)),
			max(320, int(screen.size.y * 0.9)),
	)
	# 再收进编辑器窗口本身，避免设置面板比编辑器还大。
	var editor_size := EditorInterface.get_base_control().size
	if editor_size.x > 0 and editor_size.y > 0:
		max_size.x = max(360, mini(max_size.x, int(editor_size.x * 0.9)))
		max_size.y = max(300, mini(max_size.y, int(editor_size.y * 0.9)))
	var preferred := _settings_preferred_size()
	var wanted := Vector2i(
			clampi(int(preferred.x), 420, mini(640, max_size.x)),
			clampi(int(preferred.y), 260, maxi(280, max_size.y)),
	)
	_settings_window.min_size = Vector2i(mini(380, max_size.x), mini(280, max_size.y))
	_settings_window.size = wanted
	_settings_window.popup_centered(wanted)


## 设置窗口内容的自然尺寸：两列表单，外加边距与标题栏。
func _settings_preferred_size() -> Vector2:
	var margin := _settings_window.get_node_or_null("Margin") as MarginContainer
	if margin == null:
		return Vector2(480, 300)
	var content := margin.get_node_or_null("Content") as VBoxContainer
	if content == null:
		return Vector2(480, 300)
	var fields := content.get_node_or_null("Fields") as Control
	var bounds := Vector2(480, 60)
	if fields != null:
		bounds = fields.get_combined_minimum_size()
	var vertical_margin := float(margin.get_theme_constant("margin_top")) \
			+ float(margin.get_theme_constant("margin_bottom"))
	var horizontal_margin := float(margin.get_theme_constant("margin_left")) \
			+ float(margin.get_theme_constant("margin_right"))
	# 窗口标题栏与边框。
	return Vector2(bounds.x + horizontal_margin + 32.0, bounds.y + vertical_margin + 48.0)


## 关闭窗口：输入已经即时写回，这里只负责收起窗口，不再有「保存 / 取消」分支。
func _on_settings_close_requested() -> void:
	if is_instance_valid(_settings_window):
		_settings_window.hide()


## token 输入框改动：立刻写进 EditorSettings 并重建客户端；同一 provider 下合并到下一帧，
## 免得每敲一个字符就重建一次。只有输入值确实变了才动，回填时的 set 不会触发这里。
func _on_token_text_changed(new_text: String) -> void:
	if _cancelled or _draft_provider.is_empty():
		return
	var group: Dictionary = _draft_groups.get(_draft_provider, _Provider.empty_group(_draft_provider))
	if str(group.get("token", "")) == new_text.strip_edges():
		return
	_store_provider_fields()
	_commit_settings()
	if _token_commit_queued:
		return
	_token_commit_queued = true
	_commit_token_deferred()


func _commit_token_deferred() -> void:
	await get_tree().process_frame
	_token_commit_queued = false
	if not _still_alive():
		return
	# 只重建客户端；不回填输入框（否则正在输入的光标会被顶回开头），
	# 也不在逐字输入时重拉列表（token 不影响已有列表，留在 focus_exited 再刷）。
	_reload_api()


## 失去焦点：输入框内容可能绕过 text_changed（例如 IME 上屏、程序化赋值），这里再确认一次。
func _on_token_focus_exited() -> void:
	if _cancelled or _draft_provider.is_empty():
		return
	_store_provider_fields()
	_commit_settings()
	_reload_api()
	# 输入结束、光标已离开，这时重拉一次列表（token 变了数据可能跟着变）。
	_refresh_prs()


## 把「正在编辑的那一组」的草稿一次性写回 EditorSettings，另一组一个字都不碰。
func _commit_settings() -> void:
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return
	var provider := _draft_provider if not _draft_provider.is_empty() else _Provider.DEFAULT_PROVIDER
	var group: Dictionary = _draft_groups.get(provider, _Provider.empty_group(provider))
	_syncing_settings = true
	settings.set_setting(_Provider.SETTING_PROVIDER, provider)
	for key in _Provider.keys_for(provider):
		var setting := _Provider.setting_name(provider, str(key))
		var value := str(group.get(key, _Provider.DEFAULT_AUTH if str(key) == "auth" else ""))
		if str(key) == "auth":
			value = _Provider.normalize_auth(value)
		if not settings.has_setting(setting) or str(settings.get_setting(setting)) != value:
			settings.set_setting(setting, value)
	_syncing_settings = false
	_last_settings_snapshot = _settings_snapshot()


## 认证方式下拉：只影响 GitHub 组。写回 `pull_requests/github/auth`，
## 立刻藏 / 显 token 行，并按新客户端重建、重拉列表。
func _on_auth_selected(index: int) -> void:
	if _cancelled:
		return
	# 只有 GitHub 组有这一行；切到 GitLab 时下拉被藏起来，忽略迟到信号。
	if not _draft_provider.is_empty() and _draft_provider != _Provider.PROVIDER_GITHUB:
		return
	_draft_provider = _Provider.PROVIDER_GITHUB
	_store_provider_fields()
	_commit_settings()
	_sync_auth_fields(_draft_provider, _selected_auth())
	_reload_api()
	_refresh_prs()


## 下拉就是配置组切换器：一选中就切到那一组，写回 EditorSettings、重建客户端并重拉列表。
func _on_provider_selected(index: int) -> void:
	if _cancelled:
		return
	var provider := _Provider.PROVIDER_GITLAB if index == 1 else _Provider.PROVIDER_GITHUB
	_draft_provider = provider
	_commit_settings()
	_reload_api()
	_fill_provider_fields(provider)
	# _refresh_prs 自己会把上一轮刷新作废，旧 provider 的数据不会落到新列表上。
	_refresh_prs()


## 设置项在编辑器设置里被改动时，面板跟着重建（双向同步）。
func _on_editor_settings_changed() -> void:
	if _cancelled or _busy or _refreshing or _syncing_settings:
		return
	var snapshot := _settings_snapshot()
	if snapshot == _last_settings_snapshot:
		return
	_last_settings_snapshot = snapshot
	_reload_api()
	_refresh_prs()


func _settings_snapshot() -> String:
	var settings := EditorInterface.get_editor_settings()
	var parts := PackedStringArray()
	for key in _Provider.setting_names():
		parts.append(str(settings.get_setting(key) if settings.has_setting(key) else ""))
	return "|".join(parts)


## 把 EditorSettings 里两组的当前值读进草稿（打开设置窗口 / 重建客户端时用）。
func _load_draft_groups() -> void:
	var stored := _Provider.read_settings()
	var groups: Dictionary = stored.get("groups", {})
	_draft_groups = {}
	for provider in _Provider.PROVIDERS:
		var name := str(provider)
		_draft_groups[name] = _Provider.empty_group(name)
		if groups.has(name):
			_draft_groups[name] = (groups[name] as Dictionary).duplicate(true)


## 丢掉旧客户端，按当前设置重建一个。
func _reload_api() -> void:
	if _api != null and is_instance_valid(_api):
		remove_child(_api)
		_api.queue_free()
		_api = null
	_apply_provider_config()
	_last_settings_snapshot = _settings_snapshot()
