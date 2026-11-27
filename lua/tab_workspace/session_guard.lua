-- autosave 调度：定时器 + 退出 + 切 tab 各存一次。
--
-- 以前这里还有一套「会话归属校验」（fits）：resession 只有一份 current_session，
-- 载入 A 之后在 B 里干活会把 B 写进 A.json。现在快照按项目分文件（store.save_all
-- 每个 tab 写自己的文件），归属天然不会串，所以策略层只剩「什么时候存」。
local M = {}

--- 立即保存（VimLeavePre / 定时器 / 手动调用）
---@param opts? { notify?: boolean }
function M.autosave(opts)
	local ok, err = pcall(require("tab_workspace.store").save_all, { quiet = true })
	if not ok then
		vim.notify("tab_workspace: autosave failed: " .. tostring(err), vim.log.levels.WARN)
		return false
	end
	if opts and opts.notify then
		vim.notify("tab_workspace: snapshots saved", vim.log.levels.INFO)
	end
	return true
end

--- 兼容旧 API：按项目分文件后不存在「会话被别的项目覆盖」的问题
---@return boolean
function M.fits()
	return true
end

--- 注册 autosave：定时器 + VimLeavePre + TabLeave（切走前存一下，别等 60 秒）
---@param opts? { interval?: integer, notify?: boolean }
function M.setup_autosave(opts)
	opts = opts or {}
	local interval = math.max(tonumber(opts.interval) or 60, 5)
	local uv = vim.uv or vim.loop

	if M._timer then
		M._timer:close()
		M._timer = nil
	end

	local group = vim.api.nvim_create_augroup("TabWorkspaceSessionAutosave", { clear = true })
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = group,
		callback = function()
			M.autosave({ notify = false })
		end,
	})
	-- 切 tab 前保存离开的那个：TabLeave 里它还是 current tab
	vim.api.nvim_create_autocmd("TabLeave", {
		group = group,
		callback = function()
			pcall(require("tab_workspace.store").save_tab, vim.api.nvim_get_current_tabpage(), { quiet = true })
		end,
	})

	M._timer = assert(uv.new_timer())
	M._timer:start(
		interval * 1000,
		interval * 1000,
		vim.schedule_wrap(function()
			M.autosave({ notify = opts.notify == true })
		end)
	)
end

--- 测试/退出用：停掉定时器
function M.stop_autosave()
	if M._timer then
		M._timer:close()
		M._timer = nil
	end
end

return M
