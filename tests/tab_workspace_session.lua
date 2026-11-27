-- 用户视角的行为测试：快照保存/打开不会「存 A 打开成 B」，也不会多开 tab。
--
--   nvim --headless -u NONE -l tests/tab_workspace_session.lua
--
-- 覆盖：
--   * 两个 tab 各自保存 → 各自一份快照，绝不串项目 buffer
--   * 同项目内继续干活：新 buffer 会被保存
--   * 快照里的根目录已失效：打开不抛 E344，cwd 落到有效目录
--   * 打开工作空间：干净 tab 上就地恢复（不再多开一个空 tab），重复打开不堆 tab
--   * 工作空间 = 多个项目：一起打开、各自一个 tab、聚焦上次 active 的项目
--   * 恢复后 buflisted 只包含本项目的 buffer
--   * 归属（ownership）按 tab 隔离，claim 不影响别的 tab
--   * 旧 resession 会话文件能被一次性导入
--
-- 退出码：有失败 1，全通过 0。

vim.opt.rtp:prepend(vim.fn.getcwd())

local uv = vim.uv or vim.loop
local fails = {}
local orig_notify = vim.notify
vim.notify = function() end

local function check(cond, msg)
	if not cond then
		fails[#fails + 1] = msg
	end
end

local function real(path)
	local ok, res = pcall(uv.fs_realpath, path)
	return (ok and res) or path
end

local function mkdirp(path)
	vim.fn.mkdir(path, "p")
end

local function touch(path)
	local fd = assert(io.open(path, "a"))
	fd:close()
end

local function write_file(path, lines)
	vim.fn.writefile(lines, path)
end

local function cwd()
	return real(vim.fn.getcwd())
end

local function tabcount()
	return #vim.api.nvim_list_tabpages()
end

local function current_name()
	return vim.api.nvim_buf_get_name(0)
end

local function listed_names()
	local names = {}
	for _, info in ipairs(vim.fn.getbufinfo({ buflisted = 1 })) do
		if info.name ~= "" then
			names[#names + 1] = vim.fn.fnamemodify(info.name, ":t")
		end
	end
	table.sort(names)
	return names
end

local base = vim.fn.tempname()
local A, B = base .. "/projA", base .. "/projB"
local data = base .. "/data"
for _, dir in ipairs({ A, B, data }) do
	mkdirp(dir)
end
touch(A .. "/a1.txt")
touch(A .. "/a2.txt")
touch(B .. "/b1.txt")

local tw = require("tab_workspace")
tw.setup({
	auto_root = false,
	store = { dir = data, legacy_dir = "none" },
})

local store = require("tab_workspace.store")
local registry = require("tab_workspace.registry")
local snapshot = require("tab_workspace.snapshot")
local workspace = require("tab_workspace.workspace")
local session = require("tab_workspace.session")
local state = require("tab_workspace.state")
local roots = require("tab_workspace.roots")
local legacy = require("tab_workspace.legacy")

-- 关掉所有 tab（绑定随之消失）再开一个干净 tab，等价于用户关掉工作空间后重开
local function reset()
	pcall(vim.cmd, "tabnew")
	pcall(vim.cmd, "silent! tabonly")
	pcall(vim.cmd, "silent! only")
	pcall(vim.cmd, "silent! enew!")
	local cur = vim.api.nvim_get_current_buf()
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if b ~= cur and vim.api.nvim_buf_is_valid(b) then
			pcall(vim.api.nvim_buf_delete, b, { force = true })
		end
	end
	for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
		roots.clear(tab)
	end
	state.reset()
	pcall(vim.cmd.tcd, { args = { "/" } })
end

local function edit(path)
	vim.cmd.edit({ args = { path } })
end

local function tcd(dir)
	vim.cmd.tcd({ args = { dir } })
end

local function snapshot_of(project_id)
	return store.read_snapshot(project_id)
end

local function only_project(bufs, want)
	local names = {}
	for _, b in ipairs(bufs or {}) do
		names[#names + 1] = vim.fn.fnamemodify(b.name, ":t")
	end
	table.sort(names)
	check(vim.deep_equal(names, want), ("快照 buffer 应为 %s，实际 %s"):format(table.concat(want, ","), table.concat(names, ",")))
end

----------------------------------------------------------------------
-- 1. 两个 tab 各自保存：不串项目
----------------------------------------------------------------------

reset()
tcd(A)
edit(A .. "/a1.txt")
edit(A .. "/a2.txt")
store.save_tab()
local ws_a = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
local proj_a = ws_a.projects[1]

vim.cmd.tabnew()
tcd(B)
edit(B .. "/b1.txt")
store.save_tab()
local ws_b = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
local proj_b = ws_b.projects[1]

check(ws_a.id ~= ws_b.id, "两个根应各自成为一个工作空间")
only_project(snapshot_of(proj_a.id).bufs, { "a1.txt", "a2.txt" })
only_project(snapshot_of(proj_b.id).bufs, { "b1.txt" })

-- save_all 再存一遍也不会互相污染
store.save_all()
only_project(snapshot_of(proj_a.id).bufs, { "a1.txt", "a2.txt" })
only_project(snapshot_of(proj_b.id).bufs, { "b1.txt" })

----------------------------------------------------------------------
-- 2. 同一项目内继续干活：新 buffer 会被保存
----------------------------------------------------------------------

reset()
tcd(A)
edit(A .. "/a1.txt")
store.save_tab()
local ws = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
local project = ws.projects[1]
edit(A .. "/a2.txt")
workspace.save_session()
check(#snapshot_of(project.id).bufs == 2, ("同项目再保存应有两个 buffer，实际 %d"):format(#snapshot_of(project.id).bufs))

----------------------------------------------------------------------
-- 3. 快照里的根已失效：打开不抛 E344，cwd 有效
----------------------------------------------------------------------

local snap = snapshot_of(project.id)
snap.root = base .. "/gone_root"
store.write_snapshot(project.id, snap)
reset()
local ok_open, err = pcall(workspace.open_workspace, ws.id)
check(ok_open, "根目录失效时打开工作空间不应抛错: " .. tostring(err))
check(vim.fn.isdirectory(vim.fn.getcwd()) == 1, "打开后 cwd 应是有效目录，实际 " .. vim.fn.getcwd())
check(current_name():find("a[12]%.txt$") ~= nil, "仍应恢复项目文件，实际 " .. current_name())
-- 复原快照，后面还要用
registry.set_project_root(project.id, A)
snap.root = A
store.write_snapshot(project.id, snap)

----------------------------------------------------------------------
-- 4. 打开工作空间：干净 tab 就地恢复，不多开 tab
----------------------------------------------------------------------

reset()
check(snapshot.is_clean(), "reset 后应是干净 tab")
check(workspace.open_workspace(ws.id) == true, "打开工作空间应成功")
check(tabcount() == 1, ("干净 tab 上打开应只有 1 个 tab（实际 %d）"):format(tabcount()))
check(cwd() == real(A), "cwd 应为 projA，实际 " .. cwd())
check(tabcount() == 1, "重复打开不应堆 tab")
workspace.open_workspace(ws.id)
check(tabcount() == 1, ("再次打开仍应只有 1 个 tab（实际 %d）"):format(tabcount()))

----------------------------------------------------------------------
-- 5. 恢复后 buflisted 只含本项目 buffer
----------------------------------------------------------------------

-- 先制造一个别的项目的 buffer（不归属当前 tab）
edit(B .. "/b1.txt")
vim.cmd("silent! enew!")
vim.cmd("silent! bdelete " .. vim.fn.bufnr(B .. "/b1.txt"))
local ok_buf = vim.fn.bufadd(B .. "/b1.txt")
vim.fn.bufload(ok_buf)
vim.bo[ok_buf].buflisted = false

reset()
workspace.open_workspace(ws.id)
local listed = listed_names()
check(
	vim.tbl_contains(listed, "a1.txt") and vim.tbl_contains(listed, "a2.txt"),
	"恢复后应列出本项目 buffer: " .. table.concat(listed, ",")
)
check(not vim.tbl_contains(listed, "b1.txt"), "恢复后不应列出别的项目 buffer: " .. table.concat(listed, ","))

----------------------------------------------------------------------
-- 6. 工作空间 = 多个项目：一起打开、聚焦 active
----------------------------------------------------------------------

reset()
tcd(A)
edit(A .. "/a1.txt")
store.save_tab()
local group = registry.ensure_tab(vim.api.nvim_get_current_tabpage())

-- 在 A 的 tab 里「加项目」：B 应该作为第二个项目进同一个工作空间，并新开 tab
check(workspace.add_project(B) == true, "加项目应成功")
check(#registry.get(group.id).projects == 2, ("工作空间应有两个项目，实际 %d"):format(#registry.get(group.id).projects))
check(tabcount() == 2, ("加项目应新开 1 个 tab（实际 %d）"):format(tabcount()))
store.save_all()

-- 关掉两个 tab，定义保留
while tabcount() > 1 do
	vim.cmd("tabclose")
end
reset()
check(workspace.open_workspace(group.id) == true, "打开多项目工作空间应成功")
check(tabcount() == 2, ("应打开 2 个 tab，实际 %d"):format(tabcount()))
check(cwd() == real(B), "应聚焦上次 active 的项目 projB，实际 " .. cwd())
group = registry.get(group.id)
local p_a, p_b = group.projects[1], group.projects[2]
check(snapshot_of(p_a.id) ~= nil and snapshot_of(p_b.id) ~= nil, "两个项目都应有快照")
workspace.open_workspace(group.id)
check(tabcount() == 2, ("重复打开多项目工作空间不应堆 tab（实际 %d）"):format(tabcount()))

----------------------------------------------------------------------
-- 7. 归属按 tab 隔离
----------------------------------------------------------------------

reset()
tcd(A)
edit(A .. "/a1.txt")
local tab1 = vim.api.nvim_get_current_tabpage()
local buf1 = vim.api.nvim_get_current_buf()
state.claim(tab1, buf1)
vim.cmd.tabnew()
tcd(B)
edit(B .. "/b1.txt")
local tab2 = vim.api.nvim_get_current_tabpage()
local buf2 = vim.api.nvim_get_current_buf()
state.claim(tab2, buf2)

check(state.is_owned(tab1, buf1), "tab1 拥有 a1")
check(state.is_owned(tab2, buf2), "tab2 拥有 b1")
check(not state.is_owned(tab1, buf2), "tab1 不应拥有 b1")

-- claim 一份快照不应抢走别的 tab 的归属
session.claim(tab2, { bufs = { { name = A .. "/a1.txt" } } })
check(state.is_owned(tab1, buf1), "claim 不应抢走 tab1 的归属")

----------------------------------------------------------------------
-- 8. 旧 resession 会话文件导入
----------------------------------------------------------------------

local old = {
	v = 1,
	tab_scoped = true,
	global = { cwd = A },
	tabs = {
		{
			cwd = A,
			wins = { "leaf", { bufname = A .. "/a1.txt", cursor = { 1, 0 }, width = 80, height = 20, options = {} } },
			options = {},
		},
	},
	buffers = {
		{ name = A .. "/a1.txt", cursor = { 1, 0 }, options = {} },
		{ name = A .. "/a2.txt", cursor = { 1, 0 }, options = {} },
		{ name = "term://localhost//1", cursor = { 1, 0 }, options = {} },
	},
	tab_workspace = { v = 2, scoped = true, list = { { root = A, names = { A .. "/a1.txt", A .. "/a2.txt" } } } },
}
local converted = legacy.from_resession(old)
check(converted ~= nil, "旧会话应能转换")
check(real(converted.root) == real(A), "转换后根应是 projA，实际 " .. tostring(converted.root))
check(#converted.bufs == 2, ("term:// buffer 应被剔除，实际 %d 个"):format(#converted.bufs))

----------------------------------------------------------------------
-- 收尾
----------------------------------------------------------------------

vim.notify = orig_notify
pcall(vim.cmd.tcd, { args = { "/" } })
pcall(vim.fn.delete, base, "rf")

if #fails == 0 then
	print("ok: 快照不串项目、打开工作空间不多开 tab")
	vim.cmd("qall!")
end

for _, msg in ipairs(fails) do
	io.stderr:write("FAIL " .. msg .. "\n")
end
io.stderr:write(("%d 项失败\n"):format(#fails))
vim.cmd("cq")
