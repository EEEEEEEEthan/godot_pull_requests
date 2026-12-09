@tool
extends RefCounted

## provider 配置解析：EditorSettings 优先，缺项再从 origin URL 推断。
## 全是静态函数（无状态），方便 headless 直接跑测试。
##
## 默认 provider 是 GitHub；GitLab 只在设置里显式切换后生效。

const PROVIDER_GITHUB := "github"
const PROVIDER_GITLAB := "gitlab"

const SETTING_PROVIDER := "pull_requests/provider"
const SETTING_HOST := "pull_requests/host"
const SETTING_PROJECT_PATH := "pull_requests/project_path"
const SETTING_DEFAULT_BRANCH := "pull_requests/default_branch"
const SETTING_TOKEN := "pull_requests/token"

const SETTING_PROVIDER_HINT := "github,gitlab"
const DEFAULT_PROVIDER := PROVIDER_GITHUB

## 面板里要显示 / 保存的全部设置项，顺序即设置窗口里的顺序。
const SETTING_KEYS := [
	SETTING_PROVIDER,
	SETTING_HOST,
	SETTING_PROJECT_PATH,
	SETTING_DEFAULT_BRANCH,
	SETTING_TOKEN,
]

## provider → token 环境变量名。
const ENV_TOKENS := {
	"github": "GITHUB_TOKEN",
	"gitlab": "GITLAB_TOKEN",
}

## provider → 生成 token 的网页；origin 能解析出站点时再拼具体地址。
const TOKEN_PAGE_PATHS := {
	"github": "/settings/tokens",
	"gitlab": "/-/user_settings/personal_access_tokens",
}


## 从 origin URL 推断 provider / host / 项目路径。
## 支持 https://host/a/b.git、git@host:a/b.git、ssh://git@host:2222/a/b.git。
## 返回 {provider, host, project_path}，解析不了时三项都是空串。
static func parse_remote_url(remote_url: String) -> Dictionary:
	var result := {"provider": "", "host": "", "project_path": ""}
	var url := remote_url.strip_edges()
	if url.is_empty():
		return result
	if url.ends_with(".git"):
		url = url.substr(0, url.length() - 4)

	# 去掉 scheme 与 userinfo，留下 host[:port]/path。
	var rest := url
	var scheme_sep := rest.find("://")
	if scheme_sep >= 0:
		rest = rest.substr(scheme_sep + 3)
	else:
		# scp 风格 git@host:path → host/path。
		var colon := rest.find(":")
		var slash := rest.find("/")
		if colon >= 0 and (slash < 0 or colon < slash):
			rest = rest.substr(0, colon) + "/" + rest.substr(colon + 1)
	var at := rest.find("@")
	if at >= 0:
		rest = rest.substr(at + 1)
	var parts := rest.split("/", true, 1)
	if parts.size() < 2:
		return result
	var host := str(parts[0]).strip_edges()
	var path := str(parts[1]).strip_edges().trim_prefix("/").trim_suffix("/")
	# host 去掉端口，只用于判断 provider；API 主机另外处理。
	var port_sep := host.rfind(":")
	if port_sep > 0 and not host.contains("]"):
		host = host.substr(0, port_sep)
	if host.is_empty() or path.is_empty():
		return result
	if path.contains("\n") or path.contains("\r"):
		return result
	if path.get_slice_count("/") < 2:
		return result
	result["provider"] = provider_for_host(host)
	result["host"] = host
	result["project_path"] = path
	return result


## github.com（含子域）视为 GitHub，其他一律按 GitLab 处理。
static func provider_for_host(host: String) -> String:
	var name := host.to_lower()
	if name == "github.com" or name.ends_with(".github.com"):
		return PROVIDER_GITHUB
	return PROVIDER_GITLAB


static func is_known_provider(value: String) -> bool:
	return value == PROVIDER_GITHUB or value == PROVIDER_GITLAB


## 读全部设置项；非编辑器环境（headless 测试里没有 EditorSettings 时）返回空串。
static func read_settings() -> Dictionary:
	var result := {
		"provider": "",
		"host": "",
		"project_path": "",
		"default_branch": "",
		"token": "",
	}
	if not Engine.is_editor_hint():
		return result
	var settings := EditorInterface.get_editor_settings()
	if settings == null:
		return result
	var names := {
		"provider": SETTING_PROVIDER,
		"host": SETTING_HOST,
		"project_path": SETTING_PROJECT_PATH,
		"default_branch": SETTING_DEFAULT_BRANCH,
		"token": SETTING_TOKEN,
	}
	for key in names.keys():
		var setting_name := str(names[key])
		if settings.has_setting(setting_name):
			result[key] = str(settings.get_setting(setting_name)).strip_edges()
	return result


## 合并设置与 origin URL，得到最终配置。
## 返回 {provider, host, project_path, token, token_source, inferred, origin_url, error}。
static func resolve(origin_url: String, settings: Dictionary = {}) -> Dictionary:
	var used_settings := settings if not settings.is_empty() else read_settings()
	var inferred := parse_remote_url(origin_url)

	var provider := str(used_settings.get("provider", "")).strip_edges().to_lower()
	if not is_known_provider(provider):
		provider = str(inferred.get("provider", ""))
	if not is_known_provider(provider):
		# 默认 GitHub：设置没写、origin 也推不出来时按 GitHub 试。
		provider = DEFAULT_PROVIDER

	var project_path := str(used_settings.get("project_path", "")).strip_edges()
	if project_path.is_empty():
		project_path = str(inferred.get("project_path", ""))

	var host := str(used_settings.get("host", "")).strip_edges()
	if host.is_empty() and provider == PROVIDER_GITLAB:
		host = str(inferred.get("host", ""))

	var token := str(used_settings.get("token", "")).strip_edges()
	var token_source := "" if token.is_empty() else "设置"
	if token.is_empty():
		var env_name := str(ENV_TOKENS.get(provider, ""))
		if not env_name.is_empty():
			token = OS.get_environment(env_name).strip_edges()
			if not token.is_empty():
				token_source = env_name

	# 设置里手写的默认分支优先，其次才是 API / git 推断。
	var default_branch := str(used_settings.get("default_branch", "")).strip_edges()
	if default_branch.contains(" ") or default_branch.contains("\n") or default_branch.contains("\r"):
		default_branch = ""

	var error := ""
	if project_path.is_empty():
		error = "无法从 origin 解析仓库路径，请在设置里填写项目路径"

	return {
		"provider": provider,
		"host": host,
		"project_path": project_path,
		"default_branch": default_branch,
		"token": token,
		"token_source": token_source,
		"inferred": inferred,
		"origin_url": origin_url.strip_edges(),
		"error": error,
	}


## token 生成页：GitHub 是站点 /settings/tokens，GitLab 是 /-/user_settings/personal_access_tokens。
static func token_page_url(provider: String, configured_host: String, inferred_host: String) -> String:
	var site := "https://" + str(inferred_host) if not str(inferred_host).is_empty() else ""
	var override := configured_host.strip_edges()
	if not override.is_empty():
		site = override
	# 只要站点根，API 主机（api.github.com）换成网页主机。
	if site.is_empty():
		site = "https://github.com" if provider == PROVIDER_GITHUB else "https://gitlab.com"
	site = site.replace("://api.github.com", "://github.com")
	while site.ends_with("/"):
		site = site.trim_suffix("/")
	var path := str(TOKEN_PAGE_PATHS.get(provider, ""))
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
