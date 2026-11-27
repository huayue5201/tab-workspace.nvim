-- 旧版 resession 会话文件迁移：一次性把 <data>/session/*.json 变成
-- 「工作空间定义 + 项目快照」，之后内核不再读写那些文件（原文件保留不删）。
--
-- 映射关系：
--   resession 会话文件             → 工作空间（名字 = 文件名）
--   文件里的 tab_workspace.list[1] → 项目（root + 辅助根 + buffer 归属）
--   tabs[1].wins / buffers         → 快照（布局 + buffer 列表）
--
-- 只取第一个 tab：旧版 tab 作用域会话本来就是「一个 tab 一个文件」；
-- 多 tab 的全量会话（`:mksession` 式）按 tab 顺序逐个导成独立项目太容易误伤，
-- 这里只导第一个 tab，足够覆盖用户平时的 <leader>lss。
local M = {}

---@param name string
---@return boolean
local function is_term(name)
	return type(name) == "string" and name:find("^term://") ~= nil
end

--- 剪掉指向终端的布局叶子（终端进程没法存盘）
---@param node any
---@return table?
local function sanitize_layout(node)
	if type(node) ~= "table" then
		return nil
	end
	if node[1] == "leaf" then
		local info = node[2]
		if type(info) ~= "table" then
			return nil
		end
		-- 旧 resession 由宿主扩展认领的终端窗口：记下种类，布局保留
		if info.extension == "tab_terminal" then
			local kind = type(info.extension_data) == "table" and info.extension_data.kind or "term"
			return { "leaf", { terminal = kind, width = info.width, height = info.height, current = info.current } }
		end
		if is_term(info.bufname) then
			return nil
		end
		return node
	end
	local kids = {}
	for _, child in ipairs(node[2] or {}) do
		local kept = sanitize_layout(child)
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

--- 把一份 resession 会话数据转成快照
---@param data table
---@return { root: string, aux: string[]?, wins: table?, bufs: table[] }?
function M.from_resession(data)
	if type(data) ~= "table" then
		return nil
	end
	local tw = type(data.tab_workspace) == "table" and data.tab_workspace or nil
	local entry
	if tw and tw.v == 2 and type(tw.list) == "table" then
		entry = tw.list[1]
	elseif tw then
		-- v1：以 tab 序号为键，取第一个
		for _, value in pairs(tw) do
			if type(value) == "table" then
				entry = { names = value }
				break
			end
		end
	end

	local tab = type(data.tabs) == "table" and data.tabs[1] or nil
	local root = entry and entry.root or (type(tab) == "table" and tab.cwd) or nil
	if type(root) ~= "string" or root == "" then
		root = type(data.global) == "table" and data.global.cwd or nil
	end
	if type(root) ~= "string" or root == "" or vim.fn.isdirectory(root) == 0 then
		return nil
	end

	local bufs = {}
	for _, buf in ipairs(type(data.buffers) == "table" and data.buffers or {}) do
		if type(buf) == "table" and type(buf.name) == "string" and buf.name ~= "" and not is_term(buf.name) then
			bufs[#bufs + 1] = {
				name = buf.name,
				cursor = buf.cursor,
				options = buf.options,
			}
		end
	end

	return {
		root = root,
		aux = type(entry) == "table" and type(entry.aux) == "table" and entry.aux or nil,
		wins = type(tab) == "table" and sanitize_layout(tab.wins) or nil,
		bufs = bufs,
	}
end

--- 导出一个旧会话文件
---@param path string
---@param name string
---@return boolean
local function import_one(path, name)
	local registry = require("tab_workspace.registry")
	local store = require("tab_workspace.store")
	local snapshot = require("tab_workspace.snapshot")

	local raw = store.read_json(path)
	local converted = M.from_resession(raw)
	if not converted then
		return false
	end
	-- 同一个目录已经导入过（可能来自别的旧文件）就不重复建工作空间
	local existing = registry.find_by_root(converted.root)
	if existing then
		return false
	end

	local ws = registry.create(name, converted.root)
	local project = ws and ws.projects and ws.projects[1]
	if not project then
		return false
	end
	converted.v = snapshot.FORMAT
	converted.id = project.id
	converted.name = project.name
	converted.workspace = ws.name
	converted.mtime = os.time()
	return store.write_snapshot(project.id, converted)
end

--- 扫描旧目录并导入（幂等：已导入过的文件记录在 imported.json）
---@return integer count
function M.import_all()
	local store = require("tab_workspace.store")
	local dir = store.legacy_dir()
	if vim.fn.isdirectory(dir) == 0 then
		return 0
	end

	local imported = store.read_json(store.imported_file()) or {}
	local count = 0
	local ok, iter = pcall(vim.fs.dir, dir)
	if not ok or not iter then
		return 0
	end
	for entry, kind in iter do
		if kind == "file" and entry:sub(-5) == ".json" then
			local path = vim.fs.joinpath(dir, entry)
			local name = entry:sub(1, -6)
			-- 空名字的会话（旧版 <leader>lss 直接回车写出来的）没有可读的标识
			if name ~= "" and not imported[path] then
				local ok_import, done = pcall(import_one, path, name)
				if ok_import and done then
					imported[path] = true
					count = count + 1
				end
			end
		end
	end
	store.write_json(store.imported_file(), imported)
	return count
end

return M
