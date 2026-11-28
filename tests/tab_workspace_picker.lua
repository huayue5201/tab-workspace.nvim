-- picker 的动作层 + 根 pin toggle（lwl 一个键承担所有工作空间操作）
--
--   nvim --headless -u NONE -l tests/tab_workspace_picker.lua

vim.opt.rtp:prepend(vim.fn.getcwd())

local fails = {}
local function check(cond, msg)
	if not cond then
		fails[#fails + 1] = msg
	end
end

local base = vim.fn.tempname()
local A = base .. "/A"
local B = base .. "/B"
for _, dir in ipairs({ A, B }) do
	vim.fn.mkdir(dir, "p")
	local fd = assert(io.open(dir .. "/x.txt", "a"))
	fd:close()
end

local tw = require("tab_workspace")
tw.setup({ auto_root = false, store = { dir = base .. "/data", legacy_dir = "none" } })
vim.notify = function() end

local registry = require("tab_workspace.registry")
local root = require("tab_workspace.root")
local workspace = require("tab_workspace.workspace")
local snapshot = require("tab_workspace.snapshot")

local function clean_tab()
	vim.cmd("tabnew")
	vim.cmd("silent! tabonly")
	vim.cmd("silent! only")
	vim.cmd("silent! enew!")
	vim.cmd.tcd({ args = { "/" } })
end

local function pick_action(menu, key)
	local chosen
	local original = vim.ui.select
	vim.ui.select = function(items, _, on_choice)
		for _, item in ipairs(items) do
			if item.key == key then
				chosen = item
			end
		end
		on_choice(chosen)
	end
	menu()
	vim.ui.select = original
	return chosen
end

-- 1) 新建工作空间，然后通过菜单加项目
clean_tab()
vim.cmd.tcd({ args = { A } })
vim.cmd.edit({ args = { A .. "/x.txt" } })
workspace.new_workspace(A)
local ws, project = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
check(ws ~= nil and project ~= nil, "new_workspace 后当前 tab 应绑定工作空间")
check(#ws.projects == 1, ("应有 1 个项目，实际 %d"):format(#(ws and ws.projects or {})))

local original_input = vim.ui.input
vim.ui.input = function(_, on_confirm)
	on_confirm(B)
end
pick_action(function()
	workspace.workspace_menu({ ws = registry.get_by_id(ws.id) })
end, "add")
vim.ui.input = original_input

ws = registry.get_by_id(ws.id)
check(#ws.projects == 2, ("菜单加项目后应有 2 个项目，实际 %d"):format(#ws.projects))
-- 加项目会新开一个 tab（原来那个空 tab 不动，这是设计：不碰别的 tab）
local b_project = ws.projects[2]
check(registry.tab_of_project(b_project.id) ~= nil, "加进来的项目应该有对应的 tab")
check(registry.tab_of_project(ws.projects[1].id) ~= nil, "第一个项目也应该有对应的 tab")

-- 2) 重命名
vim.ui.input = function(_, on_confirm)
	on_confirm("Renamed")
end
pick_action(function()
	workspace.workspace_menu({ ws = registry.get_by_id(ws.id) })
end, "rename")
vim.ui.input = original_input
check(registry.get_by_id(ws.id).name == "Renamed", "菜单重命名应生效")

-- 3) 打开（已打开 → 切到它的 tab，不多开）
clean_tab()
check(#vim.api.nvim_list_tabpages() == 1, "关掉工作空间后应只剩 1 个 tab")
local opened
pick_action(function()
	workspace.workspace_menu({ ws = registry.get_by_id(ws.id) })
end, "open")
opened = #vim.api.nvim_list_tabpages()
check(opened == 2, ("打开 2 项目的工作空间应有 2 个 tab，实际 %d"):format(opened))

-- 4) 关闭（保留定义）
local original_confirm = vim.fn.confirm
vim.fn.confirm = function()
	return 1
end
pick_action(function()
	workspace.workspace_menu({ ws = registry.get_by_id(ws.id) })
end, "close")
local after_close = #vim.api.nvim_list_tabpages()
vim.fn.confirm = original_confirm
check(after_close == 1, ("关闭后应剩 1 个 tab，实际 %d"):format(after_close))
check(registry.get_by_id(ws.id) ~= nil, "关闭 tab 不应删除工作空间定义")

-- 5) 删除（含快照）
vim.fn.confirm = function()
	return 1
end
pick_action(function()
	workspace.workspace_menu({ ws = registry.get_by_id(ws.id) })
end, "delete")
vim.fn.confirm = original_confirm
check(registry.get_by_id(ws.id) == nil, "删除后工作空间应不存在")
check(require("tab_workspace.store").read_snapshot(ws.projects[1].id) == nil, "删除后快照文件应被清掉")

-- 6) picker 选中已保存工作空间 → 进入动作菜单（不是直接打开）
clean_tab()
local ws2 = registry.create("MenuTest", A)
local calls = {}
local original_select = vim.ui.select
vim.ui.select = function(items, opts, on_choice)
	calls[#calls + 1] = opts.prompt
	if #calls == 1 then
		for _, item in ipairs(items) do
			if item.kind == "workspace" and item.name == "MenuTest" then
				on_choice(item)
			end
		end
	else
		on_choice(nil)
	end
end
workspace.picker()
vim.ui.select = original_select
check(#calls == 2, ("picker 选中工作空间后应进入二级菜单（select 调用 2 次，实际 %d）"):format(#calls))
check(tostring(calls[2]):find("MenuTest") ~= nil, "二级菜单标题应含工作空间名: " .. tostring(calls[2]))

-- add 入口应该真的加到当前工作空间，而不是新建一个
clean_tab()
vim.cmd.tcd({ args = { A } })
vim.cmd.edit({ args = { A .. "/x.txt" } })
local ws3 = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
local before = #registry.list()
vim.ui.input = function(_, on_confirm)
	on_confirm(B)
end
workspace.add_project()
vim.ui.input = original_input
check(#registry.list() == before, "add_project 不应新建工作空间")
ws3 = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
check(#ws3.projects == 2, ("add_project 后当前工作空间应有 2 个项目，实际 %d"):format(#ws3.projects))

-- 7) 从干净空 tab 新建工作空间：复用这个 tab，不留下多余空 tab
clean_tab()
local tabs_before = #vim.api.nvim_list_tabpages()
workspace.new_workspace(B)
check(#vim.api.nvim_list_tabpages() == tabs_before, ("新建应复用干净空 tab（tabs %d → %d）"):format(tabs_before, #vim.api.nvim_list_tabpages()))
check(tostring(require("tab_workspace.root").cwd()) == require("tab_workspace.store").norm(B), "新建后 cwd 应在新项目的根")

-- 8) pin toggle
-- 绑定到项目后根是锁定的（open_project → set_root → pin），lwp 在「锁根 / 跟随」之间切换
local tab = vim.api.nvim_get_current_tabpage()
check(root.pinned(tab), "打开项目后根应为锁定状态")
workspace.toggle_root_pin()
check(not root.pinned(tab), "第一次 toggle 应解锁为自动跟随")
workspace.toggle_root_pin()
check(root.pinned(tab), "第二次 toggle 应重新锁定")
check(
	require("tab_workspace.store").norm(root.cwd(tab)) == require("tab_workspace.store").norm(B),
	"锁定后 cwd 应是当前根（刚加进来的 B）: " .. root.cwd(tab)
)

if #fails > 0 then
	io.stderr:write(table.concat(fails, "\n") .. "\n")
	os.exit(1)
end
print("ok: picker 动作层与根 pin toggle 正常")
vim.cmd("qall!")
