@tool
extends "res://addons/godot_pull_requests/pr_api_base.gd"

## GitLab 的 REST 客户端（v4）：列表 / 详情 / 合并 / 关闭 / 草稿切换 / 项目设置。
## 草稿状态在 GitLab 里就是标题前缀（Draft: / WIP: 等），所以草稿切换是改标题。
## 自建站点由设置里的 host 决定，路径里的 `/` 编码成 %2F。

const DEFAULT_API_HOST := "https://gitlab.com"
const LIST_PAGE_SIZE := 100

## GitLab 认作草稿的标题前缀。
const _DRAFT_PREFIX_PATTERN := "(?i)^(\\[draft\\]|\\(draft\\)|draft:|wip:|\\[wip\\])\\s*"


func api_root() -> String:
	var base := host if not host.is_empty() else DEFAULT_API_HOST
	if not base.begins_with("http://") and not base.begins_with("https://"):
		base = "https://" + base
	while base.ends_with("/"):
		base = base.trim_suffix("/")
	if project_path.is_empty():
		return ""
	return base + "/api/v4/projects/" + project_path.uri_encode()


func list_open() -> Dictionary:
	var result := await request_json(
			HTTPClient.METHOD_GET,
			build_url(
				"/merge_requests",
				"state=opened&per_page=%d&order_by=updated_at&sort=desc" % LIST_PAGE_SIZE,
			),
	)
	if not bool(result.get("ok", false)):
		return result
	var items: Array = []
	for raw in _as_array(result.get("data", null)):
		if typeof(raw) != TYPE_DICTIONARY:
			continue
		var mr: Dictionary = raw
		if str(mr.get("state", "")).to_lower() != "opened":
			continue
		items.append(_normalize(mr))
	return _success(items)


func fetch_detail(number: int) -> Dictionary:
	if number <= 0:
		return _failure("无效的 MR 编号")
	var result := await request_json(
			HTTPClient.METHOD_GET,
			build_url("/merge_requests/%d" % number, "include_diverged_commits_count=true"),
	)
	if not bool(result.get("ok", false)):
		return result
	return _success(_normalize(_as_dict(result.get("data", null))))


## merge_method 取 merge / squash / rebase；GitLab 用 squash 布尔 + 项目侧合并方式。
func merge_request(number: int, merge_method: String) -> Dictionary:
	if number <= 0:
		return _failure("无效的 MR 编号")
	var payload := {
		"squash": merge_method == "squash",
		"should_remove_source_branch": true,
	}
	var result := await request_json(
			HTTPClient.METHOD_PUT,
			build_url("/merge_requests/%d/merge" % number),
			JSON.stringify(payload),
	)
	if not bool(result.get("ok", false)):
		if int(result.get("status", 0)) == 405:
			return _failure("此 MR 当前不可合并（可能有冲突或流水线未通过）", 405)
		if int(result.get("status", 0)) == 409:
			return _failure("MR head 已变动，请刷新后重试", 409)
		return result
	return _success(_normalize(_as_dict(result.get("data", null))))


func close_request(number: int) -> Dictionary:
	if number <= 0:
		return _failure("无效的 MR 编号")
	var result := await request_json(
			HTTPClient.METHOD_PUT,
			build_url("/merge_requests/%d" % number),
			JSON.stringify({"state_event": "close"}),
	)
	if not bool(result.get("ok", false)):
		return result
	return _success(_normalize(_as_dict(result.get("data", null))))


## 草稿 ↔ 可审查：只改标题前缀（GitLab 没有独立字段）。
func set_draft(pr: Dictionary, draft: bool) -> Dictionary:
	var number := int(pr.get("number", 0))
	var title := _text(pr, "title").strip_edges()
	if number <= 0:
		return _failure("无效的 MR 编号")
	if title.is_empty():
		return _failure("标题为空，无法切换草稿状态")
	var new_title := _title_for_draft(title, draft)
	if new_title == title:
		return _success({"isDraft": draft})
	var result := await request_json(
			HTTPClient.METHOD_PUT,
			build_url("/merge_requests/%d" % number),
			JSON.stringify({"title": new_title}),
	)
	if not bool(result.get("ok", false)):
		return result
	var normalized := _normalize(_as_dict(result.get("data", null)))
	return _success(normalized)


## 项目设置：默认分支 + 合并方式（squash_option 优先，其次 merge_method）。
func fetch_repository_info() -> Dictionary:
	var result := await request_json(
			HTTPClient.METHOD_GET,
			build_url("", "simple=true"),
	)
	if not bool(result.get("ok", false)):
		return result
	var project := _as_dict(result.get("data", null))
	var method := "merge"
	var squash_option := _text(project, "squash_option").to_lower()
	if squash_option == "always" or squash_option == "default_on":
		method = "squash"
	elif _text(project, "merge_method") == "rebase_merge":
		method = "rebase"
	return _success({
		"default_branch": _text(project, "default_branch"),
		"merge_method": method,
	})


func checkout_ref(number: int, _head_branch: String) -> String:
	if number <= 0:
		return ""
	return "refs/merge-requests/%d/head" % number


func merge_method_label(method: String) -> String:
	match method:
		"squash":
			return "squash（压缩提交）"
		"rebase":
			return "rebase（服务端变基）"
		_:
			return "merge（合并提交）"


## 加 / 去草稿前缀后的标题；已处于目标状态时原样返回。
func _title_for_draft(title: String, draft: bool) -> String:
	var pattern := RegEx.new()
	if pattern.compile(_DRAFT_PREFIX_PATTERN) != OK:
		return ("Draft: " + title) if draft else title
	var matched := pattern.search(title) != null
	if draft:
		return title if matched else "Draft: " + title
	if not matched:
		return title
	return pattern.sub(title, "").strip_edges()


## GitLab 原始 MR 对象 → 面板统一的字段。
func _normalize(mr: Dictionary) -> Dictionary:
	var fields := base_pull_fields()
	var number := int(mr.get("iid", 0))
	var author := _sub_dict(mr, "author")
	fields["number"] = number
	fields["display_id"] = "!%d" % number
	fields["title"] = _text(mr, "title")
	fields["url"] = _text(mr, "web_url")
	fields["head_branch"] = _text(mr, "source_branch")
	fields["base_branch"] = _text(mr, "target_branch")
	fields["draft"] = bool(mr.get("draft", mr.get("work_in_progress", false)))
	fields["author"] = _text(author, "name")
	fields["body"] = summarize_body(_text(mr, "description"))
	fields["head_sha"] = _text(_sub_dict(mr, "diff_refs"), "head_sha")
	# 冲突：has_conflicts 或旧的 merge_status / 新的 detailed_merge_status。
	var detailed := _text(mr, "detailed_merge_status")
	if bool(mr.get("has_conflicts", false)) or _text(mr, "merge_status") == "cannot_be_merged":
		fields["mergeable"] = "CONFLICTING"
	elif detailed == "checking" or (_text(mr, "merge_status") == "checking" and detailed.is_empty()):
		fields["mergeable"] = "UNKNOWN"
	elif detailed != "" and detailed != "mergeable":
		fields["mergeable"] = "BLOCKED"
	else:
		fields["mergeable"] = "MERGEABLE"
	fields["merge_state"] = detailed.to_upper()
	var pipeline := _sub_dict(mr, "head_pipeline")
	fields["ci_failed"] = _text(pipeline, "status") in ["failed", "canceled"]
	return fields
