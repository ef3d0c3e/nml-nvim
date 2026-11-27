-- A backend of `vim.ui.img` for Neovim in tmux: the kitty graphics protocol through tmux's
-- passthrough (`set -g allow-passthrough on`), to the terminal tmux runs in. Positions are
-- the pane's, made the terminal's with the pane's offset; the cursor is moved in the
-- passthrough, where tmux does not see it.
local M = {}

local next_id = 0

--- The images by id: their kitty id, and their options.
---@type table<integer, { opts: vim.ui.img.Opts }>
local state = {}

--- Where the pane is in tmux's window: rows and columns before it.
---@type { top: integer, left: integer }?
local offset

--- The pane's offset, from tmux: asked again after `M.refresh()`.
---@return { top: integer, left: integer }
local function pane_offset()
	if not offset then
		offset = { top = 0, left = 0 }
		local format = "#{pane_top} #{pane_left} #{status-position} #{status}"
		local result = vim.system({ "tmux", "display-message", "-p", "-t", vim.env.TMUX_PANE or "", format }, { text = true }):wait(1000)
		local top, left, position, status = (result.stdout or ""):match("(%d+) (%d+) (%S+) (%S+)")
		if top then
			-- A status line at the top is above the panes.
			local lines = status == "on" and 1 or tonumber(status) or 0
			offset = { top = tonumber(top) + (position == "top" and lines or 0), left = tonumber(left) }
		end
	end
	return offset
end

--- Forgets the pane's offset: panes were resized or moved.
function M.refresh()
	offset = nil
end

--- The size of the terminal's cells in pixels, as tmux knows it from the terminal.
---@return { width: number, height: number }?
function M.cell_size()
	local result = vim.system({ "tmux", "display-message", "-p", "#{client_cell_width} #{client_cell_height}" }, { text = true }):wait(1000)
	local width, height = (result.stdout or ""):match("(%d+) (%d+)")
	width, height = tonumber(width), tonumber(height)
	if width and height and width > 0 and height > 0 then
		return { width = width, height = height }
	end
end

--- Whether the terminal can read the files of this machine: it is not over SSH.
local local_files = not (vim.env.SSH_CONNECTION or vim.env.SSH_TTY)

--- A sequence sent through tmux to the terminal, its escapes doubled.
---@param sequence string
local function send(sequence)
	vim.api.nvim_ui_send("\027Ptmux;" .. sequence:gsub("\027", "\027\027") .. "\027\\")
end

local function graphics(control, payload)
	local fields = {}
	for key, value in pairs(control) do
		fields[#fields + 1] = key .. "=" .. value
	end
	return "\027_G" .. table.concat(fields, ",") .. (payload and (";" .. payload) or "") .. "\027\\"
end

local function transmit(id, data)
	local encoded = vim.base64.encode(data)
	local size = 4096
	for start = 1, #encoded, size do
		local chunk = encoded:sub(start, start + size - 1)
		local last = start + size > #encoded
		local control = { m = last and 0 or 1 }
		if start == 1 then
			control.f, control.a, control.t, control.i, control.q = 100, "t", "d", id, 2
		end
		send(graphics(control, chunk))
	end
end

local function place(id, opts)
	local pane = pane_offset()
	local control = { a = "p", i = id, p = 1, C = 1, q = 2 }
	control.c = opts.width
	control.r = opts.height
	control.z = opts.zindex
	local move = string.format("\027[%d;%dH", pane.top + (opts.row or 1), pane.left + (opts.col or 1))
	send("\0277" .. move .. graphics(control) .. "\0278")
end

--- A new id: of this Neovim, apart from other programs' in the terminal.
---@return integer
local function new_id()
	next_id = next_id + 1
	local bit = require("bit")
	return bit.bor(bit.lshift(bit.band(vim.fn.getpid(), 0x3fff), 16), next_id)
end

--- Draws a PNG file, which the terminal reads itself, when it is on this machine: one short
--- sequence, rather than the image in pieces. Returns nil when it is not.
---@param path string
---@param opts vim.ui.img.Opts
---@return integer?
function M.set_file(path, opts)
	if not local_files then
		return nil
	end
	local id = new_id()
	local control = { f = 100, a = "t", t = "f", i = id, q = 2 }
	send(graphics(control, vim.base64.encode(path)))
	place(id, opts)
	state[id] = { opts = vim.deepcopy(opts) }
	return id
end

---@param data_or_id string|integer
---@param opts? vim.ui.img.Opts
---@return integer
function M.set(data_or_id, opts)
	opts = opts or {}
	if type(data_or_id) == "string" then
		local id = new_id()
		transmit(id, data_or_id)
		place(id, opts)
		state[id] = { opts = vim.deepcopy(opts) }
		return id
	end
	local entry = assert(state[data_or_id], "invalid image id: " .. tostring(data_or_id))
	entry.opts = vim.tbl_extend("force", entry.opts, opts)
	place(data_or_id, entry.opts)
	return data_or_id
end

---@param id integer
---@return vim.ui.img.Opts?
function M.get(id)
	return state[id] and vim.deepcopy(state[id].opts)
end

---@param id integer
---@return boolean
function M.del(id)
	if id == math.huge then
		local had = next(state) ~= nil
		for each in pairs(state) do
			send(graphics({ a = "d", d = "I", i = each, q = 2 }))
		end
		state = {}
		return had
	end
	if not state[id] then
		return false
	end
	send(graphics({ a = "d", d = "I", i = id, q = 2 }))
	state[id] = nil
	return true
end

--- Whether this Neovim is in tmux with passthrough, and has a UI on a terminal.
---@return boolean
function M.usable()
	if not vim.env.TMUX then
		return false
	end
	local tty = vim.iter(vim.api.nvim_list_uis()):any(function(ui)
		return ui.stdout_tty
	end)
	if not tty then
		return false
	end
	local result = vim.system({ "tmux", "show-options", "-gqv", "allow-passthrough" }, { text = true }):wait(1000)
	local value = vim.trim(result.stdout or "")
	return value == "on" or value == "all"
end

return M
