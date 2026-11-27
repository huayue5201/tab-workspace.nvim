-- 终端窗口的快照往返：终端进程存不下，但「这里有个面板终端」要记住。
--
--   nvim --headless -u NONE -l tests/tab_workspace_terminal.lua
--
-- tab-terminal.nvim 不要求在测试环境里真实安装：这里用 package.preload 造一个
-- 假实现，只验证 tab_workspace 侧的存/取契约（kind + restore_win 调用参数）。
--
-- 退出码：有失败 1，全通过 0。

vim.opt.rtp:prepend(vim.fn.getcwd())

local fails = {}
local function check(cond, msg)
	if not cond then
		fails[#fails + 1] = msg
	end
end

local base = vim.fn.tempname()
local A = base .. "/projA"
vim.fn.mkdir(A, "p")
for _, f in ipairs({ "a1.txt", "a2.txt" }) do
	local fd = assert(io.open(A .. "/" .. f, "a"))
	fd:close()
end

-- 在窗口里起一个真终端（buftype=terminal 只能由 job 设置，不能直接赋值）
local function fake_term(win, as_panel)
	vim.api.nvim_set_current_win(win)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_win_set_buf(win, buf)
	vim.fn.termopen({ "sh", "-c", "sleep 30" })
	if as_panel ~= nil then
		vim.w[win].tab_term_panel = as_panel and true or nil
	end
	return win
end

-- 假 tab-terminal：restore_win 在新窗口里起一个真终端，与真插件行为一致
local restored = {}
package.preload["tab_terminal"] = function()
	return {
		restore_win = function(win, as_panel)
			restored[#restored + 1] = { win = win, panel = as_panel == true }
			return fake_term(win, as_panel)
		end,
	}
end
package.preload["tab_terminal.sidebar"] = function()
	return {
		restore_win = function(win)
			restored[#restored + 1] = { win = win, sidebar = true }
			return win
		end,
	}
end

local tw = require("tab_workspace")
tw.setup({ auto_root = false, store = { dir = base .. "/data", legacy_dir = "none" } })

local store = require("tab_workspace.store")
local snapshot = require("tab_workspace.snapshot")
local workspace = require("tab_workspace.workspace")
local registry = require("tab_workspace.registry")
local integration = require("tab_workspace.integrations.tab_terminal")

vim.notify = function() end

-- 造一个「文件 + 面板终端」的 tab：先垂直分屏放文件，再在下面横向分出面板
vim.cmd.tcd({ args = { A } })
vim.cmd.edit({ args = { A .. "/a1.txt" } })
local file_win = vim.api.nvim_get_current_win()
vim.cmd("split")
local term_win = vim.api.nvim_get_current_win()
fake_term(term_win, true)

check(integration.kind(term_win) == "panel", "面板终端应被识别为 panel")
check(integration.kind(file_win) == nil, "文件窗口不应被识别为终端")

local snap = snapshot.capture(vim.api.nvim_get_current_tabpage())
local function walk(node, out)
	if type(node) ~= "table" then
		return
	end
	if node[1] == "leaf" then
		out[#out + 1] = node[2].terminal or "file"
		return
	end
	for _, child in ipairs(node[2] or {}) do
		walk(child, out)
	end
end
local kinds = {}
walk(snap.wins, kinds)
table.sort(kinds)
check(vim.tbl_contains(kinds, "panel"), "快照布局应保留终端叶子: " .. vim.inspect(kinds))
check(vim.tbl_contains(kinds, "file"), "快照布局应保留文件叶子: " .. vim.inspect(kinds))
check(#snap.bufs == 1, ("终端 buffer 不应进 bufs（实际 %d）"):format(#snap.bufs))

-- 存盘 → 关掉 tab → 打开工作空间：终端窗口应被重建，且再存盘仍是 panel
store.save_tab()
local ws, project = registry.ensure_tab(vim.api.nvim_get_current_tabpage())
check(ws ~= nil, "tab 应绑定到工作空间")

vim.cmd.tabnew()
vim.cmd("silent! tabonly")
vim.cmd("silent! only")
vim.cmd("silent! enew!")
vim.cmd.tcd({ args = { "/" } })

restored = {}
check(workspace.open_workspace(ws.id) == true, "打开工作空间应成功")
check(#restored == 1 and restored[1].panel == true, "恢复时应调用 panel 版 restore_win: " .. vim.inspect(restored))
check(#vim.api.nvim_tabpage_list_wins(0) == 2, ("应恢复 2 个窗口，实际 %d"):format(#vim.api.nvim_tabpage_list_wins(0)))

store.save_tab()
local again = store.read_snapshot(project.id)
local flat = {}
walk(again.wins, flat)
check(vim.tbl_contains(flat, "panel"), "再存盘仍应保留 panel 终端: " .. vim.inspect(flat))

-- 旧 resession 会话里的终端叶子（extension = tab_terminal）也要能转换
local legacy = require("tab_workspace.legacy")
local converted = legacy.from_resession({
	tab_scoped = true,
	tabs = {
		{
			cwd = A,
			wins = {
				"col",
				{
					{ "leaf", { bufname = A .. "/a1.txt", cursor = { 1, 0 }, width = 80, height = 20 } },
					{
						"leaf",
						{
							bufname = A .. "/a2.txt",
							cursor = { 1, 0 },
							width = 80,
							height = 10,
							extension = "tab_terminal",
							extension_data = { kind = "panel" },
						},
					},
				},
			},
		},
	},
	buffers = { { name = A .. "/a1.txt" } },
	tab_workspace = { v = 2, scoped = true, list = { { root = A, names = { A .. "/a1.txt" } } } },
})
local legacy_kinds = {}
walk(converted and converted.wins, legacy_kinds)
check(vim.tbl_contains(legacy_kinds, "panel"), "旧会话的终端叶子应转成 terminal leaf: " .. vim.inspect(legacy_kinds))

if #fails > 0 then
	io.stderr:write(table.concat(fails, "\n") .. "\n")
	os.exit(1)
end
print("ok: 终端窗口在快照里保留种类并在恢复时重建")
vim.cmd("qall!")
