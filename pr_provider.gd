@tool
extends RefCounted

## provider 配置解析：每个 provider 各有独立的一组设置，互不串值。
##
## 每个 provider 都存 `token`，键名形如 `pull_requests/github/token`、
## `pull_requests/gitlab/token`；GitHub 组多一个 `auth`（`gh` / `token`），
## 决定远端读写走 `gh` CLI 还是 REST；只有「当前用哪个 provider」是全局的
## （`pull_requests/provider`，默认 github）。
##
## 仓库地址不再进设置：一律从 origin 远程解析，provider 也优先由 origin 推断。
## 旧版本留下的 `repo` / `host` / `project_path` / `default_branch` 键会被直接删掉。
##
## 全是静态函数（无状态），方便 headless 直接跑测试。

const PROVIDER_GITHUB := "github"
const PROVIDER_GITLAB := "gitlab"

## 全局：当前选中的 provider。
const SETTING_PROVIDER := "pull_requests/provider"
const PROVIDERS := [PROVIDER_GITHUB, PROVIDER_GITLAB]

## GitHub 的认证方式：走 `gh` CLI，还是走 REST + token。
## 默认 token，避免没装 gh 的环境升级后突然读不到列表。
const AUTH_GH := "gh"
const AUTH_TOKEN := "token"
const AUTH_MODES := [AUTH_GH, AUTH_TOKEN]
const DEFAULT_AUTH := AUTH_TOKEN
const SETTING_AUTH_HINT := "gh,token"

## 每个 provider 各自一组，键名 = 组前缀 + "/" + 下面这些。
## 认证方式只有 GitHub 组有，见 keys_for。
const PROVIDER_KEYS := ["token"]
const GITHUB_KEYS := ["auth", "token"]

## 旧版本用过的键；启动时直接删掉，不报错。
const LEGACY_KEYS := ["repo", "host", "project_path", "default_branch"]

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


## 某一组有哪些键：GitHub 组多一个 `auth`。
static func keys_for(provider: String) -> Array:
	return GITHUB_KEYS if normalize_provider(provider) == PROVIDER_GITHUB else PROVIDER_KEYS


## 认不认这个认证方式（只有 GitHub 有；不认的值一律回落到默认 token）。
static func is_known_auth(value: String) -> bool:
	return AUTH_MODES.has(value.strip_edges().to_lower())


static func normalize_auth(value: String) -> String:
	var mode := value.strip_edges().to_lower()
	return mode if is_known_auth(mode) else DEFAULT_AUTH


## 组前缀：`pull_requests/github` / `pull_requests/gitlab`。
static func group_prefix(provider: String) -> String:
	return "pull_requests/" + normalize_provider(provider)


## 某个 provider 某一项的完整设置键名。
static func setting_name(provider: String, key: String) -> String:
	return group_prefix(provider) + "/" + key


## 一组空值，字段与 keys_for 一致（token 永远在）。
static func empty_group(provider: String = PROVIDER_GITHUB) -> Dictionary:
	var group := {"token": ""}
	if normalize_provider(provider) == PROVIDER_GITHUB:
		group["auth"] = DEFAULT_AUTH
	return group


## 需要登记 / 快照的全部设置键名（全局 provider + 两组的 token，外加 GitHub 的 auth）。
static func setting_names() -> PackedStringArray:
	var names := PackedStringArray([SETTING_PROVIDER])
	for provider in PROVIDERS:
		for key in keys_for(str(provider)):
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


## 读全部设置：`provider` 是当前选中的，`groups` 是两组各自的值（token，GitHub 另有 auth）。
static func read_settings() -> Dictionary:
	var result := {"provider": "", "groups": {}}
	for provider in PROVIDERS:
		result["groups"][str(provider)] = empty_group(str(provider))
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
		for key in keys_for(name):
			var setting := setting_name(name, str(key))
			if settings.has_setting(setting):
				group[key] = str(settings.get_setting(setting)).strip_edges()
		if group.has("auth"):
			group["auth"] = normalize_auth(str(group["auth"]))
	return result


## 按当前 provider 解析出最终配置：仓库一律来自 origin，认证方式是 GitHub 组的 auth（默认 token）。
## 返回 {provider, group, groups, repo, repo_kind, scheme, host, hostname, port, site,
##       project_path, project_path_from_origin, token, token_source, auth, auth_source, inferred,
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
	var group: Dictionary = groups.get(provider, empty_group(provider))

	var repo := origin_url.strip_edges()
	var project_path := ""
	var scheme := ""
	var host := ""
	var hostname := ""
	var port := ""
	var site := ""
	var from_origin := false
	# 只有 origin 属于当前 provider 才用它的仓库路径；否则视为没配置。
	if str(origin.get("provider", "")) == provider:
		project_path = str(origin.get("project_path", ""))
		scheme = str(origin.get("scheme", ""))
		host = str(origin.get("host", ""))
		hostname = str(origin.get("hostname", ""))
		port = str(origin.get("port", ""))
		site = str(origin.get("site", ""))
		from_origin = not project_path.is_empty()

	var token := str(group.get("token", "")).strip_edges()
	var token_source := "" if token.is_empty() else "设置"
	if token.is_empty():
		var env_name := str(ENV_TOKENS.get(provider, ""))
		if not env_name.is_empty():
			token = OS.get_environment(env_name).strip_edges()
			if not token.is_empty():
				token_source = env_name

	# 认证方式只有 GitHub 有；GitLab 永远走 REST token，这里给空串。
	var auth := ""
	var auth_source := ""
	if provider == PROVIDER_GITHUB:
		auth = normalize_auth(str(group.get("auth", "")))
		auth_source = "设置"
		# 选了 gh CLI 却没有 token：能拿到的 gh 登录态就是实际凭据来源。
		if auth == AUTH_GH and token.is_empty():
			auth_source = "gh CLI"

	var error := ""
	if project_path.is_empty():
		error = "还没有可用的 %s 仓库：请把 origin 指向它" % provider

	return {
		"provider": provider,
		"group": group.duplicate(true),
		"groups": groups,
		"repo": repo,
		"repo_kind": str(origin.get("kind", "")),
		"scheme": scheme,
		"host": host,
		"hostname": hostname,
		"port": port,
		"site": site,
		"project_path": project_path,
		"project_path_from_origin": from_origin,
		"token": token,
		"token_source": token_source,
		"auth": auth,
		"auth_source": auth_source,
		"inferred": origin,
		"origin_url": origin_url.strip_edges(),
		"other_group_configured": has_group_values(groups, other_provider(provider)),
		"error": error,
	}


static func other_provider(provider: String) -> String:
	return PROVIDER_GITLAB if normalize_provider(provider) == PROVIDER_GITHUB else PROVIDER_GITHUB


## 这一组是否填过东西（填了 token 就算配过；GitHub 选了 gh CLI 也算，因为凭据在 gh 里）。
static func has_group_values(groups: Dictionary, provider: String) -> bool:
	var group: Dictionary = groups.get(normalize_provider(provider), {})
	if not str(group.get("token", "")).strip_edges().is_empty():
		return true
	return normalize_auth(str(group.get("auth", ""))) == AUTH_GH


## git remote URL → `owner/repo`；解析不出返回空串（`gh -R` 不接受别的写法）。
static func repo_slug(origin_url: String) -> String:
	return str(parse_repo(origin_url).get("project_path", ""))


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
