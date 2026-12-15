@tool
extends "pr_api_base.gd"

## GitHub 的 REST 客户端：只要 token 就能跑，不依赖 `gh`。
## 合并 / 关闭 / 草稿切换 / 仓库设置全走 REST；gh CLI 版见 github_gh_api.gd。
## 草稿切换 REST 不支持，用 GraphQL 的 convertPullRequestToDraft 与 markPullRequestReadyForReview。

const DEFAULT_API_HOST := "https://api.github.com"
const LIST_PAGE_SIZE := 100


func api_root() -> String:
	var base := api_base()
	if base.is_empty() or project_path.is_empty():
		return ""
	return base + "/repos/" + project_path


func default_headers() -> PackedStringArray:
	var headers := PackedStringArray([
		"Accept: application/vnd.github+json",
		"X-GitHub-Api-Version: 2022-11-28",
	])
	if not token.is_empty():
		headers.append("Authorization: Bearer " + token)
	return headers


## 列表：PR 摘要。合并状态 REST 列表里没有，留给详情补。
func list_open() -> Dictionary:
	var result := await request_json(
			HTTPClient.METHOD_GET,
			build_url("/pulls", "state=open&per_page=%d&sort=updated&direction=desc" % LIST_PAGE_SIZE),
	)
	if not bool(result.get("ok", false)):
		return result
	var items: Array = []
	for raw in _as_array(result.get("data", null)):
		if typeof(raw) != TYPE_DICTIONARY:
			continue
		var pr: Dictionary = raw
		if str(pr.get("state", "")).to_lower() != "open":
			continue
		items.append(_normalize(pr))
	return _success(items)


## 详情：补 mergeable / 变更行数 / CI 状态。
func fetch_detail(number: int) -> Dictionary:
	if number <= 0:
		return _failure("无效的 PR 编号")
	var result := await request_json(HTTPClient.METHOD_GET, build_url("/pulls/%d" % number))
	if not bool(result.get("ok", false)):
		return result
	var pr: Dictionary = _normalize(_as_dict(result.get("data", null)))
	if pr.get("head_sha", "") != "":
		var status := await request_json(
				HTTPClient.METHOD_GET,
				build_url("/commits/%s/status" % str(pr.get("head_sha", ""))),
		)
		if bool(status.get("ok", false)):
			var state := _text(_as_dict(status.get("data", null)), "state").to_lower()
			pr["ci_failed"] = state == "failure" or state == "error"
	return _success(pr)


## merge_method 取 merge / squash / rebase，对应仓库设置里的允许项。
func merge_request(number: int, merge_method: String) -> Dictionary:
	if number <= 0:
		return _failure("无效的 PR 编号")
	var method := merge_method
	if method != "squash" and method != "rebase":
		method = "merge"
	var body := JSON.stringify({"merge_method": method})
	var result := await request_json(
			HTTPClient.METHOD_PUT,
			build_url("/pulls/%d/merge" % number),
			body,
	)
	if not bool(result.get("ok", false)):
		if int(result.get("status", 0)) == 405:
			return _failure("此 PR 当前不可合并（可能有冲突或检查未通过）", 405)
		if int(result.get("status", 0)) == 409:
			return _failure("PR head 已变动，请刷新后重试", 409)
		return result
	var payload := _as_dict(result.get("data", null))
	if not bool(payload.get("merged", false)):
		return _failure(_text(payload, "message", "合并未完成"))
	return _success(payload)


func close_request(number: int) -> Dictionary:
	if number <= 0:
		return _failure("无效的 PR 编号")
	var result := await request_json(
			HTTPClient.METHOD_PATCH,
			build_url("/pulls/%d" % number),
			JSON.stringify({"state": "closed"}),
	)
	if not bool(result.get("ok", false)):
		return result
	return _success(_normalize(_as_dict(result.get("data", null))))


## 草稿 ↔ 可审查：REST 没有这个字段，只能走 GraphQL 的两条 mutation。
func set_draft(pr: Dictionary, draft: bool) -> Dictionary:
	var node_id := _text(pr, "node_id")
	if node_id.is_empty():
		return _failure("缺少 PR 的 node_id，无法切换草稿状态")
	var mutation := "convertPullRequestToDraft" if draft else "markPullRequestReadyForReview"
	var query := (
		"mutation($id:ID!){%s(input:{pullRequestId:$id}){pullRequest{isDraft}}}"
		% mutation
	)
	var result := await request_json(
			HTTPClient.METHOD_POST,
			graphql_url(),
			JSON.stringify({"query": query, "variables": {"id": node_id}}),
	)
	if not bool(result.get("ok", false)):
		return result
	var payload := _as_dict(result.get("data", null))
	var errors: Variant = payload.get("errors", null)
	if typeof(errors) == TYPE_ARRAY and not (errors as Array).is_empty():
		return _failure(_error_text(payload, int(result.get("status", 0))))
	var mutated := _as_dict(_as_dict(payload.get("data", null)).get(mutation, null))
	var changed := _as_dict(mutated.get("pullRequest", null))
	return _success({"isDraft": bool(changed.get("isDraft", draft))})


## 仓库设置：默认分支 + 允许的合并方式（merge > squash > rebase）。
func fetch_repository_info() -> Dictionary:
	var result := await request_json(HTTPClient.METHOD_GET, build_url(""))
	if not bool(result.get("ok", false)):
		return result
	var repo := _as_dict(result.get("data", null))
	var method := "merge"
	if not bool(repo.get("allow_merge_commit", true)):
		if bool(repo.get("allow_squash_merge", false)):
			method = "squash"
		elif bool(repo.get("allow_rebase_merge", false)):
			method = "rebase"
	return _success({
		"default_branch": _text(repo, "default_branch"),
		"merge_method": method,
	})


func checkout_ref(number: int, _head_branch: String) -> String:
	if number <= 0:
		return ""
	return "pull/%d/head" % number


func merge_method_label(method: String) -> String:
	match method:
		"squash":
			return "squash（压缩提交）"
		"rebase":
			return "rebase（变基）"
		_:
			return "merge（合并提交）"


## GraphQL 端点：api.github.com 是 /graphql，GHE 是 /api/graphql（`api_base` 已含 /api/v3）。
func graphql_url() -> String:
	var base := api_base()
	if base.ends_with("/api/v3"):
		return base.trim_suffix("/v3") + "/graphql"
	if base.ends_with("/api"):
		return base + "/graphql"
	return base + "/graphql"


## REST 根：空表示 api.github.com；github.com 换成 api.github.com；其它主机按 GHE 补 /api/v3。
func api_base() -> String:
	var raw := host.strip_edges()
	while raw.ends_with("/"):
		raw = raw.trim_suffix("/")
	if raw.is_empty():
		return DEFAULT_API_HOST
	var has_scheme := raw.begins_with("http://") or raw.begins_with("https://")
	var site := raw if has_scheme else "https://" + raw
	var site_host := site.split("://")[1].split("/")[0]
	var hostname := site_host.split(":")[0]
	if hostname.begins_with("api."):
		return site
	if hostname == "github.com" or hostname.ends_with(".github.com"):
		return site.replace(hostname, "api." + hostname)
	if site.ends_with("/api/v3"):
		return site
	return site + "/api/v3"


## 统一字段 → 面板用；GitHub REST 与 gh CLI 两个来源都走这里，保证 UI 不区分数据源。
func _normalize(pr: Dictionary) -> Dictionary:
	var fields := base_pull_fields()
	var number := int(pr.get("number", 0))
	var head := _sub_dict(pr, "head")
	var base := _sub_dict(pr, "base")
	var user := _sub_dict(pr, "user")
	fields["number"] = number
	fields["display_id"] = "#%d" % number
	fields["title"] = _text(pr, "title")
	fields["url"] = _text(pr, "html_url")
	fields["head_branch"] = _text(head, "ref")
	fields["base_branch"] = _text(base, "ref")
	fields["draft"] = bool(pr.get("draft", false))
	fields["author"] = _text(user, "login")
	fields["body"] = summarize_body(_text(pr, "body"))
	fields["head_sha"] = _text(head, "sha")
	fields["node_id"] = _text(pr, "node_id")
	# REST 只有 mergeable（可空）与 mergeable_state，把两者折成面板用的三态。
	var mergeable_state := _text(pr, "mergeable_state").to_lower()
	if mergeable_state == "dirty" or pr.get("mergeable", null) == false:
		fields["mergeable"] = "CONFLICTING"
	elif mergeable_state == "unknown" or pr.get("mergeable", null) == null:
		fields["mergeable"] = "UNKNOWN"
	else:
		fields["mergeable"] = "MERGEABLE"
	fields["merge_state"] = mergeable_state.to_upper()
	fields["additions"] = int(pr.get("additions", 0))
	fields["deletions"] = int(pr.get("deletions", 0))
	fields["changed_files"] = int(pr.get("changed_files", 0))
	return fields
