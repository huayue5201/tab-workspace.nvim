-- 归属（ownership）：快照恢复后，把 buffer 归到正确的 tab，再交给 listed.relist。
--
-- 以前这个模块是 resession 扩展的入口（export / on_session_restore），
-- 现在会话内核自带，export 只作为兼容 API 保留（宿主若有旧扩展仍能调用）。
local util = require("tab_workspace.util")
local state = require("tab_workspace.state")
local listed = require("tab_workspace.listed")

local M = {}

local FORMAT = 2

---@param tab integer
---@return string[]
local function owned_names(tab)
	local names = {}
	for bufnr in pairs(state.owned(tab) or {}) do
		if util.is_saved_buf(bufnr) then
			names[#names + 1] = vim.api.nvim_buf_get_name(bufnr)
		end
	end
	table.sort(names)
	return names
end

---@param tab integer
---@return string[]?
local function tab_aux(tab)
	local ok, roots = pcall(require, "tab_workspace.roots")
	if not ok then
		return nil
	end
	local dirs = roots.aux(tab)
	return #dirs > 0 and dirs or nil
end

--- 兼容 API：导出某个 tab（或全部 tab）的归属。
---@param tabpage? integer
---@return table
function M.export(tabpage)
	local function entry(tab)
		return {
			root = require("tab_workspace.root").cwd(tab),
			names = owned_names(tab),
			aux = tab_aux(tab),
		}
	end
	if tabpage then
		return { v = FORMAT, scoped = true, list = { entry(tabpage) } }
	end
	local list = {}
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		list[#list + 1] = entry(tab)
	end
	return { v = FORMAT, list = list }
end

--- 快照恢复后重建归属：只动这个 tab，其他 tab 的归属原样保留。
---@param tab integer
---@param data? table 快照（含 bufs）
function M.claim(tab, data)
	local set = {}
	for _, buf in ipairs((data and data.bufs) or {}) do
		if type(buf.name) == "string" and buf.name ~= "" then
			local bufnr = vim.fn.bufnr(buf.name)
			if bufnr > 0 and util.is_saved_buf(bufnr) then
				set[bufnr] = true
			end
		end
	end
	-- 合并（state.replace 是整表替换，别把别的 tab 一起清了）
	local merged = {}
	for _, other in ipairs(vim.api.nvim_list_tabpages()) do
		if other ~= tab then
			local copy = {}
			for bufnr in pairs(state.owned(other) or {}) do
				copy[bufnr] = true
			end
			merged[other] = copy
		end
	end
	merged[tab] = set
	state.replace(merged)

	-- 窗口里显示的 buffer 也归它（面板/浮窗由 state 自己排除）
	for _, bufnr in ipairs(state.window_buffers(tab)) do
		state.claim(tab, bufnr)
	end
end

--- 按当前窗口布局重建归属（快照不可用时的兜底）
function M.rebuild()
	state.reset()
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		for _, bufnr in ipairs(state.window_buffers(tab)) do
			state.claim(tab, bufnr)
		end
	end
	listed.relist()
end

--- 兼容旧扩展的入口：忽略参数，交给调用方在恢复完成后调 on_post_load
---@param _ table?
function M.on_session_restore(_)
	-- 会话内核已直接调用 session.claim，这里什么都不用做
end

--- 恢复完成：重排 buflisted（唯一实现仍在 listed.lua）
function M.on_post_load()
	listed.relist()
end

return M
