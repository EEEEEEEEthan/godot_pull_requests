@tool
extends RefCounted

## provider 配置解析：每个 provider 各有独立的一组设置，互不串值。
##
## 每个 provider 只存两样东西：`repo`（一行仓库地址）与 `token`。
## 键名形如 `pull_requests/github/repo`、`pull_requests/gitlab/token`；
## 只有「当前用哪个 provider」是全局的（`pull_requests/provider`，默认 github）。
##
## `repo` 既可以是 URL，也可以是裸路径：
##   `EEEEEEthan/godot_pull_requests`、`ethan/zues`、
##   `https://developer.coconut.is:3737/ethan/zues.git`、`git@host:group/proj.git`
## scheme / host / 端口 / 项目路径全部从它解析；留空则用 origin。
## host 与默认分支都不再单独存设置。
##
## 全是静态函数（无状态），方便 headless 直接跑测试。

const PROVIDER_GITHUB := "github"
const PROVIDER_GITLAB := "gitlab"

## 全局：当前选中的 provider。
const SETTING_PROVIDER := "pull_requests/provider"
const PROVIDERS := [PROVIDER_GITHUB, PROVIDER_GITLAB]

## 每个 provider 各自一组，键名 = 组前缀 + "/" + 下面这些。
const PROVIDER_KEYS := ["repo", "token"]

## 旧版本用过的键；读到就迁移成 repo / 忽略，不报错。
const LEGACY_KEYS := ["host", "project_path", "default_branch"]

const SETTING_PROVIDER_HINT := "github,gitlab"
const DEFAULT_PROVIDER := PROVIDER_GITHUB

## provider → token 环境变量名。
const ENV_TOKENS := {
	"github": "GITHUB_TOKEN",
	"gitlab": "GITLAB_TOKEN",
}

## provider → 生成 token 的网页；站点能解析出来时再拼具体地址。
const TOKEN_PAGE_PATHS := {
	"github": "/settings/tokens",
	"gitlab": "/-/user_settings/personal_access_tokens",
}


static func is_known_provider(value: String) -> bool:
	return value == PROVIDER_GITHUB or value == PROVIDER_GITLAB


static func normalize_provider(value: String) -> String:
	var name := value.strip_edges().to_lower()
	return name if is_known_provider(name) else DEFAULT_PROVIDER


## 组前缀：`pull_requests/github` / `pull_requests/gitlab`。
static func group_prefix(provider: String) -> String:
	return "pull_requests/" + normalize_provider(provider)


## 某个 provider 某一项的完整设置键名。
static func setting_name(provider: String, key: String) -> String:
	return group_prefix(provider) + "/" + key


## 一组空值，字段与 PROVIDER_KEYS 一致。
static func empty_group() -> Dictionary:
	return {"repo": "", "token": ""}


## 需要登记 / 快照的全部设置键名（全局 provider + 两组的 repo / token）。
static func setting_names() -> PackedStringArray:
	var names := PackedStringArray([SETTING_PROVIDER])
	for provider in PROVIDERS:
		for key in PROVIDER_KEYS:
			names.append(setting_name(str(provider), str(key)))
	return names


## 是不是一个带主机信息的仓库地址（而不是裸的 owner/repo 路径）。
static func looks_like_url(value: String) -> bool:
	var text := value.strip_edges()
	if text.is_empty():
		return false
	if text.contains("://"):
		return true
	# scp 风格 git@host:path（`:`` 必须出现在第一个 `/` 之前）。
	var at := text.find("@")
	var colon := text.find(":")
	var slash := text.find("/")
	return at >= 0 and colon > at and (slash < 0 or colon < slash)


## 从仓库地址解析 scheme / host（保留端口）/ hostname / 项目路径。
## 支持 https://host:port/a/b.git、git@host:a/b.git、ssh://git@host:2222/a/b.git、http://host/a/b。
## 也会接受裸路径（owner/repo、group/sub/project）：这时 host 为空，只给 project_path。
## 返回 {kind, provider, scheme, host, hostname, port, site, project_path}，解析不了时字段是空串。
static func parse_repo(value: String) -> Dictionary:
	var result := {
		"kind": "",
		"provider": "",
		"scheme": "",
		"host": "",
		"hostname": "",
		"port": "",
		"site": "",
		"project_path": "",
	}
	var text := value.strip_edges()
	if text.is_empty():
		return result

	if not looks_like_url(text):
		var bare := text.trim_prefix("/").trim_suffix("/")
		if bare.ends_with(".git"):
			bare = bare.substr(0, bare.length() - 4)
		if bare.get_slice_count("/") < 2 or _has_newline(bare):
			return result
		result["kind"] = "path"
		result["project_path"] = bare
		return result

	if text.ends_with(".git"):
		text = text.substr(0, text.length() - 4)

	var rest := text
	var scheme := "https"
	var scheme_sep := rest.find("://")
	if scheme_sep >= 0:
		scheme = rest.substr(0, scheme_sep).to_lower()
		rest = rest.substr(scheme_sep + 3)
	else:
		# scp 风格 git@host:path → host/path。
		var colon := rest.find(":")
		if colon >= 0:
			rest = rest.substr(0, colon) + "/" + rest.substr(colon + 1)
		scheme = "ssh"
	var at := rest.find("@")
	if at >= 0:
		rest = rest.substr(at + 1)
	var parts := rest.split("/", true, 1)
	if parts.size() < 2:
		return result
	var host := str(parts[0]).strip_edges()
	var path := str(parts[1]).strip_edges().trim_prefix("/").trim_suffix("/")
	if host.is_empty() or path.is_empty() or path.get_slice_count("/") < 2:
		return result
	if _has_newline(host) or _has_newline(path):
		return result

	# hostname 去掉端口（IPv6 的 [::1]:2222 也照顾到），port 单独留出来。
	var hostname := host
	var port := ""
	if host.begins_with("["):
		var close_bracket := host.find("]")
		if close_bracket > 0:
			hostname = host.substr(0, close_bracket + 1)
			if host.length() > close_bracket + 2 and host[close_bracket + 1] == ":":
				port = host.substr(close_bracket + 2)
	else:
		var port_sep := host.rfind(":")
		if port_sep > 0:
			hostname = host.substr(0, port_sep)
			port = host.substr(port_sep + 1)

	result["kind"] = "url"
	result["provider"] = provider_for_host(hostname)
	result["scheme"] = scheme
	result["host"] = host
	result["hostname"] = hostname
	result["port"] = port
	result["site"] = (scheme if scheme != "ssh" else "https") + "://" + host
	result["project_path"] = path
	return result


## 兼容旧调用：从仓库地址推断 provider / host / 项目路径。
static func parse_remote_url(remote_url: String) -> Dictionary:
	return parse_repo(remote_url)


## github.com（含子域）视为 GitHub，其他一律按 GitLab 处理。
static func provider_for_host(host: String) -> String:
	var name := host.to_lower()
	if name == "github.com" or name.ends_with(".github.com"):
		return PROVIDER_GITHUB
	return PROVIDER_GITLAB


## 读全部设置：`provider` 是当前选中的，`groups` 是两组各自的值。
## 旧版本留下的 host / project_path / default_branch 会被迁移（能拼成 repo 就拼）
## 或直接忽略，不会报错。
static func read_settings() -> Dictionary:
	var result := {"provider": "", "groups": {}}
	for provider in PROVIDERS:
		result["groups"][str(provider)] = empty_group()
	if not Engine.is_editor_hint():
		return result
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return result
	if settings.has_setting(SETTING_PROVIDER):
		result["provider"] = str(settings.get_setting(SETTING_PROVIDER)).strip_edges().to_lower()
	for provider in PROVIDERS:
		var name := str(provider)
		var group: Dictionary = result["groups"][name]
		for key in PROVIDER_KEYS:
			var setting := setting_name(name, str(key))
			if settings.has_setting(setting):
				group[key] = str(settings.get_setting(setting)).strip_edges()
		if str(group.get("repo", "")).is_empty():
			group["repo"] = legacy_repo_value(settings, name)
	return result


## 旧键迁移：`<group>/project_path` 直接当 repo；
## 若还留着 `host`，拼成 `https://host/project_path` 才能保住原来的主机。
static func legacy_repo_value(settings: EditorSettings, provider: String) -> String:
	var path_key := setting_name(provider, "project_path")
	var host_key := setting_name(provider, "host")
	var legacy_path := ""
	var legacy_host := ""
	if settings.has_setting(path_key):
		legacy_path = str(settings.get_setting(path_key)).strip_edges().trim_prefix("/").trim_suffix("/")
	if settings.has_setting(host_key):
		legacy_host = str(settings.get_setting(host_key)).strip_edges().trim_prefix("https://")
		legacy_host = legacy_host.trim_prefix("http://").trim_suffix("/")
	if legacy_path.is_empty():
		return ""
	if legacy_host.is_empty():
		return legacy_path
	return "https://" + legacy_host + "/" + legacy_path


## 按当前 provider 解析出最终配置；只读当前 provider 那一组，另一组完全不参与。
## 返回 {provider, group, groups, repo, repo_kind, scheme, host, hostname, port, site,
##       project_path, project_path_from_origin, token, token_source, inferred,
##       origin_url, other_group_configured, error}。
static func resolve(origin_url: String, settings: Dictionary = {}) -> Dictionary:
	var used := settings if not settings.is_empty() else read_settings()
	var origin := parse_repo(origin_url)

	var provider := normalize_provider(str(used.get("provider", "")))
	if not is_known_provider(str(used.get("provider", "")).strip_edges().to_lower()):
		# 没显式选过就用 origin 推断，推不出来再落到默认 GitHub。
		if is_known_provider(str(origin.get("provider", ""))):
			provider = str(origin.get("provider", ""))
	var groups: Dictionary = used.get("groups", {})
	var group: Dictionary = groups.get(provider, empty_group())

	var repo := str(group.get("repo", "")).strip_edges()
	var parsed := parse_repo(repo)
	var project_path := str(parsed.get("project_path", ""))
	var scheme := str(parsed.get("scheme", ""))
	var host := str(parsed.get("host", ""))
	var hostname := str(parsed.get("hostname", ""))
	var port := str(parsed.get("port", ""))
	var site := str(parsed.get("site", ""))
	var from_origin := false

	if project_path.is_empty():
		# 没填 repo（或填了但解析不出来）：退回 origin，但只有 origin 属于同一 provider 才用。
		if str(origin.get("provider", "")) == provider:
			project_path = str(origin.get("project_path", ""))
			scheme = str(origin.get("scheme", ""))
			host = str(origin.get("host", ""))
			hostname = str(origin.get("hostname", ""))
			port = str(origin.get("port", ""))
			site = str(origin.get("site", ""))
			from_origin = not project_path.is_empty()
	elif str(parsed.get("kind", "")) == "path":
		# 只给了 owner/repo 这种裸路径：主机要么来自 origin（同 provider），要么留空让客户端用默认。
		scheme = ""
		host = ""
		hostname = ""
		port = ""
		site = ""
		if str(origin.get("provider", "")) == provider:
			scheme = str(origin.get("scheme", ""))
			host = str(origin.get("host", ""))
			hostname = str(origin.get("hostname", ""))
			port = str(origin.get("port", ""))
			site = str(origin.get("site", ""))

	var token := str(group.get("token", "")).strip_edges()
	var token_source := "" if token.is_empty() else "设置"
	if token.is_empty():
		var env_name := str(ENV_TOKENS.get(provider, ""))
		if not env_name.is_empty():
			token = OS.get_environment(env_name).strip_edges()
			if not token.is_empty():
				token_source = env_name

	var error := ""
	if project_path.is_empty():
		error = "还没有可用的 %s 仓库：请填一行仓库地址，或把 origin 指向它" % provider

	return {
		"provider": provider,
		"group": group.duplicate(true),
		"groups": groups,
		"repo": repo,
		"repo_kind": str(parsed.get("kind", "")),
		"scheme": scheme,
		"host": host,
		"hostname": hostname,
		"port": port,
		"site": site,
		"project_path": project_path,
		"project_path_from_origin": from_origin,
		"token": token,
		"token_source": token_source,
		"inferred": origin,
		"origin_url": origin_url.strip_edges(),
		"other_group_configured": has_group_values(groups, other_provider(provider)),
		"error": error,
	}


static func other_provider(provider: String) -> String:
	return PROVIDER_GITLAB if normalize_provider(provider) == PROVIDER_GITHUB else PROVIDER_GITHUB


## 这一组是否填过东西（有 repo 或 token 就算配过）。
static func has_group_values(groups: Dictionary, provider: String) -> bool:
	var group: Dictionary = groups.get(normalize_provider(provider), {})
	return not str(group.get("repo", "")).strip_edges().is_empty() \
			or not str(group.get("token", "")).strip_edges().is_empty()


## token 生成页：GitHub 是站点 /settings/tokens，GitLab 是 /-/user_settings/personal_access_tokens。
static func token_page_url(provider: String, site: String, fallback_site: String) -> String:
	var base := site.strip_edges()
	if base.is_empty():
		base = fallback_site.strip_edges()
	if base.is_empty():
		base = "https://github.com" if normalize_provider(provider) == PROVIDER_GITHUB else "https://gitlab.com"
	# 只要站点根，API 主机（api.github.com）换成网页主机。
	if base.contains("://"):
		var scheme := base.split("://")[0]
		var rest := base.split("://")[1]
		var host := rest.split("/")[0]
		base = scheme + "://" + host
	else:
		base = "https://" + base.split("/")[0]
	base = base.replace("://api.github.com", "://github.com")
	while base.ends_with("/"):
		base = base.trim_suffix("/")
	var path := str(TOKEN_PAGE_PATHS.get(normalize_provider(provider), ""))
	if path.is_empty():
		return base
	return base + path


## `git symbolic-ref --short refs/remotes/origin/HEAD` 的结果：origin/main → main。
static func default_branch_from_symbolic_ref(output: String) -> String:
	var text := output.strip_edges()
	if text.is_empty() or text.contains(" ") or _has_newline(text):
		return ""
	if text.begins_with("refs/remotes/"):
		text = text.substr("refs/remotes/".length())
	var slash := text.find("/")
	if slash >= 0:
		text = text.substr(slash + 1)
	return text if not text.is_empty() else ""


## `git remote show origin` 输出里的 `HEAD branch: main`。
static func default_branch_from_remote_show(output: String) -> String:
	for line in output.replace("\r", "").split("\n"):
		var trimmed := line.strip_edges()
		if not trimmed.begins_with("HEAD branch:"):
			continue
		var value := trimmed.substr("HEAD branch:".length()).strip_edges()
		if value == "(unknown)" or value.is_empty():
			return ""
		return value
	return ""


static func _has_newline(value: String) -> bool:
	return value.contains("\n") or value.contains("\r")
