-- 单个项目的快照：把「一个 tab 长什么样」变成可存盘的 JSON，再原样恢复。
--
-- 为什么自己写：resession 的会话是全局的（所有 tab + 所有 buffer + 一个
-- current_session 名字），tab 作用域只是它的一个特例，于是有了这些坑：
--   * 保存时不分 tab，一个 tab 的会话里塞进所有 tab 的 buffer；
--   * 载入时先 tabnew 再复用「干净 tab」，当前 tab 没被复用 → 多出一个空 tab；
--   * 窗口里只有终端/面板时整份快照变成空（wins = false, buffers = []）。
-- 现在一个 tab 一个文件，口径和 listed.lua 完全一致：只存 util.is_saved_buf。
--
-- 数据格式（v3）：
--   { v = 3, id, name, root, aux?, mtime,
--     wins = layout?, bufs = { { name, cursor?, options?, mark? } ... } }
--   layout = { "leaf", { bufname, cursor, width, height, options, current } }
--          | { "leaf", { terminal = "panel"|"sidebar"|"term", ... } }
--          | { "row"|"col", { layout... } }
local M = {}

local FORMAT = 3

-- 存盘时带上这些 buffer 选项（buflisted 不在其中：唯一 owner 是 listed.lua）
local BUF_OPTIONS = { "binary", "bufhidden", "filetype", "modifiable", "readonly" }

-- 窗口选项：影响观感、又不属于全局设置的那几个
local WIN_OPTIONS = {
	"number",
	"relativenumber",
	"wrap",
	"winfixwidth",
	"winfixheight",
	"foldmethod",
	"foldlevel",
}

local function util()
	return require("tab_workspace.util")
end

---@param bufnr integer
---@param keys string[]
---@param scope "bo"|"wo"
---@param win integer?
---@return table<string, any>
local function save_options(bufnr, keys, scope, win)
	local out = {}
	for _, name in ipairs(keys) do
		local ok, value = pcall(function()
			return scope == "bo" and vim.bo[bufnr][name] or vim.wo[win][name]
		end)
		if ok and value ~= nil then
			out[name] = value
		end
	end
	return out
end

---@return table? tab-terminal 集成（未安装则 nil）
local function term_integration()
	local ok, mod = pcall(require, "tab_workspace.integrations.tab_terminal")
	return ok and mod or nil
end

--- 一个窗口的存盘信息；不属于工作区的窗口返回 nil（浮窗等）
---@param win integer
---@param current integer
---@return table?
local function win_info(win, current)
	local bufnr = vim.api.nvim_win_get_buf(win)

	-- 终端窗口：进程存不下，只记种类，恢复时由 tab-terminal 起新 shell
	local term = term_integration()
	local kind = term and term.kind(win) or nil
	if kind then
		local cursor = vim.api.nvim_win_get_cursor(win)
		return {
			terminal = kind,
			cursor = { cursor[1], cursor[2] },
			width = vim.api.nvim_win_get_width(win),
			height = vim.api.nvim_win_get_height(win),
			options = save_options(bufnr, WIN_OPTIONS, "wo", win),
			current = win == current,
		}
	end

	if util().is_ephemeral_win(win) then
		return nil
	end
	if not util().is_saved_buf(bufnr) then
		return nil
	end
	local cursor = vim.api.nvim_win_get_cursor(win)
	return {
		bufname = vim.api.nvim_buf_get_name(bufnr),
		cursor = { cursor[1], cursor[2] },
		width = vim.api.nvim_win_get_width(win),
		height = vim.api.nvim_win_get_height(win),
		options = save_options(bufnr, WIN_OPTIONS, "wo", win),
		current = win == current,
	}
end

--- 递归剪掉不支持的窗口；只剩一个孩子时向上折叠
---@param node any
---@param current integer
---@return table?
local function prune_layout(node, current)
	if type(node) ~= "table" then
		return nil
	end
	if node[1] == "leaf" then
		local info = win_info(node[2], current)
		return info and { "leaf", info } or nil
	end
	local kids = {}
	for _, child in ipairs(node[2] or {}) do
		local kept = prune_layout(child, current)
		if kept then
			kids[#kids + 1] = kept
		end
	end
	if #kids == 0 then
		return nil
	end
	if #kids == 1 then
		return kids[1]
	end
	return { node[1], kids }
end

--- 一个 tab 的辅助根（没有就省略，不写空表）
---@param tab integer
---@return string[]?
local function aux_roots(tab)
	local ok, roots = pcall(require, "tab_workspace.roots")
	if not ok then
		return nil
	end
	local dirs = roots.aux(tab)
	return #dirs > 0 and dirs or nil
end

---@class TabWorkspaceSnapshot
---@field v integer
---@field id? string
---@field name? string
---@field root string
---@field aux? string[]
---@field mtime? integer
---@field wins? table
---@field bufs table[]

--- 捕获一个 tab
---@param tab integer
---@param project? table
---@param ws? table
---@return TabWorkspaceSnapshot
function M.capture(tab, project, ws)
	local root = require("tab_workspace.root")
	local state = require("tab_workspace.state")

	local data = {
		v = FORMAT,
		id = project and project.id,
		name = project and project.name,
		workspace = ws and ws.name,
		root = root.cwd(tab),
		aux = aux_roots(tab),
		mtime = os.time(),
		bufs = {},
	}

	-- 布局：以 winlayout 为骨架，剪掉面板/终端窗口
	local ok, layout = pcall(vim.fn.winlayout, vim.api.nvim_tabpage_get_number(tab))
	if ok and type(layout) == "table" then
		local current = vim.api.nvim_tabpage_get_win(tab)
		local pruned = prune_layout(layout, current)
		data.wins = pruned or nil
	end

	-- buffer：归属 ∪ 窗口显示，口径与 bufferline 一致
	local seen = {}
	for _, bufnr in ipairs(state.tab_buffers(tab)) do
		if util().is_saved_buf(bufnr) and not seen[bufnr] then
			seen[bufnr] = true
			local mark = vim.api.nvim_buf_get_mark(bufnr, '"')
			data.bufs[#data.bufs + 1] = {
				name = vim.api.nvim_buf_get_name(bufnr),
				options = save_options(bufnr, BUF_OPTIONS, "bo", nil),
				mark = (mark[1] and mark[1] > 0) and { mark[1], mark[2] } or nil,
			}
		end
	end
	return data
end

--- tab 是否「干净的空白 tab」：单窗口、无名、未修改。
--- 恢复快照时优先复用它（这正是「打开工作区多出一个空 tab」的修复点）。
---@param tab? integer
---@return boolean
function M.is_clean(tab)
	tab = tab or vim.api.nvim_get_current_tabpage()
	local wins = vim.api.nvim_tabpage_list_wins(tab)
	if #wins ~= 1 then
		return false
	end
	local buf = vim.api.nvim_win_get_buf(wins[1])
	return vim.api.nvim_buf_get_name(buf) == ""
		and vim.bo[buf].buftype == ""
		and not vim.bo[buf].modified
end

--- 把当前 tab 收敛成单窗口（buffer 一个都不删，改动也不会丢）
---@param tab integer
function M.clear(tab)
	if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
		pcall(vim.cmd.only, { mods = { emsg_silent = true } })
	end
end

---@param byname table<string, integer>
---@param info table
---@return integer?
local function resolve(bufnr_by_name, info)
	local name = info.bufname
	if type(name) ~= "string" or name == "" then
		return nil
	end
	return bufnr_by_name[name] or bufnr_by_name[vim.fn.fnamemodify(name, ":p")]
end

--- 恢复 buffer 列表，返回 name -> bufnr
---@param bufs? table[]
---@return table<string, integer>
local function load_buffers(bufs)
	local byname = {}
	for _, buf in ipairs(bufs or {}) do
		local name = buf.name
		if type(name) == "string" and name ~= "" and not name:find("^term://") then
			local bufnr = vim.fn.bufadd(name)
			pcall(vim.fn.bufload, bufnr)
			-- 先保持 unlisted：恢复结束后由 listed.relist 一次性排好，
			-- 否则 bufferline 会先画出「所有 tab 的 buffer」再刷新。
			vim.bo[bufnr].buflisted = false
			for opt, value in pairs(buf.options or {}) do
				pcall(function()
					vim.bo[bufnr][opt] = value
				end)
			end
			if type(buf.mark) == "table" and buf.mark[1] and buf.mark[1] > 0 then
				pcall(vim.api.nvim_buf_set_mark, bufnr, '"', buf.mark[1], buf.mark[2] or 0, {})
			end
			byname[name] = bufnr
			byname[vim.fn.fnamemodify(name, ":p")] = bufnr
		end
	end
	return byname
end

--- 按布局树建窗口；返回「该聚焦的窗口」
---@param node table
---@param win integer
---@param byname table<string, integer>
---@param current integer[]
local function place(node, win, byname, current)
	if node[1] == "leaf" then
		local info = node[2]
		if info.terminal then
			local term = term_integration()
			if term then
				term.restore(win, info.terminal)
			end
		else
			local bufnr = resolve(byname, info)
			if bufnr then
				pcall(vim.api.nvim_win_set_buf, win, bufnr)
			end
		end
		for opt, value in pairs(info.options or {}) do
			pcall(function()
				vim.wo[win][opt] = value
			end)
		end
		if type(info.cursor) == "table" then
			pcall(vim.api.nvim_win_set_cursor, win, info.cursor)
		end
		-- 尺寸在 leaf 上设：和 resession 的做法一致，分割树会自己收敛
		if info.width then
			pcall(vim.api.nvim_win_set_width, win, info.width)
		end
		if info.height then
			pcall(vim.api.nvim_win_set_height, win, info.height)
		end
		if info.current then
			current[1] = win
		end
		return
	end

	local wins = { win }
	local cmd = node[1] == "row" and "vsplit" or "split"
	for i = 2, #node[2] do
		vim.api.nvim_set_current_win(wins[i - 1])
		pcall(vim.cmd, cmd)
		wins[i] = vim.api.nvim_get_current_win()
	end
	for i, child in ipairs(node[2]) do
		place(child, wins[i], byname, current)
	end
end

--- 在当前 tab 里恢复一份快照。
--- 调用方负责先把当前 tab 准备成「干净 tab」（workspace.open_project 会做）。
---@param data? table
---@return boolean ok
function M.restore(data)
	if type(data) ~= "table" or type(data.root) ~= "string" or data.root == "" then
		return false
	end
	local tab = vim.api.nvim_get_current_tabpage()

	M.clear(tab)

	-- 1) 主根 + 辅助根。目录被删了就跳过（不因为旧快照让打开工作区失败）
	if vim.fn.isdirectory(data.root) == 1 then
		local workspace = require("tab_workspace.workspace")
		workspace.set_root(data.root)
	end
	if type(data.aux) == "table" then
		local ok, roots = pcall(require, "tab_workspace.roots")
		if ok then
			roots.set(tab, data.aux)
		end
	end

	-- 2) buffer + 布局
	local byname = load_buffers(data.bufs)
	local win = vim.api.nvim_get_current_win()
	local current = {}
	if type(data.wins) == "table" then
		place(data.wins, win, byname, current)
		if current[1] and vim.api.nvim_win_is_valid(current[1]) then
			vim.api.nvim_set_current_win(current[1])
		end
	else
		-- 没有布局（旧快照 / 当时只有面板）：至少把第一个 buffer 显示出来
		local first = type(data.bufs) == "table" and data.bufs[1]
		local bufnr = first and byname[first.name]
		if bufnr then
			pcall(vim.api.nvim_win_set_buf, win, bufnr)
		end
	end

	-- 3) 归属：谁属于这个 tab
	local session = require("tab_workspace.session")
	session.claim(tab, data)
	return true
end

M.FORMAT = FORMAT

return M
