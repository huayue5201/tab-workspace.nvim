-- 工作空间注册表：唯一的「定义层」。
--
-- 概念（与 IDE 对齐）：
--   工作空间（workspace） = 一组项目，只有名字 + 项目列表，可跨设备/可提交
--   项目（project）       = 一个 tab + 一个主根目录（辅助根是它的附加目录）
--   快照（snapshot）      = 某个项目的布局/buffer，机器本地、自动保存（store.lua）
--
-- 本模块只负责「哪些目录属于哪个工作空间」以及「这个 tab 是哪个项目」。
-- tab 的绑定存在 tab 变量里（tw_workspace / tw_project），tab 关掉就自然消失；
-- 磁盘上只留工作空间与项目，不记录「当前打开了哪些 tab」。
--
-- 持久化：<data>/tab_workspace/workspaces.json
--   { v = 1, workspaces = { { id, name, mru, active, projects = { { id, root, name } } } } }
local M = {}

local uv = vim.uv or vim.loop

local FORMAT = 1
local seq = 0

---@return table
local function store()
	return require("tab_workspace.store")
end

--- 生成短 id（用作项目快照的文件名，必须稳定且唯一）
---@param prefix string
---@return string
function M.new_id(prefix)
	seq = (seq + 1) % 100000
	return string.format("%s-%x%05d", prefix, math.floor(uv.hrtime() / 1000) % 0xffffff, seq)
end

-- ================= 持久化 =================

---@return { v: integer, workspaces: table[] }
function M.load()
	local doc = store().read_json(store().workspaces_file())
	if type(doc) ~= "table" or type(doc.workspaces) ~= "table" then
		doc = { v = FORMAT, workspaces = {} }
	end
	doc.v = FORMAT
	return doc
end

---@param doc table
---@return boolean
function M.save(doc)
	return store().write_json(store().workspaces_file(), doc)
end

---@param doc table
---@param id string
---@return table?
local function find_id(doc, id)
	for _, ws in ipairs(doc.workspaces) do
		if ws.id == id then
			return ws
		end
	end
end

---@param doc table
---@param id string
---@return table?, table?
local function find_project(doc, id)
	for _, ws in ipairs(doc.workspaces) do
		for _, project in ipairs(ws.projects or {}) do
			if project.id == id then
				return ws, project
			end
		end
	end
end

--- 按 mru 降序排列的工作空间列表（当前使用的在最前）
---@return table[]
function M.list()
	local doc = M.load()
	local list = doc.workspaces
	table.sort(list, function(a, b)
		return (a.mru or 0) > (b.mru or 0)
	end)
	return list
end

--- 接受 id 或名字
---@param key string?
---@return table?
function M.get(key)
	if type(key) ~= "string" or key == "" then
		return nil
	end
	local doc = M.load()
	local ws = find_id(doc, key)
	if ws then
		return ws
	end
	for _, candidate in ipairs(doc.workspaces) do
		if candidate.name == key then
			return candidate
		end
	end
end

---@param ws_id string
---@return table?
function M.get_by_id(ws_id)
	return find_id(M.load(), ws_id)
end

--- 按项目 id 找项目
---@param project_id string
---@return table? project
function M.get_project(project_id)
	local _, project = find_project(M.load(), project_id)
	return project
end

--- 项目主根变了（用户在项目 tab 里 :tcd 到别处、或 root 自动跟随换了目录）
---@param project_id string
---@param root string
---@return boolean
function M.set_project_root(project_id, root)
	if not project_id or not root or root == "" then
		return false
	end
	local doc = M.load()
	local _, project = find_project(doc, project_id)
	if not project then
		return false
	end
	root = store().norm(root)
	if project.root == root then
		return false
	end
	project.root = root
	M.save(doc)
	return true
end

---@param root string
---@return table?, table? 工作空间与项目（按 project.root 匹配）
function M.find_by_root(root)
	local dir = store().norm(root)
	if not dir then
		return nil
	end
	for _, ws in ipairs(M.list()) do
		for _, project in ipairs(ws.projects or {}) do
			if store().norm(project.root) == dir then
				return ws, project
			end
		end
	end
end

---@param ws_id string
function M.touch(ws_id)
	local doc = M.load()
	local ws = find_id(doc, ws_id)
	if not ws then
		return
	end
	ws.mru = os.time()
	M.save(doc)
end

---@param ws_id string
---@param project_id? string
function M.set_active(ws_id, project_id)
	local doc = M.load()
	local ws = find_id(doc, ws_id)
	if not ws then
		return
	end
	ws.active = project_id
	M.save(doc)
end

--- 新建工作空间（名字重复时自动加序号）
---@param name? string
---@param root? string 可选：顺手加一个项目
---@return table
function M.create(name, root)
	local doc = M.load()
	if not name or name == "" then
		name = type(root) == "string" and vim.fn.fnamemodify(root, ":t") or "workspace"
	end
	local base, n = name, 1
	local taken = {}
	for _, ws in ipairs(doc.workspaces) do
		taken[ws.name] = true
	end
	while taken[name] do
		n = n + 1
		name = string.format("%s (%d)", base, n)
	end
	local ws = { id = M.new_id("ws"), name = name, mru = os.time(), projects = {} }
	doc.workspaces[#doc.workspaces + 1] = ws
	M.save(doc)
	if type(root) == "string" and root ~= "" then
		local project = M.add_project(ws.id, root)
		if project then
			ws.active = project.id
			M.set_active(ws.id, project.id)
		end
	end
	return M.get_by_id(ws.id) or ws
end

---@param ws_id string
---@param name string
---@return boolean
function M.rename(ws_id, name)
	local doc = M.load()
	local ws = find_id(doc, ws_id)
	if not ws or not name or name == "" then
		return false
	end
	ws.name = name
	M.save(doc)
	return true
end

--- 删除工作空间：连带删掉它所有项目的快照文件
---@param ws_id string
---@return boolean
function M.delete(ws_id)
	local doc = M.load()
	local ws = find_id(doc, ws_id)
	if not ws then
		return false
	end
	for _, project in ipairs(ws.projects or {}) do
		pcall(store().delete_snapshot, project.id)
	end
	for i, candidate in ipairs(doc.workspaces) do
		if candidate.id == ws_id then
			table.remove(doc.workspaces, i)
			break
		end
	end
	M.save(doc)
	return true
end

--- 往工作空间里加一个项目（同根去重）
---@param ws_id string
---@param root string
---@param name? string
---@return table? project
function M.add_project(ws_id, root, name)
	local doc = M.load()
	local ws = find_id(doc, ws_id)
	local dir = store().norm(root)
	if not ws or not dir or vim.fn.isdirectory(dir) == 0 then
		return nil
	end
	for _, project in ipairs(ws.projects or {}) do
		if store().norm(project.root) == dir then
			return project
		end
	end
	local project = { id = M.new_id("p"), root = dir, name = (name and name ~= "") and name or vim.fn.fnamemodify(dir, ":t") }
	ws.projects = ws.projects or {}
	ws.projects[#ws.projects + 1] = project
	M.save(doc)
	return project
end

--- 从工作空间里移除一个项目（连带删快照）
---@param ws_id string
---@param project_id string
---@return boolean
function M.remove_project(ws_id, project_id)
	local doc = M.load()
	local ws = find_id(doc, ws_id)
	if not ws then
		return false
	end
	for i, project in ipairs(ws.projects or {}) do
		if project.id == project_id then
			table.remove(ws.projects, i)
			if ws.active == project_id then
				ws.active = ws.projects[1] and ws.projects[1].id or nil
			end
			M.save(doc)
			pcall(store().delete_snapshot, project_id)
			return true
		end
	end
	return false
end

--- 项目改名（只影响 picker/标题显示）
---@param project_id string
---@param name string
---@return boolean
function M.rename_project(project_id, name)
	local doc = M.load()
	local _, project = find_project(doc, project_id)
	if not project or not name or name == "" then
		return false
	end
	project.name = name
	M.save(doc)
	return true
end

-- ================= tab 绑定 =================

--- tab 上记录的绑定（tab 变量，随 tab 关闭自动消失）
---@param tab integer
---@return string? ws_id, string? project_id
function M.binding(tab)
	local t = vim.t[tab]
	if type(t) ~= "table" then
		return nil
	end
	return t.tw_workspace, t.tw_project
end

---@param tab integer
---@param ws_id string
---@param project_id string
function M.bind(tab, ws_id, project_id)
	local t = vim.t[tab]
	t.tw_workspace = ws_id
	t.tw_project = project_id
end

---@param tab integer
function M.unbind(tab)
	local t = vim.t[tab]
	t.tw_workspace = nil
	t.tw_project = nil
end

--- 找到 tab 对应的「工作空间 + 项目」；没绑定时按当前根目录懒绑定。
---
--- 懒绑定是「手动 :tabnew 的 tab 也不会丢状态」的关键：第一次保存时，
--- 若当前目录已在某个工作空间里就直接并进去，否则为它建一个单项目工作空间。
---@param tab? integer
---@return table? ws, table? project
function M.ensure_tab(tab)
	tab = tab or vim.api.nvim_get_current_tabpage()
	if not vim.api.nvim_tabpage_is_valid(tab) then
		return nil
	end
	local ws_id, project_id = M.binding(tab)
	if ws_id and project_id then
		local doc = M.load()
		local ws = find_id(doc, ws_id)
		local _, project = find_project(doc, project_id)
		if ws and project then
			return ws, project
		end
		-- 定义被删了（例如用户删了工作空间）：清掉陈旧绑定，走下面的重建
		M.unbind(tab)
	end

	local root = require("tab_workspace.root")
	local dir = store().norm(root.cwd(tab))
	if not dir then
		return nil
	end
	-- 1) 目录已经在某个项目里：直接并入
	local ws, project = M.find_by_root(dir)
	if ws and project then
		M.bind(tab, ws.id, project.id)
		return ws, project
	end
	-- 2) 新目录：建一个单项目工作空间，名字 = tab 当前显示名
	local created = M.create(root.name(tab), dir)
	project = created.projects and created.projects[1]
	if not project then
		return nil
	end
	M.bind(tab, created.id, project.id)
	return created, project
end

--- 绑定到这个工作空间的所有活着的 tab
---@param ws_id string
---@return integer[]
function M.tabs_of_ws(ws_id)
	local out = {}
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		local bound_ws = M.binding(tab)
		if bound_ws == ws_id then
			out[#out + 1] = tab
		end
	end
	return out
end

--- 通用：按 project_id 找已经打开的 tab
---@param project_id string
---@return integer?
function M.tab_of_project(project_id)
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		local _, bound_project = M.binding(tab)
		if bound_project == project_id then
			return tab
		end
	end
end

return M
