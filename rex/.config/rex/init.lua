-- Rex config. Keys follow ~/.tmux.conf (prefix ctrl+a) so the same fingers work in
-- both; when a tmux binding changes, change it here too. tmux windows are Rex tabs,
-- tmux panes are Rex panes (blocks).

local P = "ctrl+a>"

-- ctrl+a twice sends ctrl+a to the program (tmux: bind C-a send-prefix)
rex.bind(P .. "ctrl+a", "pane.send_key", { key = "ctrl+a" })

-- --- Actions ---------------------------------------------------------------------

-- Show a session by label, optionally on a tab by label. R W A V below use it, like
-- tmux's switch-client -t home and switch-client -t home:garden.
rex.action{
  name = "goto_session",
  title = "Go to Session by Name",
  description = "Show the session with this label, and the named tab when one is given.",
  args = {
    type = "object",
    properties = { label = { type = "string" }, tab = { type = "string" } },
    required = { "label" },
  },
  run = function(ctx, args)
    for _, s in ipairs(rex.call("session.list").sessions) do
      if s.label == args.label then
        local select = { session_id = s.session_id }
        if args.tab then
          local att = rex.call("session.attach", { session_id = s.session_id })
          for _, w in ipairs(att and att.view and att.view.windows or {}) do
            if w.label == args.tab then select.window_id = w.window_id end
          end
        end
        rex.client.queue("session.select", select)
        return
      end
    end
    error("no session named " .. args.label .. " (rex-start creates it)")
  end,
}

-- --- Floating layers that follow you ------------------------------------------------
-- Rex floating layers belong to one tab. The server panes stay running in a minimized
-- floating layer, and ctrl+a f brings that layer to whichever tab you're on (the
-- programs keep running through the move).

local function leaves(node, out)
  out = out or {}
  if node.block_id then out[#out + 1] = node.block_id end
  if node.split then leaves(node.split.before, out); leaves(node.split.after, out) end
  return out
end

-- Finds the floating layer holding a pane whose label passes match(label), and the
-- tab you're on (the one with ctx.block_id). Returns view info for both, the view,
-- and `tiled`: matching panes that sit in a tab's layout instead of floating.
local function find_layer(ctx, match)
  local sid = ctx.session_id
  local view = rex.call("session.attach", { session_id = sid }).view
  local labels = {}
  for _, b in ipairs(rex.call("session.list_blocks", { session_id = sid }).blocks or {}) do
    labels[b.block_id] = b.label or ""
  end
  local found = {}
  for _, w in ipairs(view.windows or {}) do
    for _, layer in ipairs(w.layers or {}) do
      for _, id in ipairs(leaves(layer.layout)) do
        if id == ctx.block_id then found.cur_win = w end
        if layer.kind == "floating" and match(labels[id] or "") then
          found.layer, found.win, found.block = layer, w, found.block or id
        elseif layer.kind == "tiled" and match(labels[id] or "") then
          found.tiled = found.tiled or {}
          found.tiled[#found.tiled + 1] = id
        end
      end
    end
  end
  found.cur_win = found.cur_win or found.win
  found.view = view
  return found
end

-- Moves a floating layer's panes to another tab: the first pane goes beside the tab's
-- tiled pane and floats with the same bounds, then the splits are rebuilt around it.
-- Returns the new layer's id.
local function move_layer(sid, layer, win)
  local anchor
  for _, l in ipairs(win.layers or {}) do
    if l.kind == "tiled" then anchor = leaves(l.layout)[1] end
  end
  local first = leaves(layer.layout)[1]
  rex.call("session.move_block", { session_id = sid, block_id = first, anchor_block_id = anchor })
  rex.call("session.float_block", { session_id = sid, block_id = first, bounds = layer.bounds })
  local function rebuild(node)
    if not node.split then return end
    rebuild(node.split.before)
    rex.call("session.move_block", {
      session_id = sid, block_id = leaves(node.split.after)[1],
      anchor_block_id = leaves(node.split.before)[1],
      direction = node.split.direction, ratio = node.split.ratio,
    })
    rebuild(node.split.after)
  end
  rebuild(layer.layout)
  for _, w in ipairs(rex.call("session.view", { session_id = sid }).windows or {}) do
    for _, l in ipairs(w.layers or {}) do
      if l.kind == "floating" then
        for _, id in ipairs(leaves(l.layout)) do
          if id == first then return l.layer_id end
        end
      end
    end
  end
end

local function show_layer(sid, layer_id)
  rex.call("session.set_layer_state", { session_id = sid, layer_id = layer_id, state = "normal", focus = true })
end

-- The floating layer (in session.view) that holds block_id
local function layer_of(sid, block_id)
  for _, w in ipairs(rex.call("session.view", { session_id = sid }).windows or {}) do
    for _, l in ipairs(w.layers or {}) do
      if l.kind == "floating" then
        for _, id in ipairs(leaves(l.layout)) do
          if id == block_id then return l end
        end
      end
    end
  end
end

-- Floats panes that ended up tiled again, stacked in one layer over `win`, and returns
-- that layer's id. Rex turns a tab's floating panes into ordinary tiled ones when the
-- tab's last tiled pane closes (nvim quitting on the tab the servers sat on).
local DEFAULT_BOUNDS = { 0.5, 0.45, 0.49, 0.53 } -- bottom right, as rex-start makes it
local function refloat(sid, ids, win)
  local first = ids[1]
  local in_win = false
  for _, l in ipairs(win.layers or {}) do
    for _, id in ipairs(leaves(l.layout)) do
      if id == first then in_win = true end
    end
  end
  if not in_win then
    local anchor
    for _, l in ipairs(win.layers or {}) do
      if l.kind == "tiled" then anchor = leaves(l.layout)[1] end
    end
    rex.call("session.move_block", { session_id = sid, block_id = first, anchor_block_id = anchor })
  end
  rex.call("session.float_block", { session_id = sid, block_id = first, bounds = DEFAULT_BOUNDS })
  for i = 2, #ids do
    rex.call("session.move_block", {
      session_id = sid, block_id = ids[i], anchor_block_id = ids[i - 1],
      direction = "vertical", ratio = 0.78,
    })
  end
  local l = layer_of(sid, first)
  return l and l.layer_id
end

-- Server toggle: each project session keeps its dev servers (expo, ngrok, ...) in one
-- floating layer whose panes are labeled "server: NAME". On the layer's own tab the
-- key minimizes or restores it; on another tab it moves the panes over and shows them.
-- Hiding also sends the layer back to the session's first tab (the claude tab), so it
-- only sits on another tab while it's showing: if nvim quits on a tab the servers
-- were left on, Rex would turn them into tiled panes. If that happened anyway, the
-- key floats them again.
local SERVER_PREFIX = "server:"

rex.action{
  name = "servers_toggle",
  title = "Toggle Servers",
  description = "Show this session's floating server panes over the current tab, or hide them.",
  run = function(ctx)
    local sid = ctx.session_id
    local s = find_layer(ctx, function(label) return label:sub(1, #SERVER_PREFIX) == SERVER_PREFIX end)
    if not s.layer and s.tiled and s.cur_win then
      local id = refloat(sid, s.tiled, s.cur_win)
      if id then show_layer(sid, id) end
      return
    end
    if not s.layer then error("No server panes in this session (labels starting with \"" .. SERVER_PREFIX .. "\")") end
    if s.win.window_id ~= s.cur_win.window_id then
      show_layer(sid, move_layer(sid, s.layer, s.cur_win))
    elseif s.layer.state == "minimized" then
      show_layer(sid, s.layer.layer_id)
    else
      local home = s.view.windows[1]
      local anchor
      for _, l in ipairs(home and home.layers or {}) do
        if l.kind == "tiled" then anchor = leaves(l.layout)[1] end
      end
      if not anchor or home.window_id == s.win.window_id then
        rex.call("session.set_layer_state", { session_id = sid, layer_id = s.layer.layer_id, state = "minimized" })
        return
      end
      -- Focus a pane of this tab first: moving the focused pane would make the
      -- home tab active and take you there.
      for _, l in ipairs(s.win.layers or {}) do
        if l.kind == "tiled" and leaves(l.layout)[1] then
          rex.call("session.focus_block", { session_id = sid, block_id = leaves(l.layout)[1] })
        end
      end
      local moved = move_layer(sid, s.layer, home)
      if moved then
        rex.call("session.set_layer_state", { session_id = sid, layer_id = moved, state = "minimized" })
      end
    end
  end,
}

-- Close Tab, keeping the floats: before closing a tab, move its server layers to the tab before it (or after it, for the first tab) and minimize
-- them. Without this, closing the tab they happen to sit on kills them or turns them
-- into tiled panes that servers_toggle can't find. Closes the tab by ID rather than
-- via client.tab.close, because moving a focused pane makes its new tab active.
local function keeps_floating(label)
  return label:sub(1, #SERVER_PREFIX) == SERVER_PREFIX
end

rex.action{
  name = "tab_close_keep_floats",
  title = "Close Tab (Keep Floating Panes)",
  description = "Close the current tab after moving its server panes to a neighbouring tab.",
  run = function(ctx)
    local sid = ctx.session_id
    if not ctx.block_id then error("No focused pane, so the current tab is unknown") end
    local view = rex.call("session.attach", { session_id = sid }).view
    local labels = {}
    for _, b in ipairs(rex.call("session.list_blocks", { session_id = sid }).blocks or {}) do
      labels[b.block_id] = b.label or ""
    end

    local windows = view.windows or {}
    local cur, idx
    for i, w in ipairs(windows) do
      for _, layer in ipairs(w.layers or {}) do
        for _, id in ipairs(leaves(layer.layout)) do
          if id == ctx.block_id then cur, idx = w, i end
        end
      end
    end
    if not cur then error("Couldn't find the tab holding the focused pane") end

    local target = windows[idx - 1] or windows[idx + 1]
    if target then
      for _, layer in ipairs(cur.layers or {}) do
        if layer.kind == "floating" then
          local keep = false
          for _, id in ipairs(leaves(layer.layout)) do
            if keeps_floating(labels[id] or "") then keep = true end
          end
          if keep then
            local moved = move_layer(sid, layer, target)
            if moved then
              rex.call("session.set_layer_state", { session_id = sid, layer_id = moved, state = "minimized" })
            end
          end
        end
      end
    end

    local _, err = rex.call("session.close_window", { session_id = sid, window_id = cur.window_id })
    if err ~= nil then error(err, 0) end
  end,
}

-- Agent jump (tmux: prefix + N, tmux-agent-notify jump): go to the oldest pane whose
-- agent finished or is waiting for you. Claude Code reports its state to Rex itself
-- (Program Status: working, idle, blocked, error, done). Rex doesn't tell the server
-- which pane you're looking at, so "seen" is tracked here: a report counts as seen
-- once this jump has taken you to it, or when you press the key from that pane. A
-- new report (the agent ran again) makes the pane count again.
local AGENT_SEEN = os.getenv("HOME") .. "/.local/state/rex-agent-seen.json"
local URGENCY = { blocked = 3, error = 2, done = 1, idle = 1 }

rex.action{
  name = "agent_jump",
  title = "Go to Waiting Agent",
  description = "Show the oldest pane whose agent finished or needs input, as tmux's prefix + N does.",
  run = function(ctx)
    local seen = {}
    local f = io.open(AGENT_SEEN)
    if f then
      local ok, t = pcall(rex.json.decode, f:read("*a"))
      f:close()
      if ok and type(t) == "table" then seen = t end
    end

    local T = "com.superlogical.terminal"
    local candidates, alive = {}, {}
    for _, s in ipairs(rex.call("session.list").sessions) do
      local att = rex.call("session.attach", { session_id = s.session_id })
      for _, w in ipairs(att and att.view and att.view.windows or {}) do
        local function walk(node)
          if not node then return end
          if node.block_id then
            local st = rex.block.call(T, "program_status", { session_id = s.session_id, block_id = node.block_id })
            local records = st and st.records or {}
            local busy, best, stamp = false, 0, ""
            for _, r in ipairs(records) do
              if r.state == "working" then busy = true end
              best = math.max(best, URGENCY[r.state] or 0)
              if r.updated_at > stamp then stamp = r.updated_at end
            end
            if #records > 0 then alive[node.block_id] = stamp end
            if not busy and best > 0 then
              candidates[#candidates + 1] = { sid = s.session_id, wid = w.window_id, bid = node.block_id, stamp = stamp }
            end
          end
          if node.split then walk(node.split.before); walk(node.split.after) end
        end
        for _, layer in ipairs(w.layers or {}) do walk(layer.layout) end
      end
    end

    -- The pane you pressed the key in counts as seen
    if ctx.block_id and alive[ctx.block_id] then seen[ctx.block_id] = alive[ctx.block_id] end

    local target
    for _, c in ipairs(candidates) do
      if c.bid ~= ctx.block_id and seen[c.bid] ~= c.stamp and (not target or c.stamp < target.stamp) then
        target = c
      end
    end

    -- Keep only panes that still exist
    local keep = {}
    for bid, stamp in pairs(seen) do if alive[bid] then keep[bid] = stamp end end
    if target then keep[target.bid] = target.stamp end
    f = io.open(AGENT_SEEN, "w")
    if f then f:write(rex.json.encode(keep)); f:close() end

    if not target then error("No agent notifications") end
    rex.call("session.focus_block", { session_id = target.sid, block_id = target.bid })
    rex.client.queue("session.select", { session_id = target.sid, window_id = target.wid })
  end,
}

-- --- Sessions (tmux: switch-client, choose-tree) -----------------------------------
rex.bind(P .. "shift+n", "agent_jump")
-- ctrl+a j / ctrl+a w / cmd+k: rexkit's Go to, falling back to Rex's own picker
-- (bound in the rexkit section at the end). The custom fzf menu, rex-session-menu,
-- was retired 2026-11-21; it's in git history if it's ever wanted back.
rex.bind(P .. "s", "session.switch")              -- tmux: choose-tree -Zs (Rex's own picker)
rex.bind(P .. "shift+r", "goto_session", { label = "home" })
rex.bind(P .. "shift+w", "goto_session", { label = "snipe-it" })      -- web
rex.bind(P .. "shift+a", "goto_session", { label = "snipe-mobile" })  -- app
rex.bind(P .. "shift+v", "goto_session", { label = "home", tab = "garden" })  -- showcase
rex.bind(P .. "shift+9", "session.previous")      -- (
rex.bind(P .. "shift+0", "session.next")          -- )
rex.bind(P .. "shift+4", "session.rename")        -- $
-- Rex build 2116 (2026-11-24) replaced the scoped "recent" toggles (session.recent,
-- client.tab.recent.in_session, pane.focus_recent.in_tab) with one history of the panes
-- you've been in, across tabs and sessions. Back again goes further back, not back to
-- where you started; forward returns.
rex.bind(P .. "tab", "client.navigate.back")      -- tmux: switch-client -l (bound to Tab)
rex.bind(P .. "shift+l", "client.navigate.back")  -- tmux default L, same thing
rex.bind(P .. "shift+tab", "client.navigate.forward")

-- --- Tabs (tmux windows) -------------------------------------------------------------
-- tmux numbers windows from 0, Rex tabs from 1: ctrl+a 0 is the first tab, as in tmux
for n = 0, 9 do
  rex.bind(P .. n, "client.tab.goto", { index = n + 1 })
end
rex.bind(P .. "n", "client.tab.next")
rex.bind(P .. "p", "client.tab.previous")
rex.bind(P .. "c", "client.tab.new")
rex.bind(P .. ",", "client.tab.rename")
rex.bind(P .. "shift+7", "tab_close_keep_floats") -- & (moves floating panes off first)
rex.bind(P .. "l", "client.navigate.back")        -- tmux: last-window
rex.bind("alt+cmd+right", "client.tab.next")      -- from Ghostty
rex.bind("alt+cmd+left", "client.tab.previous")
rex.bind("shift+cmd+left", "client.tab.move", { direction = "backward" })  -- from iTerm2
rex.bind("shift+cmd+right", "client.tab.move", { direction = "forward" })

-- --- Panes -----------------------------------------------------------------------------
rex.bind(P .. "shift+5", "pane.split.right")      -- %
rex.bind(P .. "shift+'", "pane.split.down")       -- "
for _, d in ipairs({ "left", "right", "up", "down" }) do
  rex.bind(P .. d, "pane.focus", { direction = d })
end
-- Home row: ctrl+a then ctrl+h/j/k/l (same in .tmux.conf)
rex.bind(P .. "ctrl+h", "pane.focus", { direction = "left" })
rex.bind(P .. "ctrl+j", "pane.focus", { direction = "down" })
rex.bind(P .. "ctrl+k", "pane.focus", { direction = "up" })
rex.bind(P .. "ctrl+l", "pane.focus", { direction = "right" })
rex.bind(P .. "o", "pane.focus_next")
rex.bind(P .. ";", "client.navigate.back")        -- tmux: last-pane
rex.bind(P .. "z", "pane.zoom")
rex.bind(P .. "x", "pane.close")
rex.bind(P .. "shift+1", "pane.move_to_new_tab")  -- ! (break-pane)
-- tmux resizes by cells (C-arrow 1, M-arrow 5); Rex by percent of the split
for _, d in ipairs({ "left", "right", "up", "down" }) do
  rex.bind(P .. "ctrl+" .. d, "pane.resize", { direction = d, amount = 2 })
  rex.bind(P .. "alt+" .. d, "pane.resize", { direction = d, amount = 5 })
end

-- --- Other -----------------------------------------------------------------------------
rex.bind(P .. "f", "servers_toggle")             -- this session's floating servers
rex.bind(P .. "shift+;", "client.palette.toggle") -- : (tmux command prompt)
rex.bind(P .. "[", "pane.copy_mode.enter")       -- tmux: copy-mode
rex.bind(P .. "pageup", "client.scroll.page_up")  -- tmux: copy-mode -u

-- --- Program resume (session restore) -------------------------------------------------
-- After a server restart Rex restores every session, tab and pane, and starts a shell
-- in each pane's last directory. Claude comes back on its own (built-in rule). These
-- detect rules bring back the rest of what rex-start sets up, so a restart doesn't need
-- rex-start --fresh. Rex matches the pane's foreground command word for word (npm shows
-- up as its process title, "npm run dev:server"), and `run` is what it starts instead.
-- Check with: rex config check, and rex block call -b BLOCK program_resume_records.
-- Needs a server newer than 0.1.0-preview.25 (build 2181): that one doesn't know
-- `detect` or `run`, warns, and ignores these rules.
local function resume(name, rule)
  rule.detect = true
  rex.set("resume.trust." .. name, rule)
end

-- nvim tabs: nvim-project's nvim (-c restores the persistence.nvim session), or a
-- plain nvim, comes back as nvim-project so the project session loads again
resume("nvim-project", { command = { "nvim" }, flags = { ["-c"] = { "drop", values = 1 } },
  run = { "/Users/spencer/.local/bin/nvim-project" }, dir = "~/dev" })

-- dev servers (the "server: NAME" floating panes)
for _, script in ipairs({ "dev:server", "dev:vite" }) do
  resume("npm-" .. script:gsub(":", "-"), { command = { "npm run " .. script },
    run = { "npm", "run", script }, dir = "~/dev" })
end
-- npx runs as "npm exec", and resume drops env assignments, so `env` sets it again
resume("expo", { command = { "npm exec expo start" },
  run = { "env", "EXPO_UNSTABLE_MCP_SERVER=1", "npx", "expo", "start" }, dir = "~/dev/snipe-it-mobile" })
resume("ngrok-snipe-it", { command = { "ngrok", "start", "snipe-it" } })
-- ~/.local/bin/tailscale execs the app's binary
resume("tailscale-serve", { command = { "/Applications/Tailscale.app/Contents/MacOS/Tailscale", "serve", "8081" },
  run = { "/Users/spencer/.local/bin/tailscale", "serve", "8081" } })

-- home: devnull, and the garden showcase
resume("devnull", { command = { "devnull" } })
resume("btop", { command = { "btop" } })
resume("cbonsai", { command = { "cbonsai" },
  flags = { ["-l"] = "drop", ["-i"] = "drop", ["-w"] = { "drop", values = 1 }, ["-M"] = { "drop", values = 1 } },
  run = { "cbonsai", "-l", "-i", "-w", "6", "-M", "4" } })
resume("tty-clock", { command = { "tty-clock" },
  flags = { ["-c"] = "drop", ["-s"] = "drop", ["-b"] = "drop", ["-n"] = "drop", ["-C"] = { "drop", values = 1 } },
  run = { "tty-clock", "-c", "-s", "-b", "-C", "4", "-n" } })
-- kanagawa-wave is a Python script, so the foreground program is Homebrew's Python
resume("kanagawa-wave", { command = { "Python", "/Users/spencer/.local/bin/kanagawa-wave" },
  flags = { ["--fps"] = { "drop", values = 1 } },
  run = { "/Users/spencer/.local/bin/kanagawa-wave", "--fps", "12" } })

-- --- rexkit tools (trial) ----------------------------------------------------------------
-- rexkit (~/dev/rexkit, floating Go to / Files / Search / Hints / Scrollback) loads on a
-- Mac while ~/.config/rexkit/trial-on exists there (rexkit-trial on|off).
--
-- Rex for Mac runs every key from its own Mac's config, even in a session that lives on
-- another Mac, so the keys go through the `rexkit` action: in a session on another server
-- it asks that server to open its tool on this screen (as this client); in a local
-- session it opens this Mac's tool. Without rexkit, ctrl+a j falls back to Rex's own
-- picker. Rex for iOS runs keys from the config of the server that owns the session.
local home = os.getenv("HOME")
local rexkit_loaded = false
local rexkit_flag = io.open(home .. "/.config/rexkit/trial-on")
if rexkit_flag then
  rexkit_flag:close()
  rexkit_loaded = pcall(dofile, home .. "/.config/rexkit/trial.lua")
end

rex.action{
  name = "rexkit",
  title = "rexkit Tool",
  description = "Open a rexkit tool on the server that owns this session; Go to falls back to Rex's own picker.",
  args = { tool = "string" },
  run = function(ctx, args)
    local action = "rexkit_" .. args.tool
    if ctx.server then
      local ok, result, err = pcall(function()
        return rex.server(ctx.server).call("client.action",
          { action = action, session_id = ctx.session_id, block_id = ctx.block_id, origin = "key" })
      end)
      -- rexkit then switches this client's key mode, which only this Mac's server can do,
      -- so that part fails ("rexkit_goto ran, but ..."); the tool is open all the same
      if ok and (result or tostring(err):find("ran, but", 1, true)) then return result end
    elseif rexkit_loaded then
      return rex.invoke(action)
    end
    if args.tool == "goto" then
      rex.client.queue("session.switch")
      return
    end
    error("rexkit isn't running for this session's Mac (rexkit-trial on)")
  end,
}

rex.bind(P .. "j", "rexkit", { tool = "goto" })
rex.bind(P .. "w", "rexkit", { tool = "goto" })       -- tmux: choose-tree -Zw
rex.bind("cmd+k", "rexkit", { tool = "goto" })
rex.bind(P .. "e", "rexkit", { tool = "files" })
rex.bind(P .. "/", "rexkit", { tool = "search" })     -- the text of every pane
rex.bind(P .. "shift+f", "rexkit", { tool = "hints" }) -- label URLs/paths/SHAs to copy or open
rex.bind(P .. "shift+s", "rexkit", { tool = "scrollback" })
rex.bind(P .. "shift+/", "rexkit", { tool = "keys" }) -- ?
