@tool
extends "github_api.gd"

## GitHub 的 `gh` CLI 客户端：认证交给 gh 自己的登录态（`gh auth login`），
## 每条命令都带 `-R owner/repo`（从 origin 解析），不用设置里的 token。
##
## 与 REST 版输出同一套字段，面板不区分数据源。差别只在拿数据的方式：
## - `gh pr list --json` 没有 mergeable，列表返回后再逐个 `gh pr view` 补状态；
## - 合并用 `gh pr merge`，关闭用 `gh pr close`，草稿切换仍走 GraphQL（gh 没有对应子命令）。

## 最近一次 gh 失败原文，方便面板在状态里给出 gh 的报错。
var last_error := ""


func repo_slug() -> String:
	return project_path.strip_edges().trim_prefix("/").trim_suffix("/")


## gh 列表的原始对象 → 面板字段（只补列表给得出的，合并状态留给 enrich_item / 详情）。
func normalize_list_item(raw: Dictionary) -> Dictionary:
	var fields := normalize_item(raw)
	var author: Variant = raw.get("author", null)
	var login := ""
	if typeof(author) == TYPE_DICTIONARY:
		login = _text(author as Dictionary, "login")
	elif author != null:
		login = str(author)
	var number := int(raw.get("number", 0))
	fields["number"] = number
	fields["display_id"] = "#%d" % number
	fields["title"] = _text(raw, "title")
	fields["url"] = _text(raw, "url")
	fields["head_branch"] = _text(raw, "headRefName")
	fields["base_branch"] = _text(raw, "baseRefName")
	fields["draft"] = bool(raw.get("isDraft", false))
	fields["author"] = login
	fields["body"] = summarize_body(_text(raw, "body"))
	fields["head_sha"] = _text(raw, "headRefOid")
	return fields


func list_open() -> Dictionary:
	var result := await request_gh([
		"pr", "list",
		"--state", "open",
		"--limit", str(LIST_PAGE_SIZE),
		"--json", "number,title,url,headRefName,baseRefName,isDraft,author,headRefOid,body",
	])
	if not bool(result.get("ok", false)):
		return result
	var payload: Variant = result.get("data", null)
	if typeof(payload) != TYPE_ARRAY:
		return _failure("无法解析 gh pr list 的 JSON 数组")
	var items: Array = []
	for raw in (payload as Array):
		if typeof(raw) != TYPE_DICTIONARY:
			continue
		items.append(normalize_list_item(raw))
	return _success(items)


## gh 的列表没有合并状态：再逐个 `gh pr view` 补 mergeable / 变更行数。
func enrich_item(pr: Dictionary) -> Dictionary:
	var number := int(pr.get("number", 0))
	if number <= 0:
		return _failure("无效的 PR 编号")
	var result := await request_gh([
		"pr", "view", str(number),
		"--json", "mergeable,additions,deletions,changedFiles",
	])
	if not bool(result.get("ok", false)):
		# 补不到详情不算致命：列表照常显示，只是合并按钮状态未知。
		return _success(pr)
	var view: Dictionary = _as_dict(result.get("data", null))
	var mergeable := _state_text(_text(view, "mergeable"))
	var fields: Dictionary = pr.duplicate(true)
	fields["mergeable"] = "CONFLICTING" if mergeable == "CONFLICTING" else (
		"UNKNOWN" if mergeable == "UNKNOWN" else "MERGEABLE"
	)
	fields["merge_state"] = mergeable
	fields["additions"] = int(view.get("additions", pr.get("additions", 0)))
	fields["deletions"] = int(view.get("deletions", pr.get("deletions", 0)))
	fields["changed_files"] = int(view.get("changedFiles", pr.get("changed_files", 0)))
	return _success(fields)


func fetch_detail(number: int) -> Dictionary:
	if number <= 0:
		return _failure("无效的 PR 编号")
	var result := await request_gh([
		"pr", "view", str(number),
		"--json", "number,title,url,headRefName,baseRefName,isDraft,author,headRefOid,body,"
			+ "mergeable,additions,deletions,changedFiles,statusCheckRollup",
	])
	if not bool(result.get("ok", false)):
		return result
	var view: Dictionary = _as_dict(result.get("data", null))
	var pr := _normalize(_from_view(view))
	if _has_failed_check(view):
		pr["ci_failed"] = true
	return _success(pr)


## 合并：gh 的 --merge / --squash / --rebase 对应 REST 的 merge_method。
## gh 默认本地删分支（--delete-branch），插件只做远端操作，这里一律加 --delete-branch=false。
func merge_request(number: int, merge_method: String) -> Dictionary:
	if number <= 0:
		return _failure("无效的 PR 编号")
	var flag := "--merge"
	if merge_method == "squash":
		flag = "--squash"
	elif merge_method == "rebase":
		flag = "--rebase"
	var result := await request_gh(["pr", "merge", str(number), flag, "--delete-branch=false"])
	if not bool(result.get("ok", false)):
		var message := str(result.get("error", ""))
		if message.contains("not mergeable") or message.contains("conflict"):
			return _failure("此 PR 当前不可合并（可能有冲突或检查未通过）", 405)
		return _failure(message)
	return _success({"merged": true})


func close_request(number: int) -> Dictionary:
	if number <= 0:
		return _failure("无效的 PR 编号")
	var result := await request_gh(["pr", "close", str(number)])
	if not bool(result.get("ok", false)):
		return _failure(str(result.get("error", "")))
	return _success({"number": number})


## 仓库设置：默认分支用 `gh repo view --json defaultBranchRef`；
## gh 不提供「允许的合并方式」，这里按 merge，界面上仍可手动选。
## 注意 `gh repo view` 没有 -R 参数，所以这里直接传 owner/repo 位置参数。
func fetch_repository_info() -> Dictionary:
	var slug := repo_slug()
	if slug.is_empty():
		return _failure("无法从 origin 解析 owner/repo，gh 模式需要仓库路径")
	var result := await request_gh(["repo", "view", slug, "--json", "defaultBranchRef"], false)
	if not bool(result.get("ok", false)):
		return result
	var repo: Dictionary = _as_dict(result.get("data", null))
	var branch := _text(_sub_dict(repo, "defaultBranchRef"), "name")
	return _success({
		"default_branch": branch,
		"merge_method": "merge",
	})


## gh pr list 的原始对象 → REST 形状，好让共用的 _normalize 直接吃。
func _from_view(view: Dictionary) -> Dictionary:
	var author: Variant = view.get("author", null)
	var login := ""
	if typeof(author) == TYPE_DICTIONARY:
		login = _text(author as Dictionary, "login")
	elif author != null:
		login = str(author)
	var mergeable := _state_text(_text(view, "mergeable"))
	return {
		"number": int(view.get("number", 0)),
		"title": _text(view, "title"),
		"html_url": _text(view, "url"),
		"draft": bool(view.get("isDraft", false)),
		"head": {"ref": _text(view, "headRefName"), "sha": _text(view, "headRefOid")},
		"base": {"ref": _text(view, "baseRefName")},
		"user": {"login": login},
		"body": _text(view, "body"),
		# REST 用布尔 mergeable：CONFLICTING 明确给 false，MERGEABLE 交给 mergeable_state。
		"mergeable": false if mergeable == "CONFLICTING" else (
			true if mergeable == "MERGEABLE" else null
		),
		"mergeable_state": mergeable.to_lower(),
		"additions": int(view.get("additions", 0)),
		"deletions": int(view.get("deletions", 0)),
		"changed_files": int(view.get("changedFiles", 0)),
	}


## gh 的 mergeable 是 MERGEABLE / CONFLICTING / UNKNOWN 字符串，统一成大写。
func _state_text(value: String) -> String:
	var text := value.strip_edges().to_upper()
	if text == "MERGEABLE" or text == "CONFLICTING":
		return text
	return "UNKNOWN"


## statusCheckRollup 里出现失败 / 超时 / 取消就算 CI 失败。
func _has_failed_check(view: Dictionary) -> bool:
	var rollup: Variant = view.get("statusCheckRollup", null)
	if typeof(rollup) != TYPE_ARRAY:
		return false
	for item in (rollup as Array):
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var check: Dictionary = item
		var state := str(check.get("conclusion", check.get("state", ""))).strip_edges().to_upper()
		if state == "FAILURE" or state == "ERROR" or state == "TIMED_OUT" or state == "CANCELLED":
			return true
	return false


## 每次请求独立持有任务，切换配置释放客户端后仍能回收任务。
class GhRequest extends RefCounted:
	signal completed

	var output: Array = []
	var exit_code := -1
	var task_id: int

	func start(args: PackedStringArray) -> void:
		task_id = WorkerThreadPool.add_task(_execute.bind(args))

	func _execute(args: PackedStringArray) -> void:
		exit_code = OS.execute("gh", args, output, true)
		_finish.call_deferred()

	func _finish() -> void:
		WorkerThreadPool.wait_for_task_completion(task_id)
		completed.emit()


## gh 子命令对参数顺序敏感：`-R owner/repo` 只能跟 pr 这类子命令（`gh pr list -R ...`），
## 放在 `gh` 后面会被当成顶层 flag，所以这里插在子命令之后。
## `with_repo` 为 false 时由调用方自己给出仓库位置参数（例如 `gh repo view <owner/repo>`）。
func request_gh(arguments: Array, with_repo: bool = true) -> Dictionary:
	var slug := repo_slug()
	if slug.is_empty():
		return _failure("无法从 origin 解析 owner/repo，gh 模式需要仓库路径")
	if slug.contains("\n") or slug.contains("\r") or slug.get_slice_count("/") < 2:
		return _failure("origin 解析出的仓库路径不是 owner/repo：%s" % slug)
	if arguments.is_empty():
		return _failure("gh 调用缺少子命令")
	var args := PackedStringArray([str(arguments[0])])
	if with_repo:
		args.append("-R")
		args.append(slug)
	for index in range(1, arguments.size()):
		args.append(str(arguments[index]))
	var request := GhRequest.new()
	request.start(args)
	await request.completed
	var exit_code := request.exit_code
	var lines := PackedStringArray()
	for line in request.output:
		lines.append(str(line))
	# gh 的 stdout 只有 JSON；stderr（警告 / 提示）不能混进来，否则 JSON.parse_string 会整段失败。
	var joined := str(lines[0]).strip_edges() if lines.size() > 0 else ""
	if exit_code == -1:
		last_error = "无法启动 gh（请确认已安装并在 PATH 中）"
		return _failure(last_error)
	if exit_code != 0:
		last_error = joined if not joined.is_empty() else "gh 失败（退出码 %d）" % exit_code
		return _failure(last_error)
	last_error = ""
	if joined.is_empty():
		return _success(null)
	# 解析失败多半是 merge / close 这类没有 JSON 输出的子命令，按「成功但无数据」处理；
	# 需要数据的调用方会自己再判一次类型（例如列表要求数组）。
	var parsed: Variant = JSON.parse_string(joined)
	if parsed == null and not joined.begins_with("null"):
		return _success(null)
	return _success(parsed)
