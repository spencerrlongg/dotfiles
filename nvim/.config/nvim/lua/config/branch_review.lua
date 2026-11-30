-- Branch review (<leader>gU): review a branch commit by commit, like a PR, against
-- the branch it came off (usually develop), pushed or not.
--
-- Feature branches push themselves after every commit (~/.config/git/auto-push), so
-- the review measures against trunk rather than the upstream. Commits that aren't on
-- the push remote yet are marked "↑ local", and uncommitted changes are the top row
-- (working_tree.lua). The branch doesn't have to be checked out (`B`).
--
-- Stacked branches: when another local branch's tip is in this branch's first-parent
-- history (feature/b was started from feature/a), that branch is the base and the review
-- covers only this branch's own commits. `S` in the panel switches to everything
-- since trunk. Branches under backup/ never count as a base.
--
-- The panel is diffview's file history, with review marks (`m`, review_marks.lua) and
-- the commit details pane (commit_details.lua). Marks are keyed by file content. When
-- the branch has an open PR, marks sync with its "Viewed" checkboxes
-- (github_viewed.lua): opening and `r` pull then push, `m` pushes.
--
-- Panel keys, on top of diffview's own:
--   m  mark the file (or the commit's files) reviewed
--   r  refresh: new commits, uncommitted changes, pushes, a rebase, a base branch that
--      has since merged, and the PR's Viewed state
--   S  this branch's own commits <-> everything since trunk
--   H  hide / show commits whose files are all reviewed
--   B  switch to another branch, in the same tab
--   D  the whole branch as one diff against its base (read-only, like a PR's
--      "Files changed"); <leader>gX closes it

local M = {}

local panel_ui = require("config.diffview_panel")
local review_marks = require("config.review_marks")
local working_tree = require("config.working_tree")
local github_viewed = require("config.github_viewed")

-- Marker after the subject of a commit that isn't on the push remote yet.
local UNPUSHED_ICON = "↑ local"
local NS_UNPUSHED = vim.api.nvim_create_namespace("branch_review_unpushed")

-- The branch this repo's PRs merge into, in order of preference. upstream comes before
-- origin because in a fork (Snipe-IT) origin is the fork, whose develop can be years
-- behind. develop comes before main because repos that have one merge features there.
local TRUNKS = {
  "upstream/develop",
  "upstream/main",
  "upstream/master",
  "origin/develop",
  "origin/main",
  "origin/master",
  "develop",
  "main",
  "master",
}

-- The picker skips file counts for branches with more commits of their own than this:
-- `git log --raw` over thousands of commits would hold the picker up for seconds.
-- Opening the branch still counts everything.
local PICKER_COUNT_LIMIT = 300

-- How many branches the picker lists: the current one plus the most recently
-- committed others. Older branches are still found as the base of a listed one.
local RECENT_BRANCHES = 5

-- Branches that are never treated as another branch's base: a backup sitting in the
-- middle of a feature would otherwise hide every commit below it.
local NOT_A_BASE = { "^backup/" }

-- Panel buffer -> review state, for updating the winbar when marks change.
---@type table<integer, BranchReview>
local reviews = {}

---@class BranchReview
---@field toplevel string
---@field trunk string
---@field ref string         refs/heads/<name>
---@field name string
---@field base_ref? string   the stacked-on branch, nil when the base is trunk
---@field base_name? string
---@field stack boolean      true: measure against trunk even when there is a base branch
---@field hide boolean       true: leave fully reviewed commits out of the panel
---@field commits ReviewCommit[]
---@field buf? integer
---@field win? integer
---@field busy? boolean
---@field unpushed table<string, true>  hashes of commits not on the push remote yet
---@field gh? table  GitHub PR and Viewed state (github_viewed.lua)

---@class ReviewCommit
---@field hash string
---@field short string
---@field subject string
---@field age string
---@field keys string[]  review-mark keys of the commit's files
---@field done? integer  how many of `keys` are marked

---@return string|nil
local function git(dir, args)
  local cmd = { "git", "-C", dir }
  vim.list_extend(cmd, args)
  local result = vim.system(cmd, { text = true }):wait()
  if result.code ~= 0 then
    return nil
  end
  return result.stdout or ""
end

-- At most this many git processes at once. Each holds a few pipes, and nvim's
-- open-file limit is 256 on macOS (launchd's default), so one process per branch
-- in a repo with a couple hundred branches fails with EMFILE.
local MAX_JOBS = 16

---Runs `cmds` (index -> argv, gaps allowed) MAX_JOBS at a time. Returns the
---vim.system results under the same indexes; a command that couldn't start gets
---{ code = -1 }.
---@param cmds table<integer, string[]>
---@return table<integer, vim.SystemCompleted>
local function run_all(cmds)
  local keys = vim.tbl_keys(cmds)
  table.sort(keys)
  local results = {}
  for first = 1, #keys, MAX_JOBS do
    local batch = {}
    for i = first, math.min(first + MAX_JOBS - 1, #keys) do
      local ok, job = pcall(vim.system, cmds[keys[i]], { text = true })
      batch[keys[i]] = ok and job or false
    end
    for key, job in pairs(batch) do
      results[key] = job and job:wait() or { code = -1 }
    end
  end
  return results
end

local function find_trunk(toplevel)
  for _, ref in ipairs(TRUNKS) do
    if git(toplevel, { "rev-parse", "--verify", "--quiet", ref }) then
      return ref
    end
  end
end

local function can_be_base(name)
  for _, pat in ipairs(NOT_A_BASE) do
    if name:match(pat) then
      return false
    end
  end
  return true
end

---Unmerged local branches (commits that aren't in trunk), each with its stacked-on
---base. Without `want`: the current branch, then the most recently committed others,
---RECENT_BRANCHES in all, newest first. With `want` (a full ref): only that branch.
---Branches are checked newest first, MAX_JOBS rev-lists at a time, stopping once
---there are enough.
---@param want? string
---@return table[] { ref, name, current, age, first_parents = string[] (newest first), own = commits since the base, since_trunk = commits since trunk, base_ref?, base_name? }
local function list_branches(toplevel, trunk, want)
  local out = git(toplevel, {
    "for-each-ref",
    "--sort=-committerdate",
    "--format=%(refname)%09%(objectname)%09%(HEAD)%09%(committerdate:relative)",
    "refs/heads",
  }) or ""

  local all, candidates = {}, {}
  for line in out:gmatch("[^\n]+") do
    local ref, tip, head, age = line:match("^(%S+)\t(%x+)\t(.)\t(.*)$")
    if ref then
      local b = { ref = ref, name = ref:gsub("^refs/heads/", ""), tip = tip, current = head == "*", age = age }
      all[#all + 1] = b
      if not want or ref == want then
        -- The current branch goes first; the rest stay in date order.
        table.insert(candidates, (b.current and not want) and 1 or #candidates + 1, b)
      end
    end
  end

  local limit = want and 1 or RECENT_BRANCHES
  local branches = {}
  for first = 1, #candidates, MAX_JOBS do
    local cmds = {}
    for i = first, math.min(first + MAX_JOBS - 1, #candidates) do
      -- First parents only: a branch merged *into* this one sits on a second-parent
      -- side, and must not be mistaken for the branch this one was started from.
      cmds[i] = { "git", "-C", toplevel, "rev-list", "--first-parent", trunk .. ".." .. candidates[i].ref }
    end
    local results = run_all(cmds)
    for i = first, math.min(first + MAX_JOBS - 1, #candidates) do
      local b = candidates[i]
      b.first_parents = results[i].code == 0
          and vim.split(vim.trim(results[i].stdout or ""), "\n", { trimempty = true })
        or {}
      if #b.first_parents > 0 and #branches < limit then
        branches[#branches + 1] = b
      end
    end
    if #branches >= limit then
      break
    end
  end

  -- tip hash -> branches ending there. Every branch counts, not just the listed ones,
  -- so an older branch can still be the base of a recent one. A merged branch's tip is
  -- in trunk, so it never turns up in a trunk..branch walk below.
  local tips = {}
  for _, b in ipairs(all) do
    if can_be_base(b.name) then
      tips[b.tip] = tips[b.tip] or {}
      table.insert(tips[b.tip], b)
    end
  end

  -- The base is the branch whose tip comes first walking down this branch's first
  -- parents. Index 1 is the tip itself, so a branch pointing at the same commit isn't
  -- a base.
  for _, b in ipairs(branches) do
    for i = 2, #b.first_parents do
      local at = tips[b.first_parents[i]]
      if at then
        b.base_ref, b.base_name = at[1].ref, at[1].name
        break
      end
    end
  end

  -- Counts include every parent, so commits that came in through a merge count too.
  local cmds = {}
  for i, b in ipairs(branches) do
    cmds[2 * i - 1] = { "git", "-C", toplevel, "rev-list", "--count", trunk .. ".." .. b.ref }
    if b.base_ref then
      cmds[2 * i] = { "git", "-C", toplevel, "rev-list", "--count", b.base_ref .. ".." .. b.ref }
    end
  end
  local counts = run_all(cmds)
  for i, b in ipairs(branches) do
    b.since_trunk = tonumber(vim.trim(counts[2 * i - 1].stdout or "")) or #b.first_parents
    b.own = b.base_ref and tonumber(vim.trim(counts[2 * i] and counts[2 * i].stdout or "")) or b.since_trunk
  end

  return branches
end

---The `git log` for a range in the shape the counts need: one record per commit,
---with the blob of every file it touched. Same flags as diffview's file history, so
---the files match the panel's rows.
local function log_cmd(toplevel, range)
  return {
    "git",
    "-C",
    toplevel,
    "-c",
    "core.quotePath=false",
    "log",
    "--raw",
    "--no-abbrev",
    "--diff-merges=first-parent",
    "--format=%x1e%H%x1f%s%x1f%cr",
    range,
  }
end

---Parses the output of log_cmd(). Keys follow review_marks' mark_key(): the file's blob
---after the commit, or "d" + the blob before it when the commit deleted the file.
---@return ReviewCommit[]|nil
local function parse_log(result)
  if result.code ~= 0 then
    return nil
  end
  local commits = {}
  for record in (result.stdout or ""):gmatch("\30([^\30]*)") do
    local header, rest = record:match("^([^\n]*)\n?(.*)$")
    -- --no-abbrev (full blob hashes) also makes %h full length, so shorten here.
    local hash, subject, age = unpack(vim.split(header, "\31", { plain = true }))
    local keys = {}
    for line in rest:gmatch("[^\n]+") do
      local old, new, paths = line:match("^:%d+ %d+ (%x+) (%x+) %u%d*\t(.+)$")
      if old then
        -- A rename or copy lists "old<TAB>new"; the panel shows the new path.
        local path = paths:match("\t(.+)$") or paths
        local blob = new:match("^0+$") and ("d" .. old) or new
        keys[#keys + 1] = blob .. ":" .. path
      end
    end
    commits[#commits + 1] =
      { hash = hash, short = hash:sub(1, 7), subject = subject or "", age = age or "", keys = keys }
  end
  return commits
end

---Counts marked files per commit (sets commit.done) and in total.
---@param commits ReviewCommit[]
---@return integer done, integer total
local function count_reviewed(toplevel, commits)
  local marks = review_marks.marks(toplevel)
  local done, total = 0, 0
  for _, c in ipairs(commits) do
    c.done = 0
    for _, key in ipairs(c.keys) do
      if marks[key] then
        c.done = c.done + 1
      end
    end
    done, total = done + c.done, total + #c.keys
  end
  return done, total
end

---@param s BranchReview
local function base_of(s)
  if s.stack or not s.base_ref then
    return s.trunk, s.trunk
  end
  return s.base_ref, s.base_name
end

---@param s BranchReview
local function range_of(s)
  return base_of(s) .. ".." .. s.ref
end

local function winbar_escape(text)
  return (text:gsub("%%", "%%%%"))
end

---@param s BranchReview
local function winbar(s)
  local done, total = count_reviewed(s.toplevel, s.commits)
  local _, base_name = base_of(s)
  local n = #s.commits
  local parts = {
    "  %#Title#Review%*  ",
    "%#Directory#" .. winbar_escape(s.name) .. "%*",
    " %#Comment#← " .. winbar_escape(base_name),
    (s.stack and s.base_ref) and " (whole stack)" or "",
    ("  ·  %d commit%s  ·  %%*"):format(n, n == 1 and "" or "s"),
  }
  local local_only = vim.tbl_count(s.unpushed or {})
  if local_only > 0 then
    parts[#parts + 1] = ("%%#DiagnosticWarn#%d not pushed%%*  ·  "):format(local_only)
  end
  if total > 0 and done == total then
    parts[#parts + 1] = "%#DiagnosticOk#✓ all reviewed%*"
  else
    parts[#parts + 1] = ("%%#%s#%d/%d files reviewed%%*"):format(
      done > 0 and "DiagnosticWarn" or "Comment",
      done,
      total
    )
  end
  if s.hide then
    parts[#parts + 1] = "  %#Comment#(reviewed commits hidden)%*"
  end
  local pr = github_viewed.label(s)
  if pr ~= "" then
    parts[#parts + 1] = "  ·  " .. pr
  end
  return table.concat(parts)
end

---@param s BranchReview
local function update_winbar(s)
  if s.win and vim.api.nvim_win_is_valid(s.win) and vim.api.nvim_win_get_buf(s.win) == s.buf and not s.busy then
    vim.wo[s.win].winbar = winbar(s)
  end
end

---Redraws the winbar and the panel's markers, after a GitHub sync step.
---@param s BranchReview
local function after_sync(s)
  update_winbar(s)
  local view = require("diffview.lib").get_current_view()
  if view and view.panel and view.panel.bufid == s.buf then
    pcall(view.panel.redraw, view.panel)
  end
end

---@param s BranchReview
local function sync_github(s)
  github_viewed.sync(s, function()
    after_sync(s)
  end)
end

---Re-reads the branch (its tip and base may have moved) and its commits. A branch
---with no commits of its own (the trunk itself, a branch just started, or one that has
---merged) loads with none, and the panel shows only its uncommitted changes.
---@param s BranchReview
---@return boolean ok, string? err
local function load(s)
  local branch
  branch = list_branches(s.toplevel, s.trunk, s.ref)[1]
  if not branch then
    s.base_ref, s.base_name, s.stack = nil, nil, false
    s.commits, s.unpushed = {}, {}
    return true
  end
  s.base_ref, s.base_name = branch.base_ref, branch.base_name
  local commits = parse_log(run_all({ log_cmd(s.toplevel, range_of(s)) })[1])
  if not commits then
    return false, "git log failed for " .. range_of(s)
  end
  s.commits = commits
  s.unpushed = {}
  -- auto-push (~/.config/git/auto-push) pushes feature branches to remote.pushDefault,
  -- else origin. Whatever that remote's copy of the branch doesn't have is local only.
  local remote = vim.trim(git(s.toplevel, { "config", "remote.pushDefault" }) or "")
  remote = remote ~= "" and remote or "origin"
  local pushed = "refs/remotes/" .. remote .. "/" .. s.name
  local args = { "rev-list", range_of(s) }
  if git(s.toplevel, { "rev-parse", "--verify", "--quiet", pushed }) then
    args[#args + 1] = "^" .. pushed
  end
  for hash in (git(s.toplevel, args) or ""):gmatch("%x+") do
    s.unpushed[hash] = true
  end
  return true
end

---Keeps a commit in the panel unless hiding is on and all its files are marked.
---@param s BranchReview
local function panel_filter(s)
  if not s.hide then
    return nil
  end
  count_reviewed(s.toplevel, s.commits)
  local reviewed = {}
  for _, c in ipairs(s.commits) do
    reviewed[c.hash] = #c.keys > 0 and c.done == #c.keys
  end
  return function(entry)
    return not reviewed[entry.commit.hash]
  end
end

---Reloads the panel showing `s` in place, after load() has updated it.
---@param s BranchReview
---@param msg? string  notified when the reload finishes
local function reload(s, msg)
  local view = require("diffview.lib").get_current_view()
  local panel = view and view.panel
  if not (panel and panel.log_options) or panel.updating or panel.bufid ~= s.buf then
    return
  end
  s.busy = true
  panel_ui.reload_in_place(view, range_of(s), function(err)
    s.busy = false
    if err then
      vim.notify("Branch review: " .. err, vim.log.levels.ERROR)
      return
    end
    update_winbar(s)
    if msg then
      vim.notify(msg, vim.log.levels.INFO)
    end
    sync_github(s)
  end, {
    title = function()
      return winbar(s)
    end,
    filter = panel_filter(s),
    extra = working_tree.prepend,
  })
end

---@param s BranchReview
local function summary(s)
  local _, base_name = base_of(s)
  local n = #s.commits
  if n == 0 then
    return ("%s: no commits since %s, only uncommitted changes"):format(s.name, base_name)
  end
  return ("%s: %d commit%s since %s"):format(s.name, n, n == 1 and "" or "s", base_name)
end

local open_panel

---@param s BranchReview
local function panel_keys(s)
  return {
    r = {
      function()
        if s.busy then
          return
        end
        require("config.review_notes").refresh()
        local before = vim.tbl_map(function(c)
          return c.hash
        end, s.commits)
        local base_before = s.base_ref
        local ok, err = load(s)
        if not ok then
          vim.notify(err, vim.log.levels.WARN)
          return
        end
        local after = vim.tbl_map(function(c)
          return c.hash
        end, s.commits)
        -- Reload either way: the uncommitted-changes row and the pushed state can
        -- change without any new commits.
        if vim.deep_equal(before, after) and base_before == s.base_ref then
          reload(s, "No new commits — " .. summary(s))
        else
          reload(s, "Updated — " .. summary(s))
        end
      end,
      "Refresh branch review",
    },
    S = {
      function()
        if s.busy then
          return
        end
        if not s.base_ref then
          vim.notify(s.name .. " isn't stacked on another branch; already showing everything since " .. s.trunk)
          return
        end
        s.stack = not s.stack
        local ok, err = load(s)
        if not ok then
          vim.notify(err, vim.log.levels.WARN)
          return
        end
        reload(s, summary(s))
      end,
      "Toggle own commits / whole stack",
    },
    H = {
      function()
        if s.busy then
          return
        end
        s.hide = not s.hide
        reload(s, s.hide and "Hiding fully reviewed commits" or "Showing all commits")
      end,
      "Hide / show reviewed commits",
    },
    B = {
      function()
        if s.busy then
          return
        end
        M.pick(s.toplevel, function(picked)
          s.ref, s.name, s.stack = picked.ref, picked.name, false
          local ok, err = load(s)
          if not ok then
            vim.notify(err, vim.log.levels.WARN)
            return
          end
          reload(s, summary(s))
        end)
      end,
      "Review another branch",
    },
    D = {
      function()
        local base = base_of(s)
        require("diffview").open({ "-C" .. s.toplevel, base .. "..." .. s.ref })
      end,
      "Whole branch as one diff",
    },
  }
end

---Marks the commits in a review panel that aren't pushed yet. Runs after every
---redraw of a file history panel (installed once, by open_panel).
local function decorate_unpushed(panel)
  local buf = panel.bufid
  local s = buf and reviews[buf]
  if not (s and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, NS_UNPUSHED, 0, -1)
  local entries = panel.components and panel.components.log and panel.components.log.entries
  for _, struct in ipairs(entries or {}) do
    local entry = struct.comp.context
    local hash = entry and entry.commit and entry.commit.hash
    local row = struct.commit and struct.commit.comp.lstart
    if hash and row and row >= 0 and s.unpushed[hash] then
      vim.api.nvim_buf_set_extmark(buf, NS_UNPUSHED, row, 0, {
        virt_text = { { UNPUSHED_ICON, "DiagnosticWarn" } },
        virt_text_pos = "eol",
        hl_mode = "combine",
        priority = 80,
      })
    end
  end
end

local decorator_installed = false
local function install_decorator()
  if decorator_installed then
    return
  end
  local ok, mod = pcall(require, "diffview.scene.views.file_history.file_history_panel")
  if not ok then
    return
  end
  decorator_installed = true
  local redraw = mod.FileHistoryPanel.redraw
  mod.FileHistoryPanel.redraw = function(self, ...)
    redraw(self, ...)
    pcall(decorate_unpushed, self)
  end
end

---Adds the uncommitted-changes row once diffview has finished its first load of
---the panel (it streams git log in the background after opening). With no commits
---in the panel, nothing is showing yet, so the row's first file opens too.
local function add_working_tree_row(view)
  local tries = 0
  local timer = vim.uv.new_timer()
  timer:start(100, 100, vim.schedule_wrap(function()
    -- Ticks already queued when the timer stopped still run; skip them.
    if timer:is_closing() then
      return
    end
    tries = tries + 1
    local panel = view and view.panel
    if not panel or view.closing:check() or tries > 300 then
      timer:stop()
      timer:close()
      return
    end
    -- view.ready is set once diffview has started its first load.
    if not view.ready or panel.updating then
      return
    end
    timer:stop()
    timer:close()
    local had_commits = #(panel.entries or {}) > 0
    local ok, wt = pcall(working_tree.inject, view)
    -- With no commits there was no file for diffview to open, so the diff windows
    -- are empty: open the row's first file.
    if ok and wt and not had_commits and wt.files[1] then
      view:set_file(wt.files[1])
    end
  end))
end

---@param s BranchReview
open_panel = function(s)
  install_decorator()
  local args = { "-C" .. s.toplevel, "--range=" .. range_of(s) }
  if #s.commits == 0 then
    -- diffview test-runs git log first and refuses to open a file history with no
    -- commits in it. This one's only row is the uncommitted changes, added after.
    local GitAdapter = require("diffview.vcs.adapters.git").GitAdapter
    local dry_run = GitAdapter.file_history_dry_run
    GitAdapter.file_history_dry_run = function()
      return true, ""
    end
    local ok, err = pcall(require("diffview").file_history, nil, args)
    GitAdapter.file_history_dry_run = dry_run
    if not ok then
      error(err)
    end
  else
    require("diffview").file_history(nil, args)
  end
  add_working_tree_row(require("diffview.lib").get_current_view())
  panel_ui.label(
    function()
      return winbar(s)
    end,
    panel_keys(s),
    function(buf, win)
      s.buf, s.win = buf, win
      reviews[buf] = s
      vim.api.nvim_create_autocmd("BufWipeout", {
        buffer = buf,
        once = true,
        callback = function()
          reviews[buf] = nil
        end,
      })
    end
  )
  vim.notify(summary(s), vim.log.levels.INFO)
  sync_github(s)
end

review_marks.on_change(function()
  for buf, s in pairs(reviews) do
    if vim.api.nvim_buf_is_valid(buf) then
      update_winbar(s)
      github_viewed.after_mark(s, function()
        after_sync(s)
      end)
    else
      reviews[buf] = nil
    end
  end
end)

---Picker line: current-branch dot, name, base, commit count, progress, age.
local function format_item(item)
  local a = Snacks.picker.util.align
  local ret = {}
  ret[#ret + 1] = { item.current and "● " or "  ", "SnacksPickerGitBranchCurrent" }
  ret[#ret + 1] = { a(item.name, 32, { truncate = true }), "SnacksPickerGitBranch" }
  ret[#ret + 1] = { " " }
  ret[#ret + 1] = { a("← " .. item.base_name, 28, { truncate = true }), "Comment" }
  ret[#ret + 1] = { " " }
  ret[#ret + 1] = { a(("%d commit%s"):format(item.count, item.count == 1 and "" or "s"), 12), "Number" }
  ret[#ret + 1] = { " " }
  if item.total then
    local all = item.total > 0 and item.done == item.total
    ret[#ret + 1] = {
      a(all and "✓ reviewed" or ("%d/%d files"):format(item.done, item.total), 14),
      all and "DiagnosticOk" or (item.done > 0 and "DiagnosticWarn" or "Comment"),
    }
  else
    ret[#ret + 1] = { a("–", 14), "Comment" }
  end
  ret[#ret + 1] = { " " }
  ret[#ret + 1] = { item.age, "Comment" }
  return ret
end

---Preview: the branch's commits with per-commit progress, newest first.
---@param commits ReviewCommit[]
local function preview_of(b, commits)
  local lines = {
    ("%s  ←  %s"):format(b.name, b.base_name),
    b.base_ref and ("stacked on %s · %d commits since %s"):format(b.base_name, b.since_trunk, b.trunk_name)
      or ("%d commits since %s"):format(b.since_trunk, b.trunk_name),
    "",
  }
  local extmarks = {
    { row = 1, col = 0, end_col = #b.name, hl_group = "Title" },
    { row = 2, col = 0, end_col = #lines[2], hl_group = "Comment" },
  }
  for _, c in ipairs(commits) do
    local all = #c.keys > 0 and c.done == #c.keys
    local mark = all and "✓" or (c.done > 0 and ("%d/%d"):format(c.done, #c.keys) or "○")
    local line = ("%-6s %s  %s  · %s"):format(mark, c.short, c.subject, c.age)
    lines[#lines + 1] = line
    local row = #lines
    extmarks[#extmarks + 1] = {
      row = row,
      col = 0,
      end_col = #mark,
      hl_group = all and "DiagnosticOk" or (c.done > 0 and "DiagnosticWarn" or "Comment"),
    }
    local hash_col = #("%-6s "):format(mark)
    extmarks[#extmarks + 1] = { row = row, col = hash_col, end_col = hash_col + #c.short, hl_group = "Number" }
    local age_col = #line - #c.age
    extmarks[#extmarks + 1] = { row = row, col = age_col, end_col = #line, hl_group = "Comment" }
  end
  return { text = table.concat(lines, "\n"), extmarks = extmarks, loc = false }
end

---Opens the review for the branch checked out in `dir` (<leader>gU). A branch with no
---commits of its own yet (the trunk itself) gets the same panel with only the
---uncommitted-changes row. A detached HEAD opens the picker.
---@param dir string
function M.open_current(dir)
  local toplevel = git(dir, { "rev-parse", "--show-toplevel" })
  if not toplevel then
    vim.notify("Not a git repo: " .. dir, vim.log.levels.ERROR)
    return
  end
  toplevel = vim.trim(toplevel)
  local trunk = find_trunk(toplevel)
  if not trunk then
    vim.notify("No trunk branch (" .. table.concat(TRUNKS, ", ") .. ") in " .. toplevel, vim.log.levels.ERROR)
    return
  end
  local ref = git(toplevel, { "symbolic-ref", "--quiet", "HEAD" })
  if not ref then
    vim.notify("Detached HEAD: pick a branch to review", vim.log.levels.INFO)
    M.pick(dir)
    return
  end
  ref = vim.trim(ref)

  ---@type BranchReview
  local s = {
    toplevel = toplevel,
    trunk = trunk,
    ref = ref,
    name = (ref:gsub("^refs/heads/", "")),
    stack = false,
    hide = false,
    commits = {},
    unpushed = {},
  }
  load(s)
  if #s.commits == 0 and #working_tree.changes(toplevel) == 0 then
    vim.notify(("Nothing to review: %s has no commits since %s and no uncommitted changes"):format(s.name, trunk))
    return
  end
  open_panel(s)
end

---Lists branches to review and opens the chosen one. `on_choose`, when given,
---receives the branch instead (the panel's `B` uses it to switch in place).
---@param dir string
---@param on_choose? fun(branch: { ref: string, name: string })
function M.pick(dir, on_choose)
  local toplevel = git(dir, { "rev-parse", "--show-toplevel" })
  if not toplevel then
    vim.notify("Not a git repo: " .. dir, vim.log.levels.ERROR)
    return
  end
  toplevel = vim.trim(toplevel)

  local trunk = find_trunk(toplevel)
  if not trunk then
    vim.notify("No trunk branch (" .. table.concat(TRUNKS, ", ") .. ") in " .. toplevel, vim.log.levels.ERROR)
    return
  end

  local branches = list_branches(toplevel, trunk)
  if #branches == 0 then
    vim.notify("Every local branch is merged into " .. trunk, vim.log.levels.INFO)
    return
  end

  -- Each branch's own commits (since its base), for the counts and the preview.
  local cmds = {}
  for i, b in ipairs(branches) do
    if b.own <= PICKER_COUNT_LIMIT then
      cmds[i] = log_cmd(toplevel, (b.base_ref or trunk) .. ".." .. b.ref)
    end
  end
  local logs = run_all(cmds)

  local items = {}
  for i, b in ipairs(branches) do
    b.base_name = b.base_name or trunk
    b.trunk_name = trunk
    local item = {
      text = b.name,
      ref = b.ref,
      name = b.name,
      base_name = b.base_name,
      current = b.current,
      count = b.own,
      age = b.age,
    }
    if logs[i] then
      local commits = parse_log(logs[i]) or {}
      item.done, item.total = count_reviewed(toplevel, commits)
      item.preview = preview_of(b, commits)
    else
      item.preview = {
        text = ("%s  ←  %s\n\n%d commits: too many to count here. Open it to review."):format(
          b.name,
          b.base_name,
          b.own
        ),
        loc = false,
      }
    end
    items[#items + 1] = item
  end

  Snacks.picker({
    title = ("Branch Review: %d most recent (vs %s)"):format(#branches, trunk),
    items = items,
    format = format_item,
    preview = "preview",
    -- Keep list_branches' order: current branch first, then most recently committed.
    sort = { fields = { "score:desc", "idx" } },
    confirm = function(picker, item)
      picker:close()
      if not item then
        return
      end
      if on_choose then
        on_choose(item)
        return
      end
      ---@type BranchReview
      local s = {
        toplevel = toplevel,
        trunk = trunk,
        ref = item.ref,
        name = item.name,
        stack = false,
        hide = false,
        commits = {},
        unpushed = {},
      }
      local ok, err = load(s)
      if not ok then
        vim.notify(err, vim.log.levels.WARN)
        return
      end
      open_panel(s)
    end,
  })
end

return M
