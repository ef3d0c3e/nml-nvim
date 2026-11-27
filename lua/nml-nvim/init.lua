local M = {}

---@class nml.Options
---@field lsp? boolean Register and enable the server as `nml` (default true).
---@field cmd? string[] The server's command (default `{ "nml", "lsp" }`).
---@field luals? string|false The path of LuaLS, or `false` to go without it.
---@field conceal? boolean Draw markers, bullets, checkboxes, quotes and code headers (default true).
---@field style? boolean Highlight emphasis, headings, links and code (default true).
---@field code? boolean Highlight code blocks with their language's syntax (default true).
---@field follow? boolean The live preview follows the cursor (default true).
---@field codelens? boolean Show the status of `:run` blocks in code lenses (default true).
---@field fold? boolean Fold with the server's ranges: sections, blocks, lists (default true).
---@field picker? "auto"|"snacks"|"telescope"|"select" The picker of `:NmlSymbols` (default "auto": the first installed).
---@field images? nml.ImageOptions|false Draw math, LaTeX, Graphviz, Typst and images in the buffer (Neovim 0.13, a terminal with the kitty graphics protocol).

---@class nml.ImageOptions
---@field inline? "cursor"|"always"|"never" Where inline math is drawn: under the cursor's line (default), under every line, or not.
---@field scale? number The size of renders, relative to the text (default 1).
---@field max_height? integer The most rows an image takes (default 20).
---@field cell_size? [number, number] The size of the terminal's cells in pixels, if Neovim cannot tell it.
---@field zindex? integer Where images are drawn: below the text when negative (default -1).

---@type nml.Options
M.options = {
	lsp = true,
	conceal = true,
	style = true,
	code = true,
	follow = true,
	codelens = true,
	fold = true,
	picker = "auto",
	images = { inline = "cursor", scale = 1, max_height = 20, zindex = -1 },
}

--- Optional: the extras work without it, for a server registered by other means.
---@param opts? nml.Options
function M.setup(opts)
	opts = opts or {}
	if opts.images == true then
		opts.images = nil
	end
	M.options = vim.tbl_deep_extend("force", M.options, opts)
	if not M.options.lsp then
		return
	end
	local config = {}
	if M.options.cmd then
		config.cmd = M.options.cmd
	end
	if M.options.luals ~= nil then
		config.init_options = { luals = M.options.luals }
	end
	vim.lsp.config("nml", config)
	vim.lsp.enable("nml")
end

--- The buffers each client's extras are attached to.
local attached = {}

--- Attaches the extras of the NML server to a buffer: called on `LspAttach`.
---@param client vim.lsp.Client
---@param bufnr integer
function M.attach(client, bufnr)
	attached[client.id] = attached[client.id] or {}
	if attached[client.id][bufnr] then
		return
	end
	attached[client.id][bufnr] = true

	local extras = {}
	for _, name in ipairs({ "conceal", "style", "code", "images" }) do
		if M.options[name] then
			extras[#extras + 1] = require("nml-nvim." .. name)
		end
	end
	for _, extra in ipairs(extras) do
		extra.setup(bufnr)
	end
	local function update()
		for _, extra in ipairs(extras) do
			extra.update(client, bufnr)
		end
	end
	require("nml-nvim.util").on_change(client, bufnr, update)
	update()
	if M.options.fold then
		require("nml-nvim.outline").setup(bufnr)
	end
	if M.options.codelens then
		require("nml-nvim.run").setup(client, bufnr)
	end
end

--- Forgets a buffer whose client detached, or that was unloaded.
---@param client_id integer
---@param bufnr integer
function M.detach(client_id, bufnr)
	if attached[client_id] then
		attached[client_id][bufnr] = nil
	end
	for _, name in ipairs({ "conceal", "style", "code", "images" }) do
		require("nml-nvim." .. name).clear(bufnr)
	end
end

return M
