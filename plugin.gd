@tool
extends EditorPlugin

## Pull Requests 编辑器插件：在左侧底部 Dock 槽位展示打开的 PR（GitHub）或 MR（GitLab）。
## 设置按 provider 分组登记（`pull_requests/github/*`、`pull_requests/gitlab/*`），
## 只有当前用哪个 provider 是全局项，默认 github；面板经 REST API 读写，不依赖 `gh`。

const _Provider := preload("pr_provider.gd")

var _dock: EditorDock
var _panel: Control


func _enter_tree() -> void:
	_register_settings()
	_dock = EditorDock.new()
	_dock.title = "Pull Requests"
	_dock.layout_key = "PullRequestsDock"
	_dock.default_slot = EditorDock.DOCK_SLOT_LEFT_BR
	_dock.icon_name = &"ExternalLink"
	_dock.global = true

	_panel = preload("pull_requests_panel.tscn").instantiate() as Control
	_panel.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_panel.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_dock.add_child(_panel)
	add_dock(_dock)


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
