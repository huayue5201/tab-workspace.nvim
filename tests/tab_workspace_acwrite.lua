-- 用户视角的行为测试：acwrite + 有文件名的 buffer 仍然算「受管理的真文件」。
--
--   nvim --headless -u NONE -l tests/tab_workspace_acwrite.lua
--
-- 背景（曾是 bug）：jupynvim 的 .ipynb、密码加密文件这类「真文件 + 自定义写入钩子」
-- 的 buffer 会把 buftype 设成 acwrite（这样 :w 才会走它的 BufWriteCmd）。早期实现把
-- acwrite 和 nofile/help/quickfix 一起当插件内部 buffer 排掉，结果 notebook 一打开就
-- 从 bufferline 消失，只剩启动时那个空 buffer 显示成 [No Name]。
--
-- 覆盖：
--   * is_managed_buf()：有名字的 acwrite = true；无名的 acwrite = false
--   * is_managed_buf()：nofile / help / terminal / quickfix 仍然 false
--   * visible_buffers()：窗口里显示的 notebook buffer 出现在列表里
--
-- 退出码：有失败 1，全通过 0。

vim.opt.rtp:prepend(vim.fn.getcwd())

local ws = require("tab_workspace")
local util = require("tab_workspace.util")
local fails = {}

local function check(cond, msg)
	if not cond then
		fails[#fails + 1] = msg
	end
end

local base = vim.fn.fnamemodify(vim.fn.tempname(), ":p"):gsub("/+$", "")
vim.fn.mkdir(base, "p")
ws.setup({ guard_cwd = false, store = { dir = base .. "/data", legacy_dir = "none" } })

----------------------------------------------------------------------
-- is_managed_buf 的判据
----------------------------------------------------------------------

local named = vim.fn.bufadd(base .. "/Untitled.ipynb")
vim.bo[named].buftype = "acwrite"
check(util.is_managed_buf(named) == true, "有文件名的 acwrite 受管理")

local anon = vim.api.nvim_create_buf(true, false)
vim.bo[anon].buftype = "acwrite"
check(util.is_managed_buf(anon) == false, "无名的 acwrite 不受管理")

for _, bt in ipairs({ "nofile", "help", "quickfix", "prompt" }) do
	local b = vim.fn.bufadd(base .. "/x_" .. bt)
	vim.bo[b].buftype = bt
	check(util.is_managed_buf(b) == false, ("buftype=%s 不受管理"):format(bt))
end

local plain = vim.fn.bufadd(base .. "/plain.py")
check(util.is_managed_buf(plain) == true, "普通文件 buffer 受管理")

----------------------------------------------------------------------
-- visible_buffers：窗口里显示的 notebook 要在 tabline 列表里
----------------------------------------------------------------------

vim.cmd("tabnew") -- 干净的 tab，避免启动空 buffer 干扰
vim.api.nvim_win_set_buf(0, named)
local listed = ws.visible_buffers()
local found = false
for _, b in ipairs(listed) do
	if b == named then
		found = true
	end
end
check(found, "窗口里显示的 acwrite notebook 出现在 visible_buffers() 里")

----------------------------------------------------------------------

if #fails > 0 then
	for _, msg in ipairs(fails) do
		print("FAIL: " .. msg)
	end
	os.exit(1)
end
print("ok: acwrite 文件 buffer 仍受工作区管理")
