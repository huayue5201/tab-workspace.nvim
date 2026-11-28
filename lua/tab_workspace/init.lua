-- 每 tab 独立工作区：每个 tab 只显示自己的 buffer（bufferline 隔离），
-- 每个 tab 有独立 cwd（快照会自动保存/恢复）。
--
-- 概念：工作空间（workspace）= 一组项目；项目（project）= 一个 tab + 一个主根。
-- 会话内核自带，不依赖 resession。
--
-- 代码布局（lua/tab_workspace/）：
--   util.lua      —— buffer / 窗口 / 加载状态的判定
--   state.lua     —— buffer 归属表（tab -> bufnr 集合）、最近访问的 tab
--   listed.lua    —— buflisted 同步（"listed = 当前 tab 可见" 的唯一实现）
--   lifecycle.lua —— 关闭 buffer、清理已关闭 tab 的孤儿 buffer
--   registry.lua  —— 工作空间定义（workspaces.json）与 tab ↔ 项目绑定
--   store.lua     —— 路径 / JSON 原子写 / 项目快照读写 / save_all
--   snapshot.lua  —— 一个 tab 的布局+buffer 捕获与恢复
--   session.lua   —— 归属（ownership）恢复；保留旧 export API
--   legacy.lua    —— 旧 resession 会话文件的一次性导入
--   lsp.lua       —— 每 tab 的 LSP 生命周期
--   root.lua      —— 按当前文件判定项目根（marker / LSP）并自动切 tab 根目录
--   workspace.lua —— 切根目录、打开/关闭工作空间与项目、选择器
--   session_guard.lua —— autosave 调度（定时器 / 退出 / 切 tab）
--   local_settings.lua —— 工作区本地配置（<根>/.nvim.lua）的加载与回滚
--   cwd_guard.lua —— cwd 失效（目录被删）的自愈：启动时 + 切 tab 时
-- 本文件只留公共 API 与 setup/autocmd 挂接。
local util = require("tab_workspace.util")
local state = require("tab_workspace.state")
local listed = require("tab_workspace.listed")
local lifecycle = require("tab_workspace.lifecycle")
local store = require("tab_workspace.store")
local lsp = require("tab_workspace.lsp")
local workspace = require("tab_workspace.workspace")
local root = require("tab_workspace.root")
local roots = require("tab_workspace.roots")
local local_settings = require("tab_workspace.local_settings")
local cwd_guard = require("tab_workspace.cwd_guard")

local M = {}

---@type TabWorkspaceConfig
M.config = {}

local GROUP = "TabWorkspace"

-- 恢复完成后的钩子是否已注册（setup 只跑一次）
local hooks_installed = false

-- 公共 API：只留「操作/查询工作区状态」的入口，实现委托给内部模块。
-- 纯谓词（is_float_win、is_managed_buf 等）在 tab_workspace.util 里，不在这里重复。
M.picker = workspace.picker
M.tab_items = workspace.tab_items
M.goto_tab = workspace.goto_tab
M.alternate = workspace.alternate
M.new_workspace = workspace.new_workspace
M.add_project = workspace.add_project
M.workspace_menu = workspace.workspace_menu
M.toggle_root_pin = workspace.toggle_root_pin
M.close_workspace_tabs = workspace.close_workspace_tabs
M.open_workspace = workspace.open_workspace
M.open_project = workspace.open_project
M.workspaces = workspace.workspaces
M.current_workspace = workspace.current_workspace
M.close_project = workspace.close_project
M.close_workspace = workspace.close_workspace
M.delete_workspace = workspace.delete_workspace
M.rename_workspace = workspace.rename_workspace
M.set_workspace_name = workspace.set_workspace_name
M.workspace_name = root.name
M.root = root.cwd
M.set_root = workspace.set_root
M.prompt_root = workspace.prompt_root
M.root_back = root.back
M.root_unpin = root.unpin
M.root_pinned = root.pinned
M.attach_root = workspace.attach_root
M.detach_root = workspace.detach_root
M.aux_roots = roots.aux
M.find_root = roots.find_root
M.workspace_tree = workspace.tree
M.visible_buffers = listed.visible_buffers
M.close_buffer = lifecycle.close_buffer
M.save_session = workspace.save_session
M.load_session = workspace.load_session
M.delete_session = workspace.delete_session
M.edit_local_settings = local_settings.edit
M.reload_local_settings = local_settings.reload
M.guard_cwd = cwd_guard.ensure

---@class TabWorkspaceConfig
---@field lsp_stop_on_leave boolean 离开 tab 后是否停掉它不再用的 LSP client
---@field lsp_restart_on_enter boolean 进入 tab 时是否恢复被停掉的 client
---@field lsp_stop_delay integer 延迟多久（毫秒）停，给快速切回来留缓冲
---@field is_server_enabled fun(name: string, bufnr: integer): boolean? 按项目判断 LSP server 是否启用
---@field auto_root boolean 是否按当前文件自动切换 tab 根目录
---@field root_markers string[]|nil 判定项目根的标记文件（nil = 用 root.lua 的默认列表）
---@field hide_in_bar fun(bufnr: integer): boolean? 该 buffer 是否不占 bufferline 一格（默认按 buftype）
---@field on_change fun()? buflisted 变化后的重绘回调（默认 redrawtabline）
---@field excluded_filetypes table<string, boolean>? 不参与工作区归属的 filetype
---@field takeover_exrc boolean 是否接管 'exrc'（默认 false；工作区配置模块会关掉它)
---@field guard_cwd boolean cwd 失效（目录被删）时是否自动切到有效目录（默认 true）
---@field store? { dir?: string, legacy_dir?: string } 会话内核配置（dir 相对 stdpath("data")，也可传绝对路径）

---@param opts? TabWorkspaceConfig
function M.setup(opts)
	M.config = vim.tbl_deep_extend("force", {
		lsp_stop_on_leave = true,
		lsp_restart_on_enter = true,
		lsp_stop_delay = 5000,
		auto_root = true,
		root_markers = nil,
		takeover_exrc = false,
		guard_cwd = true,
	}, M.config or {}, opts or {})
	-- 必须最先跑：cwd 失效时，后面每个 setup 里读 cwd 的插件都会连环报错
	cwd_guard.setup({ enabled = M.config.guard_cwd })
	-- 会话内核：准备目录 + 导入旧的 resession 会话（幂等）
	store.setup(M.config.store)
	if not hooks_installed then
		hooks_installed = true
		-- 快照恢复结束后：各 tab 的根已就位，项目本地配置跟着落位
		store.on_post_load(function()
			local_settings.sync()
		end)
	end
	lsp.configure(M.config)
	root.setup({ enabled = M.config.auto_root, markers = M.config.root_markers })
	listed.configure({ hide_in_bar = M.config.hide_in_bar, on_change = M.config.on_change })
	util.configure({ excluded_filetypes = M.config.excluded_filetypes })
	-- 项目本地配置（.nvim.lua）随工作区加载/回滚；takeover_exrc 时才关掉 'exrc'
	local_settings.setup({ takeover_exrc = M.config.takeover_exrc })

	-- 启动时把当前 tab 已显示的 buffer 归位
	local current = vim.api.nvim_get_current_tabpage()
	for _, bufnr in ipairs(state.window_buffers(current)) do
		state.claim(current, bufnr)
	end

	local group = vim.api.nvim_create_augroup(GROUP, { clear = true })

	-- 进入窗口的 buffer 自动归当前 tab，并保持 listed。
	-- 浮窗/侧栏除外：它们内部常显示真实文件 buffer（buftype == ""），
	-- 在这里 claim + listed 会让它凭空出现在 bufferline 上。
	-- 会话加载期间不要抢归属（resession 还在按名字恢复 buffer）。
	vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
		group = group,
		callback = function(args)
			if util.resession_loading() then
				return
			end
			local win = vim.api.nvim_get_current_win()
			if util.is_ephemeral_win(win) then
				return
			end
			local tab = vim.api.nvim_win_get_tabpage(win)
			if state.claim(tab, args.buf) then
				-- 刚在真实窗口里显示的 buffer，必然属于当前 tab 的可见集合；
				-- 但终端这类「不占 bufferline」的 buffer 保持 unlisted
				vim.bo[args.buf].buflisted = not listed.is_bar_hidden(args.buf)
			end
		end,
	})

	vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
		group = group,
		callback = function(args)
			if listed.is_toggling() then
				return
			end
			state.forget(args.buf)
		end,
	})

	-- 打开/切到某个文件时：它不在本 tab 的根内，就把根切到它所属的项目根。
	-- 「在根内」是绝大多数情况，此时零动作（见 root.maybe_follow）。
	vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
		group = group,
		callback = function(args)
			if util.resession_loading() then
				return
			end
			root.maybe_follow(args.buf)
		end,
	})

	-- 记住切走前的 tab，用于 alternate / tab_items 的最近使用排序
	vim.api.nvim_create_autocmd("TabLeave", {
		group = group,
		callback = function()
			if not util.resession_loading() then
				state.touch(vim.api.nvim_get_current_tabpage())
			end
		end,
	})

	-- 切到另一个 tab 后：同步 buflisted + 同步 LSP。
	--   进入的 tab：恢复它需要、但离开期间被停掉的 client（FileType 不会再触发）
	--   离开的 tab：延迟停掉它独占的 client（给快速切回来留缓冲，TabEnter 会取消）
	vim.api.nvim_create_autocmd("TabEnter", {
		group = group,
		callback = function()
			if util.resession_loading() then
				return
			end
			local tab = vim.api.nvim_get_current_tabpage()
			-- relist 必须同步：TabEnter 在首帧绘制之前触发，此时改好 buflisted，
			-- 第一帧就是当前 tab 的正确集合；放到 schedule 里会先画一帧「所有 tab 的
			-- buffer」再刷新，这就是切 tab 时的闪烁。
			listed.relist()
			vim.schedule(function()
				if not vim.api.nvim_tabpage_is_valid(tab) or vim.api.nvim_get_current_tabpage() ~= tab then
					return
				end
				-- 有些切 tab 路径（:tabnew、会话恢复、:tab sbuffer）触发 TabEnter 时，
				-- 窗口里还是上一个 tab 的 buffer，那一刻的窗口快照会把旧 buffer 算进来。
				-- 事件循环结束后窗口才真正拿到本 tab 的 buffer，此时再校一次归属与 listed。
				for _, bufnr in ipairs(state.window_buffers(tab)) do
					state.claim(tab, bufnr)
				end
				listed.relist()
				lsp.sync(tab)
			end)
		end,
	})

	-- 关闭 tab 后：清归属（顺带删掉孤儿 buffer / 收编未保存的），停掉它独占的 LSP
	vim.api.nvim_create_autocmd("TabClosed", {
		group = group,
		callback = function()
			root.prune()
			vim.schedule(function()
				lifecycle.prune()
				lsp.on_tab_closed()
			end)
		end,
	})

	-- 主根变了：如果新主根也在辅助根里，从辅助列表里摘掉（不重复显示同一目录）
	vim.api.nvim_create_autocmd({ "DirChanged", "User" }, {
		group = group,
		pattern = { "DirChanged", "TabWorkspaceRoot" },
		callback = function(args)
			if args.event == "User" and args.pattern ~= "TabWorkspaceRoot" then
				return
			end
			roots.reconcile(vim.api.nvim_get_current_tabpage())
		end,
	})
end

--- 兼容旧 API：会话内核已内置，不再需要挂接 resession。
--- 宿主键位里若还留着 `require("tab_workspace").attach_resession()` 的调用，直接返回 true。
---@return boolean ok
function M.attach_resession()
	return true
end

return M
