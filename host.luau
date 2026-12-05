--!strict
-- The `pr` block: the pull request of the branch checked out in the pane's
-- directory, read with the GitHub CLI and refreshed every minute: CI checks,
-- the conversation, open review threads and, folded, the resolved ones.
--
-- Buttons reply to, resolve, reopen and open threads; keys: c comments on the
-- PR, r refreshes. While writing: Enter sends, Shift+Enter breaks the line,
-- Esc cancels.

local ui = tern.ui

local POLL_MS = 60 * 1000
local GH_TIMEOUT_MS = 30 * 1000

-- `gh` by name first, then where package managers put it: a daemon started
-- by launchd often has a PATH without those directories.
local GH = { "gh", "/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/home/linuxbrew/.linuxbrew/bin/gh", "/usr/bin/gh" }

local QUERY = [[
query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id number title url state isDraft headRefName baseRefName reviewDecision mergeStateStatus
      author { login } body createdAt additions deletions
      reviewRequests(first: 20) { nodes { requestedReviewer {
        ... on User { login } ... on Bot { login } ... on Mannequin { login } ... on Team { name }
      } } }
      latestReviews(first: 20) { nodes { author { __typename login } state } }
      commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
        __typename
        ... on CheckRun { name status conclusion detailsUrl }
        ... on StatusContext { context state targetUrl }
      } } } } } }
      comments(last: 100) { nodes { ...note } }
      reviews(last: 50) { nodes { ...note state } }
      reviewThreads(first: 100) { nodes {
        id isResolved isOutdated path line startLine originalLine originalStartLine resolvedBy { login }
        hunk: comments(first: 1) { nodes { diffHunk } }
        comments(first: 50) { nodes { ...note } }
      } }
    }
  }
}
fragment note on Comment {
  author { __typename login } body createdAt
  ... on IssueComment { url } ... on PullRequestReview { url } ... on PullRequestReviewComment { url }
  ... on Reactable { reactionGroups { content reactors { totalCount } } }
}]]

local REPLY = [[mutation($id: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $id, body: $body}) { comment { id } } }]]
local COMMENT = [[mutation($id: ID!, $body: String!) {
  addComment(input: {subjectId: $id, body: $body}) { clientMutationId } }]]
local RESOLVE = [[mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { id } } }]]
local UNRESOLVE = [[mutation($id: ID!) { unresolveReviewThread(input: {threadId: $id}) { thread { id } } }]]

type Check = { name: string, state: string, url: string? }
-- `review` is a review's state when the comment is a review's body.
type Comment = { author: string, bot: boolean, body: string, created: string, url: string?, review: string?, reactions: string }
type Thread = {
	id: string,
	resolved: boolean,
	resolved_by: string?,
	outdated: boolean,
	path: string,
	lines: string,
	where: string,
	-- The diff lines the thread comments on, as `diff` node hunks.
	hunk: { any }?,
	comments: { Comment },
}
-- `state` is a review state, or REQUESTED for a pending request.
type Reviewer = { login: string, bot: boolean, state: string }
type Pr = {
	id: string,
	number: number,
	title: string,
	url: string,
	state: string,
	author: string,
	body: string,
	opened: string,
	additions: number,
	deletions: number,
	decision: string?,
	merge: string?,
	branch: string,
	checks: { Check },
	reviewers: { Reviewer },
	comments: { Comment },
	threads: { Thread },
}
-- What the composer is writing: a reply to thread `target`, or a PR comment when `target` is nil.
type Draft = { target: string?, label: string, text: string, cursor: number }
-- Why there is no PR to show, when that is not an error: no repository, no PR for the branch, folder gone.
type Notice = { icon: string, title: string, text: string }

type State = {
	cx: BlockCx,
	-- The pane the viewer was opened beside; it follows that pane's directory.
	source: number?,
	cwd: string?,
	-- Bumped when the directory or branch changes: results of older `gh` runs are dropped.
	gen: number,
	host: string,
	pr: Pr?,
	notice: Notice?,
	problem: string?,
	loading: boolean,
	sending: boolean,
	fetched: number?,
	draft: Draft?,
	timer: TimerHandle?,
}

-- A pane ID survives Restart; the state object identifies this block run.
local running: { [number]: State } = {}

local function retire(state: State)
	if running[state.cx.pane] == state then
		running[state.cx.pane] = nil
	end
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
end

-- Blocks have no close hook, so callbacks also retire a disappeared pane.
local function alive(state: State): boolean
	if running[state.cx.pane] ~= state then
		return false
	end
	for _, p in tern.pane.list() do
		if p.pane == state.cx.pane then
			return true
		end
	end
	retire(state)
	return false
end

-- Seconds since the epoch of an ISO 8601 UTC time, by days-from-civil: `os.time` with a table reads local time.
local function epoch(iso: string): number?
	local y, m, d, hh, mm, ss = string.match(iso, "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not (y and m and d and hh and mm and ss) then
		return nil
	end
	local year, month, day = tonumber(y) :: number, tonumber(m) :: number, tonumber(d) :: number
	if month <= 2 then
		year -= 1
	end
	local era = year // 400
	local yoe = year - era * 400
	local doy = (153 * (if month > 2 then month - 3 else month + 9) + 2) // 5 + day - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	return (era * 146097 + doe - 719468) * 86400 + (tonumber(hh) :: number) * 3600 + (tonumber(mm) :: number) * 60 + (tonumber(ss) :: number)
end

local function age(iso: string): string
	local t = epoch(iso)
	if not t then
		return ""
	end
	local s = math.max(0, os.time() - t)
	if s < 3600 then
		return math.max(1, s // 60) .. "m"
	elseif s < 86400 then
		return s // 3600 .. "h"
	end
	return s // 86400 .. "d"
end

local function first_lines(text: string, n: number): string
	local out = {}
	for line in string.gmatch(text, "[^\n]+") do
		table.insert(out, line)
		if #out == n then
			break
		end
	end
	return table.concat(out, "\n")
end

-- Runs `gh args` in the followed directory; `done` gets the result only while this block run is alive and the
-- directory and branch are still the ones it ran for.
local function gh(state: State, args: { string }, done: (ProcessResult) -> ())
	local gen = state.gen
	local last = "gh is not on this machine's PATH"
	for _, path in GH do
		if path == "gh" or tern.fs.exists(path) then
			local argv = { path }
			for _, a in args do
				table.insert(argv, a)
			end
			local opts: ProcessOptions = {
				cwd = state.cwd,
				timeout_ms = GH_TIMEOUT_MS,
				env = { GH_PROMPT_DISABLED = "1", GH_NO_UPDATE_NOTIFIER = "1", NO_COLOR = "1" },
			}
			local ok, err = pcall(tern.process.run, argv, opts, function(result: ProcessResult, _)
				if alive(state) and state.gen == gen then
					done(result)
				end
			end)
			if ok then
				return
			end
			last = tostring(err)
		end
	end
	done({ status = -1, stdout = "", stderr = "Could not start the GitHub CLI: " .. last, timed_out = false })
end

local function failure(result: ProcessResult): string
	if result.timed_out then
		return "gh did not answer within 30 seconds."
	end
	return first_lines(result.stderr, 6)
end

-- The notice for a `gh pr view` that found no PR for an ordinary reason, from its error text.
local function notice_of(stderr: string): Notice?
	if string.find(stderr, "not a git repository", 1, true) then
		return { icon = "folder", title = "No git repository", text = "This folder is not inside a git repository." }
	end
	local branch = string.match(stderr, 'no pull requests found for branch "([^"]+)"')
	if branch then
		return { icon = "branch", title = "No pull request", text = "Branch " .. branch .. " has no pull request yet." }
	end
	if string.find(stderr, "no git remotes found", 1, true) or string.find(stderr, "known GitHub host", 1, true) then
		return { icon = "globe", title = "Not on GitHub", text = "No remote of this repository points to GitHub." }
	end
	return nil
end

local function nodes(conn: any): { any }
	return if type(conn) == "table" and type(conn.nodes) == "table" then conn.nodes else {}
end

local EMOJI = { THUMBS_UP = "👍", THUMBS_DOWN = "👎", LAUGH = "😄", HOORAY = "🎉", CONFUSED = "😕", HEART = "❤️", ROCKET = "🚀", EYES = "👀" }

local function reactions(n: any): string
	local out = {}
	for _, g in (if type(n.reactionGroups) == "table" then n.reactionGroups else {}) :: { any } do
		local count = if type(g.reactors) == "table" then tonumber(g.reactors.totalCount) or 0 else 0
		if count > 0 then
			table.insert(out, (EMOJI[g.content] or tostring(g.content)) .. " " .. count)
		end
	end
	return table.concat(out, "  ")
end

local function comment_of(n: any): Comment
	local a = if type(n.author) == "table" then n.author else {}
	return {
		author = tostring(a.login or "ghost"),
		bot = a.__typename == "Bot",
		body = tostring(n.body or ""),
		created = tostring(n.createdAt or ""),
		url = n.url,
		review = nil,
		reactions = reactions(n),
	}
end

-- The last `n` lines of a review comment's diff hunk, numbered, as `diff` node hunks; nil without a hunk header.
local function hunk_tail(hunk: string, n: number): { any }?
	local a, c = string.match(hunk, "^@@ %-(%d+),?%d* %+(%d+)")
	if not (a and c) then
		return nil
	end
	local old, new = tonumber(a) :: number, tonumber(c) :: number
	local rows: { { any } } = {}
	for line in string.gmatch(hunk .. "\n", "(.-)\n") do
		if #rows > 0 or string.sub(line, 1, 2) ~= "@@" then
			table.insert(rows, { old, new, line })
			local mark = string.sub(line, 1, 1)
			if mark == "+" then
				new += 1
			elseif mark == "-" then
				old += 1
			elseif mark ~= "\\" then
				old += 1
				new += 1
			end
		end
	end
	local from = math.max(1, #rows - math.clamp(n, 1, 20) + 1)
	if not rows[from] then
		return nil
	end
	local lines = {}
	for i = from, #rows do
		table.insert(lines, rows[i][3])
	end
	return { { oldStart = rows[from][1], newStart = rows[from][2], lines = lines } }
end

-- pass, fail, pending or skip, from a CheckRun or a StatusContext.
local function check_state(n: any): string
	if n.__typename == "StatusContext" then
		return if n.state == "SUCCESS" then "pass" elseif n.state == "PENDING" or n.state == "EXPECTED" then "pending" else "fail"
	end
	if n.status ~= "COMPLETED" then
		return "pending"
	end
	return if n.conclusion == "SUCCESS" then "pass" elseif n.conclusion == "NEUTRAL" or n.conclusion == "SKIPPED" then "skip" else "fail"
end

local RANK = { fail = 1, pending = 2, pass = 3, skip = 4 }

local function parse(stdout: string): Pr?
	local ok, data = pcall(tern.json.decode, stdout)
	local pr = ok and type(data) == "table" and type(data.data) == "table" and type(data.data.repository) == "table" and data.data.repository.pullRequest
	if type(pr) ~= "table" then
		return nil
	end
	local checks: { Check } = {}
	for _, commit in nodes(pr.commits) do
		local rollup = type(commit.commit) == "table" and commit.commit.statusCheckRollup
		for _, n in nodes(if type(rollup) == "table" then rollup.contexts else nil) do
			table.insert(checks, { name = tostring(n.name or n.context or "?"), state = check_state(n), url = n.detailsUrl or n.targetUrl })
		end
	end
	table.sort(checks, function(a, b)
		return if a.state == b.state then a.name < b.name else RANK[a.state] < RANK[b.state]
	end)
	-- The conversation: PR comments, and reviews that say something or decide, oldest first.
	local comments: { Comment } = {}
	for _, n in nodes(pr.comments) do
		table.insert(comments, comment_of(n))
	end
	for _, n in nodes(pr.reviews) do
		if (type(n.body) == "string" and n.body ~= "") or n.state == "APPROVED" or n.state == "CHANGES_REQUESTED" then
			local c = comment_of(n)
			c.review = tostring(n.state)
			table.insert(comments, c)
		end
	end
	table.sort(comments, function(a, b)
		return a.created < b.created
	end)
	local reviewers: { Reviewer } = {}
	for _, n in nodes(pr.reviewRequests) do
		local r = n.requestedReviewer
		if type(r) == "table" then
			table.insert(reviewers, { login = tostring(r.login or r.name or "?"), bot = false, state = "REQUESTED" })
		end
	end
	for _, n in nodes(pr.latestReviews) do
		local c = comment_of(n)
		table.insert(reviewers, { login = c.author, bot = c.bot, state = tostring(n.state) })
	end
	local threads: { Thread } = {}
	for _, n in nodes(pr.reviewThreads) do
		local cs: { Comment } = {}
		for _, c in nodes(n.comments) do
			table.insert(cs, comment_of(c))
		end
		local last = n.line or n.originalLine
		local first = n.startLine or n.originalStartLine
		local path = tostring(n.path or "")
		local h = nodes(n.hunk)[1]
		table.insert(threads, {
			id = tostring(n.id),
			resolved = n.isResolved == true,
			resolved_by = if type(n.resolvedBy) == "table" then n.resolvedBy.login else nil,
			outdated = n.isOutdated == true,
			path = path,
			lines = if first and last and first ~= last then "Lines " .. first .. "–" .. last elseif last then "Line " .. last else "",
			where = path .. (if last then ":" .. tostring(last) else ""),
			hunk = if type(h) == "table" and type(h.diffHunk) == "string"
				then hunk_tail(h.diffHunk, if first and last then last - first + 1 else 4)
				else nil,
			comments = cs,
		})
	end
	return {
		id = tostring(pr.id),
		number = tonumber(pr.number) or 0,
		title = tostring(pr.title or ""),
		url = tostring(pr.url or ""),
		state = if pr.isDraft == true then "DRAFT" else tostring(pr.state or ""),
		author = if type(pr.author) == "table" then tostring(pr.author.login) else "",
		body = tostring(pr.body or ""),
		opened = tostring(pr.createdAt or ""),
		additions = tonumber(pr.additions) or 0,
		deletions = tonumber(pr.deletions) or 0,
		decision = pr.reviewDecision,
		merge = pr.mergeStateStatus,
		branch = tostring(pr.headRefName or "") .. " → " .. tostring(pr.baseRefName or ""),
		checks = checks,
		reviewers = reviewers,
		comments = comments,
		threads = threads,
	}
end

-- `gh pr view` finds the branch's PR (forks and upstreams included); GraphQL then reads everything else.
local function refresh(state: State)
	if not alive(state) or state.loading then
		return
	end
	local function fail(text: string)
		state.loading = false
		state.problem = text
		state.cx:render()
	end
	local function none(notice: Notice)
		state.loading = false
		state.pr, state.problem, state.notice, state.draft = nil, nil, notice, nil
		state.cx:render()
	end
	-- Catch up with the followed pane here too, so a poll or `r` heals a missed `cwd` event.
	for _, p in tern.pane.list() do
		if p.pane == state.source and p.cwd and p.cwd ~= state.cwd then
			state.cwd, state.pr, state.notice, state.problem, state.draft = p.cwd, nil, nil, nil, nil
		end
	end
	if not (state.cwd and tern.fs.exists(state.cwd)) then
		local home = tern.getenv("HOME")
		local shown = if state.cwd and home and string.sub(state.cwd, 1, #home) == home then "~" .. string.sub(state.cwd, #home + 1) else state.cwd or "?"
		return none({
			icon = "folder-minus",
			title = "Folder not found",
			text = shown .. " no longer exists. Press ⌥⇧⌘P in your terminal to follow it again.",
		})
	end
	state.loading = true
	gh(state, { "pr", "view", "--json", "url" }, function(view)
		if view.status ~= 0 then
			local notice = notice_of(view.stderr)
			return if notice then none(notice) else fail(failure(view))
		end
		local ok, data = pcall(tern.json.decode, view.stdout)
		local url = if ok and type(data) == "table" then tostring(data.url) else ""
		local host, owner, repo, number = string.match(url, "^https?://([^/]+)/([^/]+)/([^/]+)/pull/(%d+)")
		if not (host and owner and repo and number) then
			return fail("gh pr view printed no pull request URL.")
		end
		state.host = host :: string
		gh(state, {
			"api", "graphql", "--hostname", state.host,
			"-f", "query=" .. QUERY, "-F", "owner=" .. owner, "-F", "name=" .. repo, "-F", "number=" .. number,
		}, function(result)
			if result.status ~= 0 then
				return fail(failure(result))
			end
			local pr = parse(result.stdout)
			if not pr then
				return fail("GitHub answered without the pull request.\n" .. first_lines(result.stdout, 4))
			end
			state.loading = false
			state.pr, state.problem, state.notice, state.fetched = pr, nil, nil, os.time()
			state.cx:render()
		end)
	end)
end

-- Starts over for a new directory or branch: drops what is shown and any `gh` run still in flight.
local function reload(state: State)
	state.gen += 1
	state.loading, state.sending = false, false
	refresh(state)
	state.cx:render()
end

local function poll(state: State)
	state.timer = tern.timer(POLL_MS, function()
		state.timer = nil
		if alive(state) then
			refresh(state)
			poll(state)
		end
	end)
end

-- The followed pane moved: a `cd`, or a worktree switch or removal that changed its directory.
tern.on("cwd", function(ev, _cx)
	for _, state in running do
		if state.source == ev.pane and state.cwd ~= ev.path and alive(state) then
			state.cwd, state.pr, state.notice, state.problem, state.draft = ev.path, nil, nil, nil, nil
			reload(state)
		end
	end
end)

-- A command that may have changed the branch or its PR ran in the followed pane: look again now.
local VCS = { git = true, gh = true, wt = true }
tern.on("command_finished", function(ev, _cx)
	for _, state in running do
		if state.source == ev.pane and VCS[string.match(ev.line, "^%s*(%S+)") or ""] and alive(state) then
			reload(state)
		end
	end
end)

-- Runs a GraphQL mutation with `fields`, then refreshes; `ok` runs first when it succeeded.
local function mutate(state: State, query: string, fields: { [string]: string }, ok: (() -> ())?)
	local args = { "api", "graphql", "--hostname", state.host, "-f", "query=" .. query }
	for k, v in fields do
		table.insert(args, "-f") -- raw strings: a body starting with @ is not read as a file
		table.insert(args, k .. "=" .. v)
	end
	state.sending = true
	gh(state, args, function(result)
		state.sending = false
		if result.status ~= 0 then
			state.cx:toast("error", "GitHub refused the change", failure(result))
		elseif ok then
			ok()
		end
		state.cx:render()
		refresh(state)
	end)
end

-- Composer editing. `cursor` is a byte offset; the editor wants UTF-16 units.
local function utf16(s: string): number
	local n = 0
	for _, c in utf8.codes(s) do
		n += if c > 0xFFFF then 2 else 1
	end
	return n
end

local function insert(d: Draft, text: string)
	d.text = string.sub(d.text, 1, d.cursor) .. text .. string.sub(d.text, d.cursor + 1)
	d.cursor += #text
end

local function start_draft(state: State, cx: BlockCx, target: string?, label: string)
	state.draft = { target = target, label = label, text = "", cursor = 0 }
	cx:frame({ { "focus", "dock.draft" } })
end

local function send(state: State)
	local d = state.draft
	local pr = state.pr
	if not d or not pr or state.sending or string.match(d.text, "^%s*$") then
		return
	end
	local clear = function()
		state.draft = nil
	end
	if d.target then
		mutate(state, REPLY, { id = d.target, body = d.text }, clear)
	else
		mutate(state, COMMENT, { id = pr.id, body = d.text }, clear)
	end
end

local function edit_key(state: State, d: Draft, k: Key): boolean
	if k.name == "escape" then
		state.draft = nil
	elseif k.name == "enter" and k.shift then
		insert(d, "\n")
	elseif k.name == "enter" then
		send(state)
	elseif k.name == "backspace" and d.cursor > 0 then
		local prev = utf8.offset(d.text, -1, d.cursor + 1) :: number
		d.text = string.sub(d.text, 1, prev - 1) .. string.sub(d.text, d.cursor + 1)
		d.cursor = prev - 1
	elseif k.name == "left" and d.cursor > 0 then
		d.cursor = (utf8.offset(d.text, -1, d.cursor + 1) :: number) - 1
	elseif k.name == "right" and d.cursor < #d.text then
		d.cursor = (utf8.offset(d.text, 2, d.cursor + 1) :: number) - 1
	elseif k.name == "home" then
		d.cursor = 0
	elseif k.name == "end" then
		d.cursor = #d.text
	elseif k.text and not (k.ctrl or k.meta) then
		-- typed text (Alt types characters such as @ on many layouts), or a whole paste
		insert(d, (string.gsub(k.text, "\r\n?", "\n")))
	else
		return false
	end
	return true
end

-- View.

local TONE = { pass = "success", fail = "error", pending = "pending", skip = "muted" }
local ICON = { pass = "check", fail = "x", pending = "clock", skip = "slash-circle" }

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function button(label: string, act: string, icon: string?): Node
	return ui.button(label, { size = "sm", variant = "quiet", icon = icon, actions = { click = act } })
end

-- A review state's label, tone and icon.
local REVIEW = {
	APPROVED = { "approved", "success", "check" },
	CHANGES_REQUESTED = { "changes requested", "error", "x" },
	COMMENTED = { "commented", "neutral", "message" },
	DISMISSED = { "dismissed", "muted", "slash-circle" },
	PENDING = { "pending", "muted", "clock" },
	REQUESTED = { "review requested", "warning", "clock" },
}

local MERGE = {
	CLEAN = { "ready to merge", "success" },
	HAS_HOOKS = { "ready to merge", "success" },
	UNSTABLE = { "unstable checks", "warning" },
	BLOCKED = { "blocked", "warning" },
	BEHIND = { "behind base", "warning" },
	DIRTY = { "conflicts", "error" },
}

local function avatar(login: string, bot: boolean): Node
	return ui.node("avatar", { text = login, seed = login, size = "sm", variant = if bot then "square" else "circle" })
end

local function comment_view(c: Comment, author: string): Node
	local head: { Node } = { avatar(c.author, c.bot), ui.text({ ui.span(c.author, "strong") }) }
	if c.bot then
		table.insert(head, ui.badge("bot", "neutral"))
	end
	if c.author == author then
		table.insert(head, ui.badge("author", "neutral"))
	end
	local r = if c.review then REVIEW[c.review] else nil
	if r then
		table.insert(head, ui.badge(r[1], r[2]))
	end
	table.insert(head, ui.text({ ui.span(age(c.created), "muted") }))
	local kids: { Node } = { ui.row(head) }
	if c.body ~= "" then
		table.insert(kids, ui.md(c.body))
	end
	if c.reactions ~= "" then
		table.insert(kids, ui.text({ ui.span(c.reactions, "muted") }))
	end
	return ui.col(kids)
end

-- A column with `gap` ("xs" 2px … "lg" 16px) between its children.
local function spaced(children: { Node }, gap: string): Node
	return ui.node("col", { gap = gap }, children)
end

local function thread_view(t: Thread, author: string): Node
	local kids: { Node } = {}
	if t.hunk then
		table.insert(kids, ui.node("diff", { hunks = t.hunk, path = t.path, mode = "unified", wrap = false }))
	end
	for _, c in t.comments do
		table.insert(kids, comment_view(c, author))
	end
	local first = t.comments[1]
	local actions: { Node } = { button("Reply", "reply=" .. t.id, "message") }
	table.insert(actions, if t.resolved then button("Reopen", "unresolve=" .. t.id, "undo") else button("Resolve", "resolve=" .. t.id, "check"))
	if first and first.url then
		table.insert(actions, button("Open", "open=" .. first.url, "open"))
	end
	table.insert(kids, ui.row(actions))
	local meta: { Span | string } = {}
	if t.outdated then
		table.insert(meta, ui.span("outdated  ", "warning"))
	end
	if t.resolved_by then
		table.insert(meta, ui.span("resolved by " .. t.resolved_by, "muted"))
	end
	return ui.card({ ui.span(t.path, "code"), ui.span("  " .. t.lines, "muted") }, { spaced(kids, "md") }, { key = t.id, meta = meta })
end

local function check_counts(pr: Pr): { [string]: number }
	local counts = { pass = 0, fail = 0, pending = 0, skip = 0 }
	for _, c in pr.checks do
		counts[c.state] += 1
	end
	return counts
end

local function checks_view(pr: Pr): Node
	local items: { Item } = {}
	for _, c in pr.checks do
		table.insert(items, { label = c.name, icon = ICON[c.state], tone = TONE[c.state], value = { ui.span(c.state, TONE[c.state]) } })
	end
	local list = ui.list(items)
	for i, child in list.c or {} do
		local url = pr.checks[i].url
		with(child, { key = "c" .. i, actions = if url then { click = "open=" .. url } else nil })
	end
	with(list, { key = "list", empty = { ui.span("No CI checks on the last commit.", "muted") } })
	local counts = check_counts(pr)
	local head: { Span | string } = { ui.span("Checks", "strong") }
	for _, s in { "fail", "pending", "pass" } do
		if counts[s] > 0 then
			table.insert(head, ui.span("  " .. counts[s] .. " " .. s, TONE[s]))
		end
	end
	-- All green: folded, as GitHub's merge box; a failure or a running check opens it.
	local green = #pr.checks > 0 and counts.fail == 0 and counts.pending == 0
	return with(ui.section(head, { list }), { key = "checks", collapsible = true, collapsed = green })
end

-- The merge box: checks, threads and review decision at a glance.
local function summary_view(pr: Pr): Node
	local counts = check_counts(pr)
	local total = #pr.checks
	local checks: StatItem = if total == 0
		then { label = "Checks", value = "—", sub = "none", tone = "muted" }
		else {
			label = "Checks",
			value = (counts.pass + counts.skip) .. "/" .. total,
			sub = if counts.fail > 0 then counts.fail .. " failing" elseif counts.pending > 0 then counts.pending .. " running" else "all passed",
			tone = if counts.fail > 0 then "error" elseif counts.pending > 0 then "pending" else "success",
		}
	local resolved = 0
	for _, t in pr.threads do
		resolved += if t.resolved then 1 else 0
	end
	local threads: StatItem = if #pr.threads == 0
		then { label = "Threads", value = "—", sub = "none", tone = "muted" }
		else {
			label = "Threads",
			value = resolved .. "/" .. #pr.threads,
			sub = if resolved == #pr.threads then "all resolved" else (#pr.threads - resolved) .. " open",
			tone = if resolved == #pr.threads then "success" else "warning",
		}
	local approvals = 0
	for _, r in pr.reviewers do
		approvals += if r.state == "APPROVED" then 1 else 0
	end
	local decision = ({
		APPROVED = { "Approved", "success" },
		CHANGES_REQUESTED = { "Changes", "error" },
		REVIEW_REQUIRED = { "Required", "warning" },
	})[pr.decision or ""] or (if approvals > 0 then { "Approved", "success" } else { "—", "muted" }) -- nil: no review rule on the base
	local review: StatItem = { label = "Review", value = decision[1], sub = approvals .. (if approvals == 1 then " approval" else " approvals"), tone = decision[2] }
	return with(ui.stats({ checks, threads, review }), { key = "summary" })
end

local function reviewers_view(pr: Pr): Node
	local items: { Item } = {}
	for _, r in pr.reviewers do
		local s = REVIEW[r.state] or { string.lower(r.state), "muted", "user" }
		table.insert(items, { label = r.login, icon = s[3], tone = s[2], value = { ui.span(s[1], s[2]) } })
	end
	return with(ui.section({ ui.span("Reviewers", "strong"), ui.span("  " .. #items, "muted") }, { ui.list(items) }), {
		key = "reviewers",
		collapsible = true,
	})
end

local function main_view(state: State, pr: Pr): Node
	local open: { Node } = {}
	local resolved: { Node } = {}
	for _, t in pr.threads do
		table.insert(if t.resolved then resolved else open, thread_view(t, pr.author))
	end
	local conversation: { Node } = {}
	for i, c in pr.comments do
		table.insert(conversation, with(comment_view(c, pr.author), { key = "m" .. i }))
	end
	table.insert(conversation, ui.row({ button("Comment", "comment", "plus") }))
	local tone = if pr.state == "OPEN" then "success" elseif pr.state == "MERGED" then "accent" else "muted"
	local meta: { Node } = { ui.badge(string.lower(pr.state), tone) }
	local merge = if pr.state == "OPEN" and pr.merge then MERGE[pr.merge] else nil
	if merge then
		table.insert(meta, ui.badge(merge[1], merge[2]))
	end
	table.insert(meta, ui.text({
		ui.span(pr.author, "strong"),
		ui.span(" opened " .. age(pr.opened) .. " ago  ", "muted"),
		ui.span(pr.branch, "muted code"),
		ui.span("  +" .. pr.additions, "ins"),
		ui.span(" −" .. pr.deletions, "del"),
	}))
	local kids: { Node } = {
		with(spaced({
			with(ui.text({ ui.link("#" .. pr.number, pr.url, "num"), ui.span("  " .. pr.title, "title") }), { key = "title" }),
			with(ui.row(meta), { key = "meta" }),
		}, "sm"), { key = "head" }),
		summary_view(pr),
		with(ui.section({ ui.span("Description", "strong") }, {
			if pr.body == "" then ui.text({ ui.span("No description provided.", "muted em") }) else ui.md(pr.body),
		}), { key = "desc", collapsible = true }),
	}
	if #pr.reviewers > 0 then
		table.insert(kids, reviewers_view(pr))
	end
	table.insert(kids, checks_view(pr))
	table.insert(kids, with(ui.section({ ui.span("Conversation", "strong"), ui.span("  " .. #pr.comments, "muted") }, { spaced(conversation, "lg") }), { key = "conv", collapsible = true }))
	table.insert(kids, with(ui.section({ ui.span("Open threads", "strong"), ui.span("  " .. #open, "muted") }, { spaced(open, "md") }), { key = "open", collapsible = true }))
	table.insert(kids, with(ui.section({ ui.span("Resolved threads", "strong"), ui.span("  " .. #resolved, "muted") }, { spaced(resolved, "md") }), {
		key = "resolved",
		collapsible = true,
		collapsed = true,
	}))
	return spaced(kids, "lg")
end

local function dock_view(state: State): Node
	local d = state.draft
	if d then
		return ui.col({
			ui.text({ ui.span(if state.sending then "Sending…" else d.label, "muted") }),
			ui.node("editor", {
				key = "draft",
				text = d.text,
				cursor = utf16(string.sub(d.text, 1, d.cursor)),
				placeholder = "Markdown · Enter sends · Shift+Enter new line · Esc cancels",
				maxLines = 8,
			}),
		})
	end
	local status: { Span | string } = {}
	if state.loading or state.sending then
		table.insert(status, ui.span("refreshing…  ", "muted"))
	elseif state.fetched then
		table.insert(status, ui.span("updated " .. os.date("%H:%M", state.fetched) .. "  ", "muted"))
	end
	table.insert(status, ui.span("c comment  r refresh", "dim"))
	local lines: { Node } = { ui.text(status) }
	if state.problem and state.pr then
		table.insert(lines, ui.text({ ui.span(first_lines(state.problem, 1), "warning") }))
	end
	return ui.col({ ui.lines(lines) })
end

local function problem_view(problem: string): Node
	return with(ui.card({ ui.span("Could not load the pull request", "strong") }, {
		ui.code(problem),
		ui.md("Needs the GitHub CLI signed in (`gh auth login`) and a branch with a pull request. Press **r** to retry."),
		ui.row({ ui.button("Retry", { variant = "primary", actions = { click = "retry" } }) }),
	}), { tone = "error" })
end

tern.block.define("pr", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, _saved: any): State
		local previous = running[cx.pane]
		if previous then
			retire(previous)
		end
		-- shortcut: the source id is the window's spelling, equal to the host's only for local panes; remote panes
		-- don't follow (they keep the directory the viewer opened in).
		local source = tonumber(args[1])
		local cwd = cx.cwd
		for _, p in tern.pane.list() do
			if p.pane == source and p.cwd then
				cwd = p.cwd
			end
		end
		local state: State = {
			cx = cx,
			source = source,
			cwd = cwd,
			gen = 0,
			host = "github.com",
			pr = nil,
			notice = nil,
			problem = nil,
			loading = false,
			sending = false,
			fetched = nil,
			draft = nil,
			timer = nil,
		}
		running[cx.pane] = state
		refresh(state)
		poll(state)
		return state
	end,

	title = function(state: State): string?
		local pr = state.pr
		return if pr then "PR #" .. pr.number .. " " .. pr.title else "PR viewer"
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local pr = state.pr
		local main: Node
		if pr then
			main = main_view(state, pr)
		elseif state.notice then
			local n = state.notice
			main = ui.node("empty", { icon = n.icon, title = n.title, text = n.text, grow = true })
		elseif state.problem then
			main = problem_view(state.problem)
		else
			main = ui.progress(nil, "Loading pull request…")
		end
		local hint = ui.col({ ui.text({ ui.span("r refresh", "dim") }) })
		return { main = ui.col({ main }), dock = if pr then dock_view(state) else hint }
	end,

	key = function(state: State, k: Key, cx: BlockCx): boolean?
		local d = state.draft
		if d then
			return edit_key(state, d, k)
		end
		if k.ctrl or k.alt or k.meta then
			return false
		end
		if k.text == "r" then
			refresh(state)
		elseif k.text == "c" and state.pr then
			start_draft(state, cx, nil, "New comment on the pull request")
		else
			return false
		end
		return true
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		if ev.ev ~= "action" then
			if ev.ev == "focus" and state.draft then
				cx:frame({ { "focus", ev.id } })
			end
			return
		end
		local value = tostring(ev.value or "")
		if ev.act == "open" then
			cx:open(value)
		elseif ev.act == "retry" then
			refresh(state)
		elseif ev.act == "comment" then
			start_draft(state, cx, nil, "New comment on the pull request")
		elseif ev.act == "reply" then
			local where = ""
			for _, t in (if state.pr then state.pr.threads else {}) :: { Thread } do
				if t.id == value then
					where = t.where
				end
			end
			start_draft(state, cx, value, "Reply on " .. where)
		elseif (ev.act == "resolve" or ev.act == "unresolve") and not state.sending then
			mutate(state, if ev.act == "resolve" then RESOLVE else UNRESOLVE, { id = value })
		end
	end,
})
