@tool
extends Node

## PR / MR 远端接口基类：只做 HTTP 与 JSON，不碰界面。
## GitHub 与 GitLab 共用 token、请求、错误文案与归一化字段，
## 地址与字段映射在 github_api.gd / gitlab_api.gd 里。
##
## 线程注意：请求走 HTTPRequest 的异步信号（`use_threads` 只让底层传输在线程里跑），
## 等待与回调都在编辑器主线程，不会阻塞编辑器，也不会有工作线程碰场景树。

const REQUEST_TIMEOUT_SECONDS := 20.0

## 当前 provider："github" 或 "gitlab"。
var provider := "github"
## API 主机；空串表示用子类默认值。
var host := ""
## GitHub 是 owner/repo，GitLab 是 group/sub/project（不编码）。
var project_path := ""
## token；空串表示匿名请求。
var token := ""


func configure(new_provider: String, new_host: String, new_project_path: String, new_token: String) -> void:
	provider = new_provider
	host = _normalize_host(new_host)
	project_path = new_project_path.strip_edges().trim_prefix("/").trim_suffix("/")
	token = new_token.strip_edges()


## 子类覆盖：provider 的 API 根地址；空串表示配置不全。
func api_root() -> String:
	return ""


## 请求时统一带的头，子类补 provider 专属部分。
func default_headers() -> PackedStringArray:
	var headers := PackedStringArray(["Accept: application/json"])
	if not token.is_empty():
		if provider == "gitlab":
			headers.append("PRIVATE-TOKEN: " + token)
		else:
			headers.append("Authorization: Bearer " + token)
	return headers


## 拼出完整 URL；`path` 以 / 开头，`query` 不含问号。
func build_url(path: String, query: String = "") -> String:
	var root := api_root()
	if root.is_empty():
		return ""
	var url := root + path
	if not query.is_empty():
		url += "?" + query
	return url


## 一次请求，统一返回 {ok, status, data, error}。
func request_json(
		method: int,
		url: String,
		body: String = "",
		extra_headers: PackedStringArray = PackedStringArray(),
) -> Dictionary:
	if url.is_empty():
		return _failure("API 地址为空，请检查设置里的 host 与项目路径")
	if not is_inside_tree():
		return _failure("接口客户端还没挂进场景树，无法发请求")
	var http := HTTPRequest.new()
	http.timeout = REQUEST_TIMEOUT_SECONDS
	http.use_threads = true
	add_child(http)
	var headers := default_headers()
	headers.append_array(extra_headers)
	if not body.is_empty():
		headers.append("Content-Type: application/json")
	var start_error := http.request(url, headers, method, body)
	if start_error != OK:
		http.queue_free()
		return _failure("无法发起请求：%s" % error_string(start_error))

	var response: Array = await http.request_completed
	if is_instance_valid(http):
		http.queue_free()
	if not is_instance_valid(self) or not is_inside_tree():
		return _failure("接口客户端已卸载")

	var result := int(response[0])
	var status := int(response[1])
	var raw: PackedByteArray = response[3]
	if result != HTTPRequest.RESULT_SUCCESS:
		return _failure("请求失败：%s" % _result_text(result), status)
	var text := raw.get_string_from_utf8()
	var data: Variant = null
	if not text.strip_edges().is_empty():
		data = JSON.parse_string(text)
	if status < 200 or status >= 300:
		return _failure(_error_text(data, status), status)
	return _success(data, status)


# ---- 子类实现的能力；默认返回失败，方便面板统一处理 ----

func list_open() -> Dictionary:
	return _failure("当前 provider 不支持列表")


func fetch_detail(_number: int) -> Dictionary:
	return _failure("当前 provider 不支持详情")


func merge_request(_number: int, _merge_method: String) -> Dictionary:
	return _failure("当前 provider 不支持合并")


func close_request(_number: int) -> Dictionary:
	return _failure("当前 provider 不支持关闭")


func set_draft(_pr: Dictionary, _draft: bool) -> Dictionary:
	return _failure("当前 provider 不支持草稿切换")


## 返回 {ok, data:{default_branch, merge_method}, error}；
## merge_method 取 merge / squash / rebase。
func fetch_repository_info() -> Dictionary:
	return _failure("当前 provider 不支持读取仓库设置")


## PR / MR head 的 fetch ref。
func checkout_ref(_number: int, _head_branch: String) -> String:
	return ""


## 原始列表项 → 面板字段；GitHub REST 与 gh CLI 共用这份归一化。
func normalize_item(raw: Dictionary) -> Dictionary:
	return raw


## 原始列表项 → 面板字段；子类可在这里补列表里没有、但归一化后能拿到的状态。
func normalize_list_item(raw: Dictionary) -> Dictionary:
	return normalize_item(raw)


## 列表返回后逐个补详情（子类按需覆盖：例如 gh 没有 REST 的 mergeable，只能再查一次）。
func enrich_item(pr: Dictionary) -> Dictionary:
	return _success(pr)


## PR / MR 编号 → 统一字段（供详情使用）。
func normalize_number(number: int) -> int:
	return number


## 归一化后的公共字段，两个 provider 都补上自己那部分。
func base_pull_fields() -> Dictionary:
	return {
		"number": 0,
		"title": "",
		"url": "",
		"head_branch": "",
		"base_branch": "",
		"draft": false,
		"author": "",
		"body": "",
		"mergeable": "UNKNOWN",
		"merge_state": "",
		"review": "",
		"additions": 0,
		"deletions": 0,
		"changed_files": 0,
		"ci_failed": false,
		"head_sha": "",
		"node_id": "",
	}


func _error_text(data: Variant, status: int) -> String:
	if typeof(data) == TYPE_DICTIONARY:
		var body: Dictionary = data
		var message: Variant = body.get("message", body.get("error", ""))
		if typeof(message) == TYPE_ARRAY:
			var parts := PackedStringArray()
			for item in message:
				parts.append(str(item))
			var joined := "，".join(parts).strip_edges()
			if not joined.is_empty():
				return joined
		elif message != null and not str(message).strip_edges().is_empty():
			return str(message).strip_edges()
		var errors: Variant = body.get("errors", null)
		if typeof(errors) == TYPE_ARRAY:
			var parts := PackedStringArray()
			for item in errors:
				if typeof(item) == TYPE_DICTIONARY:
					parts.append(str((item as Dictionary).get("message", "")))
				else:
					parts.append(str(item))
			var joined := "，".join(parts).strip_edges()
			if not joined.is_empty():
				return joined
	if status == 401:
		return "HTTP 401：token 缺失或无效"
	if status == 403:
		return "HTTP 403：token 权限不足或触发了限流"
	if status == 404:
		return "HTTP 404：仓库或编号不存在（也可能是 token 看不到私有仓库）"
	return "HTTP %d" % status


func _result_text(result: int) -> String:
	var where := api_root()
	match result:
		HTTPRequest.RESULT_CANT_CONNECT:
			return "连不上 %s" % where
		HTTPRequest.RESULT_CANT_RESOLVE:
			return "解析不了 %s 的域名" % where
		HTTPRequest.RESULT_CONNECTION_ERROR:
			return "连接被中断"
		HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			return "TLS 握手失败"
		HTTPRequest.RESULT_TIMEOUT:
			return "请求超时（%d 秒）" % int(REQUEST_TIMEOUT_SECONDS)
		_:
			return "HTTPRequest 结果码 %d" % result


func _success(data: Variant = null, status: int = 200) -> Dictionary:
	return {"ok": true, "status": status, "data": data, "error": ""}


func _failure(error: String, status: int = 0) -> Dictionary:
	return {"ok": false, "status": status, "data": null, "error": error}


func _normalize_host(value: String) -> String:
	var text := value.strip_edges()
	while text.ends_with("/"):
		text = text.trim_suffix("/")
	return text


## 安全取子字典：字段不是字典时返回空字典。
func _sub_dict(source: Dictionary, key: String) -> Dictionary:
	var value: Variant = source.get(key, {})
	if typeof(value) == TYPE_DICTIONARY:
		return value
	return {}


## 取字符串字段；字段缺失或为 null 时返回空串（`str(null)` 会得到 "<null>"）。
func _text(source: Dictionary, key: String, default_value: String = "") -> String:
	var value: Variant = source.get(key, null)
	if value == null:
		return default_value
	return str(value)


## 把 Variant 安全收成 Array。
func _as_array(value: Variant) -> Array:
	if typeof(value) == TYPE_ARRAY:
		return value
	return []


## 把 Variant 安全收成 Dictionary。
func _as_dict(value: Variant) -> Dictionary:
	if typeof(value) == TYPE_DICTIONARY:
		return value
	return {}


## 把 HTML/Markdown 正文压成单行摘要，供行 tooltip 用。
func summarize_body(body: String, limit: int = 160) -> String:
	var text := body.replace("\r", "").strip_edges()
	if text.length() > limit:
		text = text.substr(0, limit) + "…"
	return text
