extends SceneTree

## provider 解析自检：只测纯函数（配置隔离、默认分支兜底、字段归一化、草稿标题前缀），
## 不联网、不写编辑器设置，可直接 headless 跑：
##
##   godot --headless --path <一个有 addons/godot_pull_requests 的工程> \
##       --script res://addons/<插件目录>/tests/provider_selftest.gd
##
## 失败时退出码为 1。

const _Provider := preload("../pr_provider.gd")
const _GitHubApi := preload("../github_api.gd")
const _GitLabApi := preload("../gitlab_api.gd")

var _failed := 0
var _passed := 0


func _initialize() -> void:
	_test_parse_remote()
	_test_host_optional()
	_test_api_roots_from_origin()
	_test_setting_keys()
	_test_resolve_defaults()
	_test_provider_isolation()
	_test_default_branch_parsing()
	_test_pinned_default_branch()
	_test_token_page()
	_test_github_normalize()
	_test_gitlab_normalize()
	_test_draft_prefix()
	print("== %d passed, %d failed ==" % [_passed, _failed])
	quit(1 if _failed > 0 else 0)


func _check(name: String, actual: Variant, expected: Variant) -> void:
	if str(actual) == str(expected):
		_passed += 1
		print("OK   %s = %s" % [name, str(actual)])
	else:
		_failed += 1
		print("FAIL %s -> %s（期望 %s）" % [name, str(actual), str(expected)])


## 用两组独立 settings 拼一个 resolve 的输入。
func _settings(provider: String, github: Dictionary = {}, gitlab: Dictionary = {}) -> Dictionary:
	var groups := {
		"github": _Provider.empty_group(),
		"gitlab": _Provider.empty_group(),
	}
	for key in github.keys():
		groups["github"][key] = str(github[key])
	for key in gitlab.keys():
		groups["gitlab"][key] = str(gitlab[key])
	return {"provider": provider, "groups": groups}


func _test_parse_remote() -> void:
	var gh_https := _Provider.parse_remote_url("https://github.com/o/r.git")
	_check("https provider", gh_https["provider"], "github")
	_check("https path", gh_https["project_path"], "o/r")
	_check("https host", gh_https["host"], "github.com")

	var gh_ssh := _Provider.parse_remote_url("git@github.com:owner/repo.git")
	_check("ssh provider", gh_ssh["provider"], "github")
	_check("ssh path", gh_ssh["project_path"], "owner/repo")
	_check("ssh host", gh_ssh["host"], "github.com")

	# 自建 GitLab：域名带端口，host 必须保留端口。
	var gl_https := _Provider.parse_remote_url("https://developer.coconut.is:3737/ethan/zues.git")
	_check("gitlab provider", gl_https["provider"], "gitlab")
	_check("gitlab path", gl_https["project_path"], "ethan/zues")
	_check("gitlab host 带端口", gl_https["host"], "developer.coconut.is:3737")
	_check("gitlab hostname 去端口", gl_https["hostname"], "developer.coconut.is")
	_check("gitlab site", gl_https["site"], "https://developer.coconut.is:3737")

	var gl_ssh_sub := _Provider.parse_remote_url("ssh://git@gitlab.example.com:2222/group/sub/project.git")
	_check("gitlab 子组 path", gl_ssh_sub["project_path"], "group/sub/project")
	_check("gitlab 子组 host", gl_ssh_sub["host"], "gitlab.example.com:2222")
	_check("gitlab 子组 hostname", gl_ssh_sub["hostname"], "gitlab.example.com")

	var gl_scp := _Provider.parse_remote_url("git@gitlab.example.com:group/proj.git")
	_check("scp path", gl_scp["project_path"], "group/proj")
	_check("scp host", gl_scp["host"], "gitlab.example.com")

	_check("坏 URL provider", _Provider.parse_remote_url("not a url")["provider"], "")


## host 不是必填：留空时一律从 origin 解析（含端口），填了才覆盖。
func _test_host_optional() -> void:
	# GitHub 留空 → 用 origin 的 github.com。
	var gh := _Provider.resolve("https://github.com/o/r.git", _settings("github"))
	_check("github 留空 host 跟 origin", gh["host"], "github.com")
	_check("github host 来自 origin", gh["host_from_origin"], "true")
	_check("github 留空 path 跟 origin", gh["project_path"], "o/r")
	_check("github path 来自 origin", gh["project_path_from_origin"], "true")

	# GitLab 自建带端口：留空也解析出端口。
	var gl := _Provider.resolve(
			"https://developer.coconut.is:3737/ethan/zues.git",
			_settings("gitlab"))
	_check("gitlab 留空 host 跟 origin", gl["host"], "developer.coconut.is:3737")
	_check("gitlab 留空 path 跟 origin", gl["project_path"], "ethan/zues")
	_check("gitlab 留空不报错", gl["error"], "")

	# 手填 host 覆盖 origin，并标记为手动覆盖。
	var overridden := _Provider.resolve(
			"https://developer.coconut.is:3737/ethan/zues.git",
			_settings("gitlab", {}, {"host": "https://gitlab.internal:8443"}))
	_check("手动覆盖 host", overridden["host"], "https://gitlab.internal:8443")
	_check("覆盖后不再标 origin", overridden["host_from_origin"], "false")


## 空 host 时两个客户端的真实请求根：GitHub 换 api. 主机，GitLab 拼 /api/v4。
func _test_api_roots_from_origin() -> void:
	var github := _GitHubApi.new()
	github.configure("github", "github.com", "o/r", "")
	_check("github.com → api.github.com", github.api_root(), "https://api.github.com/repos/o/r")
	github.configure("github", "https://api.github.com", "o/r", "")
	_check("已是 api 主机保持原样", github.api_root(), "https://api.github.com/repos/o/r")
	github.configure("github", "ghe.example.com", "o/r", "")
	_check("GHE 补 /api/v3", github.api_root(), "https://ghe.example.com/api/v3/repos/o/r")
	github.free()

	var gitlab := _GitLabApi.new()
	gitlab.configure("gitlab", "developer.coconut.is:3737", "ethan/zues", "")
	_check(
			"自建 GitLab 带端口",
			gitlab.api_root(),
			"https://developer.coconut.is:3737/api/v4/projects/ethan%2Fzues")
	gitlab.configure("gitlab", "", "ethan/zues", "")
	_check("GitLab 空 host 落 gitlab.com", gitlab.api_root(), "https://gitlab.com/api/v4/projects/ethan%2Fzues")
	gitlab.free()


## 设置键必须按 provider 分组，两组不共用同一个 key。
func _test_setting_keys() -> void:
	_check("全局 provider 键", _Provider.SETTING_PROVIDER, "pull_requests/provider")
	_check("github 组前缀", _Provider.group_prefix("github"), "pull_requests/github")
	_check("gitlab 组前缀", _Provider.group_prefix("gitlab"), "pull_requests/gitlab")
	_check(
			"github token 键",
			_Provider.setting_name("github", "token"),
			"pull_requests/github/token")
	_check(
			"gitlab token 键",
			_Provider.setting_name("gitlab", "token"),
			"pull_requests/gitlab/token")
	var names := _Provider.setting_names()
	_check("键总数（1 全局 + 4×2）", names.size(), 9)
	_check("没有旧的不分组键", names.has("pull_requests/token"), "false")
	_check("每组含 host", names.has("pull_requests/gitlab/host"), "true")
	_check("每组含 default_branch", names.has("pull_requests/github/default_branch"), "true")


func _test_resolve_defaults() -> void:
	_check("默认 provider 常量", _Provider.DEFAULT_PROVIDER, "github")
	_check(
			"默认 provider",
			_Provider.resolve("https://github.com/o/r.git", _settings(""))["provider"],
			"github")
	_check(
			"无 origin 也回退 github",
			_Provider.resolve("", _settings(""))["provider"],
			"github")
	_check(
			"显式 gitlab",
			_Provider.resolve("https://github.com/o/r.git", _settings("gitlab"))["provider"],
			"gitlab")
	_check(
			"未选 provider 时按 origin 推断",
			_Provider.resolve("https://gitlab.example.com/g/p.git", _settings(""))["provider"],
			"gitlab")
	_check(
			"非法 provider 值被归一成 github",
			_Provider.normalize_provider("bitbucket"),
			"github")


## 两个 provider 各自一组：切 provider 不会串值，也不共用 token。
func _test_provider_isolation() -> void:
	var both := _settings(
			"github",
			{"host": "https://ghe.example.com", "project_path": "gh/gh-repo",
				"default_branch": "trunk", "token": "gh-token"},
			{"host": "https://gitlab.example.com", "project_path": "gl/gl-repo",
				"default_branch": "main", "token": "gl-token"})

	var as_github := _Provider.resolve("https://github.com/other/repo.git", both)
	_check("github 组 host", as_github["host"], "https://ghe.example.com")
	_check("github 组 path", as_github["project_path"], "gh/gh-repo")
	_check("github 组 default", as_github["default_branch"], "trunk")
	_check("github 组 token", as_github["token"], "gh-token")
	_check("另一组已配置", as_github["other_group_configured"], "true")

	both["provider"] = "gitlab"
	var as_gitlab := _Provider.resolve("https://github.com/other/repo.git", both)
	_check("gitlab 组 host", as_gitlab["host"], "https://gitlab.example.com")
	_check("gitlab 组 path", as_gitlab["project_path"], "gl/gl-repo")
	_check("gitlab 组 default", as_gitlab["default_branch"], "main")
	_check("gitlab 组 token", as_gitlab["token"], "gl-token")
	_check("切到 gitlab 后 token 不串", as_gitlab["token"] == as_github["token"], "false")

	# 只配了 github 一组时，切到 gitlab 不能借到 github 的值。
	var only_github := _settings(
			"gitlab",
			{"host": "https://ghe.example.com", "project_path": "gh/gh-repo", "token": "gh-token"})
	var lonely := _Provider.resolve("https://github.com/gh/gh-repo.git", only_github)
	_check("gitlab 组不借用 github 的 path", lonely["project_path"], "")
	_check("gitlab 组不借用 github 的 token", lonely["token"], "")
	_check("缺 path 时报错", lonely["error"] != "", "true")
	_check("另一组已配置（github）", lonely["other_group_configured"], "true")

	# origin 只喂给它自己的 provider：GitHub 的 origin 不该填进 GitLab 组。
	var origin_github := _settings("gitlab")
	var from_origin := _Provider.resolve("https://github.com/o/r.git", origin_github)
	_check("非本组 origin 不填 path", from_origin["project_path"], "")
	var origin_gitlab := _Provider.resolve("https://gitlab.example.com/g/p.git", _settings("gitlab"))
	_check("同组 origin 才填 path", origin_gitlab["project_path"], "g/p")
	_check("同组 origin 也填 host", origin_gitlab["host"], "gitlab.example.com")


## 默认分支：symbolic-ref 与 `git remote show` 两条兜底解析。
func _test_default_branch_parsing() -> void:
	_check(
			"symbolic-ref",
			_Provider.default_branch_from_symbolic_ref("origin/main\n"),
			"main")
	_check(
			"symbolic-ref 全名",
			_Provider.default_branch_from_symbolic_ref("refs/remotes/origin/develop"),
			"develop")
	_check(
			"symbolic-ref 失败输出",
			_Provider.default_branch_from_symbolic_ref(
					"fatal: ref refs/remotes/origin/HEAD is not a symbolic ref"),
			"")
	var remote_show := "* remote origin\n  HEAD branch: trunk\n"
	_check(
			"remote show",
			_Provider.default_branch_from_remote_show(remote_show),
			"trunk")
	_check(
			"remote show unknown",
			_Provider.default_branch_from_remote_show("  HEAD branch: (unknown)"),
			"")


func _test_pinned_default_branch() -> void:
	_check(
			"设置里的默认分支",
			_Provider.resolve(
					"https://github.com/o/r.git",
					_settings("github", {"default_branch": "release/2.0"}))["default_branch"],
			"release/2.0")
	_check(
			"含换行的默认分支被丢弃",
			_Provider.resolve(
					"https://github.com/o/r.git",
					_settings("github", {"default_branch": "bad\nbranch"}))["default_branch"],
			"")


func _test_token_page() -> void:
	_check(
			"github token 页",
			_Provider.token_page_url("github", "", "github.com"),
			"https://github.com/settings/tokens")
	_check(
			"gitlab token 页",
			_Provider.token_page_url("gitlab", "", "gitlab.example.com"),
			"https://gitlab.example.com/-/user_settings/personal_access_tokens")
	_check(
			"api 主机换成网页主机",
			_Provider.token_page_url("github", "https://api.github.com", ""),
			"https://github.com/settings/tokens")


## GitHub：URL 拼接（含 GHE）、字段归一化、checkout ref。
func _test_github_normalize() -> void:
	var api := _GitHubApi.new()
	api.configure("github", "", "o/r", "")
	_check("github api root", api.api_root(), "https://api.github.com/repos/o/r")
	var pr := {
		"number": 12,
		"title": "改默认分支",
		"html_url": "https://github.com/o/r/pull/12",
		"draft": true,
		"node_id": "PR_abc",
		"mergeable": false,
		"mergeable_state": "dirty",
		"head": {"ref": "cursor/x-1234", "sha": "abc123"},
		"base": {"ref": "main"},
		"user": {"login": "ethan"},
		"body": "说明",
		"additions": 5,
		"deletions": 1,
		"changed_files": 2,
	}
	var fields: Dictionary = api._normalize(pr)
	_check("github 编号", fields["number"], "12")
	_check("github display_id", fields["display_id"], "#12")
	_check("github head", fields["head_branch"], "cursor/x-1234")
	_check("github base", fields["base_branch"], "main")
	_check("github draft", fields["draft"], "true")
	_check("github 冲突", fields["mergeable"], "CONFLICTING")
	_check("github 作者", fields["author"], "ethan")
	_check("github head_sha", fields["head_sha"], "abc123")
	_check("github checkout ref", api.checkout_ref(12, "cursor/x-1234"), "pull/12/head")
	_check("github Accept", api.default_headers().has("Accept: application/vnd.github+json"), "true")
	api.free()

	var enterprise := _GitHubApi.new()
	enterprise.configure("github", "ghe.example.com", "o/r", "tok")
	_check("ghe root", enterprise.api_root(), "https://ghe.example.com/api/v3/repos/o/r")
	_check("ghe graphql", enterprise.graphql_url(), "https://ghe.example.com/api/graphql")
	_check("ghe Authorization", enterprise.default_headers().has("Authorization: Bearer tok"), "true")
	enterprise.free()

	var public_api := _GitHubApi.new()
	public_api.configure("github", "https://api.github.com", "o/r", "")
	_check("api.github.com 不重复加 /api/v3", public_api.api_root(), "https://api.github.com/repos/o/r")
	public_api.free()


## GitLab：URL 编码、PRIVATE-TOKEN 头、字段归一化、MR ref。
func _test_gitlab_normalize() -> void:
	var api := _GitLabApi.new()
	api.configure("gitlab", "https://gitlab.example.com", "group/sub/project", "tok")
	_check(
			"gitlab root",
			api.api_root(),
			"https://gitlab.example.com/api/v4/projects/group%2Fsub%2Fproject")
	_check("gitlab PRIVATE-TOKEN", api.default_headers().has("PRIVATE-TOKEN: tok"), "true")
	var mr := {
		"iid": 7,
		"title": "Draft: 改默认分支",
		"web_url": "https://gitlab.example.com/group/sub/project/-/merge_requests/7",
		"source_branch": "cursor/y-5678",
		"target_branch": "main",
		"draft": true,
		"author": {"name": "ethan"},
		"description": "说明",
		"has_conflicts": false,
		"merge_status": "can_be_merged",
		"head_pipeline": {"status": "failed"},
		"diff_refs": {"head_sha": "def456"},
	}
	var fields: Dictionary = api._normalize(mr)
	_check("gitlab 编号", fields["number"], "7")
	_check("gitlab display_id", fields["display_id"], "!7")
	_check("gitlab head", fields["head_branch"], "cursor/y-5678")
	_check("gitlab draft", fields["draft"], "true")
	_check("gitlab CI", fields["ci_failed"], "true")
	_check("gitlab checkout ref", api.checkout_ref(7, ""), "refs/merge-requests/7/head")
	api.free()


## GitLab 草稿状态靠标题前缀，双向都要能用。
func _test_draft_prefix() -> void:
	var api := _GitLabApi.new()
	_check("加前缀", api._title_for_draft("改默认分支", true), "Draft: 改默认分支")
	_check("已有前缀不改", api._title_for_draft("Draft: 改默认分支", true), "Draft: 改默认分支")
	_check("去前缀", api._title_for_draft("Draft: 改默认分支", false), "改默认分支")
	_check("WIP 去前缀", api._title_for_draft("WIP: 改默认分支", false), "改默认分支")
	_check("[Draft] 去前缀", api._title_for_draft("[Draft] 改默认分支", false), "改默认分支")
	_check("无前缀原样返回", api._title_for_draft("改默认分支", false), "改默认分支")
	api.free()
