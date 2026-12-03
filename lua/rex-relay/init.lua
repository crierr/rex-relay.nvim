-- Public API: setup() and the actions behind :Relay.
local M = {}
local rex = require("rex-relay.rex")
local comments = require("rex-relay.comments")

M.config = { prefix = "<leader>a", keymaps = true }

local function write(agent, text, submit)
  local ok, err = rex.write(agent, text, submit)
  if not ok then vim.notify("rex-relay: " .. err, vim.log.levels.ERROR) end
  return ok
end

local QF_TITLE = "rex-relay comments"

local function ours() return vim.fn.getqflist({ title = 0 }).title == QF_TITLE end

-- Key hint for the list window's winbar (statuslines often hide the qf
-- title, e.g. LazyVim's global lualine). Empty once another list replaces ours.
function M.qf_winbar()
  return ours() and " e: edit  d: delete  <CR>: jump" or ""
end

local function qf_items()
  return vim.tbl_map(function(c)
    return { bufnr = c.bufnr, filename = c.file, lnum = c.start_line, end_lnum = c.end_line, text = c.text }
  end, comments.list())
end

-- Rewrite our quickfix list in place after any change, if it's the current list.
local function refresh()
  if ours() then vim.fn.setqflist({}, "r", { items = qf_items() }) end
end

-- File-tree windows (Neo-tree, Snacks explorer/picker lists): rows are files
-- and folders, not lines. Each returns the paths on rows s..e of the current window.
local trees = {
  ["neo-tree"] = function(s, e)
    local state = require("neo-tree.sources.manager").get_state_for_window()
    local paths = {}
    for l = s, e do
      local node = state and state.tree and state.tree:get_node(l)
      if node and node.path then table.insert(paths, node.path) end
    end
    return paths
  end,
  snacks_picker_list = function(s, e)
    local win = vim.api.nvim_get_current_win()
    local picker = vim.tbl_filter(function(p) return p.list.win.win == win end, Snacks.picker.get())[1]
    local paths = {}
    for l = s, e do
      -- visible = what's on screen; list.items can be empty while the finder reruns
      local item = picker and picker.list.visible[picker.list:row2idx(l) - picker.list.top + 1]
      local path = item and Snacks.picker.util.path(item)
      if path then table.insert(paths, path) end
    end
    return paths
  end,
}

local function in_tree() return trees[vim.bo.filetype] ~= nil end

local function no_lines()
  if in_tree() then vim.notify("rex-relay: not available in a file tree", vim.log.levels.WARN) end
  return in_tree()
end

-- What ref and yank point at: the buffer's file with lines s..e, or in a file
-- tree the selected nodes' paths with no lines. Warns and returns nil if none.
local function targets(s, e)
  local paths = in_tree() and trees[vim.bo.filetype](s, e) or { vim.api.nvim_buf_get_name(0) }
  if #paths == 0 or paths[1] == "" then
    return vim.notify("rex-relay: " .. (in_tree() and "no file here" or "buffer has no file"), vim.log.levels.WARN)
  end
  if in_tree() then s, e = nil, nil end
  return paths, s, e
end

-- Copy `/abs/path:line` (or the tree's absolute paths) to the clipboard and the
-- unnamed register. Needs no Rex or agent.
function M.yank(s, e)
  local paths, s, e = targets(s, e)
  if not paths then return end
  local text = table.concat(vim.tbl_map(function(p) return comments.location(p, s, e) end, paths), " ")
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text) -- no clipboard provider is not an error
  vim.notify("rex-relay: yanked " .. text)
end

-- Drop `path:line ` at the agent's cursor; never submits. In Neo-tree, drop the
-- paths of the selected nodes instead (also the Snacks explorer). With focus, also move Rex's focus to the
-- agent so you can keep typing there.
function M.ref(s, e, focus)
  local paths, s, e = targets(s, e)
  if not paths then return end
  rex.with_agent(function(a)
    local refs = vim.tbl_map(function(p) return comments.location(p, s, e, a.cwd) end, paths)
    if not write(a, table.concat(refs, " ") .. " ", false) or not focus then return end
    local ok, err = rex.focus(a)
    if not ok then vim.notify("rex-relay: " .. err, vim.log.levels.ERROR) end
  end)
end

function M.comment(s, e)
  if no_lines() then return end
  local bufnr = vim.api.nvim_get_current_buf()
  vim.ui.input({ prompt = "Comment: " }, function(text)
    if text and text ~= "" then
      comments.add(bufnr, s, e, text)
      refresh()
    end
  end)
end

function M.send(submit)
  local list = comments.list()
  if #list == 0 then return vim.notify("rex-relay: no comments to send") end
  rex.with_agent(function(a)
    if not write(a, comments.format(list, a.cwd), submit) then return end
    M.clear()
    vim.notify(string.format("rex-relay: sent %d comment(s) to %s", #list, a.app))
  end)
end

-- Comments into the quickfix list for review/jumping.
function M.list()
  vim.fn.setqflist({}, " ", { title = QF_TITLE, items = qf_items() })
  vim.cmd("copen")
  vim.wo.winbar = "%{%v:lua.require'rex-relay'.qf_winbar()%}"
  -- The quickfix buffer is reused by other lists (grep, LSP...), so the keys
  -- fall back to their builtin meaning unless our list is showing.
  for key, sub in pairs({ e = "edit", d = "delete" }) do
    vim.keymap.set("n", key, function()
      return ours() and ("<cmd>Relay " .. sub .. "<cr>") or key
    end, { buffer = true, expr = true, desc = "Relay: " .. sub .. " comment" })
  end
end

-- Run fn on the comment under the cursor (or under the quickfix entry), asking
-- when several overlap.
local function on_comment(verb, fn)
  if no_lines() then return end
  local bufnr, line = vim.api.nvim_get_current_buf(), vim.fn.line(".")
  if vim.bo.buftype == "quickfix" then
    local item = vim.fn.getqflist()[line]
    if not item then return end
    bufnr, line = item.bufnr, item.lnum
  end
  local found = comments.at(bufnr, line)
  if #found == 0 then return vim.notify("rex-relay: no comment here") end
  if #found == 1 then return fn(found[1]) end
  vim.ui.select(found, { prompt = verb .. " comment", format_item = function(c) return c.text end },
    function(c) if c then fn(c) end end)
end

function M.edit()
  on_comment("Edit", function(c)
    vim.ui.input({ prompt = "Comment: ", default = c.text }, function(text)
      if text and text ~= "" then
        comments.edit(c, text)
        refresh()
      end
    end)
  end)
end

function M.delete()
  on_comment("Delete", function(c)
    comments.delete(c)
    refresh()
  end)
end

function M.clear()
  comments.clear()
  refresh()
end

-- :Relay subcommands; registered by plugin/rex-relay.lua.
M.subcommands = {
  ref = function(o) M.ref(o.line1, o.line2) end,
  ["ref-focus"] = function(o) M.ref(o.line1, o.line2, true) end,
  yank = function(o) M.yank(o.line1, o.line2) end,
  comment = function(o) M.comment(o.line1, o.line2) end,
  send = function() M.send(false) end,
  submit = function() M.send(true) end,
  edit = function() M.edit() end,
  delete = function() M.delete() end,
  list = function() M.list() end,
  clear = function() M.clear() end,
}

function M.setup(cfg)
  M.config = vim.tbl_deep_extend("force", M.config, cfg or {})
  if not M.config.keymaps then return end
  local p = M.config.prefix
  vim.keymap.set("n", p .. "I", "<cmd>Relay ref<cr>", { desc = "Relay: file:line to agent" })
  vim.keymap.set("x", p .. "I", ":Relay ref<cr>", { desc = "Relay: file:range to agent" })
  vim.keymap.set("n", p .. "i", "<cmd>Relay ref-focus<cr>", { desc = "Relay: file:line to agent, focus it" })
  vim.keymap.set("x", p .. "i", ":Relay ref-focus<cr>", { desc = "Relay: file:range to agent, focus it" })
  vim.keymap.set("n", p .. "y", "<cmd>Relay yank<cr>", { desc = "Relay: yank abs path:line" })
  vim.keymap.set("x", p .. "y", ":Relay yank<cr>", { desc = "Relay: yank abs path:range" })
  vim.keymap.set("n", p .. "c", "<cmd>Relay comment<cr>", { desc = "Relay: comment line" })
  vim.keymap.set("x", p .. "c", ":Relay comment<cr>", { desc = "Relay: comment selection" })
  vim.keymap.set("n", p .. "e", "<cmd>Relay edit<cr>", { desc = "Relay: edit comment here" })
  vim.keymap.set("n", p .. "d", "<cmd>Relay delete<cr>", { desc = "Relay: delete comment here" })
  vim.keymap.set("n", p .. "s", "<cmd>Relay send<cr>", { desc = "Relay: paste comments to agent" })
  vim.keymap.set("n", p .. "S", "<cmd>Relay submit<cr>", { desc = "Relay: submit comments to agent" })
  vim.keymap.set("n", p .. "l", "<cmd>Relay list<cr>", { desc = "Relay: list comments" })
end

return M
