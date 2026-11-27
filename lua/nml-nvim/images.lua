-- Images in the buffer: math, LaTeX, Graphviz and Typst rendered by the server, and the
-- page's images, drawn with `vim.ui.img` (Neovim 0.13, the kitty graphics protocol) under
-- the element that shows them, in space kept with virtual lines. Inline math is drawn under
-- the cursor's line.
--
-- `vim.ui.img` places images on the screen, not in the buffer: they are placed again when
-- windows scroll, change or the text moves, and removed when their space is not wholly in
-- the window.
--
-- The terminal moves images when it scrolls, but some (WezTerm) keep them in the cells
-- they cover, and delete them from the rows they were placed at: once scrolled, an image
-- could not be removed. So images are removed during the redraw, before a window scrolls,
-- moves, or its text shifts under them, and placed again after it.
local M = {}

local ns = vim.api.nvim_create_namespace("nml-nvim-images")
local group = vim.api.nvim_create_augroup("nml-nvim-images", { clear = true })

--- Whether images are drawn: `:NmlImages` changes it.
M.enabled = true

---@class nml.Image
---@field range lsp.Range
---@field block boolean
---@field kind string
---@field status "ready"|"pending"|"error"
---@field path? string
---@field width? integer
---@field height? integer
---@field message? string

---@class nml.ImageItem
---@field path string
---@field col integer Its first column, from the group's.
---@field width integer In cells.
---@field height integer In cells.

--- Images that share a line: drawn side by side under it.
---@class nml.ImageGroup
---@field line integer The line (from 0) the images are drawn under.
---@field indent integer The display column they start at.
---@field rows integer The rows of the images, above the messages.
---@field mark? integer The extmark of its virtual lines, which follows the text as it is edited.
---@field items nml.ImageItem[]

---@class nml.ImageBuffer
---@field client vim.lsp.Client
---@field images nml.Image[]
---@field groups nml.ImageGroup[]
---@field inline boolean Whether it has inline images, which follow the cursor.
---@field cursor? integer The line inline images were laid out under.
---@field dirty? integer The first line changed since images were placed: those under it may move.

---@type table<integer, nml.ImageBuffer>
local buffers = {}

--- The images on the screen, by window, then by group and item.
---@type table<integer, table<string, { id: integer, path: string, line: integer, row: integer, col: integer, width: integer, height: integer }>>
local placed = {}

--- Where each window was, and what it showed, when its images were placed.
---@type table<integer, { buf: integer, top: integer, row: integer, col: integer, height: integer, width: integer }>
local views = {}

--- Marks the lines from `line` as changed: the images under them may move.
local function touch(state, line)
	state.dirty = math.min(state.dirty or line, line)
end

--- Image files, by path.
---@type table<string, string>
local blobs = {}

local function options()
	return require("nml-nvim").options
end

--- Whether images can be drawn: Neovim has `vim.ui.img`, and the terminal the protocol.
---@type boolean?
local supported

--- What draws: `vim.ui.img`, or in tmux, the plugin's own backend through tmux.
---@type { set: fun(data_or_id: string|integer, opts?: table): integer, del: fun(id: integer): boolean }
local img

--- Whether this is tmux's backend.
local in_tmux = false

---@return boolean
local function is_supported()
	if supported == nil then
		local ui_img = vim.ui and vim.ui.img
		local tmux = require("nml-nvim.tmux")
		local own = type(ui_img) == "table" and ui_img.set and not ui_img._supported
		if own then
			-- A backend of the user's own.
			img, supported = ui_img, true
		elseif vim.env.TMUX then
			-- `vim.ui.img` writes to tmux, which keeps the sequences from the terminal.
			supported = vim.api.nvim_ui_send ~= nil and tmux.usable()
			img, in_tmux = tmux, true
		elseif type(ui_img) == "table" and ui_img.set then
			local ok, yes = pcall(ui_img._supported, { timeout = 1000 })
			img, supported = ui_img, ok and yes or false
		else
			supported = false
		end
	end
	return supported
end

--- The size of the terminal's cells in pixels, from the terminal's window size.
---@return { width: number, height: number }?
local function terminal_cells()
	local ok, ffi = pcall(require, "ffi")
	if not ok then
		return nil
	end
	pcall(ffi.cdef, [[
		struct nml_winsize { unsigned short row, col, xpixel, ypixel; };
		int ioctl(int fd, unsigned long request, ...);
		int open(const char *path, int flags, ...);
		int close(int fd);
	]])
	local request = ffi.os == "OSX" and 0x40087468 or 0x5413 -- TIOCGWINSZ
	local size = ffi.new("struct nml_winsize")
	local function query(fd)
		return ffi.C.ioctl(fd, request, size) == 0 and size.xpixel > 0 and size.col > 0
	end
	-- The server shares the terminal of its UI, whose process has it as standard output.
	local found = false
	for fd = 0, 2 do
		if query(fd) then
			found = true
			break
		end
	end
	if not found then
		local fd = ffi.C.open("/dev/tty", 0)
		if fd >= 0 then
			found = query(fd)
			ffi.C.close(fd)
		end
	end
	if not found then
		return nil
	end
	return { width = size.xpixel / size.col, height = size.ypixel / size.row }
end

---@type { width: number, height: number }?
local cells

--- The size of a cell in pixels: the `cell_size` option, the terminal's, or a guess.
---@return { width: number, height: number }
local function cell_size()
	local option = options().images.cell_size
	if option then
		return { width = option[1], height = option[2] }
	end
	if not cells then
		local ok, size
		if vim.env.TMUX then
			-- tmux knows it from the terminal; its panes may not say it.
			ok, size = pcall(require("nml-nvim.tmux").cell_size)
		end
		if not (ok and size) then
			ok, size = pcall(terminal_cells)
		end
		cells = ok and size or { width = 10, height = 20 }
	end
	return cells
end

--- The color of the text, which renders are drawn in.
---@return string
local function text_color()
	local ok, normal = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })
	if ok and normal.fg then
		return string.format("#%06x", normal.fg)
	end
	return vim.o.background == "dark" and "#d0d0d0" or "#202020"
end

--- The size of an em in pixels: a font's size is about four fifths of its line.
---@return number
local function em()
	return cell_size().height * 0.8 * (options().images.scale or 1)
end

local function blob(path)
	local data = blobs[path]
	if not data then
		local ok, read = pcall(vim.fn.readblob, path)
		if not ok or type(read) ~= "string" or read == "" then
			return nil
		end
		data = read
		blobs[path] = data
	end
	return data
end

--- The size of an image in cells: its pixels in the terminal's cells, at most `max_width`
--- columns and `max_height` rows, its proportions kept.
---@param image nml.Image
---@param max_width integer
---@return integer width, integer height
local function cell_extent(image, max_width)
	local cell = cell_size()
	local width = image.width / cell.width
	local height = image.height / cell.height
	local max_height = options().images.max_height or 20
	local scale = math.min(1, max_width / width, max_height / height)
	width = math.max(1, math.ceil(width * scale - 0.05))
	-- The terminal keeps the proportions from the width.
	height = math.max(1, math.ceil(width * cell.width * image.height / image.width / cell.height - 0.05))
	return width, height
end

--- The widest text area among the buffer's windows, or the editor's.
---@param bufnr integer
---@return integer
local function text_width(bufnr)
	local width = 0
	for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
		local info = vim.fn.getwininfo(win)[1]
		width = math.max(width, info.width - info.textoff)
	end
	return width > 0 and width or vim.o.columns
end

--- Lays a buffer's images out: what goes under which line, and the virtual lines that keep
--- their space. Inline images are under the cursor's line, in its window.
---@param bufnr integer
local function layout(bufnr)
	local state = buffers[bufnr]
	if not state then
		return
	end
	-- The space kept so far, where the text has moved it.
	local before = {}
	for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
		before[mark[2]] = (before[mark[2]] or 0) + #(mark[4].virt_lines or {})
	end
	vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
	local reserved = {}
	state.groups = {}
	state.inline = false
	-- The lines under a changed space move: from the first line whose space changed.
	local function compare()
		for line, count in pairs(before) do
			if reserved[line] ~= count then
				touch(state, line)
			end
		end
		for line, count in pairs(reserved) do
			if before[line] ~= count then
				touch(state, line)
			end
		end
	end
	if not M.enabled then
		compare()
		return
	end
	local util = require("nml-nvim.util")
	local cursor = vim.api.nvim_get_current_buf() == bufnr and vim.api.nvim_win_get_cursor(0)[1] - 1 or nil
	state.cursor = cursor
	local inline_mode = options().images.inline
	local max_width = text_width(bufnr)
	local line_count = vim.api.nvim_buf_line_count(bufnr)

	---@type table<integer, { indent: integer, images: nml.Image[] }>
	local lines = {}
	for _, image in ipairs(state.images) do
		local line = image.range["end"].line
		if image.block and image.range["end"].character == 0 and line > image.range.start.line then
			line = line - 1
		end
		local shown = image.block or inline_mode == "always" or (inline_mode == "cursor" and (line == cursor or image.range.start.line == cursor))
		if not image.block then
			state.inline = true
			if image.status ~= "ready" then
				-- Only blocks say they are being rendered or failed: the diagnostics say it of
				-- inline math as well, less loudly.
				shown = shown and image.status == "error"
			end
		end
		if shown and line < line_count then
			if not lines[line] then
				local text = vim.api.nvim_buf_get_lines(bufnr, image.range.start.line, image.range.start.line + 1, false)[1] or ""
				local column = util.byte_column(bufnr, image.range.start)
				local indent = image.block and vim.fn.strdisplaywidth(text:sub(1, column)) or 0
				lines[line] = { indent = indent, images = {} }
			end
			table.insert(lines[line].images, image)
		end
	end

	for line, at in pairs(lines) do
		---@type nml.ImageGroup
		local entry = { line = line, indent = at.indent, rows = 0, items = {} }
		local messages = {}
		local col = 0
		for _, image in ipairs(at.images) do
			if image.status == "ready" and image.width and image.width > 0 and image.height > 0 then
				local width, height = cell_extent(image, math.max(1, max_width - at.indent - col))
				if col < max_width - at.indent then
					table.insert(entry.items, { path = image.path, col = col, width = width, height = height })
					entry.rows = math.max(entry.rows, height)
					col = col + width + 2
				end
			elseif image.status == "pending" then
				table.insert(messages, { "⋯ rendering " .. image.kind, "Comment" })
			elseif image.status == "error" then
				local message = (image.message or ""):match("[^\n]*")
				table.insert(messages, { "✗ " .. image.kind .. ": " .. message, "DiagnosticError" })
			end
		end
		local virt_lines = {}
		for _ = 1, entry.rows do
			table.insert(virt_lines, { { "", "" } })
		end
		local pad = string.rep(" ", at.indent)
		for _, message in ipairs(messages) do
			table.insert(virt_lines, { { pad .. message[1], message[2] } })
		end
		if #virt_lines > 0 then
			entry.mark = vim.api.nvim_buf_set_extmark(bufnr, ns, line, 0, { virt_lines = virt_lines })
			reserved[line] = #virt_lines
		end
		if #entry.items > 0 then
			table.insert(state.groups, entry)
		end
	end
	compare()
end

--- Removes the images of a window, or those not in `keep`.
---@param win integer
---@param keep? table<string, boolean>
local function remove(win, keep)
	local images = placed[win]
	if not images then
		return
	end
	for key, image in pairs(images) do
		if not (keep and keep[key]) then
			pcall(img.del, image.id)
			images[key] = nil
		end
	end
	if next(images) == nil then
		placed[win] = nil
		views[win] = nil
	end
end

--- Removes a window's images before the screen is drawn, if the terminal would move them:
--- the window scrolled or moved, or the text above them changed.
---@param win integer
---@param bufnr integer
---@param toprow integer
---@return boolean? removed
local function before_draw(win, bufnr, toprow)
	local images = placed[win]
	local view = views[win]
	if not images or not view then
		return
	end
	local position = vim.api.nvim_win_get_position(win)
	local moved = view.buf ~= bufnr
		or view.top ~= toprow
		or view.row ~= position[1]
		or view.col ~= position[2]
		or view.height ~= vim.api.nvim_win_get_height(win)
		or view.width ~= vim.api.nvim_win_get_width(win)
	if moved then
		remove(win)
		return true
	end
	local dirty = buffers[bufnr] and buffers[bufnr].dirty
	local removed = false
	if dirty then
		for key, image in pairs(images) do
			if image.line >= dirty then
				pcall(img.del, image.id)
				images[key] = nil
				removed = true
			end
		end
	end
	return removed
end

--- Places the images of a window's buffer where its text is now.
---@param win integer
---@param keep table<string, boolean>
local function place_window(win, keep)
	local bufnr = vim.api.nvim_win_get_buf(win)
	local state = buffers[bufnr]
	if not state or #state.groups == 0 then
		return
	end
	local info = vim.fn.getwininfo(win)[1]
	local top = info.winrow + (info.winbar or 0)
	local bottom = top + info.height - 1
	local left = info.wincol + info.textoff
	local right = info.wincol + info.width - 1
	local leftcol = vim.api.nvim_win_call(win, vim.fn.winsaveview).leftcol
	local zindex = options().images.zindex or -1
	placed[win] = placed[win] or {}
	views[win] = { buf = bufnr, top = info.topline - 1, row = info.winrow - 1, col = info.wincol - 1, height = info.height, width = info.width }
	for _, entry in ipairs(state.groups) do
		-- Where the text is now, if it was edited since the layout.
		if entry.mark then
			local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, entry.mark, {})
			if mark[1] then
				entry.line = mark[1]
			end
		end
		local lnum = entry.line + 1
		if lnum >= info.topline and lnum <= info.botline and vim.fn.foldclosed(lnum) == -1 then
			local position = vim.fn.screenpos(win, lnum, 1)
			if position.row > 0 then
				local text_height = vim.api.nvim_win_text_height(win, { start_row = entry.line, end_row = entry.line })
				local row = position.row + text_height.all - text_height.fill
				for index, item in ipairs(entry.items) do
					local col = left + entry.indent + item.col - leftcol
					local width = math.min(item.width, right - col + 1)
					-- The image is drawn only if its space is wholly in the window.
					if row >= top and row + item.height - 1 <= bottom and col >= left and width == item.width then
						local key = entry.line .. ":" .. index .. ":" .. item.path
						local current = placed[win][key]
						-- The height too: the image fills the rows kept for it, and no more.
						local height = item.height
						if current and current.path == item.path then
							if current.row ~= row or current.col ~= col or current.width ~= width or current.height ~= height then
								img.set(current.id, { row = row, col = col, width = width, height = height })
								current.row, current.col, current.width, current.height = row, col, width, height
							end
							keep[key] = true
						else
							local opts = { row = row, col = col, width = width, height = height, zindex = zindex }
							local ok, id = false, nil
							if img.set_file then
								ok, id = pcall(img.set_file, item.path, opts)
								ok = ok and id ~= nil
							end
							if not ok then
								local data = blob(item.path)
								if data then
									ok, id = pcall(img.set, data, opts)
								end
							end
							if ok then
								placed[win][key] = { id = id, path = item.path, line = entry.line, row = row, col = col, width = width, height = height }
								keep[key] = true
							end
						end
					end
				end
			end
		end
	end
end

local scheduled = false

--- Places the images of every window of the tab page, once the screen is drawn, and
--- removes the others.
function M.redraw()
	if scheduled then
		return
	end
	scheduled = true
	vim.schedule(function()
		scheduled = false
		if not is_supported() then
			return
		end
		-- The screen is drawn first: the terminal would move images it scrolls.
		pcall(vim.api.nvim__redraw, { flush = true })
		local windows = {}
		for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
			if vim.api.nvim_win_get_config(win).relative == "" then
				windows[win] = true
			end
		end
		for win in pairs(placed) do
			if not windows[win] or not M.enabled then
				remove(win)
			end
		end
		if not M.enabled then
			return
		end
		for win in pairs(windows) do
			local keep = {}
			local ok = pcall(place_window, win, keep)
			remove(win, ok and keep or nil)
		end
		-- The images are where the text is now.
		for _, state in pairs(buffers) do
			state.dirty = nil
		end
	end)
end

--- Whether the server's error was told.
local warned = false

--- Asks the server for a buffer's images, and lays them out.
---@param client vim.lsp.Client
---@param bufnr integer
function M.update(client, bufnr)
	local state = buffers[bufnr]
	if not state or not M.enabled then
		return
	end
	state.client = client
	local params = {
		textDocument = { uri = vim.uri_from_bufnr(bufnr) },
		color = text_color(),
		em = em(),
	}
	client:request("textDocument/images", params, function(err, result)
		if err then
			if not warned then
				warned = true
				vim.notify("textDocument/images: " .. err.message .. " (an nml older than its images?)", vim.log.levels.WARN)
			end
			return
		end
		if not vim.api.nvim_buf_is_valid(bufnr) or not buffers[bufnr] then
			return
		end
		buffers[bufnr].images = result or {}
		-- Files drawn again have new names: those not shown any more are forgotten.
		local used = {}
		for _, state_ in pairs(buffers) do
			for _, image in ipairs(state_.images) do
				if image.path then
					used[image.path] = true
				end
			end
		end
		for path in pairs(blobs) do
			if not used[path] then
				blobs[path] = nil
			end
		end
		layout(bufnr)
		M.redraw()
	end, bufnr)
end

--- Asks every buffer's server again: the colors or the size of cells changed.
local function update_all()
	for bufnr, state in pairs(buffers) do
		if vim.api.nvim_buf_is_valid(bufnr) then
			M.update(state.client, bufnr)
		end
	end
end

local global_setup = false

local function setup_global()
	if global_setup then
		return
	end
	global_setup = true
	vim.api.nvim_set_decoration_provider(ns, {
		on_win = function(_, win, bufnr, toprow)
			if placed[win] then
				local ok, removed = pcall(before_draw, win, bufnr, toprow)
				if ok and removed then
					-- Placed again once the screen is drawn.
					M.redraw()
				end
			end
			return false
		end,
	})
	vim.lsp.handlers["nml/imagesChanged"] = function(_, result, ctx)
		local client = vim.lsp.get_client_by_id(ctx.client_id)
		local bufnr = result and result.uri and vim.uri_to_bufnr(result.uri)
		if client and bufnr and buffers[bufnr] then
			M.update(client, bufnr)
		end
	end
	vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized", "WinClosed", "BufWinEnter", "BufWinLeave", "TabEnter", "TextChanged", "TextChangedI", "FocusGained", "CmdlineLeave" }, {
		group = group,
		callback = M.redraw,
	})
	vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
		group = group,
		callback = function(args)
			local state = buffers[args.buf]
			if state and state.inline and state.cursor ~= vim.api.nvim_win_get_cursor(0)[1] - 1 then
				layout(args.buf)
			end
			M.redraw()
		end,
	})
	vim.api.nvim_create_autocmd("VimResized", {
		group = group,
		callback = function()
			-- The font may have changed with the size, and tmux's panes moved.
			cells = nil
			require("nml-nvim.tmux").refresh()
			update_all()
		end,
	})
	if in_tmux then
		-- Images are drawn on the terminal, over tmux: they go when the pane is left (with
		-- tmux's `focus-events`), and come back where the pane is now.
		vim.api.nvim_create_autocmd("FocusLost", {
			group = group,
			callback = function()
				for win in pairs(placed) do
					remove(win)
				end
			end,
		})
		vim.api.nvim_create_autocmd("FocusGained", {
			group = group,
			callback = function()
				require("nml-nvim.tmux").refresh()
				M.redraw()
			end,
		})
	end
	vim.api.nvim_create_autocmd("ColorScheme", {
		group = group,
		callback = update_all,
	})
	vim.api.nvim_create_autocmd("TabLeave", {
		group = group,
		callback = function()
			for win in pairs(placed) do
				remove(win)
			end
		end,
	})
end

--- Draws a buffer's images, if Neovim and the terminal can.
---@param bufnr integer
function M.setup(bufnr)
	if not is_supported() then
		return
	end
	setup_global()
	if buffers[bufnr] then
		return
	end
	buffers[bufnr] = { images = {}, groups = {}, inline = false }
	vim.api.nvim_buf_attach(bufnr, false, {
		on_lines = function(_, buf, _, first)
			local state = buffers[buf]
			if not state then
				return true
			end
			touch(state, first)
		end,
		on_reload = function(_, buf)
			if buffers[buf] then
				touch(buffers[buf], 0)
			end
		end,
	})
end

--- Forgets a buffer.
---@param bufnr integer
function M.clear(bufnr)
	buffers[bufnr] = nil
	if vim.api.nvim_buf_is_valid(bufnr) then
		vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
	end
	M.redraw()
end

--- Turns images on or off: `on`, `off`, or `toggle` without an argument.
---@param arg? string
function M.toggle(arg)
	if not is_supported() then
		vim.notify("Images need Neovim 0.13 and a terminal with the kitty graphics protocol", vim.log.levels.WARN)
		return
	end
	if arg == "on" then
		M.enabled = true
	elseif arg == "off" then
		M.enabled = false
	else
		M.enabled = not M.enabled
	end
	if M.enabled then
		update_all()
	else
		for bufnr in pairs(buffers) do
			layout(bufnr)
		end
		M.redraw()
	end
end

return M
