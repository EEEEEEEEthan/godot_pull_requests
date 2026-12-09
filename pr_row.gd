@tool
extends VBoxContainer

## 单条 PR / MR：先显示列表摘要，再自行异步补详情；合并 / 关闭 / 切换为图标，说明在 tooltip。
## 远端读写都交给面板挂的 provider 客户端（GitHub REST / GitLab REST），本行不碰命令行。

signal merge_requested(pull_request: Dictionary)
signal close_requested(pull_request: Dictionary)
signal checkout_requested(pull_request: Dictionary)
signal link_opened(number: int)
signal action_finished(ok: bool, message: String)

var pull_request: Dictionary = {}:
	set(value):
		pull_request = value.duplicate(true)
		if not is_node_ready():
			await ready
		_begin_detail_fetch()

## provider 客户端（github_api.gd / gitlab_api.gd），由面板注入。
var api = null
var current_branch := ""

var _busy := false
var _merge_blocked := false
var _details_pending := false
var _action_pending := false
var _detail_token := 0
## 切换 Ready 失败时要还原的 draft；null 表示这次操作不是 Ready。
var _ready_revert_draft: Variant = null


func _ready() -> void:
	set_process(false)


func _process(delta: float) -> void:
	if %Refreshing.visible:
		%Refreshing.pivot_offset = %Refreshing.size * 0.5
		%Refreshing.rotation -= delta * TAU
	if not _details_pending and not _action_pending:
		set_process(false)


func _still_alive() -> bool:
	return is_instance_valid(self) and is_inside_tree()


func set_busy(busy: bool) -> void:
	_busy = busy
	if not is_node_ready():
		await ready
	_apply_buttons()


func show_pull_request(summary: Dictionary, provider_api: Node, checked_out_branch: String = "") -> void:
	api = provider_api
	current_branch = checked_out_branch
	pull_request = summary


func request_merge() -> void:
	if pull_request.is_empty() or _merge_blocked or _details_pending or _action_pending:
		return
	merge_requested.emit(pull_request.duplicate(true))


func request_close() -> void:
	if pull_request.is_empty() or _action_pending:
		return
	close_requested.emit(pull_request.duplicate(true))


func request_checkout() -> void:
	if pull_request.is_empty():
		return
	checkout_requested.emit(pull_request.duplicate(true))


func open_link() -> void:
	if pull_request.is_empty():
		return
	link_opened.emit(int(pull_request.get("number", 0)))


## 合并；返回 {ok, message}，由面板负责写状态并刷新列表。
func merge_pull_request(merge_method: String) -> Dictionary:
	var number := int(pull_request.get("number", 0))
	if number <= 0 or api == null or _action_pending:
		return {"ok": false, "message": "无法执行合并：缺少编号或客户端"}
	_action_pending = true
	_apply_summary()
	var result: Dictionary = await api.merge_request(number, merge_method)
	if not _still_alive():
		return {"ok": false, "message": "行已卸载"}
	_action_pending = false
	_apply_summary()
	var label := _display_id()
	if bool(result.get("ok", false)):
		return {"ok": true, "message": "已合并 %s「%s」" % [label, _title()]}
	return {"ok": false, "message": "合并 %s 失败：%s" % [label, str(result.get("error", ""))]}


func close_pull_request() -> Dictionary:
	var number := int(pull_request.get("number", 0))
	if number <= 0 or api == null or _action_pending:
		return {"ok": false, "message": "无法执行关闭：缺少编号或客户端"}
	_action_pending = true
	_apply_summary()
	var result: Dictionary = await api.close_request(number)
	if not _still_alive():
		return {"ok": false, "message": "行已卸载"}
	_action_pending = false
	_apply_summary()
	var label := _display_id()
	if bool(result.get("ok", false)):
		return {"ok": true, "message": "已关闭 %s「%s」" % [label, _title()]}
	return {"ok": false, "message": "关闭 %s 失败：%s" % [label, str(result.get("error", ""))]}


func _display_id() -> String:
	var display := str(pull_request.get("display_id", ""))
	if not display.is_empty():
		return display
	return "#%d" % int(pull_request.get("number", 0))


func _title() -> String:
	return str(pull_request.get("title", ""))


func _apply_summary() -> void:
	var title := _title()
	var branch := str(pull_request.get("head_branch", ""))
	var url := str(pull_request.get("url", ""))
	var checked_out := not branch.is_empty() and branch == current_branch
	var label := "%s  %s" % [_display_id(), title]
	if checked_out:
		label = "▶ " + label
	%TitleLink.text = label
	%TitleLink.uri = url
	if checked_out:
		var current_color := Color(0.45, 0.95, 0.5)
		%TitleLink.add_theme_color_override("font_color", current_color)
		%TitleLink.add_theme_color_override("font_hover_color", current_color)
		%TitleLink.add_theme_color_override("font_pressed_color", current_color)
	else:
		%TitleLink.remove_theme_color_override("font_color")
		%TitleLink.remove_theme_color_override("font_hover_color")
		%TitleLink.remove_theme_color_override("font_pressed_color")
	%TitleLink.disabled = url.is_empty() or _busy
	_merge_blocked = bool(pull_request.get("draft", false)) or _has_conflict()
	_apply_indicators()
	_apply_buttons()
	_apply_tooltips()


func _apply_indicators() -> void:
	%Refreshing.visible = _details_pending or _action_pending
	%Conflict.visible = not _details_pending and _has_conflict()
	%CIFailed.visible = not _details_pending and bool(pull_request.get("ci_failed", false))
	if _details_pending or _action_pending:
		set_process(true)


func _has_conflict() -> bool:
	if str(pull_request.get("mergeable", "")) == "CONFLICTING":
		return true
	return str(pull_request.get("merge_state", "")) == "DIRTY"


func _apply_buttons() -> void:
	var draft_known := pull_request.has("draft")
	%ReadyToggle.set_pressed_no_signal(draft_known and not bool(pull_request.get("draft", false)))
	%ReadyToggle.disabled = _busy or _details_pending or _action_pending or not draft_known
	%MergeButton.disabled = _busy or _merge_blocked or _details_pending or _action_pending
	%CloseButton.disabled = _busy or _action_pending
	var branch := str(pull_request.get("head_branch", ""))
	%CheckoutButton.disabled = _busy or branch.is_empty()
	%TitleLink.disabled = _busy or str(pull_request.get("url", "")).is_empty()


func _apply_tooltips() -> void:
	%TitleLink.tooltip_text = _detail_text()
	if not pull_request.has("draft"):
		%ReadyToggle.tooltip_text = "正在确认是不是草稿"
	elif bool(pull_request.get("draft", false)):
		%ReadyToggle.tooltip_text = "草稿。打开后标为可审查"
	else:
		%ReadyToggle.tooltip_text = "可审查。关掉后回到草稿"
	%MergeButton.tooltip_text = "合并"
	%CloseButton.tooltip_text = "关闭"
	%CheckoutButton.tooltip_text = "切换到此分支"


func _detail_text() -> String:
	var head := str(pull_request.get("head_branch", ""))
	var base := str(pull_request.get("base_branch", ""))
	var lines: PackedStringArray = ["%s  %s" % [_display_id(), _title()]]
	if not head.is_empty():
		lines.append("%s → %s" % [head, base])
	if _details_pending:
		lines.append("正在读取详情…")
		return "\n".join(lines)
	var detail_error := str(pull_request.get("detail_error", ""))
	if not detail_error.is_empty():
		lines.append(detail_error)
		return "\n".join(lines)
	if not pull_request.has("mergeable"):
		return "\n".join(lines)
	lines.append(_merge_status_text())
	var review := str(pull_request.get("review", ""))
	if not review.is_empty():
		lines.append("审查：%s" % _review_text(review))
	if pull_request.has("additions"):
		lines.append("变更：+%d  −%d，%d 个文件" % [
			int(pull_request.get("additions", 0)),
			int(pull_request.get("deletions", 0)),
			int(pull_request.get("changed_files", 0)),
		])
	var author := str(pull_request.get("author", ""))
	if not author.is_empty():
		lines.append("作者：%s" % author)
	var body := str(pull_request.get("body", "")).strip_edges()
	if not body.is_empty():
		lines.append(body)
	return "\n".join(lines)


func _merge_status_text() -> String:
	if bool(pull_request.get("draft", false)):
		return "草稿，不能合并"
	var mergeable := str(pull_request.get("mergeable", ""))
	if mergeable == "CONFLICTING":
		return "有合并冲突，不能合并"
	if mergeable == "MERGEABLE":
		return "可以合并"
	var state := str(pull_request.get("merge_state", ""))
	if state.is_empty():
		return "合并状态未知"
	return "合并状态：%s" % state


func _review_text(review: String) -> String:
	match review:
		"APPROVED":
			return "已通过"
		"CHANGES_REQUESTED":
			return "需要修改"
		"REVIEW_REQUIRED":
			return "等待审查"
		_:
			return review


## Ready 开关：GitHub 走 GraphQL 两条 mutation，GitLab 改标题前缀；失败还原开关。
func _on_ready_toggled(pressed: bool) -> void:
	if pull_request.is_empty() or _action_pending or _details_pending or not pull_request.has("draft"):
		_apply_buttons()
		return
	if api == null:
		_apply_buttons()
		return
	var number := int(pull_request.get("number", 0))
	if number <= 0:
		_apply_buttons()
		return
	_ready_revert_draft = bool(pull_request.get("draft", false))
	pull_request["draft"] = not pressed
	_action_pending = true
	_apply_summary()
	var result: Dictionary = await api.set_draft(pull_request.duplicate(true), not pressed)
	if not _still_alive():
		return
	_action_pending = false
	if bool(result.get("ok", false)):
		_ready_revert_draft = null
		var updated: Variant = result.get("data", null)
		if typeof(updated) == TYPE_DICTIONARY:
			var changed: Dictionary = updated
			if changed.has("draft"):
				pull_request["draft"] = bool(changed["draft"])
			if changed.has("title"):
				pull_request["title"] = str(changed["title"])
		_apply_summary()
		action_finished.emit(true, "%s 已%s" % [
			_display_id(),
			"标为可审查" if pressed else "改回草稿",
		])
		return
	pull_request["draft"] = bool(_ready_revert_draft)
	_ready_revert_draft = null
	_apply_summary()
	action_finished.emit(false, "切换草稿状态失败：" + str(result.get("error", "")))


## 拉到详情后覆盖列表摘要；token 变了就丢弃旧结果。
func _begin_detail_fetch() -> void:
	_detail_token += 1
	var token := _detail_token
	var number := int(pull_request.get("number", 0))
	pull_request.erase("detail_error")
	_details_pending = number > 0 and api != null
	_apply_summary()
	if not _details_pending:
		return
	var result: Dictionary = await api.fetch_detail(number)
	if not _still_alive() or token != _detail_token:
		return
	_details_pending = false
	if bool(result.get("ok", false)):
		var detail: Variant = result.get("data", null)
		if typeof(detail) == TYPE_DICTIONARY:
			for key in (detail as Dictionary).keys():
				# 操作进行中不要用旧快照覆盖本地乐观改写的草稿状态。
				if _action_pending and str(key) == "draft":
					continue
				pull_request[key] = (detail as Dictionary)[key]
		else:
			pull_request["detail_error"] = "无法解析详情"
	else:
		pull_request["detail_error"] = str(result.get("error", "详情加载失败"))
	_apply_summary()
