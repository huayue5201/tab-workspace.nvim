-- 工作区动作：切根目录、新建/打开/关闭工作空间与项目、保存快照。
--
-- 术语（与 registry.lua 一致）：
--   工作空间（workspace）= 一组项目，磁盘上只有定义（名字 + 目录列表）
--   项目（project）      = 一个 tab + 一个主根目录
--   快照（snapshot）     = 项目的布局/buffer，自动保存，不需要手动「保存会话」
local lifecycle = require("tab_workspace.lifecycle")
local state = require("tab_workspace.state")

local M = {}

---@return table
local function registry()
	return require("tab_workspace.registry")
end

---@return table
local function store()
	return require("tab_workspace.store")
end

--- 设置当前 tab 的工作区根目录（按 tab 用 :tcd，neo-tree 会经 DirChanged 自动跟随）
---@param dir? string
---@return boolean ok
function M.set_root(dir)
	if not dir or dir == "" then
		dir = vim.fn.getcwd()
	end
	dir = vim.fn.fnamemodify(vim.fn.expand(dir), ":p")
	-- 末尾的 / 让 :tcd 之后的显示更好看，同时 isdirectory 也接受它
	if vim.fn.isdirectory(dir) == 0 then
		vim.notify(string.format("workspace root does not exist: %s", dir), vim.log.levels.WARN)
		return false
	end
	-- 用表形式传参：目录里带空格/特殊字符也不需要手动 fnameescape
	local ok, err = pcall(vim.cmd.tcd, { args = { dir } })
	if ok then
		-- 显式设根 = 锁定：自动跟随不再覆盖它（<leader>lwR 解除）
		require("tab_workspace.root").set_pin(vim.api.nvim_get_current_tabpage(), dir)
	else
		vim.notify(string.format("failed to switch workspace root: %s", tostring(err)), vim.log.levels.ERROR)
	end
	return ok
end

--- 交互式设置当前 tab 根目录
---@param on_done? fun(ok: boolean)
function M.prompt_root(on_done)
	vim.ui.input({ prompt = "Workspace root: ", default = vim.fn.getcwd(), completion = "dir" }, function(input)
		if not input or input == "" then
			return
		end
		local ok = M.set_root(input)
		if on_done then
			on_done(ok)
		end
	end)
end

-- ================= 名字 =================

--- 重命名当前工作空间（同时更新定义层名字与 tab 显示别名；空串 = 恢复默认）
---@param name string
---@return boolean
function M.set_workspace_name(name)
	local root = require("tab_workspace.root")
	local tab = vim.api.nvim_get_current_tabpage()
	local ws_id = registry().binding(tab)
	if ws_id and (name or "") ~= "" then
		registry().rename(ws_id, name)
	end
	root.set_alias(root.cwd(), name)
	local label = root.name()
	if (name or "") == "" then
		vim.notify(string.format("workspace name reset → %s", label), vim.log.levels.INFO)
	else
		vim.notify(string.format("workspace renamed → %s", label), vim.log.levels.INFO)
	end
	return true
end

--- 交互式重命名当前工作空间：留空回车 = 恢复默认名
function M.rename_workspace()
	local root = require("tab_workspace.root")
	local dir = root.cwd()
	local ws_id = registry().binding(vim.api.nvim_get_current_tabpage())
	local ws = ws_id and registry().get_by_id(ws_id)
	local current = (ws and ws.name) or root.alias(dir) or root.name()
	vim.ui.input({ prompt = string.format("Workspace name (%s): ", dir), default = current }, function(input)
		if input == nil then
			return -- 取消
		end
		M.set_workspace_name(input)
	end)
end

-- ================= 保存 =================

--- 立即把所有 tab 的快照写盘（autosave 之外的手动入口，<leader>lst / <leader>lss）
---@param opts? { notify?: boolean }
function M.save_session(opts)
	opts = opts or {}
	store().save_all({ quiet = true })
	if opts.notify then
		vim.notify("tab_workspace: snapshots saved", vim.log.levels.INFO)
	end
end

-- ================= 列表 / 切换 =================

--- 工作区（tab）列表：列表切换的唯一数据源，也开放给用户自建 UI。
---
--- 默认按最近使用排序（当前 tab 在前，其余按最近访问，没访问过的补在末尾）；
--- 传 `{ order = "number" }` 按 tab 序号排。切 tab 时 tab 序号会变，所以序号只用来显示。
---@class TabWorkspaceItem
---@field tab integer tabpage handle
---@field number integer tab 序号（从 1 开始）
---@field name string 工作区名（别名 > 根目录末段）
---@field dir string 根目录（家目录写成 ~）
---@field buffers integer 该 tab 的 buffer 数
---@field current boolean 是否是当前 tab
---@field workspace? string 所属工作空间名
---@field project? string 所属项目名

---@param opts? { order?: "recent"|"number" }
---@return TabWorkspaceItem[]
function M.tab_items(opts)
	opts = opts or {}
	local root = require("tab_workspace.root")
	local current = vim.api.nvim_get_current_tabpage()
	local tabs, seen = {}, {}
	local function add(tab)
		if not seen[tab] then
			seen[tab] = true
			tabs[#tabs + 1] = tab
		end
	end

	if opts.order == "number" then
		for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
			add(tab)
		end
	else
		add(current)
		for _, tab in ipairs(state.recent_tabs()) do
			add(tab)
		end
		for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
			add(tab)
		end
	end

	local items = {}
	for _, tab in ipairs(tabs) do
		local ws_name, project_name
		local ws_id, project_id = registry().binding(tab)
		if ws_id then
			local ws = registry().get_by_id(ws_id)
			ws_name = ws and ws.name or nil
			for _, project in ipairs((ws and ws.projects) or {}) do
				if project.id == project_id then
					project_name = project.name
					break
				end
			end
		end
		items[#items + 1] = {
			tab = tab,
			number = vim.api.nvim_tabpage_get_number(tab),
			name = root.name(tab),
			dir = vim.fn.fnamemodify(root.cwd(tab), ":~"),
			buffers = #state.tab_buffers(tab),
			current = tab == current,
			workspace = ws_name,
			project = project_name,
		}
	end
	return items
end

--- 切到某个工作区（tab）：接受 tabpage handle、tab 序号、或 tab_items() 的条目
---@param target integer|TabWorkspaceItem
---@return boolean 是否切换成功
function M.goto_tab(target)
	local tab = type(target) == "table" and target.tab or target
	if type(tab) ~= "number" then
		return false
	end
	if not vim.api.nvim_tabpage_is_valid(tab) then
		tab = vim.api.nvim_list_tabpages()[tab]
	end
	if not tab or not vim.api.nvim_tabpage_is_valid(tab) then
		return false
	end
	vim.api.nvim_set_current_tabpage(tab)
	return true
end

--- 在当前 tab 与上一个 tab 之间切换（多步切换用 picker / tab_items）
function M.alternate()
	local current = vim.api.nvim_get_current_tabpage()
	for _, tab in ipairs(state.recent_tabs()) do
		if tab ~= current then
			vim.api.nvim_set_current_tabpage(tab)
			return
		end
	end
end

-- ================= 打开 =================

--- 在「当前 tab（若干净）或新 tab」里恢复一个项目
---@param project table
---@param ws table
---@param opts? { reuse?: boolean }
---@return integer tab
function M.open_project(project, ws, opts)
	opts = opts or {}
	local snapshot = require("tab_workspace.snapshot")
	local current = vim.api.nvim_get_current_tabpage()
	-- 只有「干净、且还没绑定到别的工作空间的空 tab」才复用 —— 这正是
	-- 「打开工作区多出一个空 tab」的修复点；已绑定的空 tab 不能抢，否则原项目丢 tab。
	if not (opts.reuse and snapshot.is_clean(current) and registry().binding(current) == nil) then
		vim.cmd("tabnew")
	end
	local tab = vim.api.nvim_get_current_tabpage()
	registry().bind(tab, ws.id, project.id)

	local data = store().read_snapshot(project.id)
	if data then
		snapshot.restore(data)
	else
		-- 第一次打开：没有快照，只把根设好
		if vim.fn.isdirectory(project.root) == 0 then
			vim.notify(string.format("project root does not exist: %s", project.root), vim.log.levels.WARN)
		else
			M.set_root(project.root)
		end
	end
	return tab
end

--- 打开工作空间：已打开的项目直接切过去，没打开的项目按定义顺序依次恢复。
---@param key string? 工作空间 id 或名字；省略 = 交互选择
---@param opts? table
---@return boolean ok
function M.open_workspace(key, opts)
	if not key then
		return M.picker(opts)
	end
	local ws = registry().get(key)
	if not ws then
		vim.notify(string.format("workspace not found: %s", tostring(key)), vim.log.levels.WARN)
		return false
	end
	if #(ws.projects or {}) == 0 then
		vim.notify(string.format("workspace has no projects: %s", ws.name), vim.log.levels.WARN)
		return false
	end

	local ok, err = pcall(function()
		store().set_loading(true)
		local first = true
		local focused
		for _, project in ipairs(ws.projects) do
			local tab = registry().tab_of_project(project.id)
			if not tab then
				tab = M.open_project(project, ws, { reuse = first })
			end
			first = false
			if project.id == ws.active then
				focused = tab
			end
		end
		focused = focused or registry().tab_of_project(ws.projects[1].id)
		if focused and vim.api.nvim_tabpage_is_valid(focused) then
			vim.api.nvim_set_current_tabpage(focused)
		end
		registry().touch(ws.id)
	end)
	store().set_loading(false)

	if not ok then
		vim.notify(string.format("failed to open workspace %s: %s", ws.name, tostring(err)), vim.log.levels.ERROR)
		return false
	end

	require("tab_workspace.listed").relist()
	store().emit_post_load()
	return true
end

--- 把一个目录作为项目加进已存在的工作空间，并打开它的 tab。
---@param ws table 工作空间
---@param abs string 归一化后的绝对路径
---@return boolean
local function add_to_workspace(ws, abs)
	local project = registry().add_project(ws.id, abs)
	if not project then
		vim.notify("failed to add project: " .. abs, vim.log.levels.ERROR)
		return false
	end

	-- 已经打开过（比如刚才在别的 tab 里打开）：切过去，不重复开 tab
	local existing = registry().tab_of_project(project.id)
	if existing then
		registry().set_active(ws.id, project.id)
		vim.api.nvim_set_current_tabpage(existing)
		return true
	end

	M.save_session()
	-- 新建/加项目与「打开工作空间」同一套复用规则：当前是干净空 tab 就地用它，
	-- 否则新开 tab（不再无条件 tabnew，否则从空 tab 新建会剩一个空 tab）
	M.open_project(project, ws, { reuse = true })
	registry().set_active(ws.id, project.id)
	return true
end

---@param dir string
---@return string?
local function resolve_dir(dir)
	local abs = store().norm(dir)
	if not abs or vim.fn.isdirectory(abs) == 0 then
		vim.notify(string.format("workspace root does not exist: %s", tostring(dir)), vim.log.levels.WARN)
		return nil
	end
	return abs
end

--- 新建工作空间（目录已属于某个工作空间时，直接打开它）。
---@param dir? string
---@return boolean|nil
function M.new_workspace(dir)
	if not dir or dir == "" then
		-- 先问目录再建 tab：取消就什么都不做
		vim.ui.input({ prompt = "New workspace root: ", default = vim.fn.getcwd(), completion = "dir" }, function(input)
			if input and input ~= "" then
				M.new_workspace(input)
			end
		end)
		return
	end
	local abs = resolve_dir(dir)
	if not abs then
		return false
	end

	local existing_ws, existing_project = registry().find_by_root(abs)
	if existing_ws then
		if registry().tab_of_project(existing_project.id) then
			registry().set_active(existing_ws.id, existing_project.id)
			return M.open_workspace(existing_ws.id)
		end
		return add_to_workspace(existing_ws, abs)
	end

	local ws = registry().create(vim.fn.fnamemodify(abs, ":t"))
	return add_to_workspace(ws, abs)
end

--- 把目录作为新项目加进「当前 tab 所属的工作空间」（当前 tab 未绑定则先按它的根懒绑定）
---@param dir? string
---@return boolean|nil
function M.add_project(dir)
	if not dir or dir == "" then
		vim.ui.input({ prompt = "Add project root: ", default = vim.fn.getcwd(), completion = "dir" }, function(input)
			if input and input ~= "" then
				M.add_project(input)
			end
		end)
		return
	end
	local abs = resolve_dir(dir)
	if not abs then
		return false
	end

	local ws = registry().ensure_tab(vim.api.nvim_get_current_tabpage())
	if not ws then
		return false
	end
	return add_to_workspace(ws, abs)
end

--- 载入工作空间（兼容旧 API 名）
---@param name? string
---@param opts? table
function M.load_session(name, opts)
	if not name then
		return M.picker(opts)
	end
	return M.open_workspace(name, opts)
end

--- 当前 tab 的根：已锁定则解锁（恢复自动跟随），否则把当前 cwd 锁成根。
--- 一个键两种状态，取代旧的「设根 / 解绑 / 回到上一个」三个键。
---@return boolean pinned_now
function M.toggle_root_pin()
	local root = require("tab_workspace.root")
	if root.pinned() then
		return not root.unpin()
	end
	return root.set_pin(vim.api.nvim_get_current_tabpage(), root.cwd())
end

--- 工作空间的二级动作菜单：lwl 选中已有工作空间后进来。
--- 打开/切换是默认动作（回车两次即打开），其余都是季度级频次的操作。
---@param item table picker 的 workspace item
---@param opts? { select?: fun(items: table[], o: table, on_choice: fun(item?: table)) }
---@return boolean
function M.workspace_menu(item, opts)
	opts = opts or {}
	local select = opts.select or vim.ui.select
	local ws = item and item.ws
	if not ws then
		return false
	end

	local tabs = registry().tabs_of_ws(ws.id)
	local open_tab = tabs[1]
	local actions = {
		{
			key = "open",
			label = open_tab and "切换到（已打开）" or "打开",
			run = function()
				return M.open_workspace(ws.id, opts)
			end,
		},
		{
			key = "add",
			label = "加入一个项目…",
			run = function()
				vim.ui.input({ prompt = "Project root: ", default = vim.fn.getcwd(), completion = "dir" }, function(input)
					if input and input ~= "" then
						add_to_workspace(ws, input)
					end
				end)
				return true
			end,
		},
		{
			key = "rename",
			label = "重命名…",
			run = function()
				vim.ui.input({ prompt = "Workspace name: ", default = ws.name }, function(input)
					if input and input ~= "" then
						registry().rename(ws.id, input)
						vim.notify(string.format('renamed to "%s"', input))
					end
				end)
				return true
			end,
		},
		{
			key = "edit",
			label = open_tab and "编辑本地配置 (.nvim.lua)" or "编辑本地配置（需先打开）",
			run = function()
				if not open_tab then
					vim.notify("open the workspace first", vim.log.levels.INFO)
					return false
				end
				vim.api.nvim_set_current_tabpage(open_tab)
				M.edit_local_settings()
				return true
			end,
		},
		{
			key = "close",
			label = open_tab and "关闭它的 tab（保留定义）" or "关闭它的 tab（未打开）",
			run = function()
				return M.close_workspace_tabs(ws.id)
			end,
		},
		{
			key = "delete",
			label = "删除（含快照）",
			run = function()
				return M.delete_workspace(ws.id)
			end,
		},
	}

	local function format(action)
		return string.format("%s  [%s]", action.label, action.key)
	end

	select(actions, { prompt = "Workspace: " .. ws.name, format_item = format }, function(action)
		if not action then
			return
		end
		action.run()
	end)
	return true
end

-- ================= 关闭 / 删除 =================

--- 关闭当前项目（tab）：先存快照，再关 tab，最后清理孤儿 buffer。
---@return boolean
function M.close_project()
	if #vim.api.nvim_list_tabpages() <= 1 then
		vim.notify("last workspace: use :q to quit Neovim", vim.log.levels.INFO)
		return false
	end
	local tab = vim.api.nvim_get_current_tabpage()
	store().save_tab(tab, { quiet = true })
	vim.cmd("tabclose")
	lifecycle.prune()
	-- 把工作空间的 focus 交给同组剩下的 tab
	local ws_id = registry().binding(vim.api.nvim_get_current_tabpage())
	if ws_id then
		local tabs = registry().tabs_of_ws(ws_id)
		if tabs[1] then
			local _, project_id = registry().binding(tabs[1])
			registry().set_active(ws_id, project_id)
		end
	end
	return true
end

--- 关掉某个工作空间的所有 tab（只关 tab，保留定义）；删除定义用 delete_workspace。
---@param ws_id string
---@param opts? { quiet?: boolean }
---@return boolean
function M.close_workspace_tabs(ws_id, opts)
	opts = opts or {}
	local ws = registry().get_by_id(ws_id)
	local tabs = registry().tabs_of_ws(ws_id)
	if #tabs == 0 then
		vim.notify("workspace is not open", vim.log.levels.INFO)
		return false
	end

	if not opts.quiet then
		local choice = vim.fn.confirm(
			string.format("Close workspace %s (%d tabs)?", ws and ws.name or ws_id, #tabs),
			"&Yes\n&No",
			2
		)
		if choice ~= 1 then
			return false
		end
	end

	-- 先存：tabclose 之后就抓不到这些 tab 的布局了
	store().save_all({ quiet = true })
	for i = #tabs, 1, -1 do
		local tab = tabs[i]
		if vim.api.nvim_tabpage_is_valid(tab) and #vim.api.nvim_list_tabpages() > 1 then
			vim.api.nvim_set_current_tabpage(tab)
			pcall(vim.cmd.tabclose)
		end
	end
	lifecycle.prune()
	return true
end

--- 关闭当前工作空间（它的所有 tab）；单 tab 时等价于 close_project。
---@return boolean
function M.close_workspace()
	local ws_id = registry().binding(vim.api.nvim_get_current_tabpage())
	if not ws_id then
		return M.close_project()
	end
	if #registry().tabs_of_ws(ws_id) <= 1 then
		return M.close_project()
	end
	return M.close_workspace_tabs(ws_id)
end

--- 删除工作空间定义（连带它的项目快照）。打开中的 tab 会解绑，不会被关掉。
---@param name? string 省略 = 交互选择
---@return boolean
function M.delete_workspace(name)
	local all = registry().list()
	local function do_delete(ws)
		if not ws then
			return false
		end
		local choice = vim.fn.confirm(
			string.format('Delete workspace "%s" (%d projects)?', ws.name, #(ws.projects or {})),
			"&Yes\n&No",
			2
		)
		if choice ~= 1 then
			return false
		end
		for _, tab in ipairs(registry().tabs_of_ws(ws.id)) do
			registry().unbind(tab)
		end
		registry().delete(ws.id)
		vim.notify(string.format('deleted workspace "%s"', ws.name))
		return true
	end

	if name then
		return do_delete(registry().get(name))
	end
	if #all == 0 then
		vim.notify("没有可删除的工作空间", vim.log.levels.INFO)
		return false
	end
	vim.ui.select(all, {
		prompt = "Delete workspace",
		format_item = function(ws)
			local roots = {}
			for _, project in ipairs(ws.projects or {}) do
				roots[#roots + 1] = vim.fn.fnamemodify(project.root, ":~")
			end
			return string.format("%s  %s", ws.name, table.concat(roots, ", "))
		end,
	}, function(wa)
		do_delete(wa)
	end)
	return true
end

--- 兼容旧 API 名
function M.delete_session()
	return M.delete_workspace()
end

-- ================= 选择器 =================

--- 工作空间选择器
---
--- 列表 = 已打开的 tab（最近使用的在前） + 已保存的工作空间 + 「打开新目录」。
--- 选择已打开的 tab → 切过去；选择工作空间 → 打开它缺失的项目并聚焦到 active 项目；
--- 选择「打开新目录」→ 在当前工作空间里加项目（当前 tab 没绑定时新建工作空间）。
---
--- 注意：这里**不再**预先 `tabnew`。复不复用当前 tab 由 snapshot.is_clean 决定，
--- 否则就会重现「从干净 tab 打开工作区，结果多一个空 tab」。
---@param opts? table `select` 可换成自己的选择器（签名同 vim.ui.select），
--- `dir` 可覆盖存储目录
function M.picker(opts)
	opts = opts or {}
	local select = opts.select or vim.ui.select
	local root = require("tab_workspace.root")

	local items = {}
	for _, item in ipairs(M.tab_items()) do
		item.kind = "tab"
		items[#items + 1] = item
	end

	-- 已保存的工作空间（mru 降序）；标出「已打开几个项目」
	local workspaces = registry().list()
	local open_counts = {}
	for _, ws in ipairs(workspaces) do
		local count = 0
		for _, project in ipairs(ws.projects or {}) do
			if registry().tab_of_project(project.id) then
				count = count + 1
			end
		end
		open_counts[ws.id] = count
		items[#items + 1] = {
			kind = "workspace",
			ws = ws,
			name = ws.name,
			projects = #(ws.projects or {}),
			open = count,
			dirs = (function()
				local dirs = {}
				for _, project in ipairs(ws.projects or {}) do
					dirs[#dirs + 1] = vim.fn.fnamemodify(project.root, ":~")
				end
				return table.concat(dirs, ", ")
			end)(),
		}
	end

	if registry().binding(vim.api.nvim_get_current_tabpage()) then
		items[#items + 1] = { kind = "add" }
	end
	items[#items + 1] = { kind = "new" }

	---@param item table
	---@return string
	local function format_item(item)
		if item.kind == "new" then
			return "+ Open new workspace…"
		end
		if item.kind == "add" then
			return "+ Add project to this workspace…"
		end
		if item.kind == "tab" then
			return string.format(
				"%s %d  %s  %s  %d buf",
				item.current and "●" or "○",
				item.number,
				item.name,
				item.dir,
				item.buffers
			)
		end
		local status = item.open > 0 and string.format("  [open %d/%d]", item.open, item.projects) or ""
		return string.format("▸ %s  (%d)  %s%s", item.name, item.projects, item.dirs, status)
	end

	select(items, {
		prompt = "Workspace",
		format_item = format_item,
	}, function(item)
		if not item then
			return
		end
		if item.kind == "tab" then
			M.goto_tab(item)
		elseif item.kind == "workspace" then
			M.workspace_menu(item, opts)
		elseif item.kind == "add" then
			M.add_project()
		else
			M.new_workspace()
		end
	end)
end

-- ================= 辅助根（主根 + N 辅助根）=================

--- 给当前工作区附加一个辅助根（<leader>lw+）
--- cwd 永远是主根；辅助根只影响多根消费者（<leader>ew 的 workspace 树、快照）。
---@param dir? string 省略则交互输入
function M.attach_root(dir)
	local roots = require("tab_workspace.roots")
	local function run(input)
		local ok, err = roots.attach(vim.api.nvim_get_current_tabpage(), input)
		if not ok then
			vim.notify("not attached: " .. tostring(err), vim.log.levels.WARN)
		end
		return ok
	end
	if dir then
		return run(dir)
	end
	vim.ui.input(
		{ prompt = "Attach root directory: ", default = vim.fn.getcwd() .. "/", completion = "dir" },
		function(input)
			if input and input ~= "" then
				run(input)
			end
		end
	)
end

--- 移除辅助根（<leader>lw-）：无参数时在当前辅助根里选
---@param dir? string
function M.detach_root(dir)
	local roots = require("tab_workspace.roots")
	local tab = vim.api.nvim_get_current_tabpage()
	if dir then
		if not roots.detach(tab, dir) then
			vim.notify("not an extra root: " .. dir, vim.log.levels.WARN)
		end
		return
	end
	local list = roots.aux(tab)
	if #list == 0 then
		vim.notify("no extra roots in this workspace", vim.log.levels.INFO)
		return
	end
	vim.ui.select(list, {
		prompt = "Remove extra root: ",
		format_item = function(d)
			return vim.fn.fnamemodify(d, ":~")
		end,
	}, function(choice)
		if choice then
			roots.detach(tab, choice)
		end
	end)
end

--- 打开多根树（neo-tree 的 workspace 源）
function M.tree()
	vim.cmd("Neotree workspace toggle")
end

--- 当前 tab 所属工作空间（定义层对象）
---@return table? ws, table? project
function M.current_workspace()
	return registry().ensure_tab(vim.api.nvim_get_current_tabpage())
end

--- 所有已保存的工作空间
---@return table[]
function M.workspaces()
	return registry().list()
end

return M
