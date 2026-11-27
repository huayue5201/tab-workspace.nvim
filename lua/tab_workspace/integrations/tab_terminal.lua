-- 终端窗口的存盘/恢复（可选依赖 tab-terminal.nvim）。
--
-- 终端进程本身没法放进 JSON，所以「存」只是记下这是一个终端窗口、它是哪种
-- （面板 / 侧栏 / 普通分屏），「恢复」时让 tab-terminal 在同一个窗口里起一个
-- 新 shell —— 位置与尺寸由快照里的布局负责。
--
-- tab-terminal.nvim 不需要任何改动：它已经暴露了 `restore_win(win, as_panel)`
-- 与 `sidebar.restore_win(win)`，这里只是调用方。
local M = {}

--- 这个窗口是不是终端窗口？是则返回种类
---@param win integer
---@return "sidebar"|"panel"|"term"|nil
function M.kind(win)
	if vim.w[win].tab_term_sidebar then
		return "sidebar"
	end
	if vim.w[win].tab_term_panel then
		return "panel"
	end
	local buf = vim.api.nvim_win_get_buf(win)
	if vim.bo[buf].buftype == "terminal" then
		return "term"
	end
	return nil
end

--- 在已有窗口里重建终端；失败时保持窗口原样（降级成空窗口，不打断整个恢复）
---@param win integer
---@param kind "sidebar"|"panel"|"term"
---@return boolean ok
function M.restore(win, kind)
	if kind == "sidebar" then
		local ok = pcall(function()
			require("tab_terminal.sidebar").restore_win(win)
		end)
		return ok
	end
	local ok = pcall(function()
		require("tab_terminal").restore_win(win, kind == "panel")
	end)
	return ok
end

return M
