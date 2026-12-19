-- Extra tmux sockets: lets the <leader>st picker show, one at a time, the
-- workspace tmux socket of nvim plus other sockets, local (another socket file
-- on this laptop, to split the work) or remote (the socket of another laptop,
-- reached over ssh).
--
-- It is an extra. keymaps.lua only loads this module when the per-laptop file
-- lua/local/servers.lua (ignored by git) lists extra sockets:
--
--   return {
--     name = "server 1",
--     extra_tmux_servers = {
--       { name = "trabajo", socket = "~/.local/state/nvim/workspace-tmux/trabajo.sock" },
--       { name = "server 2", ssh = "user@100.x.y.z" },
--     },
--   }
--
-- An entry with ssh is remote (its socket defaults to the workspace socket of
-- that laptop); an entry with only socket is local. The picker shows them as
-- "tmux socket N (local)" or "(remoto)", N being the position: the workspace
-- socket of this nvim is 1 and the entries follow in order.
--
-- Without that file, or with extra_tmux_servers = nil, nothing here runs and
-- the picker stays as it was.
--
-- A remote laptop can be off or unreachable at any time, so:
--   - nothing remote blocks nvim: the session list comes in the background,
--     ssh gives up connecting after 2 seconds and every call has a hard timeout
--   - after a failure the server is skipped for a while instead of retrying on
--     every picker
--   - a remote terminal that loses its connection says so; the tmux session
--     keeps running on its laptop

local M = {}

local uv = vim.uv or vim.loop

-- How long a failed server is skipped before trying again.
local OFFLINE_MS = 30000
local CONNECT_TIMEOUT_S = 2
local LIST_TIMEOUT_MS = 8000
local COMMAND_TIMEOUT_MS = 4000
-- A non-interactive ssh shell may not have Homebrew on PATH.
local REMOTE_PATH = "export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH"
local DEFAULT_SOCKET = "~/.local/state/nvim/workspace-tmux/workspace-init.sock"
-- Buffers and panes of a remote session carry this instead of a socket path.
local PREFIX = "rdx-remote://"

-- servers: the remote entries. locals: the extra local sockets. order: every
-- extra entry in the order of the config, as { name, kind }.
local config = { name = "server 1", servers = {}, locals = {}, order = {} }
local state = {} -- per server: sessions, offline_until, fetching, error

function M.setup(opts)
  config.name = opts.name or config.name
  config.servers = {}
  config.locals = {}
  config.order = {}
  for _, server in ipairs(opts.extra_tmux_servers or {}) do
    if type(server) == "table" and server.name and server.ssh then
      table.insert(config.servers, {
        name = server.name,
        ssh = server.ssh,
        socket = server.socket or DEFAULT_SOCKET,
      })
      table.insert(config.order, { name = server.name, kind = "remote" })
      state[server.name] = state[server.name] or { sessions = {}, offline_until = 0 }
    elseif type(server) == "table" and server.name and server.socket then
      local path = vim.fn.expand(server.socket)
      vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
      config.locals[server.name] = path
      table.insert(config.order, { name = server.name, kind = "local" })
    end
  end
  return M
end

function M.enabled()
  return #config.order > 0
end

-- "local" for the workspace socket and the extra local sockets, "remote" for
-- the ssh ones.
function M.kind(name)
  for _, entry in ipairs(config.order) do
    if entry.name == name then
      return entry.kind
    end
  end
  return "local"
end

-- Socket file of an extra local socket; nil for the workspace socket and the
-- remote ones.
function M.local_socket(name)
  return config.locals[name]
end

function M.local_name()
  return config.name
end

function M.is_remote(socket_path)
  return type(socket_path) == "string" and socket_path:sub(1, #PREFIX) == PREFIX
end

local function server_of(socket_path)
  local name = socket_path:sub(#PREFIX + 1)
  for _, server in ipairs(config.servers) do
    if server.name == name then
      return server
    end
  end
  return nil
end

-- ssh options go before the host and the remote command after it.
local function ssh_command(server, options, remote)
  local cmd = {
    "ssh",
    "-o", "BatchMode=yes",
    "-o", "ConnectTimeout=" .. CONNECT_TIMEOUT_S,
    "-o", "ServerAliveInterval=5",
    "-o", "ServerAliveCountMax=2",
    -- One connection shared by every call to the same server.
    "-o", "ControlMaster=auto",
    "-o", "ControlPath=" .. vim.fn.stdpath("state") .. "/rdx-ssh-%C",
    "-o", "ControlPersist=120",
  }
  vim.list_extend(cmd, options or {})
  table.insert(cmd, server.ssh)
  vim.list_extend(cmd, remote or {})
  return cmd
end

-- The socket as a shell word on the remote side, with ~ as $HOME.
local function remote_socket(server)
  local socket = server.socket
  if socket:sub(1, 2) == "~/" then
    return '"$HOME/' .. socket:sub(3):gsub('"', '\\"') .. '"'
  end
  return vim.fn.shellescape(socket)
end

local function now()
  return uv.now()
end

local function mark_offline(server, message)
  local s = state[server.name]
  s.offline_until = now() + OFFLINE_MS
  s.error = message
  s.sessions = {}
end

-- Lists every pane with its history, then the sessions and the clients, in
-- one ssh call. Records start with \030 so pane text cannot be mistaken for them.
local LIST_SCRIPT = [[
%s
S=%s
printf '\036H\t%%s\n' "$(hostname -s 2>/dev/null || hostname)"
printf '\036U\t%%s\n' "$(id -un)"
printf '\036V\t%%s\n' "$(tmux -V 2>/dev/null)"
[ -S "$S" ] || exit 0
printf '\036T\t%%s\n' "$(tmux -S "$S" display-message -p '#{start_time}' 2>/dev/null)"
tmux -S "$S" list-panes -a -F '#{session_name}	#{window_id}	#{window_index}	#{window_name}	#{pane_id}	#{pane_current_command}' |
while IFS= read -r line; do
  printf '\036P\t%%s\n' "$line"
  id=$(printf '%%s\n' "$line" | cut -f5)
  tmux -S "$S" capture-pane -p -S - -t "$id"
done
printf '\036S\n'
tmux -S "$S" list-sessions -F '#{session_name}	#{session_last_attached}	#{session_created}'
printf '\036C\n'
tmux -S "$S" list-clients -F '#{client_session}	#{client_activity}'
]]

local function parse_listing(server, output)
  local socket_path = PREFIX .. server.name
  local panes, last_used = {}, {}
  local current, section = nil, nil
  for _, line in ipairs(vim.split(output, "\n", { plain = true })) do
    if line:sub(1, 1) == "\030" then
      local kind = line:sub(2, 2)
      if kind == "P" then
        local session_name, window_id, window_index, window_name, pane_id, command =
          line:sub(4):match("^([^\t]+)\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]+)\t([^\t]*)$")
        current = nil
        if session_name ~= nil then
          current = {
            socket_path = socket_path,
            server = server.name,
            session_name = session_name,
            window_id = window_id,
            window_index = window_index,
            window_name = window_name,
            pane_id = pane_id,
            command = command,
            lines = {},
          }
          table.insert(panes, current)
        end
        section = "pane"
      elseif kind == "H" or kind == "U" or kind == "V" or kind == "T" then
        local field = ({ H = "hostname", U = "user", V = "tmux", T = "start_time" })[kind]
        state[server.name][field] = vim.trim(line:sub(4))
        section, current = nil, nil
      elseif kind == "S" then
        section, current = "sessions", nil
      elseif kind == "C" then
        section, current = "clients", nil
      end
    elseif section == "pane" and current ~= nil then
      table.insert(current.lines, line)
    elseif section == "sessions" then
      local name, attached, created = line:match("^(.*)\t(%d*)\t(%d*)$")
      if name ~= nil then
        last_used[name] = math.max(tonumber(attached) or 0, tonumber(created) or 0)
      end
    elseif section == "clients" then
      local name, activity = line:match("^(.*)\t(%d*)$")
      if name ~= nil then
        last_used[name] = math.max(last_used[name] or 0, tonumber(activity) or 0)
      end
    end
  end

  -- Same shape as workspace_tmux_build_sessions in keymaps.lua: one entry per
  -- session, its panes by window, most recently used first.
  local sessions, by_name = {}, {}
  for _, pane in ipairs(panes) do
    while #pane.lines > 0 and not pane.lines[#pane.lines]:match("%S") do
      table.remove(pane.lines)
    end
    pane.lower_lines = {}
    for index, text in ipairs(pane.lines) do
      pane.lower_lines[index] = text:lower()
    end
    local session = by_name[pane.session_name]
    if session == nil then
      session = {
        name = pane.session_name,
        label = server.name .. " / " .. pane.session_name,
        remote = server.name,
        panes = {},
      }
      by_name[pane.session_name] = session
      table.insert(sessions, session)
    end
    table.insert(session.panes, pane)
  end
  for _, session in ipairs(sessions) do
    table.sort(session.panes, function(a, b)
      return tonumber(a.window_index) < tonumber(b.window_index)
    end)
  end
  table.sort(sessions, function(a, b)
    local used_a, used_b = last_used[a.name] or 0, last_used[b.name] or 0
    if used_a ~= used_b then
      return used_a > used_b
    end
    return a.name < b.name
  end)
  return sessions
end

-- Names of every socket, the workspace socket first, in the order ] and [ cycle.
function M.servers()
  local names = { config.name }
  for _, entry in ipairs(config.order) do
    table.insert(names, entry.name)
  end
  return names
end

-- The socket after name (step 1) or before it (step -1), wrapping around.
function M.next_server(name, step)
  local names = M.servers()
  for index, candidate in ipairs(names) do
    if candidate == name then
      return names[(index - 1 + (step or 1)) % #names + 1]
    end
  end
  return names[1]
end

-- Name of the socket a buffer belongs to, from its workspace_tmux_socket_path.
-- nil for the workspace socket and unknown paths.
function M.view_of(socket_path)
  if M.is_remote(socket_path) then
    local server = server_of(socket_path)
    return server and server.name
  end
  for name, path in pairs(config.locals) do
    if path == socket_path then
      return name
    end
  end
  return nil
end

-- Sessions of a remote server known so far, none while it is offline.
function M.sessions(name)
  local s = state[name]
  if s == nil or s.offline_until > now() then
    return {}
  end
  return s.sessions
end

-- State of a server for the picker title: "", "cargando" or "sin conexión".
function M.status(name)
  local s = state[name]
  if s == nil then
    return ""
  end
  if s.offline_until > now() then
    return "sin conexión"
  end
  if s.fetching and #s.sessions == 0 then
    return "cargando"
  end
  return ""
end

-- Each socket is shown as "tmux socket N (local)" or "(remoto)", N being its
-- position: the workspace socket is 1 and the extra ones follow in order.
function M.display_name(name)
  for index, candidate in ipairs(M.servers()) do
    if candidate == name then
      return "tmux socket " .. index .. (M.kind(name) == "remote" and " (remoto)" or " (local)")
    end
  end
  return name
end

-- Where a socket lives: localhost for the local ones, the hostname of the
-- laptop for the remote ones (the ssh host until the first listing arrives).
local function host_of(name)
  if M.kind(name) ~= "remote" then
    return "localhost"
  end
  local s = state[name]
  if s and s.hostname and s.hostname ~= "" then
    return s.hostname
  end
  for _, server in ipairs(config.servers) do
    if server.name == name then
      return server.ssh:match("@(.+)$") or server.ssh
    end
  end
  return name
end

-- The header of the picker list, laid out like neofetch: a small drawing of
-- a tmux window on the left and, on the right, the facts of the socket in
-- view (where it lives, its socket file, its sessions, how long its tmux
-- server has been up) and a row of the terminal colors.

local MAIN_SOCKET = vim.fn.stdpath("state") .. "/workspace-tmux/workspace-init.sock"

local LOGO = {
  "┌────────┬────────┐",
  "│ $ _    │ ⏺      │",
  "│        │        │",
  "│        ├────────┤",
  "│        │ ❯ _    │",
  "│        │        │",
  "├────────┴────────┤",
  "│ 0:main  1:aux   │",
  "└─────────────────┘",
}

local local_tmux_version = nil

local function short_path(path)
  local home = vim.env.HOME or ""
  if home ~= "" and path:sub(1, #home) == home then
    return "~" .. path:sub(#home + 1)
  end
  return path
end

local function age(seconds)
  seconds = math.max(0, math.floor(seconds))
  local days, hours, minutes = math.floor(seconds / 86400), math.floor(seconds % 86400 / 3600), math.floor(seconds % 3600 / 60)
  if days > 0 then
    return string.format("%dd %dh", days, hours)
  elseif hours > 0 then
    return string.format("%dh %dm", hours, minutes)
  end
  return string.format("%dm", minutes)
end

-- Facts of a socket. Local ones ask tmux directly (a few milliseconds);
-- remote ones use what the last listing brought.
local function socket_info(name)
  local number = name
  for index, candidate in ipairs(M.servers()) do
    if candidate == name then
      number = tostring(index)
    end
  end
  local info = { socket = "tmux-socket-" .. number }
  if M.kind(name) == "remote" then
    local s = state[name] or {}
    local server
    for _, candidate in ipairs(config.servers) do
      if candidate.name == name then
        server = candidate
      end
    end
    info.kind = "remoto"
    info.user = s.user or (server and server.ssh:match("^(.-)@")) or "?"
    info.host = host_of(name)
    info.where = host_of(name) .. "  (ssh " .. (server and server.ssh or "?") .. ")"
    info.path = server and server.socket or "?"
    info.tmux = s.tmux
    local status = M.status(name)
    info.status = status ~= "" and status or "en línea"
    info.sessions = tostring(#(s.sessions or {}))
    info.last = s.sessions and s.sessions[1] and s.sessions[1].name or "-"
    local start = tonumber(s.start_time or "")
    info.uptime = start and age(os.time() - start) or "-"
    return info
  end

  local path = M.local_socket(name) or MAIN_SOCKET
  info.kind = "local"
  info.user = (uv.os_get_passwd() or {}).username or vim.env.USER or "?"
  info.host = (uv.os_gethostname() or "localhost"):gsub("%..*$", "")
  info.where = "localhost"
  info.path = short_path(path)
  if local_tmux_version == nil then
    local_tmux_version = vim.trim(vim.fn.system({ "tmux", "-V" }))
  end
  info.tmux = local_tmux_version
  local rows = vim.fn.systemlist({ "tmux", "-S", path, "list-sessions", "-F", "#{session_name}\t#{session_attached}\t#{session_activity}" })
  if vim.v.shell_error ~= 0 then
    info.status = "sin servidor tmux"
    info.sessions, info.last, info.uptime = "0", "-", "-"
    return info
  end
  info.status = "en línea"
  local attached, newest, last = 0, -1, "-"
  for _, row in ipairs(rows) do
    local session, clients, activity = row:match("^(.*)\t(%d*)\t(%d*)$")
    if session then
      if (tonumber(clients) or 0) > 0 then
        attached = attached + 1
      end
      if (tonumber(activity) or 0) > newest then
        newest, last = tonumber(activity) or 0, session
      end
    end
  end
  info.sessions = #rows .. ", " .. attached .. (attached == 1 and " abierta" or " abiertas")
  info.last = last
  local start = tonumber(vim.trim(vim.fn.system({ "tmux", "-S", path, "display-message", "-p", "#{start_time}" })))
  info.uptime = start and age(os.time() - start) or "-"
  return info
end

-- Lines of the header and the highlights of each piece, as
-- { text, { { start_byte, end_byte, group }, ... } }.
local function banner_lines(name, width, info)
  local rows = {}
  local function row(pieces)
    local text, marks = "", {}
    for _, piece in ipairs(pieces) do
      local start = #text
      text = text .. piece[1]
      if piece[2] then
        table.insert(marks, { start, #text, piece[2] })
      end
    end
    table.insert(rows, { text, marks })
  end

  local logo_width = vim.fn.strdisplaywidth(LOGO[1])
  local show_logo = width >= logo_width + 3 + 40
  local key_width = 10
  local value_width = width - key_width - (show_logo and (logo_width + 3) or 0)
  local function fit(value)
    value = tostring(value or "-")
    if vim.fn.strdisplaywidth(value) > value_width then
      return "…" .. vim.fn.strcharpart(value, vim.fn.strchars(value) - value_width + 1)
    end
    return value
  end

  local title = info.user .. "@" .. info.host
  local right = {
    { { info.user, "RemoteServersAccent" }, { "@", "RemoteServersValue" }, { info.host, "RemoteServersAccent" } },
    { { string.rep("─", vim.fn.strdisplaywidth(title)), "RemoteServersDim" } },
  }
  local function fact(key, value, group)
    table.insert(right, { { string.format("%-" .. key_width .. "s", key), "RemoteServersKey" }, { fit(value), group or "RemoteServersValue" } })
  end
  fact("Socket", info.socket .. " (" .. info.kind .. ")")
  fact("Host", info.where)
  -- The socket path is long, so file and directory go on their own lines.
  fact("File", vim.fn.fnamemodify(info.path, ":t"))
  fact("Dir", vim.fn.fnamemodify(info.path, ":h"))
  fact("Status", info.status, info.status == "en línea" and "RemoteServersOk" or "RemoteServersWarn")
  fact("Sessions", info.sessions)
  fact("Last", info.last)
  fact("Uptime", info.uptime)
  fact("Tmux", info.tmux or "-")
  fact("Keys", "] next   [ prev   <C-a> new   <C-x> kill")
  -- The terminal colors, like the blocks at the end of neofetch.
  local blocks = {}
  for color = 0, 7 do
    table.insert(blocks, { "   ", "RemoteServersColor" .. color })
  end
  table.insert(right, {})
  table.insert(right, blocks)

  local height = math.max(#right, show_logo and #LOGO or 0)
  for index = 1, height do
    local pieces = {}
    if show_logo then
      local art = LOGO[index] or ""
      table.insert(pieces, { art .. string.rep(" ", logo_width - vim.fn.strdisplaywidth(art)) .. "   ", "RemoteServersLogo" })
    end
    vim.list_extend(pieces, right[index] or {})
    row(pieces)
  end
  return rows
end

-- Colors from the colorscheme, set on every draw so they follow a change of
-- colorscheme: the accent of the logo and the keys, the normal text for the
-- values so they read clearly, and the terminal palette for the blocks.
local function banner_highlights(remote)
  local function fg(name)
    return vim.api.nvim_get_hl(0, { name = name, link = false }).fg
  end
  local accent = fg(remote and "Constant" or "Function") or fg("Title")
  vim.api.nvim_set_hl(0, "RemoteServersLogo", { fg = accent })
  vim.api.nvim_set_hl(0, "RemoteServersAccent", { fg = accent, bold = true })
  vim.api.nvim_set_hl(0, "RemoteServersKey", { fg = accent, bold = true })
  vim.api.nvim_set_hl(0, "RemoteServersValue", { fg = fg("Normal") })
  vim.api.nvim_set_hl(0, "RemoteServersDim", { fg = fg("Comment") })
  vim.api.nvim_set_hl(0, "RemoteServersOk", { fg = fg("DiagnosticOk") or fg("String"), bold = true })
  vim.api.nvim_set_hl(0, "RemoteServersWarn", { fg = fg("DiagnosticWarn"), bold = true })
  for color = 0, 7 do
    local value = vim.g["terminal_color_" .. color]
    vim.api.nvim_set_hl(0, "RemoteServersColor" .. color, { bg = value })
  end
end

-- Shows the banner of a server as a float over the top rows of the results
-- window of a telescope picker. It hides while the list reaches those rows
-- and closes with the picker.
--
-- The float opens after the first draw of the list (or after a short delay if
-- that draw already happened), and follows it on every redraw.
local function draw_banner(picker, banner)
  local results_win = picker.results_win
  if results_win == nil or not vim.api.nvim_win_is_valid(results_win) then
    return
  end
  local win_width = vim.api.nvim_win_get_width(results_win)
  local win_height = vim.api.nvim_win_get_height(results_win)
  -- One column of margin on each side, like the list.
  local width = math.max(1, win_width - 2)
  -- A local socket is asked once per picker; a remote one is rebuilt on every
  -- draw from the last listing, which is already in memory.
  banner.info = banner.info or {}
  if M.kind(banner.name) == "remote" or banner.info[banner.name] == nil then
    banner.info[banner.name] = socket_info(banner.name)
  end
  local rows = banner_lines(banner.name, width, banner.info[banner.name])
  if #rows >= win_height then
    rows = { rows[3] or rows[1] }
  end
  local lines = {}
  for _, row in ipairs(rows) do
    table.insert(lines, row[1])
  end

  if banner.buf == nil or not vim.api.nvim_buf_is_valid(banner.buf) then
    banner.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[banner.buf].bufhidden = "wipe"
  end
  banner_highlights(M.kind(banner.name) == "remote")
  vim.api.nvim_buf_set_lines(banner.buf, 0, -1, false, lines)
  local ns = vim.api.nvim_create_namespace("remote_servers_banner")
  vim.api.nvim_buf_clear_namespace(banner.buf, ns, 0, -1)
  for index, row in ipairs(rows) do
    for _, mark in ipairs(row[2]) do
      vim.api.nvim_buf_set_extmark(banner.buf, ns, index - 1, mark[1], { end_col = mark[2], hl_group = mark[3] })
    end
  end
  banner.height = #lines

  local count = picker.manager and picker.manager:num_results() or 0
  -- Placed on the editor over the results window: a float relative to the
  -- results window itself keeps telescope from drawing the list.
  local position = vim.api.nvim_win_get_position(results_win)
  local config = {
    relative = "editor",
    row = position[1],
    col = position[2] + 1,
    width = math.max(1, width),
    height = #lines,
    style = "minimal",
    focusable = false,
    zindex = 200,
    -- Hidden while the list reaches the rows it covers.
    hide = count > win_height - #lines - 1,
  }
  if banner.win and vim.api.nvim_win_is_valid(banner.win) then
    vim.api.nvim_win_set_config(banner.win, config)
  else
    config.noautocmd = true
    banner.win = vim.api.nvim_open_win(banner.buf, false, config)
    vim.wo[banner.win].winhighlight = "Normal:TelescopeResultsNormal"
    vim.api.nvim_create_autocmd("WinClosed", {
      pattern = tostring(results_win),
      once = true,
      callback = function()
        if banner.win and vim.api.nvim_win_is_valid(banner.win) then
          pcall(vim.api.nvim_win_close, banner.win, true)
        end
      end,
    })
  end
end

function M.show_banner(picker, name)
  local banner = picker._remote_banner
  if banner == nil then
    banner = {}
    picker._remote_banner = banner
    -- Every time the list is drawn: the first draw opens the float, the next
    -- ones hide or show it as the list grows or shrinks.
    picker:register_completion_callback(function(self)
      vim.schedule(function()
        pcall(draw_banner, self, banner)
      end)
    end)
    vim.defer_fn(function()
      if banner.win == nil then
        pcall(draw_banner, picker, banner)
      end
    end, 200)
  end
  banner.name = name
  if banner.win and vim.api.nvim_win_is_valid(banner.win) then
    draw_banner(picker, banner)
  end
end

-- Why a server is offline, for :lua print(...) when debugging.
function M.last_error(name)
  return state[name] and state[name].error
end

-- Refreshes the session list of every server in the background and calls
-- on_change on the main loop each time one finishes. Servers that failed
-- recently are skipped.
function M.fetch(on_change)
  for _, server in ipairs(config.servers) do
    local s = state[server.name]
    if not s.fetching and s.offline_until <= now() then
      s.fetching = true
      local script = string.format(LIST_SCRIPT, REMOTE_PATH, remote_socket(server))
      local ok = pcall(vim.system, ssh_command(server, nil, { "sh", "-s" }), {
        text = true,
        stdin = script,
        timeout = LIST_TIMEOUT_MS,
      }, function(result)
        vim.schedule(function()
          s.fetching = false
          if result.code == 0 then
            s.sessions = parse_listing(server, result.stdout or "")
            s.error = nil
          else
            mark_offline(server, vim.trim(result.stderr or "") ~= "" and vim.trim(result.stderr) or ("exit " .. tostring(result.code)))
          end
          on_change()
        end)
      end)
      if not ok then
        s.fetching = false
        mark_offline(server, "ssh failed to start")
      end
    end
  end
end

-- Opens the remote session in the current buffer, which keymaps.lua has just
-- created with enew. If the connection drops, the buffer stops being reused
-- for that session, so opening it again reconnects.
function M.termopen(socket_path, session_name)
  local server = server_of(socket_path)
  if server == nil then
    vim.notify("unknown remote server " .. socket_path, vim.log.levels.ERROR)
    return
  end
  local remote = string.format(
    "%s; exec tmux -S %s attach-session -t %s",
    REMOTE_PATH, remote_socket(server), vim.fn.shellescape("=" .. session_name)
  )
  local cmd = ssh_command(server, { "-t" })
  table.insert(cmd, remote)
  local buf = vim.api.nvim_get_current_buf()
  -- ssh also exits with 255 when nvim stops it, so closing the buffer or
  -- quitting nvim must not count as a lost connection.
  local closing = false
  local group = vim.api.nvim_create_augroup("remote_servers_term_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = group, buffer = buf,
    callback = function() closing = true end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function() closing = true end,
  })
  vim.fn.termopen(cmd, {
    on_exit = function(_, code)
      pcall(vim.api.nvim_del_augroup_by_id, group)
      -- ssh exits with 255 when the connection fails or drops. Other codes
      -- are tmux ending, which is not a problem.
      if code ~= 255 or closing then
        return
      end
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(buf) then
          return
        end
        pcall(vim.api.nvim_buf_del_var, buf, "workspace_tmux_session_name")
        mark_offline(server, "connection lost")
        vim.notify(
          string.format("%s: se perdió la conexión con %s. La sesión sigue corriendo allá; ábrela de nuevo con <leader>st cuando vuelva.", server.name, session_name),
          vim.log.levels.WARN
        )
      end)
    end,
  })
end

local function run(server, script, timeout, callback)
  local ok = pcall(vim.system, ssh_command(server, nil, { "sh", "-s" }), {
    text = true,
    stdin = REMOTE_PATH .. "\nS=" .. remote_socket(server) .. "\n" .. script,
    timeout = timeout,
  }, callback and function(result)
    vim.schedule(function()
      callback(result)
    end)
  end or nil)
  return ok
end

-- Scrolls the remote pane to the matched line, like workspace_tmux_jump_to_line
-- does locally. It runs in the background; a failure only skips the scroll.
function M.jump(pane, line_index)
  local server = server_of(pane.socket_path)
  if server == nil or line_index == nil then
    return
  end
  local script = string.format([[
tmux -S "$S" select-window -t %s
tmux -S "$S" select-pane -t %s
h=$(tmux -S "$S" display-message -p -t %s '#{history_size}')
off=$((h - %d + 5))
[ "$off" -gt "$h" ] && off=$h
if [ "$off" -gt 0 ]; then
  tmux -S "$S" copy-mode -t %s
  tmux -S "$S" send-keys -X -t %s goto-line "$off"
fi
]], vim.fn.shellescape(pane.window_id), vim.fn.shellescape(pane.pane_id), vim.fn.shellescape(pane.pane_id),
    line_index, vim.fn.shellescape(pane.pane_id), vim.fn.shellescape(pane.pane_id))
  run(server, script, COMMAND_TIMEOUT_MS, function() end)
end

-- Kills a remote session. Waits at most COMMAND_TIMEOUT_MS.
function M.kill(session)
  local server
  for _, candidate in ipairs(config.servers) do
    if candidate.name == session.remote then
      server = candidate
    end
  end
  if server == nil then
    return false, "unknown server " .. tostring(session.remote)
  end
  local result
  local ok = pcall(function()
    result = vim.system(ssh_command(server, nil, { "sh", "-s" }), {
      text = true,
      stdin = REMOTE_PATH .. "\nS=" .. remote_socket(server) .. "\ntmux -S \"$S\" kill-session -t " .. vim.fn.shellescape("=" .. session.name) .. "\n",
      timeout = COMMAND_TIMEOUT_MS,
    }):wait()
  end)
  if not ok or result == nil or result.code ~= 0 then
    return false, result and vim.trim(result.stderr or "") or "ssh failed"
  end
  local s = state[server.name]
  for index, known in ipairs(s.sessions) do
    if known.name == session.name then
      table.remove(s.sessions, index)
      break
    end
  end
  return true
end

return M
