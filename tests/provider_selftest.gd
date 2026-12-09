extends SceneTree

## provider 解析自检：只测纯函数（配置解析、默认分支兜底、字段归一化、草稿标题前缀），
## 不联网、不写编辑器设置，可直接 headless 跑：
##
##   godot --headless --path <一个有 addons/godot_pull_requests 的工程> \
##       --script res://addons/godot_pull_requests/tests/provider_selftest.gd
##
## 失败时退出码为 1。

const _Provider := preload("res://addons/godot_pull_requests/pr_provider.gd")
const _GitHubApi := preload("res://addons/godot_pull_requests/github_api.gd")
const _GitLabApi := preload("res://addons/godot_pull_requests/gitlab_api.gd")

var _failed := 0
var _passed := 0


func _initialize() -> void:
	_test_parse_remote()
	_test_resolve_defaults()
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


## 默认 provider 必须是 github；origin 推断与 settings 覆盖。
func _test_parse_remote() -> void:
	var gh_https := _Provider.parse_remote_url("https://github.com/o/r.git")
	_check("https provider", gh_https["provider"], "github")
	_check("https path", gh_https["project_path"], "o/r")
	_check("https host", gh_https["host"], "github.com")

	var gh_ssh := _Provider.parse_remote_url("git@github.com:owner/repo.git")
	_check("ssh provider", gh_ssh["provider"], "github")
	_check("ssh path", gh_ssh["project_path"], "owner/repo")

	var gl_https := _Provider.parse_remote_url("https://gitlab.example.com:3737/group/project.git")
	_check("gitlab provider", gl_https["provider"], "gitlab")
	_check("gitlab path", gl_https["project_path"], "group/project")
	_check("gitlab host", gl_https["host"], "gitlab.example.com")

	var gl_ssh_sub := _Provider.parse_remote_url("ssh://git@gitlab.example.com:2222/group/sub/project.git")
	_check("gitlab 子组 path", gl_ssh_sub["project_path"], "group/sub/project")
	_check("gitlab 子组 host", gl_ssh_sub["host"], "gitlab.example.com")

	_check("坏 URL provider", _Provider.parse_remote_url("not a url")["provider"], "")


func _test_resolve_defaults() -> void:
	_check("默认 provider 常量", _Provider.DEFAULT_PROVIDER, "github")
	_check("设置项键名", _Provider.SETTING_PROVIDER, "pull_requests/provider")
	_check("默认 provider", _Provider.resolve("https://github.com/o/r.git", {})["provider"], "github")
	_check(
			"无 origin 也回退 github",
			_Provider.resolve("", {})["provider"],
			"github")
	_check(
			"显式 gitlab",
			_Provider.resolve("https://gitlab.com/g/p.git", {"provider": "gitlab"})["provider"],
			"gitlab")
	var overridden := _Provider.resolve(
			"https://github.com/o/r.git",
			{
				"provider": "gitlab",
				"host": "git.example.com",
				"project_path": "a/b",
				"token": "t",
			})
	_check("设置覆盖 provider", overridden["provider"], "gitlab")
	_check("设置覆盖 host", overridden["host"], "git.example.com")
	_check("设置覆盖 path", overridden["project_path"], "a/b")
	_check("token 来源", overridden["token_source"], "设置")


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
			_Provider.resolve("https://github.com/o/r.git", {"default_branch": "release/2.0"})["default_branch"],
			"release/2.0")
	_check(
			"含换行的默认分支被丢弃",
			_Provider.resolve("https://github.com/o/r.git", {"default_branch": "bad\nbranch"})["default_branch"],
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
