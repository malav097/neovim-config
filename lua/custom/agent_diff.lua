-- Agent diff: shows the git diff of the repo an agent (or you) is working on in
-- the banner window on the left, and refreshes it while it is visible.
--
-- The repos come from the first of these that gives a git repo:
--   1. the agent state file of the tmux session, written by the claude hook
--      ~/.claude/hooks/agent-repo.sh (one path per line, newest first). Every
--      repo of that list with changes gets its own section, up to max_repos.
--   2. the cwd passed by the show-diff skill
--   3. the current path of the tmux pane of the workspace terminal
--   4. the cwd of nvim
--
-- Modes: "work" diffs the working tree against HEAD, "pr" diffs it against the
-- merge base with the default branch, which is what the PR would show.
--
-- Agents reach this nvim through a fixed socket:
--   nvim --server <state>/workspace-tmux/nvim.sock \
--     --remote-expr "v:lua.agent_diff_show('pr', '/repo', 'tmux-session')"
--
-- The explain-diff skill lists the hunks of the open diff with
-- agent_diff_hunks() and sends one short explanation per hunk with
-- agent_diff_explain(). They are drawn above each hunk as virtual lines.
--
-- The explain-relation skill sends how the changed repos and files relate
-- with agent_diff_relations(). nvim draws them as a tree in a telescope picker
-- (<leader>gr) whose preview shows the hunks of each file.

local M = {}

local state_dir = vim.fn.stdpath("state") .. "/workspace-tmux"
M.socket_path = state_dir .. "/nvim.sock"
M.agent_repo_dir = state_dir .. "/agent-repo"
M.refresh_ms = 1500
-- Share of the screen width the diff window takes.
M.width_ratio = 0.5
M.max_untracked = 30
-- Repos with changes shown at once, and repos of the hook list looked at.
M.max_repos = 5
M.max_scanned_repos = 10
-- Remote branches compared to find the branch a pr diff starts from.
M.max_base_candidates = 30
-- Base branch chosen with b in the diff, per repo root.
M.base_overrides = {}

function M.window_width()
  return math.max(40, math.floor(vim.o.columns * M.width_ratio))
end

-- Width of the text area: the window minus the line number gutter.
local function text_width()
  return M.window_width() - 12
end

local empty_tree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
local ns = vim.api.nvim_create_namespace("agent_diff")
local ns_explain = vim.api.nvim_create_namespace("agent_diff_explain")
-- Explanations, relations and what the diff window of each session shows are
-- also kept on disk, one file per session, so a restart of nvim keeps them.
M.state_dir = vim.fn.stdpath("state") .. "/agent-diff"

local function state_file(kind, key)
  return string.format("%s/%s-%s.json", M.state_dir, kind, (key:gsub("[^%w%-_.]", "_")))
end

local function load_state(kind, key)
  local handle = io.open(state_file(kind, key), "r")
  if handle == nil then
    return nil
  end
  local content = handle:read("*a")
  handle:close()
  local ok, data = pcall(vim.json.decode, content, { luanil = { object = true, array = true } })
  return ok and type(data) == "table" and data or nil
end

-- Writes to a temporary file first, so a crash never leaves half a file.
local function save_state(kind, key, data)
  local path = state_file(kind, key)
  if data == nil then
    os.remove(path)
    return
  end
  local ok, json = pcall(vim.json.encode, data)
  if not ok then
    return
  end
  vim.fn.mkdir(M.state_dir, "p")
  local handle = io.open(path .. ".tmp", "w")
  if handle == nil then
    return
  end
  handle:write(json)
  handle:close()
  os.rename(path .. ".tmp", path)
end

-- A table that reads a session's entry from disk the first time it is used.
local function stored(kind)
  return setmetatable({}, {
    __index = function(t, key)
      if type(key) ~= "string" then
        return nil
      end
      local data = load_state(kind, key)
      if data ~= nil then
        rawset(t, key, data)
      end
      return data
    end,
  })
end

-- Explanations per tmux session (or "nvim"), keyed by hunk id. They outlive
-- the diff buffer, so closing and opening the diff keeps them.
M.explanations = stored("explanations")
-- Relations per tmux session (or "nvim"): { data, ids } where ids are the
-- hunk ids of the diff when the agent sent them, to tell when they are stale.
M.relations = stored("relations")

-- What the diff window of a session shows, so it can be opened again after a
-- restart of nvim: mode and repo of the diff, root picked with w, whether the
-- explain-and-graph document is on top (explain) and the messages of a PR
-- sketch under it (sketch = { lua, messages }). false clears a field.
function M.remember_window(session, changes)
  if session == nil or session == "" then
    return
  end
  local state = load_state("window", session) or {}
  for field, value in pairs(changes) do
    state[field] = value
  end
  save_state("window", session, state)
end

-- q on the diff closes it on purpose, so it is not opened again.
function M.forget_window(session)
  if session ~= nil and session ~= "" then
    save_state("window", session, nil)
  end
end
-- Lines of a hunk sent to the agent; longer hunks get cut.
M.max_hunk_lines = 60
local views = {}

-- Async helpers: run() must be called inside a coroutine started by async().

local function run(cmd, cwd)
  local co = coroutine.running()
  local ok, err = pcall(vim.system, cmd, { text = true, cwd = cwd }, function(res)
    vim.schedule(function()
      coroutine.resume(co, res)
    end)
  end)
  if not ok then
    return { code = -1, stdout = "", stderr = tostring(err) }
  end
  return coroutine.yield()
end

local function async(fn)
  coroutine.wrap(fn)()
end

local function git(dir, args)
  local cmd = { "git", "-C", dir }
  vim.list_extend(cmd, args)
  local res = run(cmd)
  if res.code ~= 0 then
    return nil
  end
  return res.stdout
end

local function git_line(dir, args)
  local out = git(dir, args)
  if out == nil then
    return nil
  end
  out = vim.trim(out)
  return out ~= "" and out or nil
end

-- The root of a directory does not change, so it is cached. The refresh runs
-- every 1.5 s over every path of the hook list.
local root_cache = {}

local function repo_root(dir)
  if dir == nil or dir == "" or vim.fn.isdirectory(dir) == 0 then
    return nil
  end
  if root_cache[dir] ~= nil and vim.fn.isdirectory(root_cache[dir]) == 1 then
    return root_cache[dir]
  end
  local root = git_line(dir, { "rev-parse", "--show-toplevel" })
  root_cache[dir] = root
  return root
end

-- Same transformation as agent-repo.sh, so both agree on the file name.
local function session_file(session)
  return M.agent_repo_dir .. "/" .. session:gsub("/", "_")
end

local function agent_repo_paths(session)
  if session == nil or session == "" then
    return {}
  end
  local file = session_file(session)
  if vim.fn.filereadable(file) == 0 then
    return {}
  end
  local paths = {}
  for _, line in ipairs(vim.fn.readfile(file)) do
    if line ~= "" then
      table.insert(paths, line)
    end
  end
  return paths
end

local function tmux_pane_path(ctx)
  if ctx.socket == nil or ctx.session == nil then
    return nil
  end
  local res = run({ "tmux", "-S", ctx.socket, "display-message", "-p", "-t", "=" .. ctx.session .. ":", "#{pane_current_path}" })
  if res.code ~= 0 then
    return nil
  end
  local path = vim.trim(res.stdout)
  return path ~= "" and path or nil
end

-- Returns the repos to show, newest first, and where they came from.
local function resolve_repos(view)
  if view.pinned_root ~= nil then
    local root = repo_root(view.pinned_root)
    if root ~= nil then
      return { root }, "elegido a mano (a = todos)"
    end
    view.pinned_root = nil
  end

  local ctx = view.ctx
  local roots, seen = {}, {}
  for _, path in ipairs(agent_repo_paths(ctx.session)) do
    local root = repo_root(path)
    if root ~= nil and not seen[root] then
      seen[root] = true
      table.insert(roots, root)
      if #roots >= M.max_scanned_repos then
        break
      end
    end
  end
  if #roots > 0 then
    return roots, "hook del agente"
  end

  local root = repo_root(ctx.cwd)
  if root ~= nil then
    return { root }, "cwd de la skill"
  end

  root = repo_root(tmux_pane_path(ctx))
  if root ~= nil then
    return { root }, "pane de tmux"
  end

  local nvim_cwd = view.nvim_cwd or vim.fn.getcwd(0)
  root = repo_root(nvim_cwd)
  if root ~= nil then
    return { root }, "cwd de nvim"
  end
  return {}, "no hay repo git en " .. (ctx.cwd or nvim_cwd)
end

local function default_branch(root)
  local ref = git_line(root, { "symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD" })
  if ref ~= nil then
    return ref
  end
  for _, candidate in ipairs({ "origin/main", "origin/master", "main", "master" }) do
    if git_line(root, { "rev-parse", "--verify", "-q", candidate .. "^{commit}" }) ~= nil then
      return candidate
    end
  end
  return nil
end

-- Returns the base commit and a description of it for the header.
local parent_cache = {}
local pr_base_cache = {}

-- The base branch of the GitHub PR of the branch, when gh is logged in.
-- Asked once per repo and branch.
local function pr_base(root, branch)
  local key = root .. "\n" .. branch
  if pr_base_cache[key] == nil then
    pr_base_cache[key] = false
    if vim.fn.executable("gh") == 1 then
      local co = coroutine.running()
      local ok = pcall(vim.system, { "gh", "pr", "view", branch, "--json", "baseRefName", "-q", ".baseRefName" },
        { text = true, cwd = root, timeout = 5000, env = { GH_PROMPT_DISABLED = "1" } }, function(res)
          vim.schedule(function()
            coroutine.resume(co, res)
          end)
        end)
      local res = ok and coroutine.yield() or nil
      local name = res and res.code == 0 and vim.trim(res.stdout or "") or ""
      if name ~= "" then
        for _, ref in ipairs({ "origin/" .. name, name }) do
          if git_line(root, { "rev-parse", "--verify", "-q", ref .. "^{commit}" }) ~= nil then
            pr_base_cache[key] = ref
            break
          end
        end
      end
    end
  end
  return pr_base_cache[key] or nil
end

-- The branch the current branch came from, and how it was found:
--   1. the branch chosen with b (git config branch.<name>.agentdiffbase),
--   2. the base of the GitHub PR of the branch,
--   3. "Created from" in the reflog of the branch,
--   4. of origin/HEAD and the remote branches without a slash in their name
--      (main, main-hipaa, develop), the one with the fewest commits between
--      its merge-base and HEAD. On a tie, origin/HEAD.
-- The result is cached until HEAD moves.
local function parent_branch(root, head)
  if M.base_overrides[root] ~= nil then
    return M.base_overrides[root], "elegida con b"
  end
  local cached = parent_cache[root]
  if cached ~= nil and cached.head == head then
    return cached.branch, cached.how
  end
  local current = git_line(root, { "branch", "--show-current" })
  local found, how = nil, nil
  if current ~= nil then
    local chosen = git_line(root, { "config", "--get", "branch." .. current .. ".agentdiffbase" })
    if chosen ~= nil and git_line(root, { "rev-parse", "--verify", "-q", chosen .. "^{commit}" }) ~= nil then
      found, how = chosen, "elegida con b"
    end
  end
  if found == nil and current ~= nil then
    found = pr_base(root, current)
    how = found and "base del PR" or nil
  end
  if found == nil and current ~= nil then
    local created = nil
    for line in (git(root, { "reflog", "show", "--format=%gs", "refs/heads/" .. current }) or ""):gmatch("[^\n]+") do
      created = line:match("^branch: Created from (.+)$") or created
    end
    if created ~= nil and created ~= "HEAD" and git_line(root, { "rev-parse", "--verify", "-q", created .. "^{commit}" }) ~= nil then
      found, how = created, "rama de origen según el reflog"
    end
  end
  if found == nil then
    local default = default_branch(root)
    local candidates = default and { default } or {}
    local refs = git(root, { "for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/remotes/origin" }) or ""
    for ref in refs:gmatch("[^\n]+") do
      local name = ref:match("^origin/(.+)$")
      if name ~= nil and name ~= "HEAD" and not name:find("/", 1, true) and ref ~= default and name ~= current
        and #candidates < M.max_base_candidates then
        table.insert(candidates, ref)
      end
    end
    local best_count = nil
    for _, candidate in ipairs(candidates) do
      local merge_base = git_line(root, { "merge-base", candidate, "HEAD" })
      local count = merge_base and tonumber(git_line(root, { "rev-list", "--count", merge_base .. "..HEAD" }) or "")
      if count ~= nil and (best_count == nil or count < best_count) then
        found, best_count = candidate, count
      end
    end
    if found ~= nil then
      how = found == default and "rama default" or "la rama más cercana"
    end
  end
  parent_cache[root] = { head = head, branch = found, how = how }
  return found, how
end

local function resolve_base(root, mode)
  local head = git_line(root, { "rev-parse", "--verify", "-q", "HEAD" })
  if head == nil then
    return empty_tree, "sin commits todavía"
  end
  if mode == "pr" then
    local branch, how = parent_branch(root, head)
    if branch ~= nil then
      local merge_base = git_line(root, { "merge-base", branch, "HEAD" })
      if merge_base ~= nil then
        return merge_base, string.format("merge-base con %s (%s, %s)", branch, merge_base:sub(1, 7), how)
      end
    end
    return head, "HEAD (no encontré la rama de origen)"
  end
  return head, "HEAD (" .. head:sub(1, 7) .. ")"
end

-- Paths of other worktrees, so the main repo does not list them as untracked.
local function worktree_paths(root)
  local out = git(root, { "worktree", "list", "--porcelain" })
  local paths = {}
  for line in (out or ""):gmatch("[^\n]+") do
    local path = line:match("^worktree (.+)$")
    if path ~= nil then
      table.insert(paths, path)
    end
  end
  return paths
end

local function untracked_files(root)
  local out = git(root, { "ls-files", "--others", "--exclude-standard", "-z" }) or ""
  local nested = {}
  for _, path in ipairs(worktree_paths(root)) do
    if path ~= root and vim.startswith(path, root .. "/") then
      table.insert(nested, path:sub(#root + 2) .. "/")
    end
  end
  local files = {}
  for file in out:gmatch("[^%z]+") do
    local inside_worktree = false
    for _, prefix in ipairs(nested) do
      if vim.startswith(file, prefix) then
        inside_worktree = true
        break
      end
    end
    if not inside_worktree then
      table.insert(files, file)
    end
  end
  return files
end

local function split_lines(text)
  if text == nil or text == "" then
    return {}
  end
  local lines = vim.split(text, "\n", { plain = true })
  if lines[#lines] == "" then
    table.remove(lines)
  end
  return lines
end

-- Marks the start of a repo section in the buffer. The line is drawn as the
-- repo title, and the files below it belong to that repo.
local repo_marker = "agent-diff-repo: "

-- Lines of one repo section, its info and whether it has changes.
-- The original name of a repo: from the origin remote, else from the folder
-- of the main checkout, so a worktree or a clone in another folder shows the
-- real name. Cached per root.
local name_cache = {}

local function repo_name(root)
  if name_cache[root] ~= nil then
    return name_cache[root]
  end
  local name = nil
  local url = git_line(root, { "config", "--get", "remote.origin.url" })
  if url ~= nil then
    name = url:gsub("/+$", ""):match("([^/:]+)$")
    name = name and name:gsub("%.git$", "") or nil
  end
  if name == nil or name == "" then
    local common = git_line(root, { "rev-parse", "--path-format=absolute", "--git-common-dir" })
    if common ~= nil then
      common = common:gsub("/+$", "")
      if vim.fn.fnamemodify(common, ":t") == ".git" then
        name = vim.fn.fnamemodify(common, ":h:t")
      else
        name = vim.fn.fnamemodify(common, ":t"):gsub("%.git$", "")
      end
    end
  end
  if name == nil or name == "" then
    name = vim.fn.fnamemodify(root, ":t")
  end
  name_cache[root] = name
  return name
end

-- Name shown for a root in this view. Two sections of the same repo, like
-- the main checkout and a worktree, get their folder added to tell them apart.
local function name_of(view, root)
  if root == nil then
    return "?"
  end
  local info = (view.sections or {})[root]
  if info ~= nil and info.label ~= nil then
    return info.label
  end
  return name_cache[root] or vim.fn.fnamemodify(root, ":t")
end

local function root_of_name(view, name)
  for root, _ in pairs(view.sections or {}) do
    if name_of(view, root) == name then
      return root
    end
  end
  return nil
end

local function repo_lines(view, root)
  local base, base_desc = resolve_base(root, view.mode)
  local branch = git_line(root, { "rev-parse", "--abbrev-ref", "HEAD" }) or "?"
  local stat = git(root, { "diff", "--no-color", "--no-ext-diff", "--stat=" .. text_width(), base }) or ""
  local diff = git(root, { "diff", "--no-color", "--no-ext-diff", base }) or ""
  local untracked = untracked_files(root)

  local lines = { repo_marker .. root }
  vim.list_extend(lines, split_lines(stat))
  if #untracked > 0 then
    table.insert(lines, string.format(" %d archivo(s) nuevo(s) sin trackear", #untracked))
  end
  if diff == "" and #untracked == 0 then
    table.insert(lines, " sin cambios")
  end
  table.insert(lines, string.rep("-", text_width()))
  vim.list_extend(lines, split_lines(diff))

  for index, file in ipairs(untracked) do
    if index > M.max_untracked then
      table.insert(lines, string.format("... y %d archivo(s) nuevo(s) más", #untracked - M.max_untracked))
      break
    end
    -- --no-index exits with 1 when the files differ, so read stdout directly.
    local res = run({ "git", "diff", "--no-color", "--no-ext-diff", "--no-index", "--", "/dev/null", file }, root)
    vim.list_extend(lines, split_lines(res.stdout))
  end

  local info = { root = root, base = base, base_desc = base_desc, branch = branch, name = repo_name(root) }
  return lines, info, diff ~= "" or #untracked > 0
end

-- Builds the buffer lines. Returns lines and the number of header lines.
local function build_lines(view)
  local roots, source = resolve_repos(view)
  if #roots == 0 then
    view.root = nil
    view.sections = {}
    view.section_count = 0
    return { "agent diff", source, "", "q cierra" }, 4
  end

  -- Repos with changes, newest first. With none, the newest one alone.
  local sections, bodies = {}, {}
  local first_lines, first_info = nil, nil
  for _, root in ipairs(roots) do
    local lines, info, has_changes = repo_lines(view, root)
    if first_lines == nil then
      first_lines, first_info = lines, info
    end
    if has_changes then
      table.insert(sections, info)
      table.insert(bodies, lines)
      if #sections >= M.max_repos then
        break
      end
    end
  end
  if #sections == 0 then
    sections, bodies = { first_info }, { first_lines }
  end

  view.sections = {}
  for _, info in ipairs(sections) do
    view.sections[info.root] = info
  end
  view.section_count = #sections
  local name_count = {}
  for _, info in ipairs(sections) do
    name_count[info.name] = (name_count[info.name] or 0) + 1
  end
  for _, info in ipairs(sections) do
    info.label = name_count[info.name] > 1 and (info.name .. " (" .. vim.fn.fnamemodify(info.root, ":t") .. ")") or info.name
  end
  view.root = sections[1].root
  view.base = sections[1].base

  local header = {
    string.format("agent diff [%s]  %d repo(s) con cambios", view.mode, #sections),
    "fuente " .. source,
    "q banner  m modo  b base  w repo  a todos  f archivos  ]f [f ]r [r  e/<leader>ge explicar  <leader>gr/gv/gR relaciones  <CR> abrir  D diffview",
    string.rep("-", text_width()),
  }
  local header_count = #header
  local lines = header
  for _, body in ipairs(bodies) do
    vim.list_extend(lines, body)
  end
  return lines, header_count
end

-- Colors of the GitHub dark diff, blended over the Normal background like
-- GitHub blends its translucent colors over the page.
M.colors = {
  add = 0x2ea043,
  delete = 0xf85149,
  add_sign = 0x3fb950,
  delete_sign = 0xf85149,
  hunk = 0x388bfd,
  file = 0x8b949e,
  line_alpha = 0.25,
  number_alpha = 0.4,
  number_fg = 0xf0f6fc,
  hunk_alpha = 0.18,
  file_alpha = 0.18,
  repo_alpha = 0.4,
  explain = 0xd2a8ff,
  explain_alpha = 0.12,
}
M.max_highlight_bytes = 1024 * 1024
-- Empty lines above and below each "diff --git" title.
M.file_spacing = 2

local function blend(color, background, alpha)
  local function channel(shift)
    local fg = bit.band(bit.rshift(color, shift), 0xff)
    local bg = bit.band(bit.rshift(background, shift), 0xff)
    return math.floor(fg * alpha + bg * (1 - alpha) + 0.5)
  end
  return channel(16) * 0x10000 + channel(8) * 0x100 + channel(0)
end

local function setup_highlights()
  local c = M.colors
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local background = normal.bg or 0x0d1117
  local delete_bg = blend(c.delete, background, c.line_alpha)
  -- Added lines keep the normal background and only the + is green; deleted
  -- lines get the red background.
  vim.api.nvim_set_hl(0, "AgentDiffAdd", {})
  vim.api.nvim_set_hl(0, "AgentDiffDelete", { bg = delete_bg })
  vim.api.nvim_set_hl(0, "AgentDiffAddSign", { fg = c.add_sign, bold = true })
  vim.api.nvim_set_hl(0, "AgentDiffDeleteSign", { fg = c.delete_sign, bg = delete_bg, bold = true })
  vim.api.nvim_set_hl(0, "AgentDiffHunk", { fg = 0x8b949e, bg = blend(c.hunk, background, c.hunk_alpha) })
  vim.api.nvim_set_hl(0, "AgentDiffFile", { fg = normal.fg, bg = blend(c.file, background, c.file_alpha), bold = true })
  vim.api.nvim_set_hl(0, "AgentDiffMeta", { link = "Comment" })
  vim.api.nvim_set_hl(0, "AgentDiffRepo", { fg = normal.fg, bg = blend(c.hunk, background, c.repo_alpha), bold = true })
  -- White text on the gray band.
  vim.api.nvim_set_hl(0, "AgentDiffExplain", { fg = 0xffffff, bg = blend(0xffffff, background, c.explain_alpha / 2), italic = true })
  vim.api.nvim_set_hl(0, "AgentDiffNode", { fg = normal.fg, bg = blend(c.hunk, background, c.repo_alpha), bold = true })
  vim.api.nvim_set_hl(0, "AgentDiffRelLabel", { fg = c.explain })
  vim.api.nvim_set_hl(0, "AgentDiffCard", { fg = c.hunk })
  vim.api.nvim_set_hl(0, "AgentDiffCardTitle", { fg = normal.fg, bold = true })
  vim.api.nvim_set_hl(0, "AgentDiffStatAdd", { fg = c.add_sign })
  vim.api.nvim_set_hl(0, "AgentDiffStatDelete", { fg = c.delete_sign })
  vim.api.nvim_set_hl(0, "AgentDiffLineNr", { fg = 0x8b949e })
  -- An explicit light color: without a Normal fg the terminal default looks dim on the green and red.
  vim.api.nvim_set_hl(0, "AgentDiffAddNr", { fg = c.add_sign, bold = true })
  vim.api.nvim_set_hl(0, "AgentDiffDeleteNr", { fg = c.number_fg, bg = blend(c.delete, background, c.number_alpha), bold = true })
end

setup_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("agent-diff-colors", { clear = true }),
  callback = setup_highlights,
})

-- Gives every body line a kind and collects, per file, the old or new line
-- number of each diff line so syntax highlighting can come from the real file.
local function classify(lines, header_count)
  local kinds = {}
  local files = {}
  local numbers = {}
  local repos = {}
  local current_root = nil
  local current = nil
  local in_stat = true
  local in_hunk = false
  local old_line, new_line = 0, 0
  for index = header_count + 1, #lines do
    local text = lines[index]
    local first = text:sub(1, 1)
    if vim.startswith(text, repo_marker) then
      current_root = text:sub(#repo_marker + 1)
      table.insert(repos, { root = current_root, row = index })
      in_stat = true
      in_hunk = false
      current = nil
      kinds[index] = "repo"
    elseif vim.startswith(text, "diff --git ") then
      in_stat = false
      in_hunk = false
      current = { rows = {}, header_row = index, root = current_root }
      -- Paths from the title line, replaced below by the ---/+++ lines when present.
      current.old_path, current.path = text:match("^diff %-%-git a/(.-) b/(.+)$")
      table.insert(files, current)
      kinds[index] = "file"
    elseif in_stat then
      kinds[index] = "stat"
    elseif current ~= nil and vim.startswith(text, "@@ ") then
      local old_start, new_start = text:match("^@@ %-(%d+),?%d* %+(%d+)")
      old_line, new_line = tonumber(old_start) or 0, tonumber(new_start) or 0
      in_hunk = true
      current.seen_hunk = true
      kinds[index] = "hunk"
    elseif current ~= nil and in_hunk and first == "+" then
      kinds[index] = "add"
      numbers[index] = { nil, new_line }
      table.insert(current.rows, { index, "new", new_line, new_line })
      new_line = new_line + 1
    elseif current ~= nil and in_hunk and first == "-" then
      kinds[index] = "delete"
      numbers[index] = { old_line, nil }
      table.insert(current.rows, { index, "old", old_line, new_line })
      old_line = old_line + 1
    elseif current ~= nil and in_hunk and first == " " then
      kinds[index] = "context"
      numbers[index] = { old_line, new_line }
      table.insert(current.rows, { index, "new", new_line, new_line })
      old_line = old_line + 1
      new_line = new_line + 1
    else
      local file_meta = false
      if current ~= nil and not in_hunk then
        if text == "--- /dev/null" then
          current.old_path = nil
        elseif text == "+++ /dev/null" then
          current.path = nil
        end
        current.old_path = text:match("^%-%-%- a/(.+)$") or text:match("^rename from (.+)$") or current.old_path
        current.path = text:match("^%+%+%+ b/(.+)$") or text:match("^rename to (.+)$") or current.path
        -- Git header lines between the title and the first hunk. GitHub does
        -- not show them, so they get hidden.
        file_meta = not current.seen_hunk
          and (text:match("^index ") or text:match("^%-%-%- ") or text:match("^%+%+%+ ")
            or text:match("^new file mode ") or text:match("^deleted file mode ")
            or text:match("^old mode ") or text:match("^new mode ")
            or text:match("^similarity index ") or text:match("^rename from ")
            or text:match("^rename to ")) ~= nil
      end
      if first ~= "\\" then
        in_hunk = false
      end
      kinds[index] = file_meta and "file_meta" or "meta"
    end
  end
  return kinds, files, numbers, repos
end

-- The file title as GitHub shows it: the path, or "old → new" for a rename.
local function file_title(file)
  if file.old_path ~= nil and file.path ~= nil and file.old_path ~= file.path then
    return file.old_path .. " → " .. file.path
  end
  if file.path == nil and file.old_path ~= nil then
    return file.old_path .. "  (borrado)"
  end
  if file.old_path == nil and file.path ~= nil then
    return file.path .. "  (nuevo)"
  end
  return file.path or file.old_path or "?"
end

local function add_file_titles(spans, lines, files)
  for _, file in ipairs(files) do
    local text = " " .. file_title(file)
    -- Pad so the overlay covers the whole "diff --git" text under it.
    local padding = math.max(vim.fn.strdisplaywidth(lines[file.header_row]) - vim.fn.strdisplaywidth(text), 0)
    table.insert(spans, { row = file.header_row - 1, overlay = text .. string.rep(" ", padding), hl = "AgentDiffFile" })
  end
end

-- Repo titles: name, branch and base over the marker line.
local function add_repo_titles(spans, lines, repos, view)
  for index, repo in ipairs(repos) do
    local info = (view.sections or {})[repo.root] or {}
    local text = string.format(" ▌ %s   rama %s   base %s", name_of(view, repo.root),
      info.branch or "?", info.base_desc or "?")
    local padding = math.max(vim.fn.strdisplaywidth(lines[repo.row]) - vim.fn.strdisplaywidth(text), 0)
    table.insert(spans, { row = repo.row - 1, overlay = text .. string.rep(" ", padding), hl = "AgentDiffRepo" })
    table.insert(spans, { row = repo.row - 1, line_hl = "AgentDiffRepo" })
    table.insert(spans, { row = repo.row - 1, spacer = { index > 1 and 3 or 1, 1 } })
  end
end

local function add_line_spans(spans, lines, kinds)
  for index, kind in pairs(kinds) do
    local row = index - 1
    local text = lines[index]
    if kind == "add" then
      table.insert(spans, { row = row, line_hl = "AgentDiffAdd" })
      table.insert(spans, { row = row, col = 0, end_col = 1, hl = "AgentDiffAddSign", priority = 200 })
    elseif kind == "delete" then
      table.insert(spans, { row = row, line_hl = "AgentDiffDelete" })
      table.insert(spans, { row = row, col = 0, end_col = 1, hl = "AgentDiffDeleteSign", priority = 200 })
    elseif kind == "hunk" then
      table.insert(spans, { row = row, line_hl = "AgentDiffHunk" })
    elseif kind == "file" then
      table.insert(spans, { row = row, line_hl = "AgentDiffFile" })
      table.insert(spans, { row = row, spacer = { M.file_spacing, M.file_spacing } })
    elseif kind == "file_meta" then
      table.insert(spans, { row = row, conceal_line = true })
    elseif kind == "meta" then
      table.insert(spans, { row = row, col = 0, end_col = #text, hl = "AgentDiffMeta" })
    elseif kind == "stat" then
      local graph_start = text:find("[%+%-]+$")
      if graph_start ~= nil and text:find("|", 1, true) ~= nil then
        for position = graph_start, #text do
          local group = text:sub(position, position) == "+" and "AgentDiffStatAdd" or "AgentDiffStatDelete"
          table.insert(spans, { row = row, col = position - 1, end_col = position, hl = group })
        end
      end
    end
  end
end

-- Parses the source with treesitter and maps the captures of the wanted source
-- rows to buffer rows, one column to the right because of the +/- prefix.
local function add_treesitter_spans(spans, source, lang, wanted)
  if source == nil or #source > M.max_highlight_bytes or next(wanted) == nil then
    return
  end
  local ok, parser = pcall(vim.treesitter.get_string_parser, source, lang)
  if not ok or parser == nil then
    return
  end
  if not pcall(parser.parse, parser, true) then
    return
  end
  local source_lines = vim.split(source, "\n", { plain = true })
  local first_row, last_row = math.huge, 0
  for source_row, _ in pairs(wanted) do
    first_row = math.min(first_row, source_row)
    last_row = math.max(last_row, source_row)
  end

  parser:for_each_tree(function(tree, language_tree)
    local tree_lang = language_tree:lang()
    local ok_query, query = pcall(vim.treesitter.query.get, tree_lang, "highlights")
    if not ok_query or query == nil then
      return
    end
    for id, node, metadata in query:iter_captures(tree:root(), source, first_row, last_row + 1) do
      local name = query.captures[id]
      if name ~= nil and not vim.startswith(name, "_") and name ~= "spell" and name ~= "nospell" and name ~= "conceal" then
        local start_row, start_col, end_row, end_col = node:range()
        local priority = tonumber(metadata.priority or (metadata[id] and metadata[id].priority)) or 100
        for source_row = math.max(start_row, first_row), math.min(end_row, last_row) do
          local buffer_row = wanted[source_row]
          if buffer_row ~= nil then
            local line_length = #(source_lines[source_row + 1] or "")
            local from = source_row == start_row and start_col or 0
            local to = source_row == end_row and end_col or line_length
            if to > from then
              table.insert(spans, {
                row = buffer_row,
                col = from + 1,
                end_col = to + 1,
                hl = "@" .. name .. "." .. tree_lang,
                priority = priority,
              })
            end
          end
        end
      end
    end
  end)
end

-- Languages whose parser was asked to nvim-treesitter, so each one is asked
-- once. When it finishes the open diffs are drawn again, with colors.
local parser_requests = {}
local refresh_all

local function install_parser(lang)
  if parser_requests[lang] then
    return
  end
  parser_requests[lang] = true
  local ok, ts = pcall(require, "nvim-treesitter")
  if not ok or type(ts.install) ~= "function" or not vim.list_contains(ts.get_available(), lang) then
    return
  end
  if vim.fn.executable("tree-sitter") == 0 then
    vim.schedule(function()
      vim.notify("agent diff: sin colores para " .. lang .. ", falta el CLI tree-sitter (brew install tree-sitter-cli)", vim.log.levels.WARN)
    end)
    return
  end
  ts.install({ lang }):await(function(_, success)
    if success then
      vim.schedule(refresh_all)
    end
  end)
end

local function file_lang(path)
  local filetype = vim.filetype.match({ filename = path })
  if filetype == nil then
    return nil
  end
  -- Neovim calls *.tf "tf" (TinyFugue); in a repo they are terraform.
  if filetype == "tf" then
    filetype = "terraform"
  end
  local lang = vim.treesitter.language.get_lang(filetype) or filetype
  local ok, loaded = pcall(vim.treesitter.language.add, lang)
  if not ok or not loaded then
    install_parser(lang)
    return nil
  end
  return lang
end

local function read_file(path)
  local handle = io.open(path, "rb")
  if handle == nil then
    return nil
  end
  local content = handle:read("*a")
  handle:close()
  return content
end

-- Builds every highlight of the body. Runs inside the refresh coroutine.
local function compute_spans(view, lines, header_count)
  local spans = {}
  local kinds, files, _, repos = classify(lines, header_count)
  add_line_spans(spans, lines, kinds)
  add_file_titles(spans, lines, files)
  add_repo_titles(spans, lines, repos, view)

  view.old_sources = view.old_sources or {}
  for _, file in ipairs(files) do
    local info = (view.sections or {})[file.root or ""]
    local lang = info ~= nil and file_lang(file.path or file.old_path or "") or nil
    if lang ~= nil then
      local root, base = info.root, info.base
      local wanted_new, wanted_old = {}, {}
      for _, entry in ipairs(file.rows) do
        local target = entry[2] == "new" and wanted_new or wanted_old
        target[entry[3] - 1] = entry[1] - 1
      end

      if file.path ~= nil and next(wanted_new) ~= nil then
        add_treesitter_spans(spans, read_file(root .. "/" .. file.path), lang, wanted_new)
      end

      if file.old_path ~= nil and next(wanted_old) ~= nil and base ~= empty_tree then
        local key = root .. ":" .. base .. ":" .. file.old_path
        if view.old_sources[key] == nil then
          local res = run({ "git", "-C", root, "show", base .. ":" .. file.old_path })
          view.old_sources[key] = res.code == 0 and res.stdout or false
        end
        add_treesitter_spans(spans, view.old_sources[key] or nil, lang, wanted_old)
      end
    end
  end
  return spans
end

local function render(buf, lines, header_count, spans, numbers)
  local view = views[buf]
  if view == nil or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local text = table.concat(lines, "\n")
  if text == view.last_text then
    return
  end
  view.last_text = text
  view.header_count = header_count
  view.numbers = numbers or {}
  if spans ~= nil then
    view.hidden_rows = {}
    for _, span in ipairs(spans) do
      if span.conceal_line then
        view.hidden_rows[span.row + 1] = true
      end
    end
  end
  local largest = 1
  for _, pair in pairs(view.numbers) do
    largest = math.max(largest, pair[1] or 0, pair[2] or 0)
  end
  view.number_width = #tostring(largest)

  local saved = {}
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    saved[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false

  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for row = 0, header_count - 1 do
    local group = row == 0 and "Title" or "Comment"
    vim.api.nvim_buf_set_extmark(buf, ns, row, 0, { end_col = #lines[row + 1], hl_group = group })
  end
  for _, span in ipairs(spans or {}) do
    if span.overlay ~= nil then
      vim.api.nvim_buf_set_extmark(buf, ns, span.row, 0, {
        virt_text = { { span.overlay, span.hl } },
        virt_text_pos = "overlay",
        priority = 300,
        strict = false,
      })
    elseif span.conceal_line then
      vim.api.nvim_buf_set_extmark(buf, ns, span.row, 0, { conceal_lines = "", strict = false })
    elseif span.spacer ~= nil then
      -- Empty virtual lines around the file title. They are not buffer text,
      -- so the cursor skips them and the diff parsing does not change.
      local blank = {}
      local function blank(count)
        local result = {}
        for _ = 1, count do
          table.insert(result, { { "", "Normal" } })
        end
        return result
      end
      local above, below = span.spacer[1], span.spacer[2]
      if above > 0 then
        vim.api.nvim_buf_set_extmark(buf, ns, span.row, 0, { virt_lines = blank(above), virt_lines_above = true, strict = false })
      end
      if below > 0 then
        vim.api.nvim_buf_set_extmark(buf, ns, span.row, 0, { virt_lines = blank(below), strict = false })
      end
    elseif span.line_hl ~= nil then
      vim.api.nvim_buf_set_extmark(buf, ns, span.row, 0, { line_hl_group = span.line_hl, priority = 10, strict = false })
    else
      vim.api.nvim_buf_set_extmark(buf, ns, span.row, span.col, {
        end_col = span.end_col,
        hl_group = span.hl,
        priority = span.priority or 100,
        strict = false,
      })
    end
  end

  -- Setting the lines dropped the explanation marks, so draw them again.
  M.draw_explanations(buf)

  for win, view_state in pairs(saved) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_call(win, function()
        vim.fn.winrestview(view_state)
      end)
    end
  end
end

local function refresh(buf, on_done)
  local view = views[buf]
  if view == nil then
    return
  end
  if view.busy then
    -- Run once more when the current refresh ends, so this request is not lost.
    view.pending = true
    view.pending_done = on_done or view.pending_done
    return
  end
  view.busy = true
  async(function()
    local ok, lines, header_count = pcall(build_lines, view)
    if not ok then
      lines, header_count = { "agent diff", "error: " .. tostring(lines) }, 2
    end
    -- Highlights cost a parse per file, so only build them when the text changed.
    local spans = nil
    local numbers = nil
    if table.concat(lines, "\n") ~= view.last_text then
      local ok_spans, result = pcall(compute_spans, view, lines, header_count)
      spans = ok_spans and result or nil
      local _, _, line_numbers = classify(lines, header_count)
      numbers = line_numbers
    end
    view.busy = false
    render(buf, lines, header_count, spans, numbers)
    if on_done ~= nil then
      on_done()
    end
    if view.pending and views[buf] == view then
      local pending_done = view.pending_done
      view.pending = false
      view.pending_done = nil
      refresh(buf, pending_done)
    end
  end)
end

-- Draws every open diff again, after a parser for its colors got installed.
refresh_all = function()
  for buf, view in pairs(views) do
    if vim.api.nvim_buf_is_valid(buf) then
      view.last_text = nil
      refresh(buf)
    end
  end
end

-- Hunks of the diff buffer. The id hashes the repo, the file and the hunk
-- lines without the @@ header, so a hunk keeps its id when an earlier hunk
-- moves its line numbers, and gets a new one when its own lines change.
local function hunks_of(buf)
  local view = views[buf]
  if view == nil then
    return {}
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local kinds, files = classify(lines, view.header_count or 0)
  local file_at = {}
  for _, file in ipairs(files) do
    file_at[file.header_row] = file
  end
  local hunks = {}
  local file, hunk = nil, nil
  for index = (view.header_count or 0) + 1, #lines do
    local kind = kinds[index]
    if kind == "file" then
      file, hunk = file_at[index], nil
    elseif kind == "repo" then
      file, hunk = nil, nil
    elseif kind == "hunk" and file ~= nil then
      hunk = { row = index, header = lines[index], body = {}, root = file.root, path = file.path or file.old_path or "?" }
      table.insert(hunks, hunk)
    elseif hunk ~= nil and (kind == "add" or kind == "delete" or kind == "context") then
      table.insert(hunk.body, lines[index])
    end
  end
  for _, item in ipairs(hunks) do
    local key = (item.root or "") .. "\n" .. item.path .. "\n" .. table.concat(item.body, "\n")
    item.id = vim.fn.sha256(key):sub(1, 12)
  end
  return hunks
end

local function explain_key(view)
  return view.ctx.session or "nvim"
end

-- Splits text into lines of at most width display columns.
local function wrap_text(text, width)
  local result, current = {}, ""
  for word in text:gmatch("%S+") do
    if current == "" then
      current = word
    elseif vim.fn.strdisplaywidth(current .. " " .. word) <= width then
      current = current .. " " .. word
    else
      table.insert(result, current)
      current = word
    end
  end
  if current ~= "" then
    table.insert(result, current)
  end
  return result
end

-- Draws each explanation as virtual lines above its @@ line.
function M.draw_explanations(buf)
  local view = views[buf]
  if view == nil or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, ns_explain, 0, -1)
  local store = M.explanations[explain_key(view)]
  if view.hide_explanations or store == nil or next(store) == nil then
    return
  end
  for _, hunk in ipairs(hunks_of(buf)) do
    local text = store[hunk.id]
    if text ~= nil then
      -- An empty line above and below keeps the explanation apart from the code.
      local virt = { { { "", "Normal" } } }
      for _, line in ipairs(wrap_text(text, text_width() - 4)) do
        table.insert(virt, { { " " .. line .. " ", "AgentDiffExplain" } })
      end
      table.insert(virt, { { "", "Normal" } })
      vim.api.nvim_buf_set_extmark(buf, ns_explain, hunk.row - 1, 0, {
        virt_lines = virt,
        virt_lines_above = true,
        strict = false,
      })
    end
  end
end

-- Asks the agent of the tmux session of the diff to explain it, by typing a
-- message in its pane. Claude and codex queue it when they are busy.
local function ask_agent(buf, message)
  local view = views[buf]
  local session = view and view.ctx.session
  if session == nil then
    vim.notify("Este diff no está asociado a una sesión tmux con un agente", vim.log.levels.WARN)
    return
  end
  local socket = view.ctx.socket or (state_dir .. "/workspace-init.sock")
  local windows = vim.fn.systemlist({ "tmux", "-S", socket, "list-windows", "-t", "=" .. session, "-F", "#{window_name}" })
  if vim.v.shell_error ~= 0 then
    vim.notify("No encontré la sesión tmux " .. session, vim.log.levels.WARN)
    return
  end
  local target = "=" .. session .. ":" .. (vim.tbl_contains(windows, "main") and "main" or "")
  vim.fn.system({ "tmux", "-S", socket, "send-keys", "-t", target, "-l", message })
  vim.fn.system({ "tmux", "-S", socket, "send-keys", "-t", target, "Enter" })
  vim.notify("Le pedí al agente de " .. session .. ": " .. message)
end

local function stop_view(buf)
  local view = views[buf]
  if view == nil then
    return
  end
  if view.timer ~= nil and not view.timer:is_closing() then
    view.timer:stop()
    view.timer:close()
  end
  views[buf] = nil
end

-- Finds the file and line of the diff under the cursor.
local function location_at_cursor(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local count = 0
  local line_number = nil
  local file_row = nil
  for index = row, 1, -1 do
    local text = lines[index]
    if vim.startswith(text, "diff --git ") then
      file_row = index
      break
    end
    local start = text:match("^@@ %-%d+,?%d* %+(%d+)")
    if start ~= nil and line_number == nil then
      line_number = tonumber(start) + math.max(count - 1, 0)
    elseif line_number == nil and not vim.startswith(text, "-") and not vim.startswith(text, "\\") then
      count = count + 1
    end
  end
  if file_row == nil then
    return nil
  end
  local path = nil
  for index = file_row + 1, math.min(file_row + 6, #lines) do
    local new_path = lines[index]:match("^%+%+%+ b/(.+)$")
    if new_path ~= nil then
      path = new_path
      break
    end
    local old_path = lines[index]:match("^%-%-%- a/(.+)$")
    if old_path ~= nil then
      path = old_path
    end
  end
  local root = nil
  for index = file_row, 1, -1 do
    if vim.startswith(lines[index], repo_marker) then
      root = lines[index]:sub(#repo_marker + 1)
      break
    end
  end
  return path, line_number or 1, root
end

-- Repo of the section under the cursor, or the first one.
local function root_at_cursor(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local lines = vim.api.nvim_buf_get_lines(buf, 0, row, false)
  for index = row, 1, -1 do
    if vim.startswith(lines[index], repo_marker) then
      return lines[index]:sub(#repo_marker + 1)
    end
  end
  local view = views[buf]
  return view and view.root
end

-- Left gutter like GitHub: line number in the old file, then in the new file.
-- Added lines only have the new number and deleted lines only the old one.
function _G.agent_diff_statuscolumn()
  local win = vim.g.statusline_winid
  local view = views[vim.api.nvim_win_get_buf(win)]
  if view == nil or view.numbers == nil then
    return ""
  end
  local width = view.number_width or 1
  local blank = string.rep(" ", width * 2 + 3)
  -- virtnum is not 0 on the spacer virtual lines and on wrapped parts.
  if vim.v.virtnum ~= 0 then
    return blank
  end
  local pair = view.numbers[vim.v.lnum]
  if pair == nil then
    return blank
  end
  local group = "AgentDiffLineNr"
  if pair[1] == nil then
    group = "AgentDiffAddNr"
  elseif pair[2] == nil then
    group = "AgentDiffDeleteNr"
  end
  local format = "%" .. width .. "s %" .. width .. "s "
  return "%#" .. group .. "#" .. string.format(format, pair[1] or "", pair[2] or "") .. "%* "
end

local function open_banner(win)
  -- Undo the gutter of the diff so the banner looks as before.
  vim.wo[win].statuscolumn = ""
  vim.wo[win].number = false
  vim.wo[win].signcolumn = vim.go.signcolumn
  vim.wo[win].conceallevel = 0
  vim.wo[win].concealcursor = ""
  if type(startscreen_create_buffer) == "function" then
    vim.api.nvim_win_set_buf(win, startscreen_create_buffer())
  else
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_win_set_buf(win, buf)
  end
end

local function close_view(buf)
  local view = views[buf]
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local tab = vim.api.nvim_win_get_tabpage(win)
    if view ~= nil and view.created_win and #vim.api.nvim_tabpage_list_wins(tab) > 1 then
      vim.api.nvim_win_close(win, true)
    else
      open_banner(win)
      if view ~= nil and view.banner_width ~= nil then
        vim.api.nvim_win_set_width(win, view.banner_width)
      end
    end
  end
  stop_view(buf)
  if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) == -1 then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
end

local function pick_repo(buf)
  local view = views[buf]
  if view == nil then
    return
  end
  async(function()
    local seen = {}
    local choices = {}
    local function add(path)
      local root = repo_root(path)
      if root ~= nil and not seen[root] then
        seen[root] = true
        table.insert(choices, root)
      end
    end
    for root, _ in pairs(view.sections or {}) do
      add(root)
    end
    for _, path in ipairs(agent_repo_paths(view.ctx.session)) do
      add(path)
    end
    for root, _ in pairs(view.sections or {}) do
      for _, path in ipairs(worktree_paths(root)) do
        add(path)
      end
    end
    vim.ui.select(choices, { prompt = "Mostrar solo este repo o worktree" }, function(choice)
      if choice ~= nil and views[buf] ~= nil then
        views[buf].pinned_root = choice
        M.remember_window(views[buf].ctx.session, { root = choice })
        refresh(buf)
      end
    end)
  end)
end

-- Moves the cursor of the diff window to the "diff --git" line of a file.
local function jump_to_file(buf, item)
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    return
  end
  vim.api.nvim_set_current_win(win)
  vim.fn.winrestview({ topline = item.header_row, lnum = item.header_row, col = 0 })
end

-- Changed files of the diff buffer, each with the row of its first added or
-- deleted line and the matching line number in the file.
local function changed_files(buf)
  local view = views[buf]
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local kinds, files = classify(lines, view.header_count or 0)
  local items = {}
  for _, file in ipairs(files) do
    local path = file.path or file.old_path
    if path ~= nil then
      local item = { path = path, root = file.root, header_row = file.header_row, row = file.header_row, lnum = 1 }
      for _, entry in ipairs(file.rows) do
        local kind = kinds[entry[1]]
        if kind == "add" or kind == "delete" then
          item.row = entry[1]
          item.lnum = math.max(entry[4], 1)
          break
        end
      end
      table.insert(items, item)
    end
  end
  return items
end

-- True when every character of prompt appears in text in order, ignoring case.
local function fuzzy_match(prompt, text)
  text = text:lower()
  local position = 1
  for char in prompt:lower():gmatch("%S") do
    position = text:find(char, position, true)
    if position == nil then
      return false
    end
    position = position + 1
  end
  return true
end

-- Lines and highlights for the preview of one file: its diff from the title
-- to the next file or repo, without the git header lines.
local function file_preview(lines, kinds, item)
  local out = { item.path, "" }
  local marks = { { 0, "AgentDiffFile" } }
  for index = item.header_row + 1, #lines do
    local kind = kinds[index]
    if kind == "file" or kind == "repo" then
      break
    end
    if kind ~= "file_meta" then
      table.insert(out, lines[index])
      local hl = ({ add = "AgentDiffAdd", delete = "AgentDiffDelete", hunk = "AgentDiffHunk", meta = "AgentDiffMeta" })[kind]
      if hl ~= nil then
        table.insert(marks, { #out - 1, hl })
      end
    end
  end
  return out, marks
end

-- Lines for the preview of a repo title: the stat lines of that repo.
local function repo_preview(lines, kinds, view, root)
  local out = { name_of(view, root), "" }
  local marks = { { 0, "AgentDiffRepo" } }
  local inside = false
  for index, text in ipairs(lines) do
    if kinds[index] == "repo" then
      inside = text == repo_marker .. root
    elseif inside and kinds[index] == "stat" then
      if not text:match("^%-+$") then
        table.insert(out, text)
      end
    elseif inside then
      break
    end
  end
  return out, marks
end

-- A picker like <leader>ff with the files of the diff grouped under a title
-- per repo. The preview shows the diff of the file. Choosing a file jumps to
-- its title in the diff, choosing a repo jumps to its section.
local function pick_file(buf)
  local view = views[buf]
  if view == nil or view.root == nil then
    return
  end
  local items = changed_files(buf)
  if #items == 0 then
    vim.notify("No hay archivos con cambios", vim.log.levels.INFO)
    return
  end

  local pickers = require("telescope.pickers")
  local finders = require("telescope.finders")
  local previewers = require("telescope.previewers")
  local sorters = require("telescope.sorters")
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")

  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local kinds = classify(lines, view.header_count or 0)

  -- One title entry per repo followed by its files, in the order of the diff.
  local results = {}
  local titles = {}
  for _, item in ipairs(items) do
    local root = item.root or view.root
    local title = titles[root]
    if title == nil then
      title = { kind = "repo", root = root, name = name_of(view, root), texts = {} }
      titles[root] = title
      table.insert(title.texts, title.name)
      table.insert(results, title)
    end
    local ordinal = title.name .. "/" .. item.path
    table.insert(title.texts, ordinal)
    table.insert(results, { kind = "file", root = root, item = item, ordinal = ordinal })
  end

  pickers
    .new({}, {
      prompt_title = "Archivos del diff",
      sorting_strategy = "ascending",
      default_selection_index = 2,
      finder = finders.new_table({
        results = results,
        entry_maker = function(value)
          if value.kind == "repo" then
            local text = "▌ " .. value.name
            return {
              value = value,
              ordinal = value.name,
              display = function()
                return text, { { { 0, #text }, "AgentDiffRepo" } }
              end,
            }
          end
          return { value = value, ordinal = value.ordinal, display = "   " .. value.item.path }
        end,
      }),
      -- Keeps the order of the diff. A repo title stays while its name or one
      -- of its files matches.
      sorter = sorters.Sorter:new({
        scoring_function = function(_, prompt, _, entry)
          if prompt == nil or prompt == "" then
            return 1
          end
          local texts = entry.value.kind == "repo" and entry.value.texts or { entry.ordinal }
          for _, text in ipairs(texts) do
            if fuzzy_match(prompt, text) then
              return 1
            end
          end
          return -1
        end,
      }),
      previewer = previewers.new_buffer_previewer({
        title = "Diff",
        define_preview = function(self, entry)
          local value = entry.value
          local out, marks
          if value.kind == "repo" then
            out, marks = repo_preview(lines, kinds, view, value.root)
          else
            out, marks = file_preview(lines, kinds, value.item)
          end
          local preview_buf = self.state.bufnr
          vim.api.nvim_buf_set_lines(preview_buf, 0, -1, false, out)
          local preview_ns = vim.api.nvim_create_namespace("agent_diff_preview")
          vim.api.nvim_buf_clear_namespace(preview_buf, preview_ns, 0, -1)
          for _, mark in ipairs(marks) do
            vim.api.nvim_buf_set_extmark(preview_buf, preview_ns, mark[1], 0, { line_hl_group = mark[2] })
          end
        end,
      }),
      attach_mappings = function(prompt_bufnr)
        actions.select_default:replace(function()
          local entry = action_state.get_selected_entry()
          actions.close(prompt_bufnr)
          if entry == nil or views[buf] == nil then
            return
          end
          if entry.value.kind == "file" then
            jump_to_file(buf, entry.value.item)
          else
            local win = vim.fn.bufwinid(buf)
            if win == -1 then
              return
            end
            vim.api.nvim_set_current_win(win)
            for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
              if line == repo_marker .. entry.value.root then
                vim.fn.winrestview({ topline = index, lnum = index, col = 0 })
                return
              end
            end
          end
        end)
        return true
      end,
    })
    :find()
end

-- Chooses the branch the pr diff of the repo under the cursor compares
-- against, or goes back to finding it automatically.
local function pick_base(buf)
  local view = views[buf]
  local root = root_at_cursor(buf) or (view and view.root)
  if root == nil then
    return
  end
  local result = vim.system({ "git", "-C", root, "for-each-ref", "--sort=-committerdate", "--format=%(refname:short)", "refs/remotes", "refs/heads" }, { text = true }):wait()
  local choices = { "automático" }
  for ref in (result.stdout or ""):gmatch("[^\n]+") do
    if not ref:match("/HEAD$") and ref ~= "origin" then
      table.insert(choices, ref)
    end
  end
  vim.ui.select(choices, { prompt = "Base del diff pr de " .. name_of(view, root) }, function(choice)
    if choice == nil or views[buf] == nil then
      return
    end
    local chosen = choice ~= "automático" and choice or nil
    -- Saved in the git config of the branch so it survives a restart. Without
    -- a branch (detached HEAD) it only lasts for this nvim.
    local current = vim.trim(vim.system({ "git", "-C", root, "branch", "--show-current" }, { text = true }):wait().stdout or "")
    if current ~= "" then
      local key = "branch." .. current .. ".agentdiffbase"
      vim.system(chosen and { "git", "-C", root, "config", key, chosen } or { "git", "-C", root, "config", "--unset", key }):wait()
      M.base_overrides[root] = nil
    else
      M.base_overrides[root] = chosen
    end
    parent_cache[root] = nil
    views[buf].mode = "pr"
    views[buf].last_text = nil
    refresh(buf)
  end)
end

local function set_buffer_keymaps(buf)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
  map("q", function()
    M.forget_window(views[buf] and views[buf].ctx.session)
    close_view(buf)
  end, "Agent diff: back to the banner")
  map("m", function()
    local view = views[buf]
    view.mode = view.mode == "pr" and "work" or "pr"
    M.remember_window(view.ctx.session, { mode = view.mode })
    refresh(buf)
  end, "Agent diff: toggle work and pr mode")
  map("w", function()
    pick_repo(buf)
  end, "Agent diff: pick repo or worktree")
  map("a", function()
    views[buf].pinned_root = nil
    M.remember_window(views[buf].ctx.session, { root = false })
    refresh(buf)
  end, "Agent diff: show every repo again")
  map("R", function()
    views[buf].last_text = nil
    refresh(buf)
  end, "Agent diff: refresh now")
  map("f", function()
    pick_file(buf)
  end, "Agent diff: pick a file and jump to its title")
  map("<leader>gf", function()
    pick_file(buf)
  end, "Agent diff: pick a file and jump to its title")
  map("]f", function()
    vim.fn.search("^diff --git ", "W")
  end, "Agent diff: next file")
  map("[f", function()
    vim.fn.search("^diff --git ", "bW")
  end, "Agent diff: previous file")
  map("e", function()
    local view = views[buf]
    view.hide_explanations = not view.hide_explanations
    M.draw_explanations(buf)
  end, "Agent diff: show or hide the explanations")
  map("<leader>ge", function()
    ask_agent(buf, "Usá la skill explain-diff para explicar los bloques del diff que tengo abierto en nvim.")
  end, "Agent diff: ask the agent to explain each hunk")
  map("<leader>gr", function()
    M.open_relations(buf)
  end, "Agent diff: show the relations between repos and files")
  map("<leader>gv", function()
    M.open_relations(buf, { inline = true })
  end, "Agent diff: show the relations in place of the diff")
  map("<leader>gR", function()
    ask_agent(buf, "Usá la skill explain-relation para explicar las relaciones entre los repos y archivos del diff que tengo abierto en nvim.")
  end, "Agent diff: ask the agent for the relations between repos and files")
  map("]r", function()
    vim.fn.search("^" .. repo_marker, "W")
  end, "Agent diff: next repo")
  map("[r", function()
    vim.fn.search("^" .. repo_marker, "bW")
  end, "Agent diff: previous repo")
  map("<CR>", function()
    local path, line_number, root = location_at_cursor(buf)
    root = root or views[buf].root
    if path == nil or root == nil then
      return
    end
    vim.cmd("tabedit +" .. line_number .. " " .. vim.fn.fnameescape(root .. "/" .. path))
  end, "Agent diff: open the file at this change in a new tab")
  map("b", function()
    pick_base(buf)
  end, "Agent diff: choose the base branch of the pr diff")
  map("D", function()
    local view = views[buf]
    local root = root_at_cursor(buf)
    local info = root and (view.sections or {})[root]
    if info == nil then
      return
    end
    local ok = pcall(require, "diffview")
    if not ok then
      vim.notify("diffview.nvim no está instalado", vim.log.levels.WARN)
      return
    end
    vim.cmd("DiffviewOpen " .. info.base .. " -C" .. vim.fn.fnameescape(info.root))
  end, "Agent diff: open the same diff in diffview")
end

local function create_buffer(mode, ctx)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  -- Hidden, not wiped: each tmux session keeps its diff while another
  -- session's diff is on screen.
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  -- Not "diff": the diff syntax would color whole lines and hide the syntax
  -- of the files. agent_diff applies its own highlights.
  vim.bo[buf].filetype = "agentdiff"
  vim.api.nvim_buf_set_name(buf, "agent-diff://" .. buf)

  views[buf] = { mode = mode, ctx = ctx, nvim_cwd = vim.fn.getcwd(0), shown_at = vim.uv.hrtime() }
  set_buffer_keymaps(buf)

  -- Picking this diff again, for example a PR sketch from <leader><leader>,
  -- makes it the one the session shows after a switch or a restart.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    buffer = buf,
    callback = function()
      local view = views[buf]
      if view == nil then
        return
      end
      view.shown_at = vim.uv.hrtime()
      local changes = { mode = view.mode, cwd = view.ctx.cwd or false, root = view.pinned_root or false }
      local lua_path, messages = vim.b[buf].pr_sketch_lua, vim.b[buf].pr_complete_sketch
      changes.sketch = (lua_path ~= nil and messages ~= nil) and { lua = lua_path, messages = messages } or false
      M.remember_window(view.ctx.session, changes)
    end,
  })

  -- The cursor can land on a hidden git header line and look stuck. Move it
  -- past the hidden lines in the direction it was going.
  vim.api.nvim_create_autocmd("CursorMoved", {
    buffer = buf,
    callback = function()
      local view = views[buf]
      if view == nil then
        return
      end
      local hidden = view.hidden_rows or {}
      local row = vim.api.nvim_win_get_cursor(0)[1]
      local previous = view.cursor_row or row
      if hidden[row] then
        local step = row >= previous and 1 or -1
        local last = vim.api.nvim_buf_line_count(buf)
        local target = row
        while hidden[target] and target + step >= 1 and target + step <= last do
          target = target + step
        end
        if hidden[target] then
          -- Nothing visible that way, so go back the other way.
          target = row
          while hidden[target] and target - step >= 1 and target - step <= last do
            target = target - step
          end
        end
        row = target
        vim.api.nvim_win_set_cursor(0, { row, 0 })
      end
      view.cursor_row = row
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      stop_view(buf)
    end,
  })

  local timer = vim.uv.new_timer()
  views[buf].timer = timer
  timer:start(M.refresh_ms, M.refresh_ms, vim.schedule_wrap(function()
    if views[buf] ~= nil and vim.fn.bufwinid(buf) ~= -1 then
      refresh(buf)
    end
  end))
  return buf
end

local function setup_window(win)
  -- number must be on for the statuscolumn to show; the function draws the
  -- old and new line numbers instead of the buffer line number.
  vim.wo[win].statuscolumn = "%!v:lua.agent_diff_statuscolumn()"
  vim.wo[win].signcolumn = "no"
  -- conceal_lines hides the git header lines only when conceallevel > 0, and
  -- concealcursor keeps them hidden when the cursor passes over them.
  vim.wo[win].conceallevel = 2
  vim.wo[win].concealcursor = "nvic"
  vim.wo[win].number = true
  vim.wo[win].relativenumber = false
  vim.wo[win].wrap = false
  vim.wo[win].list = false
  vim.wo[win].winfixheight = false
  vim.wo[win].winfixwidth = false
end

local function terminal_session(buf)
  if not vim.api.nvim_buf_is_valid(buf) or vim.bo[buf].buftype ~= "terminal" then
    return nil
  end
  local ok_socket, socket = pcall(vim.api.nvim_buf_get_var, buf, "workspace_tmux_socket_path")
  local ok_session, session = pcall(vim.api.nvim_buf_get_var, buf, "workspace_tmux_session_name")
  if ok_socket and ok_session then
    return session, socket
  end
  return nil
end

-- The tab that shows the terminal of the tmux session, or the current tab.
local function target_tab(session)
  if session ~= nil then
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
      for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        if terminal_session(vim.api.nvim_win_get_buf(win)) == session then
          return tab
        end
      end
    end
  end
  return vim.api.nvim_get_current_tabpage()
end

-- Shows the diff in the banner window of the tab, reusing a diff that is
-- already there. opts: mode, cwd, session, socket, focus, only_if_closed.
-- The diff buffer whose window shows its relations in buf, if any.
local function inline_owner(buf)
  for diff_buf, view in pairs(views) do
    if view.inline_relations ~= nil and view.inline_relations.rbuf == buf then
      return diff_buf
    end
  end
  return nil
end

function M.show(opts)
  opts = opts or {}
  local mode = opts.mode == "work" and "work" or "pr"
  local ctx = { cwd = opts.cwd, session = opts.session, socket = opts.socket }
  if ctx.session ~= nil and ctx.socket == nil then
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      local session, socket = terminal_session(buf)
      if session == ctx.session then
        ctx.socket = socket
        break
      end
    end
  end

  local tab = target_tab(ctx.session)
  local diff_win, banner_win = nil, nil
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    local buf = vim.api.nvim_win_get_buf(win)
    local owner = inline_owner(buf)
    if owner ~= nil then
      -- The diff window shows the relations: automatic opening leaves it,
      -- an explicit one puts the diff back.
      if opts.only_if_closed then
        return owner, win
      end
      views[owner].inline_relations.close()
      diff_win = win
    elseif views[buf] ~= nil then
      diff_win = win
    elseif vim.bo[buf].filetype == "startscreen" and banner_win == nil then
      banner_win = win
    end
  end

  -- Automatic opening never touches a diff that is already open, so it keeps
  -- the mode, the repo picked by hand and the cursor.
  if diff_win ~= nil and opts.only_if_closed then
    return vim.api.nvim_win_get_buf(diff_win), diff_win
  end

  local buf
  local win
  -- A PR sketch is never reused for another diff, and neither is the diff of
  -- another session that the window shows after a session switch: the new
  -- diff goes to a hidden diff of this session, or to a new buffer, and the
  -- other one stays as it was.
  local current = diff_win ~= nil and vim.api.nvim_win_get_buf(diff_win) or nil
  local sketch_root = current ~= nil and vim.b[current].pr_sketch_root or nil
  local keep_sketch = sketch_root ~= nil and ctx.cwd ~= sketch_root
  local current_session = current ~= nil and views[current] ~= nil and views[current].ctx.session or nil
  local other_session = current_session ~= nil and ctx.session ~= nil and current_session ~= ctx.session
  if diff_win ~= nil and (keep_sketch or other_session) then
    win = diff_win
    for other, view in pairs(views) do
      if vim.api.nvim_buf_is_valid(other) and view.ctx.session == ctx.session
        and vim.b[other].pr_sketch_root == nil and vim.fn.bufwinid(other) == -1 then
        buf = other
        view.mode = mode
        view.ctx = ctx
        view.pinned_root = nil
        break
      end
    end
    if buf == nil then
      buf = create_buffer(mode, ctx)
    end
    views[buf].banner_width = views[current].banner_width
    vim.api.nvim_win_set_buf(win, buf)
    setup_window(win)
  elseif diff_win ~= nil then
    win = diff_win
    buf = vim.api.nvim_win_get_buf(win)
    local view = views[buf]
    view.mode = mode
    view.ctx = ctx
    view.pinned_root = nil
  else
    buf = create_buffer(mode, ctx)
    if banner_win ~= nil then
      win = banner_win
      -- q gives the banner its width back.
      views[buf].banner_width = vim.api.nvim_win_get_width(win)
      vim.api.nvim_win_set_buf(win, buf)
    else
      local anchor = tab == vim.api.nvim_get_current_tabpage() and -1 or vim.api.nvim_tabpage_list_wins(tab)[1]
      win = vim.api.nvim_open_win(buf, false, { split = "left", win = anchor, width = M.window_width() })
      views[buf].created_win = true
    end
    setup_window(win)
  end
  vim.api.nvim_win_set_width(win, M.window_width())

  if opts.focus and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage() then
    vim.api.nvim_set_current_win(win)
  end
  views[buf].last_text = nil
  views[buf].shown_at = vim.uv.hrtime()
  refresh(buf, opts.on_done)
  if ctx.session ~= nil then
    local changes = { mode = mode, cwd = ctx.cwd or false, root = false, explain = false }
    -- The sketch messages belong to the repo they were written for.
    local previous = load_state("window", ctx.session)
    if previous ~= nil and previous.cwd ~= changes.cwd then
      changes.sketch = false
    end
    M.remember_window(ctx.session, changes)
  end
  return buf, win
end

-- Opens again what the diff window of the session showed before nvim
-- restarted. Returns false when nothing was saved for it.
function M.restore_window(session, socket)
  local state = session ~= nil and load_state("window", session) or nil
  if state == nil or state.mode == nil then
    return false
  end
  local buf = M.show({ mode = state.mode, cwd = state.cwd or nil, session = session, socket = socket })
  if buf == nil then
    return false
  end
  -- M.show wrote its own state; the saved one is what has to stay.
  save_state("window", session, state)
  if state.root then
    views[buf].pinned_root = state.root
    views[buf].last_text = nil
    refresh(buf)
  end
  vim.schedule(function()
    local sketch = state.sketch
    if type(sketch) == "table" and vim.fn.filereadable(sketch.lua or "") == 1 and vim.fn.filereadable(sketch.messages or "") == 1 then
      pcall(function()
        local helpers = dofile(sketch.lua)
        if type(helpers.mark) == "function" then
          helpers.mark(buf, state.root or state.cwd)
        end
        helpers.message(sketch.messages, session)
      end)
    end
    local doc = vim.fn.stdpath("state") .. "/explain-and-graph/" .. session .. ".txt"
    if state.explain and vim.fn.filereadable(doc) == 1 then
      local ok, render = pcall(dofile, M.explain_render)
      if ok and type(render) == "function" then
        pcall(render, doc, session, state.cwd or "")
      end
    end
  end)
  return true
end

-- Shows the diff for the focused window: the workspace terminal it shows, the
-- only workspace terminal of the tab, or the cwd of nvim.
function M.show_for_current(mode)
  local current = vim.api.nvim_get_current_buf()
  if views[current] ~= nil then
    views[current].mode = mode
    refresh(current)
    return
  end
  local session, socket = terminal_session(current)
  if session == nil then
    local found = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local win_session, win_socket = terminal_session(vim.api.nvim_win_get_buf(win))
      if win_session ~= nil then
        table.insert(found, { win_session, win_socket })
      end
    end
    if #found == 1 then
      session, socket = found[1][1], found[1][2]
    end
  end
  M.show({ mode = mode, session = session, socket = socket, focus = true })
end

-- The diff window follows the tmux session of the workspace terminal. When
-- the terminal switches to another session (<leader>st), the diff window shows
-- that session's diff, or the start banner if it has none, and the
-- explanation of explain-and-graph comes back if that session had it open.
M.explain_render = vim.fn.expand("~/Dropbox/log/agents/skills/explain-and-graph/render.lua")
local last_session = {}
local parked = {}

local function diff_window(tab)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if views[buf] ~= nil then
      return win, buf, "diff"
    end
    local owner = inline_owner(buf)
    if owner ~= nil then
      return win, owner, "relations"
    end
    if vim.b[buf].explain_and_graph then
      return win, nil, "explain"
    end
  end
  -- The banner window, where a session with a diff shows it.
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "startscreen" then
      return win, nil, "banner"
    end
  end
  return nil
end

-- Diffs of sessions whose terminal is gone and that are not on screen.
local function drop_orphan_views()
  local alive = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local session = terminal_session(b)
    if session ~= nil then
      alive[session] = true
    end
  end
  for b, view in pairs(views) do
    local session = view.ctx and view.ctx.session
    if session ~= nil and not alive[session] and vim.fn.bufwinid(b) == -1 then
      stop_view(b)
      if vim.api.nvim_buf_is_valid(b) then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
  end
end

function M.follow_session(term_buf)
  local session, socket = terminal_session(term_buf)
  if session == nil then
    return
  end
  local tab = vim.api.nvim_get_current_tabpage()
  local previous = last_session[tab]
  last_session[tab] = session
  local win, buf, kind = diff_window(tab)
  if win == nil then
    return
  end
  local shown = previous
  if (kind == "diff" or kind == "relations") and views[buf].ctx.session ~= nil then
    shown = views[buf].ctx.session
  end
  if shown == session then
    return
  end
  if shown ~= nil then
    parked[shown] = { explain = kind == "explain" }
  end
  if kind == "explain" and type(_G.explain_and_graph_close) == "function" then
    pcall(_G.explain_and_graph_close)
  elseif kind == "relations" and views[buf].inline_relations ~= nil then
    views[buf].inline_relations.close()
  end
  if not vim.api.nvim_win_is_valid(win) then
    return
  end

  -- The diff of the session seen last, when it has several (a PR sketch and
  -- another diff).
  local target
  for b, view in pairs(views) do
    if vim.api.nvim_buf_is_valid(b) and view.ctx.session == session then
      if target == nil or (view.shown_at or 0) > (views[target].shown_at or 0) then
        target = b
      end
    end
  end
  if target == nil then
    -- No diff for this session: the start banner, without opening one,
    -- unless the session had something open before nvim restarted.
    if kind ~= "banner" then
      local width = buf ~= nil and views[buf] ~= nil and views[buf].banner_width or nil
      open_banner(win)
      if width ~= nil then
        vim.api.nvim_win_set_width(win, width)
      end
    end
    drop_orphan_views()
    M.restore_window(session, socket)
    return
  end
  if vim.api.nvim_win_get_buf(win) ~= target then
    vim.api.nvim_win_set_buf(win, target)
    setup_window(win)
    vim.api.nvim_win_set_width(win, M.window_width())
  end
  views[target].last_text = nil
  refresh(target)
  drop_orphan_views()

  local doc = vim.fn.stdpath("state") .. "/explain-and-graph/" .. session .. ".txt"
  if parked[session] ~= nil and parked[session].explain and vim.fn.filereadable(doc) == 1 then
    vim.schedule(function()
      local ok, render = pcall(dofile, M.explain_render)
      if ok and type(render) == "function" then
        pcall(render, doc, session, views[target] and views[target].ctx.cwd or "")
      end
    end)
  end
end

vim.api.nvim_create_autocmd("BufWinEnter", {
  group = vim.api.nvim_create_augroup("agent-diff-follow-session", { clear = true }),
  callback = function(args)
    -- A new terminal gets its session variables right after it opens.
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(args.buf) and vim.bo[args.buf].buftype == "terminal" then
        M.follow_session(args.buf)
      end
    end)
  end,
})

-- Entry point for agents through --remote-expr. Empty strings mean "not given".
-- mode is "pr", "work" or "auto". socket is the tmux server of the session,
-- so <leader>ge can reach an agent outside the workspace tmux server.
-- It returns right away and opens the diff on the next loop iteration, so it
-- does not run in the middle of whatever the editor is doing.
function _G.agent_diff_show(mode, cwd, session, socket)
  local function given(value)
    if value == nil or value == "" or value == vim.NIL then
      return nil
    end
    return value
  end
  vim.schedule(function()
    -- "auto" opens the pr diff only when the tab has no diff open yet.
    local auto = mode == "auto"
    local ok, err = pcall(M.show, {
      mode = auto and "pr" or given(mode),
      cwd = given(cwd),
      session = given(session),
      socket = given(socket),
      only_if_closed = auto,
    })
    if not ok then
      vim.notify("agent diff: " .. tostring(err), vim.log.levels.ERROR)
    end
  end)
  return "ok"
end

-- The diff of a tmux session; without a match, the only diff open. A session
-- can keep hidden diffs from before, so the one shown in a window wins.
local function view_for(session)
  local only, count = nil, 0
  local match
  for buf, view in pairs(views) do
    if session ~= nil and view.ctx.session == session then
      if vim.fn.bufwinid(buf) ~= -1 then
        return buf, view
      end
      match = match or buf
    end
    only, count = buf, count + 1
  end
  if match ~= nil then
    return match, views[match]
  end
  if count == 1 then
    return only, views[only]
  end
  return nil
end

local function given_value(value)
  if value == nil or value == "" or value == vim.NIL then
    return nil
  end
  return value
end

-- For the explain-diff skill: the hunks of the open diff as text, each one
-- after a "### <id>  <repo>/<file>" line. Without "all", only the hunks that
-- have no explanation yet.
function _G.agent_diff_hunks(session, all)
  local buf, view = view_for(given_value(session))
  if buf == nil then
    return "ERROR: no hay un diff abierto en nvim"
  end
  local store = M.explanations[explain_key(view)] or {}
  local out, count = {}, 0
  for _, hunk in ipairs(hunks_of(buf)) do
    if all == "all" or all == "numbered" or store[hunk.id] == nil then
      count = count + 1
      table.insert(out, string.format("### %s  %s/%s", hunk.id, name_of(view, hunk.root), hunk.path))
      table.insert(out, hunk.header)
      for index, line in ipairs(hunk.body) do
        if index > M.max_hunk_lines then
          table.insert(out, string.format("... (%d líneas más)", #hunk.body - M.max_hunk_lines))
          break
        end
        -- explain-relation names the lines of a relation by these positions.
        table.insert(out, all == "numbered" and string.format("%3d %s", index, line) or line)
      end
      table.insert(out, "")
    end
  end
  if count == 0 then
    return "No hay bloques sin explicar."
  end
  return table.concat(out, "\n")
end

-- For the explain-diff skill: reads a JSON file {"<id>": "explanation"} and
-- draws the explanations. Returns how many matched a hunk of the open diff.
function _G.agent_diff_explain(session, path)
  local buf, view = view_for(given_value(session))
  if buf == nil then
    return "ERROR: no hay un diff abierto en nvim"
  end
  local content = read_file(path)
  local ok, data = pcall(vim.json.decode, content or "")
  if not ok or type(data) ~= "table" then
    return "ERROR: el JSON no es válido"
  end
  local key = explain_key(view)
  M.explanations[key] = M.explanations[key] or {}
  local known = {}
  for _, hunk in ipairs(hunks_of(buf)) do
    known[hunk.id] = true
  end
  local matched, unknown = 0, {}
  for id, text in pairs(data) do
    if type(text) == "string" and text ~= "" then
      M.explanations[key][id] = text
      if known[id] then
        matched = matched + 1
      else
        table.insert(unknown, id)
      end
    end
  end
  save_state("explanations", key, M.explanations[key])
  view.hide_explanations = false
  M.draw_explanations(buf)
  local result = string.format("ok: %d explicaciones dibujadas", matched)
  if #unknown > 0 then
    result = result .. ", ids desconocidos: " .. table.concat(unknown, " ")
  end
  return result
end

-- Rows of a relation tree. Roots are the nodes nobody points to; a node seen
-- before is marked as seen and not expanded again, so cycles end. nodes keeps
-- the order and shows nodes without relations too. Each edge row has the tree
-- prefix, the connector and the edge.
local function relation_rows(edges, nodes)
  local children, incoming, order, known = {}, {}, {}, {}
  local function add_node(name)
    if not known[name] then
      known[name] = true
      table.insert(order, name)
    end
  end
  for _, name in ipairs(nodes) do
    add_node(name)
  end
  for _, edge in ipairs(edges) do
    add_node(edge.from)
    add_node(edge.to)
    children[edge.from] = children[edge.from] or {}
    table.insert(children[edge.from], edge)
    incoming[edge.to] = true
  end

  local rows, visited = {}, {}
  local function walk(name, prefix)
    for index, edge in ipairs(children[name] or {}) do
      local last = index == #children[name]
      local seen = visited[edge.to]
      table.insert(rows, { kind = "edge", prefix = prefix, connector = last and "└──▶ " or "├──▶ ", name = edge.to, seen = seen, edge = edge })
      if not seen then
        visited[edge.to] = true
        walk(edge.to, prefix .. (last and "     " or "│    "))
      end
    end
  end
  local function root(name)
    visited[name] = true
    table.insert(rows, { kind = "node", name = name, alone = children[name] == nil and not incoming[name] })
    walk(name, "")
  end
  for _, name in ipairs(order) do
    if not incoming[name] and not visited[name] then
      root(name)
    end
  end
  -- Nodes only reachable through a cycle.
  for _, name in ipairs(order) do
    if not visited[name] then
      root(name)
    end
  end
  return rows
end

-- Repo names and changed files per repo, in the order of the diff.
local function diff_layout(buf)
  local view = views[buf]
  local names, files_of = {}, {}
  for _, item in ipairs(changed_files(buf)) do
    local name = name_of(view, item.root)
    if files_of[name] == nil then
      files_of[name] = {}
      table.insert(names, name)
    end
    table.insert(files_of[name], item.path)
  end
  return names, files_of
end

-- A hunk reference of explain-relation: "<id>" or "<id>:<lines>", where the
-- lines are positions in the numbered list of the hunk, like "3-7,12".
-- Returns the id and the set of positions, or nil when it names none.
local function parse_hunk_ref(ref)
  if type(ref) ~= "string" then
    return nil, nil
  end
  local id, spec = ref:match("^%s*(%x+)%s*:(.+)$")
  if id == nil then
    return vim.trim(ref), nil
  end
  local picked = {}
  for part in spec:gmatch("[^,%s]+") do
    local from, to = part:match("^(%d+)%-(%d+)$")
    if from ~= nil then
      for index = tonumber(from), tonumber(to) do
        picked[index] = true
      end
    elseif part:match("^%d+$") then
      picked[tonumber(part)] = true
    end
  end
  return id, next(picked) ~= nil and picked or nil
end

-- Every relation in display order, numbered, with its level, the repos that
-- have files, and the number of each edge.
local function relation_list(data, names)
  local relations = {}
  for _, edge in ipairs(data.repos or {}) do
    table.insert(relations, { edge = edge, level = "repo" })
  end
  local file_repos = vim.deepcopy(names)
  for name, _ in pairs(data.files or {}) do
    if not vim.tbl_contains(file_repos, name) then
      table.insert(file_repos, name)
    end
  end
  for _, name in ipairs(file_repos) do
    for _, edge in ipairs((data.files or {})[name] or {}) do
      table.insert(relations, { edge = edge, level = "file", repo = name })
    end
  end
  local number_of = {}
  for index, relation in ipairs(relations) do
    number_of[relation.edge] = index
  end
  return relations, file_repos, number_of
end

-- Size of a character cell in inches for dot, and the gaps between nodes.
-- ranksep is in inches along the ranks: columns left to right, rows top to bottom.
M.graph = { col_inches = 0.1, row_inches = 0.2, ranksep = 1.4, ranksep_tb = 0.8, nodesep = 0.4 }

-- Runs dot on the nodes and edges ({from, to} as node indexes) and returns
-- the size of the graph and the center of each node, or nil when dot fails.
local function dot_layout(nodes, edges, rankdir)
  local g = M.graph
  local src = {
    "digraph G {",
    string.format("graph [rankdir=%s, nodesep=%.2f, ranksep=%.2f];", rankdir, g.nodesep, rankdir == "TB" and g.ranksep_tb or g.ranksep),
    'node [shape=box, fixedsize=true, label=""];',
  }
  for index, node in ipairs(nodes) do
    local width = (vim.fn.strdisplaywidth(node.name) + 4) * g.col_inches
    table.insert(src, string.format("n%d [width=%.2f, height=%.2f];", index, width, 3 * g.row_inches))
  end
  for _, edge in ipairs(edges) do
    table.insert(src, string.format("n%d -> n%d;", edge.from, edge.to))
  end
  table.insert(src, "}")
  local ok, result = pcall(function()
    return vim.system({ "dot", "-Tplain" }, { stdin = table.concat(src, "\n") }):wait(10000)
  end)
  if not ok or result.code ~= 0 then
    return nil
  end
  local layout = { nodes = {}, rankdir = rankdir }
  for line in result.stdout:gmatch("[^\n]+") do
    local f = vim.split(line, " ", { trimempty = true })
    if f[1] == "graph" then
      layout.width, layout.height = tonumber(f[3]), tonumber(f[4])
    elseif f[1] == "node" then
      layout.nodes[tonumber(f[2]:sub(2))] = { x = tonumber(f[3]), y = tonumber(f[4]) }
    end
  end
  if layout.width == nil or vim.tbl_count(layout.nodes) ~= #nodes then
    return nil
  end
  return layout
end

-- Box drawing character for the directions a line cell connects to.
local line_chars = {
  [1] = "│", [2] = "│", [3] = "│", [4] = "─", [8] = "─", [12] = "─",
  [5] = "╯", [9] = "╰", [6] = "╮", [10] = "╭",
  [7] = "┤", [11] = "├", [13] = "┴", [14] = "┬", [15] = "┼",
}
local UP, DOWN, LEFT, RIGHT = 1, 2, 4, 8

-- Draws the layout of dot on a grid of characters: a rounded box per node and
-- an arrow per edge with its number. dot places the nodes; each edge goes in
-- straight segments from its box to a free channel between the ranks and then
-- to the other box. Returns one row per line with its text, highlights in
-- bytes and the target of each cell.
local function draw_graph(nodes, edges, layout)
  local g = M.graph
  local function to_cell(x, y)
    return math.floor((layout.height - y) / g.row_inches + 0.5) + 2, math.floor(x / g.col_inches + 0.5) + 2
  end
  local chars, groups, targets, bits, owner = {}, {}, {}, {}, {}
  local height, width = 0, 0
  local function ensure(r)
    for i = height + 1, r do
      chars[i], groups[i], targets[i], bits[i], owner[i] = {}, {}, {}, {}, {}
    end
    height = math.max(height, r)
  end
  local function put(r, c, char, group, target)
    if r >= 1 and c >= 1 then
      ensure(r)
      width = math.max(width, c)
      chars[r][c], groups[r][c] = char, group
      if target ~= nil then
        targets[r][c] = target
      end
    end
  end
  local function bits_at(r, c)
    return bits[r] ~= nil and bits[r][c] or 0
  end

  local boxes = {}
  for index, node in ipairs(nodes) do
    local pos = layout.nodes[index]
    local r, c = to_cell(pos.x, pos.y)
    local w = vim.fn.strdisplaywidth(node.name) + 4
    local left = c - math.floor(w / 2)
    boxes[index] = { top = r - 1, bottom = r + 1, left = left, right = left + w - 1, row = r, col = left + math.floor(w / 2) }
    ensure(r + 1)
  end
  local function inside(box, r, c)
    return r >= box.top and r <= box.bottom and c >= box.left and c <= box.right
  end
  local function in_any_box(r, c)
    for _, box in ipairs(boxes) do
      if inside(box, r, c) then
        return true
      end
    end
    return false
  end

  -- A channel is free when no other edge runs along it.
  local function free_vertical(c, r1, r2)
    for r = math.min(r1, r2), math.max(r1, r2) do
      if bit.band(bits_at(r, c), UP + DOWN) ~= 0 then
        return false
      end
    end
    return true
  end
  local function free_horizontal(r, c1, c2)
    for c = math.min(c1, c2), math.max(c1, c2) do
      if bit.band(bits_at(r, c), LEFT + RIGHT) ~= 0 then
        return false
      end
    end
    return true
  end
  -- The free value closest to the middle of lo..hi, else the middle.
  local function pick(lo, hi, free)
    local mid = math.floor((lo + hi) / 2)
    for d = 0, hi - lo do
      for _, v in ipairs({ mid + d, mid - d }) do
        if v >= lo and v <= hi and free(v) then
          return v
        end
      end
    end
    return mid
  end
  -- The first free value from start on.
  local function first_free(start, free)
    for v = start, start + 20 do
      if free(v) then
        return v
      end
    end
    return start
  end

  -- Waypoints from a cell on the border of the source to a cell on the border
  -- of the target.
  local function route(s, t)
    if layout.rankdir == "LR" then
      if t.left > s.right + 2 then
        if s.row == t.row then
          return { { s.row, s.right }, { t.row, t.left } }
        end
        local x = pick(s.right + 1, t.left - 2, function(x)
          return free_vertical(x, s.row, t.row)
        end)
        return { { s.row, s.right }, { s.row, x }, { t.row, x }, { t.row, t.left } }
      end
      -- Backwards or in the same rank: below both boxes.
      local y = first_free(math.max(s.bottom, t.bottom) + 1, function(y)
        return free_horizontal(y, s.col, t.col)
      end)
      return { { s.bottom, s.col }, { y, s.col }, { y, t.col }, { t.bottom, t.col } }
    end
    if t.top > s.bottom + 2 then
      if s.col == t.col then
        return { { s.bottom, s.col }, { t.top, t.col } }
      end
      local y = pick(s.bottom + 1, t.top - 2, function(y)
        return free_horizontal(y, s.col, t.col)
      end)
      return { { s.bottom, s.col }, { y, s.col }, { y, t.col }, { t.top, t.col } }
    end
    -- Backwards or in the same rank: right of both boxes.
    local x = first_free(math.max(s.right, t.right) + 2, function(x)
      return free_vertical(x, s.row, t.row)
    end)
    return { { s.row, s.right }, { s.row, x }, { t.row, x }, { t.row, t.right } }
  end

  local function direction(a, b)
    if b[1] < a[1] then
      return UP
    elseif b[1] > a[1] then
      return DOWN
    elseif b[2] < a[2] then
      return LEFT
    end
    return RIGHT
  end

  local arrows, junctions, label_paths = {}, {}, {}
  for index, edge in ipairs(edges) do
    local source, target = boxes[edge.from], boxes[edge.to]
    if edge.from ~= edge.to then
      local points = route(source, target)
      local path = { points[1] }
      for i = 2, #points do
        local r, c = path[#path][1], path[#path][2]
        local tr, tc = points[i][1], points[i][2]
        while c ~= tc do
          c = c + (tc > c and 1 or -1)
          table.insert(path, { r, c })
        end
        while r ~= tr do
          r = r + (tr > r and 1 or -1)
          table.insert(path, { r, c })
        end
      end
      local first, last = nil, nil
      for i, cell in ipairs(path) do
        if first == nil and not inside(source, cell[1], cell[2]) then
          first = i
        end
        if not inside(target, cell[1], cell[2]) then
          last = i
        end
      end
      if first ~= nil and last ~= nil and first <= last then
        local drawn = {}
        for i = first, last do
          local cell = path[i]
          local r, c = cell[1], cell[2]
          if r >= 1 and c >= 1 and not in_any_box(r, c) then
            ensure(r)
            local value = 0
            if path[i - 1] ~= nil then
              value = bit.bor(value, direction(cell, path[i - 1]))
            end
            if path[i + 1] ~= nil then
              value = bit.bor(value, direction(cell, path[i + 1]))
            end
            bits[r][c] = bit.bor(bits[r][c] or 0, value)
            owner[r][c] = owner[r][c] or index
            targets[r][c] = targets[r][c] or edge.target
            table.insert(drawn, cell)
          end
        end
        local tip = path[last]
        local dir = direction(tip, path[last + 1])
        table.insert(arrows, { tip[1], tip[2], ({ [UP] = "▲", [DOWN] = "▼", [LEFT] = "◀", [RIGHT] = "▶" })[dir], edge.target })
        if first > 1 then
          table.insert(junctions, { path[first - 1], source })
        end
        table.insert(label_paths, { index = index, cells = drawn, text = "[" .. edge.number .. "]", target = edge.target })
      end
    end
  end

  for r = 1, height do
    for c, value in pairs(bits[r]) do
      put(r, c, line_chars[value] or "─", "AgentDiffRelLabel")
    end
  end
  local taken = {}
  for _, arrow in ipairs(arrows) do
    put(arrow[1], arrow[2], arrow[3], "AgentDiffRelLabel", arrow[4])
    taken[arrow[1] .. ":" .. arrow[2]] = true
  end

  for index, node in ipairs(nodes) do
    local box = boxes[index]
    for c = box.left, box.right do
      local top, bottom = "─", "─"
      if c == box.left then
        top, bottom = "╭", "╰"
      elseif c == box.right then
        top, bottom = "╮", "╯"
      end
      put(box.top, c, top, "AgentDiffCard", node.target)
      put(box.bottom, c, bottom, "AgentDiffCard", node.target)
    end
    put(box.row, box.left, "│", "AgentDiffCard", node.target)
    put(box.row, box.right, "│", "AgentDiffCard", node.target)
    local c = box.left + 1
    for char in (" " .. node.name .. " "):gmatch("[%z\1-\127\194-\244][\128-\191]*") do
      put(box.row, c, char, "AgentDiffNode", node.target)
      c = c + 1
    end
  end

  -- Where a line leaves a box, its border gets a junction.
  for _, junction in ipairs(junctions) do
    local cell, box = junction[1], junction[2]
    local r, c = cell[1], cell[2]
    local char = nil
    if c > box.left and c < box.right then
      char = r == box.bottom and "┬" or (r == box.top and "┴" or nil)
    elseif r > box.top and r < box.bottom then
      char = c == box.right and "├" or (c == box.left and "┤" or nil)
    end
    if char ~= nil then
      put(r, c, char, "AgentDiffCard")
    end
  end

  -- The number of each edge near the middle of its own line. It only covers
  -- empty cells and straight horizontal cells of the same edge.
  for _, label in ipairs(label_paths) do
    local cells = label.cells
    local order = {}
    for i = 1, #cells do
      table.insert(order, i)
    end
    local middle = (#cells + 1) / 2
    table.sort(order, function(a, b)
      return math.abs(a - middle) < math.abs(b - middle)
    end)
    local half = math.floor(#label.text / 2)
    for _, i in ipairs(order) do
      local r, start = cells[i][1], cells[i][2] - half
      local free = start >= 1
      for k = 0, #label.text - 1 do
        local c = start + k
        local key = r .. ":" .. c
        local empty = chars[r][c] == nil
        local own = owner[r][c] == label.index and (bits_at(r, c) == LEFT + RIGHT or c == cells[i][2])
        if not free or taken[key] or in_any_box(r, c) or not (empty or own) then
          free = false
        end
      end
      if free then
        for k = 0, #label.text - 1 do
          put(r, start + k, label.text:sub(k + 1, k + 1), "AgentDiffCardTitle", label.target)
          taken[r .. ":" .. (start + k)] = true
        end
        break
      end
    end
  end

  local rows = {}
  for r = 1, height do
    local parts, marks, last_col, bytes = {}, {}, 0, 0
    for c = 1, width do
      if chars[r][c] ~= nil then
        last_col = c
      end
    end
    for c = 1, last_col do
      local char = chars[r][c] or " "
      if groups[r][c] ~= nil then
        table.insert(marks, { bytes, bytes + #char, groups[r][c] })
      end
      table.insert(parts, char)
      bytes = bytes + #char
    end
    table.insert(rows, { text = table.concat(parts), marks = marks, cells = targets[r] })
  end
  while #rows > 0 and rows[1].text == "" do
    table.remove(rows, 1)
  end
  while #rows > 0 and rows[#rows].text == "" do
    table.remove(rows)
  end
  return rows
end

-- Lays out a graph left to right, or top to bottom when that does not fit.
-- Returns nil when dot is not installed or fails.
local function graph_rows(nodes, edges, max_width)
  if #nodes == 0 or vim.fn.executable("dot") == 0 then
    return nil
  end
  local layout = dot_layout(nodes, edges, "LR")
  if layout ~= nil and layout.width / M.graph.col_inches > max_width then
    layout = dot_layout(nodes, edges, "TB") or layout
  end
  if layout == nil then
    return nil
  end
  return draw_graph(nodes, edges, layout)
end

-- Writes the relations as an SVG graph with dot and returns its path.
local function relations_svg(buf, data)
  local names, files_of = diff_layout(buf)
  local relations, file_repos, number_of = relation_list(data, names)
  local function quote(text)
    return '"' .. tostring(text or ""):gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", " ") .. '"'
  end
  local src = {
    "digraph G {",
    'graph [rankdir=LR, fontname="Helvetica", bgcolor="#0d1117", fontcolor="#c9d1d9", color="#30363d", nodesep=0.4, ranksep=1.2, pad=0.4];',
    'node [shape=box, style="rounded,filled", fillcolor="#161b22", color="#388bfd", fontcolor="#c9d1d9", fontname="Helvetica"];',
    'edge [color="#d2a8ff", fontcolor="#d2a8ff", fontname="Helvetica", fontsize=10];',
  }
  local function section(id, title, nodes, edges)
    table.insert(src, "subgraph cluster_" .. id .. " {")
    table.insert(src, "label=" .. quote(title) .. ";")
    local ids = {}
    local function node(name)
      if ids[name] == nil then
        ids[name] = quote(id .. ":" .. name)
        table.insert(src, ids[name] .. " [label=" .. quote(name) .. "];")
      end
      return ids[name]
    end
    for _, name in ipairs(nodes) do
      node(name)
    end
    for _, edge in ipairs(edges) do
      local label = "[" .. (number_of[edge] or "?") .. "] " .. (edge.label or "")
      table.insert(src, node(edge.from) .. " -> " .. node(edge.to) .. " [label=" .. quote(label) .. ", tooltip=" .. quote(edge.detail or edge.label) .. "];")
    end
    table.insert(src, "}")
  end
  section("repos", "repos", names, data.repos or {})
  for index, name in ipairs(file_repos) do
    section("files" .. index, "archivos · " .. name, files_of[name] or {}, (data.files or {})[name] or {})
  end
  table.insert(src, "}")
  local path = vim.fn.stdpath("cache") .. "/agent-diff-relations.svg"
  local ok, result = pcall(function()
    return vim.system({ "dot", "-Tsvg", "-o", path }, { stdin = table.concat(src, "\n") }):wait(10000)
  end)
  if not ok or result.code ~= 0 then
    return nil, ok and result.stderr or tostring(result)
  end
  return path
end

-- Builds the content of the relations window: a tree overview, then one card
-- per relation with its explanation and the hunks it talks about.
-- Returns lines, highlights, the target of each line and the card rows.
local function relations_content(buf, data, width)
  local view = views[buf]
  local store = M.explanations[explain_key(view)] or {}
  local lines, marks, targets, cards = {}, {}, {}, {}
  local function add(text, target)
    table.insert(lines, text)
    targets[#lines] = target
    return #lines
  end
  local function hl(row, from, to, group)
    table.insert(marks, { row = row, col = from, end_col = to, group = group })
  end
  local function line_hl(row, group)
    table.insert(marks, { row = row, line = group })
  end

  local names = diff_layout(buf)
  local all_hunks = hunks_of(buf)
  local hunk_by_id = {}
  for _, hunk in ipairs(all_hunks) do
    hunk_by_id[hunk.id] = hunk
  end

  local relations, file_repos, number_of = relation_list(data, names)

  add(" ]] [[ relación   <CR> ir a la relación o al archivo en el diff   o abrir el grafo en el navegador   q cerrar")
  hl(#lines - 1, 0, #lines[#lines], "AgentDiffLineNr")
  add("")

  -- Overview: one tree per level, nodes as colored labels.
  local function tree(title, rows, repo)
    local row = add(" " .. title)
    hl(row - 1, 0, #lines[row], "Title")
    for _, item in ipairs(rows) do
      local text, target
      if item.kind == "node" then
        text = "   " .. " " .. item.name .. " "
        target = repo and { kind = "file", repo = repo, path = item.name } or { kind = "repo", repo = item.name }
      else
        text = "   " .. item.prefix .. item.connector .. " " .. item.name .. " "
        target = { kind = "card", number = number_of[item.edge] }
      end
      local node_start = #text - #item.name - 2
      if item.kind == "edge" then
        text = text .. (item.seen and "  ↺" or "") .. "  [" .. (number_of[item.edge] or "?") .. "] " .. (item.edge.label or "")
      elseif item.alone then
        text = text .. "  sin relaciones"
      end
      local r = add(text, target)
      hl(r - 1, 3, node_start, "AgentDiffLineNr")
      hl(r - 1, node_start, node_start + #item.name + 2, "AgentDiffNode")
      if #text > node_start + #item.name + 2 then
        hl(r - 1, node_start + #item.name + 2, #text, item.kind == "edge" and "AgentDiffRelLabel" or "AgentDiffLineNr")
      end
    end
    add("")
  end
  -- A graph of the nodes that have a relation, drawn from the layout of dot
  -- and followed by the list of its edges. Without dot, the tree.
  local function graph(title, edges, repo)
    local nodes, index_of, graph_edges = {}, {}, {}
    local function node(name)
      if index_of[name] == nil then
        table.insert(nodes, { name = name, target = repo and { kind = "file", repo = repo, path = name } or { kind = "repo", repo = name } })
        index_of[name] = #nodes
      end
      return index_of[name]
    end
    for _, edge in ipairs(edges) do
      local number = number_of[edge]
      table.insert(graph_edges, { from = node(edge.from), to = node(edge.to), number = number, target = { kind = "card", number = number } })
    end
    local rows = graph_rows(nodes, graph_edges, width - 6)
    if rows == nil then
      tree(title, relation_rows(edges, {}), repo)
      return
    end
    local row = add(" " .. title)
    hl(row - 1, 0, #lines[row], "Title")
    add("")
    local prefix = "   "
    for _, item in ipairs(rows) do
      local r = add(prefix .. item.text, { kind = "grid", cells = item.cells, offset = #prefix })
      for _, mark in ipairs(item.marks) do
        hl(r - 1, #prefix + mark[1], #prefix + mark[2], mark[3])
      end
    end
    add("")
    for _, edge in ipairs(edges) do
      local number = number_of[edge]
      local head = string.format("   [%d] %s ──▶ %s", number, edge.from, edge.to)
      local r = add(head .. "   " .. (edge.label or ""), { kind = "card", number = number })
      hl(r - 1, 0, #head, "AgentDiffLineNr")
      hl(r - 1, #head, #lines[r], "AgentDiffRelLabel")
    end
    add("")
  end
  -- Cards.
  -- A hunk with only the lines the agent named, else only its changed lines.
  -- A ⋯ marks the lines left out between two shown ones.
  local function hunk_lines(hunk, picked)
    local repo = name_of(view, hunk.root)
    local target = { kind = "file", repo = repo, path = hunk.path }
    local r = add("  ── " .. repo .. "/" .. hunk.path, target)
    hl(r - 1, 0, #lines[r], "AgentDiffFile")
    if store[hunk.id] then
      r = add("   ✎ " .. store[hunk.id], target)
      hl(r - 1, 0, #lines[r], "AgentDiffRelLabel")
    end
    r = add("  " .. hunk.header, target)
    line_hl(r - 1, "AgentDiffHunk")
    local shown_any, skipped = false, false
    for index, body in ipairs(hunk.body) do
      local first = body:sub(1, 1)
      local keep
      if picked ~= nil then
        keep = picked[index] == true
      else
        keep = first == "+" or first == "-"
      end
      if not keep then
        skipped = true
        goto continue
      end
      if skipped and shown_any then
        r = add("  ⋯", target)
        hl(r - 1, 0, #lines[r], "AgentDiffLineNr")
      end
      skipped, shown_any = false, true
      r = add("  " .. body, target)
      if first == "+" then
        line_hl(r - 1, "AgentDiffAdd")
        hl(r - 1, 2, 3, "AgentDiffAddSign")
      elseif first == "-" then
        line_hl(r - 1, "AgentDiffDelete")
        hl(r - 1, 2, 3, "AgentDiffDeleteSign")
      end
      ::continue::
    end
    add("", target)
  end

  local function card(index, relation)
    local edge = relation.edge
    local where = relation.level == "repo" and "repos" or relation.repo
    local title = string.format(" %d · %s  ──▶  %s   (%s)", index, edge.from, edge.to, where)
    local inner = math.max(width - 4, vim.fn.strdisplaywidth(title) + 2)
    local top = add("╭" .. string.rep("─", inner) .. "╮", { kind = "card", number = index })
    cards[index] = top
    local r = add("│" .. title .. string.rep(" ", inner - vim.fn.strdisplaywidth(title)) .. "│", { kind = "card", number = index })
    hl(r - 1, 0, #lines[r], "AgentDiffCard")
    hl(r - 1, #"│", #lines[r] - #"│", "AgentDiffCardTitle")
    hl(top - 1, 0, #lines[top], "AgentDiffCard")
    r = add("╰" .. string.rep("─", inner) .. "╯", { kind = "card", number = index })
    hl(r - 1, 0, #lines[r], "AgentDiffCard")
    for _, text in ipairs(wrap_text(edge.detail or edge.label or "", width - 6)) do
      r = add("   " .. text, { kind = "card", number = index })
      hl(r - 1, 0, #lines[r], "AgentDiffRelLabel")
    end
    add("")

    -- The hunks the agent named, else the hunks of both files.
    local shown = {}
    for _, ref in ipairs(type(edge.hunks) == "table" and edge.hunks or {}) do
      local id, picked = parse_hunk_ref(ref)
      if id ~= nil and hunk_by_id[id] ~= nil then
        table.insert(shown, { hunk_by_id[id], picked })
      end
    end
    if #shown == 0 and relation.level == "file" then
      local root = root_of_name(view, relation.repo)
      for _, hunk in ipairs(all_hunks) do
        if hunk.root == root and (hunk.path == edge.from or hunk.path == edge.to) then
          table.insert(shown, { hunk, nil })
        end
      end
    end
    if #shown == 0 then
      r = add("   (el agente no indicó bloques del diff para esta relación)")
      hl(r - 1, 0, #lines[r], "AgentDiffLineNr")
      add("")
    end
    for _, item in ipairs(shown) do
      hunk_lines(item[1], item[2])
    end
  end

  -- First the repos, their graph and their cards, then the files of each
  -- repo the same way. Sections without relations are left out.
  local first_section = true
  local function section(title, edges, repo, level)
    if #edges == 0 then
      return
    end
    if not first_section then
      local r = add(" " .. string.rep("━", math.max(width - 4, 10)))
      hl(r - 1, 0, #lines[r], "AgentDiffCard")
      add("")
    end
    first_section = false
    graph(title, edges, repo)
    for index, relation in ipairs(relations) do
      if relation.level == level and relation.repo == repo then
        card(index, relation)
      end
    end
  end
  section("REPOS", data.repos or {}, nil, "repo")
  for _, name in ipairs(file_repos) do
    section("ARCHIVOS · " .. name, (data.files or {})[name] or {}, name, "file")
  end
  if #relations == 0 then
    local r = add("   No hay relaciones entre los repos ni entre los archivos del diff.")
    hl(r - 1, 0, #lines[r], "AgentDiffLineNr")
  end
  return lines, marks, targets, cards
end

-- Moves to the file or repo title in the diff.
local function relation_jump(buf, target)
  local view = views[buf]
  local win = vim.fn.bufwinid(buf)
  if win == -1 then
    return
  end
  if target.kind == "file" then
    local root = root_of_name(view, target.repo)
    for _, item in ipairs(changed_files(buf)) do
      if item.root == root and item.path == target.path then
        jump_to_file(buf, item)
        return
      end
    end
  elseif target.kind == "repo" then
    local root = root_of_name(view, target.repo)
    vim.api.nvim_set_current_win(win)
    for index, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      if line == repo_marker .. (root or "") then
        vim.fn.winrestview({ topline = index, lnum = index, col = 0 })
        return
      end
    end
  end
end

local ns_relations = vim.api.nvim_create_namespace("agent_diff_relations")

-- Opens the relations in a large floating window, like the <leader>55
-- terminal, that can be navigated like a normal buffer.
-- With opts.inline the relations replace the diff in its window and q puts
-- the diff back.
function M.open_relations(buf, opts)
  opts = opts or {}
  local view = views[buf]
  if view == nil then
    return
  end
  local stored = M.relations[explain_key(view)]
  if stored == nil then
    vim.notify("No hay relaciones para este diff. <leader>gR se las pide al agente", vim.log.levels.INFO)
    return
  end
  local stale = false
  local current = {}
  for _, hunk in ipairs(hunks_of(buf)) do
    current[hunk.id] = true
    stale = stale or not stored.ids[hunk.id]
  end
  for id, _ in pairs(stored.ids) do
    stale = stale or not current[id]
  end

  local inline_win = nil
  if opts.inline then
    if view.inline_relations ~= nil then
      view.inline_relations.close()
    end
    inline_win = vim.fn.bufwinid(buf)
    if inline_win == -1 then
      vim.notify("El diff no está abierto en una ventana", vim.log.levels.WARN)
      return
    end
  end
  local width = inline_win and vim.api.nvim_win_get_width(inline_win) - 2 or math.floor(vim.o.columns * 0.9)
  local height = math.floor(vim.o.lines * 0.85)
  local lines, marks, targets, cards = relations_content(buf, stored.data, width)

  local rbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[rbuf].bufhidden = "wipe"
  vim.api.nvim_buf_set_lines(rbuf, 0, -1, false, lines)
  vim.bo[rbuf].modifiable = false
  vim.bo[rbuf].filetype = "agentrelations"
  for _, mark in ipairs(marks) do
    if mark.line ~= nil then
      vim.api.nvim_buf_set_extmark(rbuf, ns_relations, mark.row, 0, { line_hl_group = mark.line, priority = 10 })
    else
      vim.api.nvim_buf_set_extmark(rbuf, ns_relations, mark.row, mark.col, { end_col = mark.end_col, hl_group = mark.group, priority = 100, strict = false })
    end
  end

  local title = stale and " Relaciones · desactualizado, <leader>gR para pedirlas de nuevo " or " Relaciones "
  local rwin, close
  if inline_win ~= nil then
    rwin = inline_win
    local saved = {}
    for _, name in ipairs({ "statuscolumn", "number", "cursorline", "conceallevel", "winbar" }) do
      saved[name] = vim.wo[rwin][name]
    end
    -- The diff stays loaded, and refreshing, while it is hidden.
    vim.bo[buf].bufhidden = "hide"
    vim.api.nvim_win_set_buf(rwin, rbuf)
    vim.api.nvim_set_current_win(rwin)
    vim.wo[rwin].statuscolumn = ""
    vim.wo[rwin].number = false
    vim.wo[rwin].conceallevel = 0
    vim.wo[rwin].winbar = "%#AgentDiffCardTitle#" .. title:gsub("%%", "%%%%") .. "%*"
    close = function()
      if view.inline_relations == nil or view.inline_relations.rbuf ~= rbuf then
        return
      end
      view.inline_relations = nil
      if vim.api.nvim_buf_is_valid(buf) then
        if vim.api.nvim_win_is_valid(rwin) and vim.api.nvim_win_get_buf(rwin) == rbuf then
          vim.api.nvim_win_set_buf(rwin, buf)
          for name, value in pairs(saved) do
            vim.wo[rwin][name] = value
          end
        end
        vim.bo[buf].bufhidden = "hide"
      end
    end
    view.inline_relations = { rbuf = rbuf, close = close }
    -- If the relations go away some other way, the hidden diff goes too.
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = rbuf,
      once = true,
      callback = function()
        if view.inline_relations ~= nil and view.inline_relations.rbuf == rbuf then
          view.inline_relations = nil
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(buf) and vim.fn.bufwinid(buf) == -1 then
              stop_view(buf)
              pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end
          end)
        end
      end,
    })
  else
    rwin = vim.api.nvim_open_win(rbuf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = math.floor((vim.o.lines - height) / 2) - 1,
      col = math.floor((vim.o.columns - width) / 2),
      border = "rounded",
      title = title,
      title_pos = "center",
      style = "minimal",
    })
    close = function()
      if vim.api.nvim_win_is_valid(rwin) then
        vim.api.nvim_win_close(rwin, true)
      end
    end
  end
  vim.wo[rwin].wrap = false
  vim.wo[rwin].cursorline = true
  vim.cmd("stopinsert")

  M.relations_window = { buf = rbuf, win = rwin, targets = targets, cards = cards, inline = inline_win ~= nil }
  local function goto_card(step)
    local row = vim.api.nvim_win_get_cursor(rwin)[1]
    local found = nil
    for _, card_row in ipairs(cards) do
      if (step > 0 and card_row > row) or (step < 0 and card_row < row) then
        if found == nil or (step > 0 and card_row < found) or (step < 0 and card_row > found) then
          found = card_row
        end
      end
    end
    if found ~= nil then
      vim.api.nvim_win_set_cursor(rwin, { found, 0 })
      vim.cmd("normal! zt")
    end
  end
  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = rbuf, nowait = true, silent = true })
  end
  map("q", close)
  map("<Esc>", close)
  map("]]", function()
    goto_card(1)
  end)
  map("[[", function()
    goto_card(-1)
  end)
  map("<Tab>", function()
    goto_card(1)
  end)
  map("<S-Tab>", function()
    goto_card(-1)
  end)
  map("<CR>", function()
    local target = targets[vim.api.nvim_win_get_cursor(rwin)[1]]
    if target ~= nil and target.kind == "grid" then
      target = target.cells[vim.fn.virtcol(".") - target.offset]
    end
    if target == nil then
      return
    end
    if target.kind == "card" then
      local row = cards[target.number]
      if row ~= nil then
        vim.api.nvim_win_set_cursor(rwin, { row, 0 })
        vim.cmd("normal! zt")
      end
      return
    end
    close()
    relation_jump(buf, target)
  end)
  map("o", function()
    local path, err = relations_svg(buf, stored.data)
    if path == nil then
      vim.notify("No se pudo dibujar el grafo con dot: " .. (err or ""), vim.log.levels.ERROR)
      return
    end
    vim.ui.open(path)
  end)
  return rbuf, rwin
end

-- For the explain-relation skill: reads a JSON file
-- {"repos": [edge], "files": {"<repo>": [edge]}} with edges
-- {"from", "to", "label", "detail", "hunks"}, stores it and opens the window.
function _G.agent_diff_relations(session, path)
  local buf, view = view_for(given_value(session))
  if buf == nil then
    return "ERROR: no hay un diff abierto en nvim"
  end
  local ok, data = pcall(vim.json.decode, read_file(path) or "")
  if not ok or type(data) ~= "table" then
    return "ERROR: el JSON no es válido"
  end
  local function valid_edges(list)
    if list == nil then
      return true
    end
    if type(list) ~= "table" then
      return false
    end
    for _, edge in ipairs(list) do
      if type(edge) ~= "table" or type(edge.from) ~= "string" or type(edge.to) ~= "string" then
        return false
      end
    end
    return true
  end
  if not valid_edges(data.repos) or (data.files ~= nil and type(data.files) ~= "table") then
    return "ERROR: cada relación necesita from y to como texto"
  end
  local file_count = 0
  for _, list in pairs(data.files or {}) do
    if not valid_edges(list) then
      return "ERROR: cada relación necesita from y to como texto"
    end
    file_count = file_count + #list
  end
  local ids = {}
  local unknown = {}
  for _, hunk in ipairs(hunks_of(buf)) do
    ids[hunk.id] = true
  end
  local function check_hunks(list)
    for _, edge in ipairs(list or {}) do
      for _, ref in ipairs(type(edge.hunks) == "table" and edge.hunks or {}) do
        local id = parse_hunk_ref(ref)
        if not ids[id] then
          table.insert(unknown, tostring(ref))
        end
      end
    end
  end
  check_hunks(data.repos)
  for _, list in pairs(data.files or {}) do
    check_hunks(list)
  end
  M.relations[explain_key(view)] = { data = data, ids = ids }
  save_state("relations", explain_key(view), M.relations[explain_key(view)])
  vim.schedule(function()
    if views[buf] ~= nil then
      -- Where the user looked at them last: in the diff window or the float.
      M.open_relations(buf, { inline = view.inline_relations ~= nil })
    end
  end)
  local result = string.format("ok: %d relaciones entre repos y %d entre archivos", #(data.repos or {}), file_count)
  if #unknown > 0 then
    result = result .. ", ids de bloques desconocidos: " .. table.concat(unknown, " ")
  end
  return result
end

M.relation_rows = relation_rows
M.relations_content = relations_content
M.parent_branch = parent_branch
M.pick_base = pick_base
M.graph_rows = graph_rows
M.relations_svg = relations_svg
M.repo_name = repo_name
M.hunks_of = hunks_of
M.ask_agent = ask_agent

-- Listens on the fixed socket unless another live nvim already owns it.
function M.start_server()
  vim.fn.mkdir(state_dir, "p")
  if vim.uv.fs_stat(M.socket_path) ~= nil then
    local ok, chan = pcall(vim.fn.sockconnect, "pipe", M.socket_path, { rpc = true })
    if ok and chan > 0 then
      vim.fn.chanclose(chan)
      return false
    end
    os.remove(M.socket_path)
  end
  return pcall(vim.fn.serverstart, M.socket_path)
end

M.views = views
M.location_at_cursor = location_at_cursor
M.changed_files = changed_files
M.pick_file = pick_file

-- Keep the diff at its share of the screen when the terminal is resized.
vim.api.nvim_create_autocmd("VimResized", {
  group = vim.api.nvim_create_augroup("agent-diff-resize", { clear = true }),
  callback = function()
    for buf, view in pairs(views) do
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        vim.api.nvim_win_set_width(win, M.window_width())
      end
      view.last_text = nil
      refresh(buf)
    end
  end,
})

vim.api.nvim_create_user_command("AgentDiff", function(opts)
  local mode = opts.fargs[1] == "work" and "work" or "pr"
  if opts.fargs[2] ~= nil then
    M.show({ mode = mode, cwd = vim.fn.fnamemodify(opts.fargs[2], ":p"), focus = true })
  else
    M.show_for_current(mode)
  end
end, {
  nargs = "*",
  complete = function(_, line)
    if #vim.split(line, "%s+") <= 2 then
      return { "work", "pr" }
    end
    return vim.fn.getcompletion("", "dir")
  end,
  desc = "Show the agent diff in the banner window: AgentDiff [work|pr] [path]",
})

vim.keymap.set("n", "<leader>gd", function()
  M.show_for_current("work")
end, { desc = "Agent [g]it [d]iff of uncommitted changes" })

vim.keymap.set("n", "<leader>gp", function()
  M.show_for_current("pr")
end, { desc = "Agent [g]it diff of the whole [p]R" })

-- Opens again what the diff window of the terminal's session showed last,
-- with its explanations, sketch messages or explain-and-graph document.
vim.keymap.set("n", "<leader>gL", function()
  local session, socket = terminal_session(vim.api.nvim_get_current_buf())
  if session == nil then
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local win_session, win_socket = terminal_session(vim.api.nvim_win_get_buf(win))
      if win_session ~= nil then
        session, socket = win_session, win_socket
        break
      end
    end
  end
  if not M.restore_window(session, socket) then
    vim.notify("agent diff: no hay nada guardado para la sesión " .. tostring(session), vim.log.levels.WARN)
  end
end, { desc = "Agent [g]it diff: open the [L]ast view of the session again" })

if not vim.tbl_contains(vim.v.argv, "--headless") then
  M.start_server()
end

return M
