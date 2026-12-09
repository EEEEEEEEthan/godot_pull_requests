@tool
extends EditorPlugin

## Pull Requests 编辑器插件：在左侧底部 Dock 槽位展示打开的 PR（GitHub）或 MR（GitLab）。
## 设置按 provider 分组登记（`pull_requests/github/*`、`pull_requests/gitlab/*`），
## 只有当前用哪个 provider 是全局项，默认 github；面板经 REST API 读写，不依赖 `gh`。

const _Provider := preload("pr_provider.gd")

## Dock 的固定标识：同一时刻全局只应存在一个这个 layout_key 的 Dock。
const DOCK_TITLE := "Pull Requests"
const DOCK_LAYOUT_KEY := "PullRequestsDock"

var _dock: EditorDock
var _panel: Control


func _enter_tree() -> void:
	_register_settings()
	# 热重载 / 重复启用时，先清掉上一轮遗留的同名 Dock，保证全局只有一个。
	_prune_stale_docks()
	if is_instance_valid(_dock):
		return
	_dock = EditorDock.new()
	_dock.title = DOCK_TITLE
	_dock.layout_key = DOCK_LAYOUT_KEY
	_dock.default_slot = EditorDock.DOCK_SLOT_LEFT_BR
	_dock.icon_name = &"ExternalLink"
	_dock.global = true

	_panel = preload("pull_requests_panel.tscn").instantiate() as Control
	_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_dock.add_child(_panel)
	add_dock(_dock)


## 遍历编辑器控件树，移除残留的同标识 Dock（自己持有的除外）。
## 热重载会留下旧实例，不清掉就会出现两个同名 Dock。
func _prune_stale_docks() -> void:
	var base := EditorInterface.get_base_control()
	if base == null:
		return
	for found in _find_stale_docks(base):
		if found == _dock:
			continue
		var dock := found as EditorDock
		if dock == null:
			continue
		remove_dock(dock)
		dock.queue_free()


## layout_key 命中，或标题命中且里面装的确实是本插件的面板，才算同一个 Dock
## （旧版本可能只改了其中一个，重载后就可能留下两份）。
func _find_stale_docks(node: Node) -> Array:
	var result: Array = []
	if node is EditorDock:
		var dock := node as EditorDock
		if str(dock.layout_key) == DOCK_LAYOUT_KEY:
			result.append(node)
		elif dock.title == DOCK_TITLE and dock.find_child("PullRequestsPanel", true, false) != null:
			result.append(node)
	for child in node.get_children():
		result.append_array(_find_stale_docks(child))
	return result


func _exit_tree() -> void:
	# 先取消面板中可能挂起的切换流程，再移除 Dock。
	if _panel != null and is_instance_valid(_panel) and _panel.has_method("cancel_operations"):
		_panel.call("cancel_operations")
	if _dock != null:
		remove_dock(_dock)
		_dock.queue_free()
		_dock = null
	_panel = null


## 全局 provider + 每个 provider 各自一组设置；默认 provider 是 github。
func _register_settings() -> void:
	var settings := EditorInterface.get_editor_settings()
	_register_setting(settings, _Provider.SETTING_PROVIDER, _Provider.DEFAULT_PROVIDER, {
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_ENUM,
		"hint_string": _Provider.SETTING_PROVIDER_HINT,
	})
	for provider in _Provider.PROVIDERS:
		var label := "GitHub" if str(provider) == _Provider.PROVIDER_GITHUB else "GitLab"
		_register_setting(
				settings,
				_Provider.setting_name(str(provider), "host"),
				"",
				{"type": TYPE_STRING, "hint_string": "%s API host（留空则按 origin 推断）" % label},
		)
		_register_setting(
				settings,
				_Provider.setting_name(str(provider), "project_path"),
				"",
				{"type": TYPE_STRING, "hint_string": "%s 仓库路径（owner/repo 或 group/project）" % label},
		)
		_register_setting(
				settings,
				_Provider.setting_name(str(provider), "default_branch"),
				"",
				{"type": TYPE_STRING, "hint_string": "%s 默认分支（留空则自动解析）" % label},
		)
		_register_setting(
				settings,
				_Provider.setting_name(str(provider), "token"),
				"",
				{"type": TYPE_STRING, "hint": PROPERTY_HINT_PASSWORD, "hint_string": "%s token" % label},
		)


func _register_setting(settings: EditorSettings, name: String, default_value: String, info: Dictionary) -> void:
	if not settings.has_setting(name):
		settings.set_setting(name, default_value)
	settings.set_initial_value(name, default_value, false)
	info["name"] = name
	settings.add_property_info(info)
