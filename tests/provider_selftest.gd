extends SceneTree

## provider 解析自检：只测纯函数（仓库地址解析、配置隔离、默认分支兜底、字段归一化、草稿前缀），
## 不联网、不写编辑器设置，可直接 headless 跑：
##
##   godot --headless --path <启用了本插件的工程> \
##       --script res://addons/<插件目录>/tests/provider_selftest.gd
##
## 失败时退出码为 1。

const _Provider := preload("../pr_provider.gd")
const _GitHubApi := preload("../github_api.gd")
const _GitLabApi := preload("../gitlab_api.gd")

var _failed := 0
var _passed := 0


func _initialize() -> void:
	_test_parse_repo()
	_test_setting_keys()
	_test_repo_field()
	_test_provider_isolation()
	_test_default_branch_parsing()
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


## 一个 repo 字段要能吃下多种写法，并给出 scheme / host / 端口 / 路径。
func _test_parse_repo() -> void:
	var gh := _Provider.parse_repo("EEEEEEEEthan/godot_pull_requests")
	_check("裸路径 kind", gh["kind"], "path")
	_check("裸路径 project", gh["project_path"], "EEEEEEEEthan/godot_pull_requests")
	_check("裸路径没有 host", gh["host"], "")

	var gl_bare := _Provider.parse_repo("ethan/zues")
	_check("GitLab 裸路径", gl_bare["project_path"], "ethan/zues")

	var gl_url := _Provider.parse_repo("https://developer.coconut.is:3737/ethan/zues.git")
	_check("URL kind", gl_url["kind"], "url")
	_check("URL scheme", gl_url["scheme"], "https")
	_check("URL host 带端口", gl_url["host"], "developer.coconut.is:3737")
	_check("URL hostname", gl_url["hostname"], "developer.coconut.is")
	_check("URL 端口", gl_url["port"], "3737")
	_check("URL site", gl_url["site"], "https://developer.coconut.is:3737")
	_check("URL project", gl_url["project_path"], "ethan/zues")
	_check("URL provider", gl_url["provider"], "gitlab")

	var scp := _Provider.parse_repo("git@host:group/proj.git")
	_check("scp scheme", scp["scheme"], "ssh")
	_check("scp host", scp["host"], "host")
	_check("scp project", scp["project_path"], "group/proj")

	var ssh := _Provider.parse_repo("ssh://git@gitlab.example.com:2222/group/sub/project.git")
	_check("ssh scheme", ssh["scheme"], "ssh")
	_check("ssh host 带端口", ssh["host"], "gitlab.example.com:2222")
	_check("ssh project", ssh["project_path"], "group/sub/project")

	var gh_https := _Provider.parse_repo("https://github.com/o/r.git")
	_check("github provider", gh_https["provider"], "github")
	_check("github host", gh_https["host"], "github.com")
	_check("github site", gh_https["site"], "https://github.com")

	_check("坏输入 kind", _Provider.parse_repo("nonsense")["kind"], "")
	_check("空输入 kind", _Provider.parse_repo("  ")["kind"], "")


## 设置键只剩 provider + 每组 repo / token；旧的 host / default_branch 不再登记。
func _test_setting_keys() -> void:
	_check("全局 provider 键", _Provider.SETTING_PROVIDER, "pull_requests/provider")
	_check("github 组前缀", _Provider.group_prefix("github"), "pull_requests/github")
	_check(
			"github repo 键",
			_Provider.setting_name("github", "repo"),
			"pull_requests/github/repo")
	_check(
			"gitlab token 键",
			_Provider.setting_name("gitlab", "token"),
			"pull_requests/gitlab/token")
	var names := _Provider.setting_names()
	_check("键总数（1 全局 + 2×2）", names.size(), 5)
	_check("没有 host 键", names.has("pull_requests/github/host"), "false")
	_check("没有 default_branch 键", names.has("pull_requests/github/default_branch"), "false")
	_check("旧键被列为 legacy", _Provider.LEGACY_KEYS.has("host"), "true")
	_check("旧键被列为 legacy（branch）", _Provider.LEGACY_KEYS.has("default_branch"), "true")


## repo 字段：填了就用它，留空就用 origin（且只认同一 provider 的 origin）。
func _test_repo_field() -> void:
	# 填完整 URL：host / 端口 / 路径全部来自它。
	var filled := _Provider.resolve(
			"https://github.com/other/repo.git",
			_settings("gitlab", {}, {"repo": "https://developer.coconut.is:3737/ethan/zues.git"}))
	_check("填 URL 的 host", filled["host"], "developer.coconut.is:3737")
	_check("填 URL 的端口", filled["port"], "3737")
	_check("填 URL 的路径", filled["project_path"], "ethan/zues")
	_check("填 URL 不来自 origin", filled["project_path_from_origin"], "false")
	_check("填 URL 没有报错", filled["error"], "")

	# 填裸路径：路径用它，主机跟 origin（同 provider）。
	var bare := _Provider.resolve(
			"https://developer.coconut.is:3737/old/repo.git",
			_settings("gitlab", {}, {"repo": "group/another"}))
	_check("裸路径 project", bare["project_path"], "group/another")
	_check("裸路径复用 origin 主机", bare["host"], "developer.coconut.is:3737")
	_check("裸路径复用 origin scheme", bare["scheme"], "https")

	# 留空：完全跟 origin。
	var from_origin := _Provider.resolve(
			"git@gitlab.example.com:group/proj.git",
			_settings("gitlab"))
	_check("留空跟 origin 路径", from_origin["project_path"], "group/proj")
	_check("留空跟 origin 主机", from_origin["host"], "gitlab.example.com")
	_check("留空标记来自 origin", from_origin["project_path_from_origin"], "true")

	# 留空但 origin 是另一个 provider：不给别的组的路径。
	var mismatched := _Provider.resolve("https://github.com/o/r.git", _settings("gitlab"))
	_check("origin 不匹配时不给路径", mismatched["project_path"], "")
	_check("origin 不匹配时报错", mismatched["error"] != "", "true")


## 两个 provider 各自一组：切 provider 不会串值，也不共用 token。
func _test_provider_isolation() -> void:
	var both := _settings(
			"github",
			{"repo": "https://ghe.example.com/gh/gh-repo.git", "token": "gh-token"},
			{"repo": "https://gitlab.example.com/gl/gl-repo.git", "token": "gl-token"})

	var as_github := _Provider.resolve("", both)
	_check("github 组 repo", as_github["project_path"], "gh/gh-repo")
	_check("github 组 host", as_github["host"], "ghe.example.com")
	_check("github 组 token", as_github["token"], "gh-token")
	_check("另一组已配置", as_github["other_group_configured"], "true")

	both["provider"] = "gitlab"
	var as_gitlab := _Provider.resolve("", both)
	_check("gitlab 组 repo", as_gitlab["project_path"], "gl/gl-repo")
	_check("gitlab 组 host", as_gitlab["host"], "gitlab.example.com")
	_check("gitlab 组 token", as_gitlab["token"], "gl-token")
	_check("切组后 token 不串", as_gitlab["token"] == as_github["token"], "false")

	var only_github := _settings(
			"gitlab",
			{"repo": "https://ghe.example.com/gh/gh-repo.git", "token": "gh-token"})
	var lonely := _Provider.resolve("", only_github)
	_check("gitlab 组不借用 github 的 repo", lonely["project_path"], "")
	_check("gitlab 组不借用 github 的 token", lonely["token"], "")
	_check("缺 repo 时报错", lonely["error"] != "", "true")


## 默认分支只有自动解析：symbolic-ref 与 `git remote show` 两条兜底。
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
	# resolve 不再产出任何「手写默认分支」字段。
	_check(
			"resolve 不含手写默认分支",
			_Provider.resolve("https://github.com/o/r.git", _settings("github")).has("default_branch"),
			"false")


func _test_token_page() -> void:
	_check(
			"github token 页",
			_Provider.token_page_url("github", "", "github.com"),
			"https://github.com/settings/tokens")
	_check(
			"gitlab token 页",
			_Provider.token_page_url("gitlab", "https://developer.coconut.is:3737", ""),
			"https://developer.coconut.is:3737/-/user_settings/personal_access_tokens")
	_check(
			"api 主机换成网页主机",
			_Provider.token_page_url("github", "", "https://api.github.com"),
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
	enterprise.configure("github", "https://ghe.example.com", "o/r", "tok")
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
	api.configure("gitlab", "https://developer.coconut.is:3737", "group/sub/project", "tok")
	_check(
			"gitlab root（自建 + 端口）",
			api.api_root(),
			"https://developer.coconut.is:3737/api/v4/projects/group%2Fsub%2Fproject")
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

	var bare := _GitLabApi.new()
	bare.configure("gitlab", "", "g/p", "")
	_check("gitlab 空 host 落 gitlab.com", bare.api_root(), "https://gitlab.com/api/v4/projects/g%2Fp")
	bare.free()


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
