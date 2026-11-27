-- 会话内核的存储层：路径、JSON 原子写、项目快照的读写。
--
-- 这里不再依赖 resession。旧版本所有「存 A 打开成 B」的 bug 都来自
-- resession 的全局会话模型（一个文件里塞所有 tab + 所有 buffer + 当前会话名），
-- 现在每个项目一个文件，写入前不需要再猜归属：
--
--   <data>/tab_workspace/workspaces.json     工作空间定义（registry.lua）
--   <data>/tab_workspace/projects/<id>.json  单个项目的快照（布局/buffer/cwd）
--
-- 分工：
--   store.lua     —— 存取原语 + 保存入口（save_tab / save_all）
--   registry.lua  —— 工作空间定义与 tab 绑定
--   snapshot.lua  —— 一个 tab 的快照捕获/恢复
--   legacy.lua    —— 旧的 resession 会话文件导入
--   session_guard —— autosave 调度（定时器 / 退出 / 切 tab）
local M = {}

local uv = vim.uv or vim.loop

local DEFAULT_CONFIG = {
	-- 相对路径按 stdpath("data") 解析；也可以传绝对路径（测试/多实例）
	dir = "tab_workspace",
	-- 旧版 resession 会话目录（只为迁移读取，不会写）
	legacy_dir = "session",
}

local config = vim.deepcopy(DEFAULT_CONFIG)
local loading = false
local post_load_hooks = {}

-- ================= 路径 =================

---@param dir string
---@return string
local function resolve_dir(dir)
	if type(dir) == "string" and dir:sub(1, 1) == "/" then
		return (dir:gsub("/+$", ""))
	end
	return vim.fs.joinpath(vim.fn.stdpath("data"), dir or "tab_workspace")
end

---@return string
function M.dir()
	return resolve_dir(config.dir)
end

---@return string
function M.projects_dir()
	return vim.fs.joinpath(M.dir(), "projects")
end

---@return string
function M.workspaces_file()
	return vim.fs.joinpath(M.dir(), "workspaces.json")
end

---@return string
function M.imported_file()
	return vim.fs.joinpath(M.dir(), "imported.json")
end

---@param project_id string
---@return string
function M.snapshot_file(project_id)
	return vim.fs.joinpath(M.projects_dir(), tostring(project_id) .. ".json")
end

--- 旧版 resession 会话目录
---@return string
function M.legacy_dir()
	local dir = config.legacy_dir or "session"
	if vim.fn.fnamemodify(dir, ":p"):sub(1, 1) == "/" then
		return vim.fn.fnamemodify(dir, ":p"):gsub("/+$", "")
	end
	return vim.fs.joinpath(vim.fn.stdpath("data"), dir)
end

-- ================= JSON =================

---@param path string
---@return table?
function M.read_json(path)
	local fd = io.open(path, "r")
	if not fd then
		return nil
	end
	local raw = fd:read("*a")
	fd:close()
	if type(raw) ~= "string" or raw == "" then
		return nil
	end
	local ok, data = pcall(vim.json.decode, raw)
	return (ok and type(data) == "table") and data or nil
end

--- 原子写：先写 .tmp 再 rename，避免写一半被 kill 掉留下坏文件
---@param path string
---@param data table
---@return boolean ok
function M.write_json(path, data)
	local ok, raw = pcall(vim.json.encode, data)
	if not ok then
		return false
	end
	vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
	local tmp = path .. ".tmp"
	local fd = io.open(tmp, "w")
	if not fd then
		return false
	end
	fd:write(raw)
	fd:close()
	local renamed = uv.fs_rename(tmp, path)
	if not renamed then
		os.remove(tmp)
		return false
	end
	return true
end

--- 规范化目录：绝对路径、解析符号链接、去掉末尾 /
---@param path? string
---@return string?
function M.norm(path)
	if type(path) ~= "string" or path == "" then
		return nil
	end
	local abs = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
	local ok, real = pcall(uv.fs_realpath, abs)
	return ((ok and real) or abs):gsub("/+$", "")
end

-- ================= 快照读写 =================

---@param project_id string
---@return table?
function M.read_snapshot(project_id)
	local data = M.read_json(M.snapshot_file(project_id))
	if type(data) ~= "table" or type(data.root) ~= "string" or data.root == "" then
		return nil
	end
	return data
end

---@param project_id string
---@param data table
---@return boolean
function M.write_snapshot(project_id, data)
	return M.write_json(M.snapshot_file(project_id), data)
end

---@param project_id string
---@return boolean
function M.delete_snapshot(project_id)
	local path = M.snapshot_file(project_id)
	local ok, err = os.remove(path)
	if ok then
		return true
	end
	return err ~= nil and vim.fn.filereadable(path) == 0
end

-- ================= 保存 / 载入 =================

---@param tab integer
---@return boolean
local function is_empty_tab(tab)
	local wins = vim.api.nvim_tabpage_list_wins(tab)
	if #wins ~= 1 then
		return false
	end
	local buf = vim.api.nvim_win_get_buf(wins[1])
	return vim.api.nvim_buf_get_name(buf) == ""
		and vim.bo[buf].buftype == ""
		and not vim.bo[buf].modified
end

--- 保存单个 tab 的快照。
---
--- 没绑定过的 tab 会先按当前根目录懒绑定（registry.ensure_tab）：
--- 手动 :tabnew 开出来的 tab 也会被保存，不会因为「没走 new_workspace」而丢状态。
---@param tab? integer
---@param opts? { quiet?: boolean }
---@return boolean ok
---@return table? project
function M.save_tab(tab, opts)
	opts = opts or {}
	tab = tab or vim.api.nvim_get_current_tabpage()
	if not vim.api.nvim_tabpage_is_valid(tab) then
		return false
	end
	local registry = require("tab_workspace.registry")
	local ws_id = registry.binding(tab)
	-- 干净空 tab 不值得为它创造一个工作空间
	if not ws_id and is_empty_tab(tab) then
		return false
	end
	local ws, project = registry.ensure_tab(tab)
	if not ws or not project then
		return false
	end
	-- tab 的 cwd 被改到别处（:tcd / root 自动跟随）时，定义层跟着走，
	-- 否则下次打开会回到旧根，而快照写的是新根。
	local cwd = require("tab_workspace.root").cwd(tab)
	if cwd and vim.fn.isdirectory(cwd) == 1 and M.norm(cwd) ~= M.norm(project.root) then
		registry.set_project_root(project.id, cwd)
		project = registry.get_project(project.id) or project
	end
	local snapshot = require("tab_workspace.snapshot")
	local data = snapshot.capture(tab, project, ws)
	if not M.write_snapshot(project.id, data) then
		if not opts.quiet then
			vim.notify("tab_workspace: failed to write snapshot for " .. project.root, vim.log.levels.WARN)
		end
		return false, project
	end
	return true, project
end

--- 保存所有 tab（autosave / VimLeavePre / <leader>lss 的统一入口）
---@param opts? { quiet?: boolean }
function M.save_all(opts)
	opts = opts or {}
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		pcall(M.save_tab, tab, opts)
	end
	pcall(require("tab_workspace.registry").save, require("tab_workspace.registry").load())
end

--- 工作空间列表（名字，按 mru 降序）——给删除/调试 UI 用
---@return string[]
function M.list()
	local names = {}
	for _, ws in ipairs(require("tab_workspace.registry").list()) do
		names[#names + 1] = ws.name
	end
	return names
end

--- 当前 tab 所属工作空间的名字
---@return string?
function M.current()
	local registry = require("tab_workspace.registry")
	local ws_id = registry.binding(vim.api.nvim_get_current_tabpage())
	if not ws_id then
		return nil
	end
	local ws = registry.get_by_id(ws_id)
	return ws and ws.name or nil
end

--- 删除一个已保存的工作空间（定义 + 快照）；打开中的 tab 不受影响
---@param name string
---@return boolean ok
---@return string? err
function M.delete(name)
	local registry = require("tab_workspace.registry")
	local ws = registry.get(name)
	if not ws then
		return false, "workspace not found: " .. tostring(name)
	end
	return registry.delete(ws.id), nil
end

--- 载入工作空间（打开它的所有项目）。参数可以是 id 或名字。
---@param name string
---@param opts? table
---@return boolean
function M.load(name, opts)
	return require("tab_workspace.workspace").open_workspace(name, opts)
end

--- 兼容旧 API：`save(name)` 等价于保存全部（快照按项目分文件，不再需要名字）
---@param _ string?
---@param opts? table
function M.save(_, opts)
	M.save_all(opts)
end

--- 是否正在恢复快照（期间不要 relist / 抢归属 / 删 buffer）
---@return boolean
function M.is_loading()
	return loading
end

---@param value boolean
function M.set_loading(value)
	loading = value == true
end

--- 注册恢复完成钩子（宿主用来补渲染、同步本地配置）
---@param fn fun()
function M.on_post_load(fn)
	if type(fn) == "function" then
		post_load_hooks[#post_load_hooks + 1] = fn
	end
end

--- 快照恢复完成后触发所有钩子（在 schedule 里跑，等窗口真正就位）
function M.emit_post_load()
	vim.schedule(function()
		for _, fn in ipairs(post_load_hooks) do
			pcall(fn)
		end
	end)
end

--- 初始化：准备目录 + 导入旧 resession 会话
---@param opts? { dir?: string, legacy_dir?: string }
---@return boolean
function M.setup(opts)
	config = vim.tbl_extend("force", config, opts or {})
	vim.fn.mkdir(M.projects_dir(), "p")
	local ok, legacy = pcall(require, "tab_workspace.legacy")
	if ok then
		pcall(legacy.import_all)
	end
	return true
end

return M
