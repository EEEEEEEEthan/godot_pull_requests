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
const _GitHubGhApi := preload("../github_gh_api.gd")
const _GitLabApi := preload("../gitlab_api.gd")

var _failed := 0
var _passed := 0


func _initialize() -> void:
	_test_parse_repo()
	_test_setting_keys()
	_test_repo_from_origin()
	_test_provider_isolation()
	_test_github_auth_mode()
	_test_github_gh_api()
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
		"github": _Provider.empty_group("github"),
		"gitlab": _Provider.empty_group("gitlab"),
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


## 设置键只剩 provider + 每组 token；repo / host / default_branch 全部不再登记。
func _test_setting_keys() -> void:
	_check("全局 provider 键", _Provider.SETTING_PROVIDER, "pull_requests/provider")
	_check("github 组前缀", _Provider.group_prefix("github"), "pull_requests/github")
	_check(
			"gitlab token 键",
			_Provider.setting_name("gitlab", "token"),
			"pull_requests/gitlab/token")
	var names := _Provider.setting_names()
	_check("键总数（1 全局 + github 2 + gitlab 1）", names.size(), 4)
	_check("github auth 键", _Provider.setting_name("github", "auth"), "pull_requests/github/auth")
	_check("auth 默认 token", _Provider.DEFAULT_AUTH, "token")
	_check("gitlab 组没有 auth 键", _Provider.keys_for("gitlab").has("auth"), "false")
	_check("没有 repo 键", names.has("pull_requests/github/repo"), "false")
	_check("没有 host 键", names.has("pull_requests/github/host"), "false")
	_check("没有 default_branch 键", names.has("pull_requests/github/default_branch"), "false")
	_check("repo 被列为 legacy", _Provider.LEGACY_KEYS.has("repo"), "true")
	_check("旧键被列为 legacy（host）", _Provider.LEGACY_KEYS.has("host"), "true")


## 仓库一律来自 origin：设置里无论塞什么 repo 都不再影响解析结果。
func _test_repo_from_origin() -> void:
	var from_origin := _Provider.resolve(
			"git@gitlab.example.com:group/proj.git",
			_settings("gitlab"))
	_check("origin 路径", from_origin["project_path"], "group/proj")
	_check("origin 主机", from_origin["host"], "gitlab.example.com")
	_check("标记来自 origin", from_origin["project_path_from_origin"], "true")
	_check("origin 不报错", from_origin["error"], "")

	# 设置里塞一个别的 repo：必须被忽略，仍然用 origin。
	var ignored := _Provider.resolve(
			"https://developer.coconut.is:3737/ethan/zues.git",
			_settings("gitlab", {}, {"repo": "https://other.example.com/x/y.git"}))
	_check("忽略设置里的 repo", ignored["project_path"], "ethan/zues")
	_check("host 仍来自 origin", ignored["host"], "developer.coconut.is:3737")

	# origin 是另一个 provider：不给路径并报错。
	var mismatched := _Provider.resolve("https://github.com/o/r.git", _settings("gitlab"))
	_check("origin 不匹配时不给路径", mismatched["project_path"], "")
	_check("origin 不匹配时报错", mismatched["error"] != "", "true")


## 两个 provider 各自一组：切 provider 不会串 token，也不共用仓库。
func _test_provider_isolation() -> void:
	var both := _settings("github", {"token": "gh-token"}, {"token": "gl-token"})
	var origin := "https://github.com/o/r.git"

	var as_github := _Provider.resolve(origin, both)
	_check("github 路径来自 origin", as_github["project_path"], "o/r")
	_check("github token", as_github["token"], "gh-token")
	_check("另一组已配置", as_github["other_group_configured"], "true")

	both["provider"] = "gitlab"
	var as_gitlab := _Provider.resolve(origin, both)
	_check("gitlab token", as_gitlab["token"], "gl-token")
	_check("切组后 token 不串", as_gitlab["token"] == as_github["token"], "false")
	# origin 是 GitHub，切到 gitlab 组就不能借用它的仓库路径。
	_check("gitlab 组不借用 github 的 origin", as_gitlab["project_path"], "")
	_check("缺 origin 时报错", as_gitlab["error"] != "", "true")

	var lonely := _Provider.resolve(origin, _settings("gitlab", {"token": "gh-token"}))
	_check("gitlab 组不借用 github 的 token", lonely["token"], "")


## 认证方式只在 GitHub 组：默认 token，认 gh / token，别的值回落 token；GitLab 恒为空。
func _test_github_auth_mode() -> void:
	var origin := "https://github.com/o/r.git"
	var defaulted := _Provider.resolve(origin, _settings("github"))
	_check("auth 默认 token", defaulted["auth"], "token")
	_check("GitLab 组没有 auth", _Provider.resolve(origin, _settings("gitlab"))["auth"], "")

	var gh := _Provider.resolve(origin, _settings("github", {"auth": "gh"}))
	_check("github 选 gh", gh["auth"], "gh")
	_check("gh 模式没 token 时来源是 gh CLI", gh["auth_source"], "gh CLI")

	var with_token := _Provider.resolve(origin, _settings("github", {"auth": "gh", "token": "t"}))
	_check("gh 模式只影响认证，不改 token 回落", with_token["token"], "t")

	var bogus := _Provider.resolve(origin, _settings("github", {"auth": "ssh-key"}))
	_check("未知 auth 回落 token", bogus["auth"], "token")
	_check("auth 大小写不敏感", _Provider.normalize_auth(" GH "), "gh")

	# 选了 gh CLI 没填 token，也算这一组配过（凭据在 gh 自己的登录态里）。
	_check(
			"gh 组算已配置",
			_Provider.has_group_values({"github": {"auth": "gh", "token": ""}}, "github"),
			"true")
	_check(
			"默认 token 且空 token 不算已配置",
			_Provider.has_group_values({"github": {"auth": "token", "token": ""}}, "github"),
			"false")


## gh 模式：`-R owner/repo` 从 origin 解析；列表归一化与 REST 走同一套字段。
func _test_github_gh_api() -> void:
	var api := _GitHubGhApi.new()
	api.configure("github", "https://github.com", "o/r", "")
	var unconfigured := _GitHubGhApi.new()
	_check("gh 继承 REST 版", api is _GitHubApi, "true")
	_check("gh repo slug", api.repo_slug(), "o/r")
	# 没有仓库路径时必须提前失败，不往下跑 gh。
	_check("gh 缺仓库路径报错", str(unconfigured.repo_slug()).is_empty(), "true")
	unconfigured.free()
	api.free()

	var list_api := _GitHubGhApi.new()
	list_api.configure("github", "", "o/r", "")
	# gh pr list --json 的原始对象形态 → 面板字段（列表里没有 mergeable）。
	var summary: Dictionary = list_api.normalize_list_item({
		"number": 9,
		"title": "加认证方式",
		"url": "https://github.com/o/r/pull/9",
		"headRefName": "cursor/auth-1",
		"baseRefName": "main",
		"isDraft": false,
		"author": {"login": "ethan"},
		"headRefOid": "abc123",
		"body": "说明",
	})
	_check("gh 列表编号", summary["number"], "9")
	_check("gh 列表 display_id", summary["display_id"], "#9")
	_check("gh 列表 head", summary["head_branch"], "cursor/auth-1")
	_check("gh 列表作者", summary["author"], "ethan")
	_check("gh 列表没有合并状态（留给补详情）", summary.has("mergeable"), "false")
	# gh pr view 的详情形态：mergeable 是字符串，折叠成三态由共用的 _normalize 负责。
	var view := list_api._from_view({
		"number": 9,
		"title": "加认证方式",
		"url": "https://github.com/o/r/pull/9",
		"headRefName": "cursor/auth-1",
		"baseRefName": "main",
		"isDraft": true,
		"author": {"login": "ethan"},
		"headRefOid": "abc123",
		"body": "说明",
		"mergeable": "CONFLICTING",
		"additions": 3,
		"deletions": 1,
		"changedFiles": 2,
	})
	var detail: Dictionary = list_api._normalize(view)
	_check("gh 详情 draft", detail["draft"], "true")
	_check("gh 详情冲突", detail["mergeable"], "CONFLICTING")
	_check("gh 详情变更行", detail["additions"], "3")
	_check("gh 详情可合并", list_api._normalize(list_api._from_view({
		"mergeable": "MERGEABLE",
	}))["mergeable"], "MERGEABLE")
	_check("gh 详情 mergeable 未知", list_api._normalize(list_api._from_view({
		"mergeable": "UNKNOWN",
	}))["mergeable"], "UNKNOWN")
	_check("gh 详情 CI 从 rollup 折出来", list_api._has_failed_check({
		"statusCheckRollup": [{"conclusion": "SUCCESS"}, {"conclusion": "FAILURE"}],
	}), "true")
	_check("gh CI 成功不报失败", list_api._has_failed_check({
		"statusCheckRollup": [{"conclusion": "SUCCESS"}],
	}), "false")
	list_api.free()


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
	# 本组的 site 与 fallback 都为空时必须落到 provider 默认站点，
	# 不能因为 origin 属于别的 provider 就串过去（GitHub 组不该拿到 GitLab 自建站）。
	_check(
			"github 无 site 无 fallback 落默认",
			_Provider.token_page_url("github", "", ""),
			"https://github.com/settings/tokens")
	_check(
			"gitlab 无 site 无 fallback 落默认",
			_Provider.token_page_url("gitlab", "", ""),
			"https://gitlab.com/-/user_settings/personal_access_tokens")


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
