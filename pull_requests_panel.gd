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
@onready var _host_edit: LineEdit = %HostEdit
@onready var _path_edit: LineEdit = %PathEdit
@onready var _default_branch_edit: LineEdit = %DefaultBranchEdit
@onready var _token_input: LineEdit = %TokenInput
@onready var _token_link: LinkButton = %TokenLink
@onready var _settings_hint: Label = %SettingsHint

## 交互锁定：确认框打开 / 切换、合并、关闭、Ready 进行中。列表刷新不占用这把锁。
var _busy: bool = false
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
## 仓库真实默认分支；空串表示还没解析成功。
var _default_branch := ""
## 设置里手写的默认分支；非空时优先于 API / git 推断。
var _pinned_default_branch := ""
## 仓库允许的合并方式：merge / squash / rebase。
var _merge_method := "merge"
## 上次刷新失败时用的错误文案（避免重复弹同一个错）。
var _last_error := ""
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


func _sync_refresh_button() -> void:
	var disabled := _busy or _refreshing
	_refresh_button.disabled = disabled
	_settings_button.disabled = _refreshing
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

## 读设置与 origin，重建 API 客户端，并同步工具栏文案。
## 设置里手写的默认分支优先；否则先留空，等 API / git 解析。
func _apply_provider_config() -> void:
	var config := _Provider.resolve(_read_origin_url())
	_project_path = str(config.get("project_path", ""))
	var provider := str(config.get("provider", _Provider.DEFAULT_PROVIDER))
	var host := str(config.get("host", ""))
	var token := str(config.get("token", ""))
	_api = _make_api(provider)
	_api.name = "PullRequestsApi"
	add_child(_api)
	_api.configure(provider, host, _project_path, token)
	_pinned_default_branch = str(config.get("default_branch", ""))
	_default_branch = _pinned_default_branch
	_merge_method = "merge"
	_update_default_branch_button()
	_sync_settings_fields(config)


func _read_origin_url() -> String:
	var result := _run_git(PackedStringArray(["remote", "get-url", _REMOTE_ORIGIN]))
	if not bool(result["ok"]):
		return ""
	return str(result["output"]).strip_edges()


func _make_api(provider: String) -> Node:
	if provider == _Provider.PROVIDER_GITLAB:
		return _GitLabApi.new()
	return _GitHubApi.new()


func _provider_name() -> String:
	return "GitLab" if _api != null and str(_api.get("provider")) == _Provider.PROVIDER_GITLAB else "GitHub"


func _pr_noun() -> String:
	return "MR" if _provider_name() == "GitLab" else "PR"


func _pr_noun_plural() -> String:
	return "Merge Request" if _provider_name() == "GitLab" else "Pull Request"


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


## 设置窗口回填：字段值与 EditorSettings 里的一致，只改占位提示表明「留空会怎样」。
func _sync_settings_fields(config: Dictionary) -> void:
	var inferred: Dictionary = config.get("inferred", {})
	var provider := str(config.get("provider", _Provider.DEFAULT_PROVIDER))
	if is_instance_valid(_provider_option):
		_provider_option.select(0 if provider == _Provider.PROVIDER_GITHUB else 1)
	if is_instance_valid(_host_edit):
		_host_edit.text = str(config.get("host", ""))
		_host_edit.placeholder_text = "留空则按 origin 推断：%s" % str(inferred.get("host", ""))
	if is_instance_valid(_path_edit):
		_path_edit.text = str(config.get("project_path", ""))
		_path_edit.placeholder_text = "留空则按 origin 推断：%s" % str(inferred.get("project_path", ""))
	if is_instance_valid(_default_branch_edit):
		_default_branch_edit.text = str(config.get("default_branch", ""))
		_default_branch_edit.placeholder_text = "留空则自动解析（当前：%s）" % (
			_default_branch if not _default_branch.is_empty() else "未解析"
		)
	if is_instance_valid(_token_input):
		var from_settings := str(config.get("token_source", "")) == "设置"
		_token_input.text = str(config.get("token", "")) if from_settings else ""
		var env_name := "GITLAB_TOKEN" if provider == _Provider.PROVIDER_GITLAB else "GITHUB_TOKEN"
		_token_input.placeholder_text = "留空则读环境变量 " + env_name
	if is_instance_valid(_token_link):
		_token_link.uri = _Provider.token_page_url(
				provider,
				str(config.get("host", "")),
				str(inferred.get("host", "")))
		_token_link.text = "生成 " + ("GitLab" if provider == _Provider.PROVIDER_GITLAB else "GitHub") + " token"
	if is_instance_valid(_settings_hint):
		var source := str(config.get("token_source", ""))
		var parts := PackedStringArray([
			"provider：%s" % ("GitLab" if provider == _Provider.PROVIDER_GITLAB else "GitHub"),
			"仓库：%s" % (_project_path if not _project_path.is_empty() else "未解析"),
			"默认分支：%s" % (_default_branch if not _default_branch.is_empty() else "未解析"),
			"token：%s" % (source if not source.is_empty() else "未配置（只能读公开数据）"),
			"改任一处即生效，面板与编辑器设置双向同步",
		])
		_settings_hint.text = "\n".join(parts)


# ---- git / 进程 ----

func _project_dir() -> String:
	return ProjectSettings.globalize_path("res://").rstrip("/").rstrip("\\")


func _has_newline(value: String) -> bool:
	return value.contains("\n") or value.contains("\r")


## 直接 OS.execute，不经 shell。
func _execute(executable: String, arguments: PackedStringArray) -> Dictionary:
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

func _refresh_prs() -> void:
	if _refreshing or _cancelled or _busy:
		return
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
	await _load_repository_info()
	if _cancelled or token != _refresh_token:
		return
	var result: Dictionary = await _api.list_open()
	if not _still_alive() or token != _refresh_token:
		return
	result["token"] = token
	_finish_refresh(result)


## 默认分支与合并方式：只成功一次就缓存；失败不打断列表。
func _load_repository_info() -> void:
	if _api == null:
		return
	var result: Dictionary = await _api.fetch_repository_info()
	if not _still_alive():
		return
	if bool(result.get("ok", false)):
		var info: Dictionary = result.get("data", {})
		var branch := str(info.get("default_branch", "")).strip_edges()
		# 设置里手写了默认分支就以它为准，不被 API 覆盖。
		if _pinned_default_branch.is_empty() and not branch.is_empty() and not _has_newline(branch):
			_default_branch = branch
		var method := str(info.get("merge_method", "merge"))
		if method == "squash" or method == "rebase":
			_merge_method = method
		else:
			_merge_method = "merge"
		_update_default_branch_button()
		return
	# API 不可用（无 token / 网络 / 私有仓库）：退回 git 的本地推断。
	_resolve_default_branch_from_git()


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
			_default_branch = from_ref
			_update_default_branch_button()
			return
	var shown := _run_git(PackedStringArray(["remote", "show", _REMOTE_ORIGIN]))
	if shown["ok"]:
		var from_show := _Provider.default_branch_from_remote_show(str(shown["output"]))
		if not from_show.is_empty():
			_default_branch = from_show
			_update_default_branch_button()


func _finish_refresh(result: Dictionary) -> void:
	_refreshing = false
	%RefreshIcon.rotation = 0.0
	_sync_refresh_button()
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
		_resolve_default_branch_from_git()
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
	var result := _run_git(arguments)
	if not _still_alive():
		return false
	if not result["ok"]:
		_set_status(failure_prefix + " 失败：" + str(result["error"]), true)
		_set_busy(false)
		return false
	return true


func _finish_checkout_success(message: String) -> void:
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

## 点工具栏齿轮：先把 EditorSettings 里的当前值同步进面板字段，再打开窗口。
func _on_settings_pressed() -> void:
	if _cancelled:
		return
	_sync_settings_fields(_Provider.resolve(_read_origin_url()))
	if is_instance_valid(_settings_window):
		_settings_window.popup_centered()


## 保存：五项一起写进 EditorSettings，然后重建客户端并刷新。
## 本版 EditorSettings 没有 save()，值由编辑器自己定期落盘，这里只写内存并立即生效。
func _on_token_save_pressed() -> void:
	var settings := EditorInterface.get_editor_settings()
	var provider := _Provider.PROVIDER_GITLAB if _provider_option.selected == 1 else _Provider.PROVIDER_GITHUB
	_syncing_settings = true
	settings.set_setting(_Provider.SETTING_PROVIDER, provider)
	settings.set_setting(_Provider.SETTING_HOST, _host_edit.text.strip_edges())
	settings.set_setting(_Provider.SETTING_PROJECT_PATH, _path_edit.text.strip_edges())
	settings.set_setting(_Provider.SETTING_DEFAULT_BRANCH, _default_branch_edit.text.strip_edges())
	settings.set_setting(_Provider.SETTING_TOKEN, _token_input.text.strip_edges())
	_syncing_settings = false
	_settings_window.hide()
	_reload_api()
	_refresh_prs()
	_set_status("已保存设置（%s）" % _provider_name())


func _on_settings_canceled() -> void:
	if is_instance_valid(_settings_window):
		_settings_window.hide()


## 面板里切 provider：立刻把下拉值写进设置并重建客户端，host/token/默认分支提示跟着变；
## 用户正在填的字段内容保留，不会被设置里的旧值覆盖。
func _on_provider_selected(_index: int) -> void:
	var settings := EditorInterface.get_editor_settings()
	var provider := _Provider.PROVIDER_GITLAB if _provider_option.selected == 1 else _Provider.PROVIDER_GITHUB
	var typed := {
		"host": _host_edit.text,
		"project_path": _path_edit.text,
		"default_branch": _default_branch_edit.text,
		"token": _token_input.text,
	}
	# 面板自己写设置时不要被 settings_changed 再触发一次刷新。
	_syncing_settings = true
	settings.set_setting(_Provider.SETTING_PROVIDER, provider)
	_syncing_settings = false
	_reload_api()
	_host_edit.text = str(typed["host"])
	_path_edit.text = str(typed["project_path"])
	_default_branch_edit.text = str(typed["default_branch"])
	_token_input.text = str(typed["token"])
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
	for key in _Provider.SETTING_KEYS:
		parts.append(str(settings.get_setting(key) if settings.has_setting(key) else ""))
	return "|".join(parts)


## 丢掉旧客户端，按当前设置重建一个。
func _reload_api() -> void:
	if _api != null and is_instance_valid(_api):
		remove_child(_api)
		_api.queue_free()
		_api = null
	_apply_provider_config()
	_last_settings_snapshot = _settings_snapshot()
