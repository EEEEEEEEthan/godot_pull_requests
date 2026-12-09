@tool
extends RefCounted

## provider 配置解析：每个 provider 各有独立的一组设置，互不串值。
##
## 键名形如 `pull_requests/github/host`、`pull_requests/gitlab/token`；
## 只有「当前用哪个 provider」是全局的（`pull_requests/provider`，默认 github）。
## 全是静态函数（无状态），方便 headless 直接跑测试。

const PROVIDER_GITHUB := "github"
const PROVIDER_GITLAB := "gitlab"

## 全局：当前选中的 provider。
const SETTING_PROVIDER := "pull_requests/provider"
const PROVIDERS := [PROVIDER_GITHUB, PROVIDER_GITLAB]

## 每个 provider 各自一组，键名 = 组前缀 + "/" + 下面这些。
const PROVIDER_KEYS := ["host", "project_path", "default_branch", "token"]

const SETTING_PROVIDER_HINT := "github,gitlab"
const DEFAULT_PROVIDER := PROVIDER_GITHUB

## provider → token 环境变量名。
const ENV_TOKENS := {
	"github": "GITHUB_TOKEN",
	"gitlab": "GITLAB_TOKEN",
}

## provider → 生成 token 的网页；origin / host 能解析出站点时再拼具体地址。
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
	return {"host": "", "project_path": "", "default_branch": "", "token": ""}


## 需要登记 / 快照的全部设置键名（全局 provider + 两组）。
static func setting_names() -> PackedStringArray:
	var names := PackedStringArray([SETTING_PROVIDER])
	for provider in PROVIDERS:
		for key in PROVIDER_KEYS:
			names.append(setting_name(str(provider), str(key)))
	return names


## 从 origin URL 推断 provider / host / 项目路径。host 不填时的默认值就来自这里。
## 支持 https://host/a/b.git、git@host:a/b.git、ssh://git@host:2222/a/b.git。
## host 保留端口（自建 GitLab 常见 developer.coconut.is:3737），hostname 去掉端口只用于判 provider。
## 返回 {provider, host, hostname, scheme, site, project_path}，解析不了时都是空串。
static func parse_remote_url(remote_url: String) -> Dictionary:
	var result := {
		"provider": "",
		"host": "",
		"hostname": "",
		"scheme": "",
		"site": "",
		"project_path": "",
	}
	var url := remote_url.strip_edges()
	if url.is_empty():
		return result
	if url.ends_with(".git"):
		url = url.substr(0, url.length() - 4)

	# 去掉 scheme 与 userinfo，留下 host[:port]/path。
	var rest := url
	var scheme := "https"
	var scheme_sep := rest.find("://")
	if scheme_sep >= 0:
		scheme = rest.substr(0, scheme_sep).to_lower()
		rest = rest.substr(scheme_sep + 3)
	else:
		# scp 风格 git@host:path → host/path；ssh 用 ssh 协议。
		var colon := rest.find(":")
		var slash := rest.find("/")
		if colon >= 0 and (slash < 0 or colon < slash):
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
	if host.is_empty() or path.is_empty():
		return result
	if path.contains("\n") or path.contains("\r") or host.contains("\n") or host.contains("\r"):
		return result
	if path.get_slice_count("/") < 2:
		return result
	# hostname 去掉端口（IPv6 的 [::1]:2222 也照顾到），只用来判断 provider。
	var hostname := host
	if host.begins_with("["):
		var close_bracket := host.find("]")
		if close_bracket > 0:
			hostname = host.substr(0, close_bracket + 1)
	else:
		var port_sep := host.rfind(":")
		if port_sep > 0:
			hostname = host.substr(0, port_sep)
	result["provider"] = provider_for_host(hostname)
	result["host"] = host
	result["hostname"] = hostname
	result["scheme"] = scheme
	result["site"] = scheme + "://" + host if scheme != "ssh" else "https://" + host
	result["project_path"] = path
	return result


## github.com（含子域）视为 GitHub，其他一律按 GitLab 处理。
static func provider_for_host(host: String) -> String:
	var name := host.to_lower()
	if name == "github.com" or name.ends_with(".github.com"):
		return PROVIDER_GITHUB
	return PROVIDER_GITLAB


## 读全部设置：`provider` 是当前选中的，`groups` 是两组各自的值。
## 非编辑器环境（headless 测试里没有 EditorSettings 时）返回空值。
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
		var group: Dictionary = result["groups"][str(provider)]
		for key in PROVIDER_KEYS:
			var name := setting_name(str(provider), str(key))
			if settings.has_setting(name):
				group[key] = str(settings.get_setting(name)).strip_edges()
	return result


## 按当前 provider 解析出最终配置；只读当前 provider 那一组，另一组完全不参与。
## 返回 {provider, group, host, project_path, default_branch, token, token_source,
##       inferred, origin_url, other_group_configured, error}。
static func resolve(origin_url: String, settings: Dictionary = {}) -> Dictionary:
	var used := settings if not settings.is_empty() else read_settings()
	var inferred := parse_remote_url(origin_url)

	var provider := normalize_provider(str(used.get("provider", "")))
	if not is_known_provider(str(used.get("provider", "")).strip_edges().to_lower()):
		# 没显式选过就用 origin 推断，推不出来再落到默认 GitHub。
		if is_known_provider(str(inferred.get("provider", ""))):
			provider = str(inferred.get("provider", ""))
	var groups: Dictionary = used.get("groups", {})
	var group: Dictionary = groups.get(provider, empty_group())
	# origin 只喂给「它自己对应的那个 provider」，避免把 GitHub 的值塞进 GitLab 组。
	var inferred_matches := str(inferred.get("provider", "")) == provider

	var project_path := str(group.get("project_path", "")).strip_edges()
	var path_from_origin := false
	if project_path.is_empty() and inferred_matches:
		project_path = str(inferred.get("project_path", ""))
		path_from_origin = not project_path.is_empty()

	var host := str(group.get("host", "")).strip_edges()
	var host_from_origin := false
	if host.is_empty() and inferred_matches:
		host = str(inferred.get("host", ""))
		host_from_origin = not host.is_empty()

	var token := str(group.get("token", "")).strip_edges()
	var token_source := "" if token.is_empty() else "设置"
	if token.is_empty():
		var env_name := str(ENV_TOKENS.get(provider, ""))
		if not env_name.is_empty():
			token = OS.get_environment(env_name).strip_edges()
			if not token.is_empty():
				token_source = env_name

	# 设置里手写的默认分支优先，其次才是 API / git 推断。
	var default_branch := str(group.get("default_branch", "")).strip_edges()
	if default_branch.contains(" ") or default_branch.contains("\n") or default_branch.contains("\r"):
		default_branch = ""

	var error := ""
	if project_path.is_empty():
		error = "无法从 origin 推断 %s 的仓库路径，请在设置里填写项目路径" % provider

	return {
		"provider": provider,
		"group": group.duplicate(true),
		"groups": groups,
		"host": host,
		# host / project_path 是不是来自 origin（也就是设置里留空的表现）。
		"host_from_origin": host_from_origin,
		"project_path_from_origin": path_from_origin,
		"origin_host": str(inferred.get("host", "")) if inferred_matches else "",
		"origin_project_path": str(inferred.get("project_path", "")) if inferred_matches else "",
		"project_path": project_path,
		"default_branch": default_branch,
		"token": token,
		"token_source": token_source,
		"inferred": inferred,
		"origin_url": origin_url.strip_edges(),
		"other_group_configured": has_group_values(groups, other_provider(provider)),
		"error": error,
	}


static func other_provider(provider: String) -> String:
	return PROVIDER_GITLAB if normalize_provider(provider) == PROVIDER_GITHUB else PROVIDER_GITHUB


## 这一组是否填过东西（有 project_path 或 token 就算配过）。
static func has_group_values(groups: Dictionary, provider: String) -> bool:
	var group: Dictionary = groups.get(normalize_provider(provider), {})
	return not str(group.get("project_path", "")).strip_edges().is_empty() \
			or not str(group.get("token", "")).strip_edges().is_empty()


## token 生成页：GitHub 是站点 /settings/tokens，GitLab 是 /-/user_settings/personal_access_tokens。
static func token_page_url(provider: String, configured_host: String, inferred_host: String) -> String:
	var site := ""
	var override := configured_host.strip_edges()
	if not override.is_empty():
		site = override
	elif not str(inferred_host).is_empty():
		site = "https://" + str(inferred_host)
	# 只要站点根，API 主机（api.github.com）换成网页主机。
	if site.is_empty():
		site = "https://github.com" if normalize_provider(provider) == PROVIDER_GITHUB else "https://gitlab.com"
	site = site.replace("://api.github.com", "://github.com")
	while site.ends_with("/"):
		site = site.trim_suffix("/")
	var path := str(TOKEN_PAGE_PATHS.get(normalize_provider(provider), ""))
	if path.is_empty():
		return site
	return site + path


## `git symbolic-ref --short refs/remotes/origin/HEAD` 的结果：origin/main → main。
static func default_branch_from_symbolic_ref(output: String) -> String:
	var text := output.strip_edges()
	if text.is_empty() or text.contains(" ") or text.contains("\n") or text.contains("\r"):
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
