local M = {}

function M.check()
	local health = vim.health or require("health")
	health.start("tab_workspace")
	if vim.fn.has("nvim-0.10") == 1 then
		health.ok("Neovim >= 0.10")
	else
		health.error("Neovim >= 0.10 required")
	end
	local ok = pcall(require, "tab_workspace")
	health[ok and "ok" or "error"](ok and "core module loads" or "core module failed to load")
	local integrations = {
		{ "neo-tree (optional multi-root source)", "neo-tree" },
		{ "overseer (optional .nvim.lua w.task)", "overseer" },
		{ "nvim-dap (optional .nvim.lua w.launch)", "dap" },
	}
	for _, it in ipairs(integrations) do
		local found = pcall(require, it[2])
		health.info(string.format("%s: %s", it[1], found and "found" or "not installed (optional)"))
	end

	-- 会话内核是自带的：只要目录可写、定义文件可读就正常
	local ok_store, store = pcall(require, "tab_workspace.store")
	if ok_store then
		health.info("store dir: " .. store.dir())
		health.info("legacy (resession) dir: " .. store.legacy_dir())
		local ws_file = store.workspaces_file()
		health.info("workspaces file: " .. ws_file .. (vim.fn.filereadable(ws_file) == 1 and " (found)" or " (not created yet)"))
	end
	health.info("open workspaces (tabs): " .. #vim.api.nvim_list_tabpages())
	local ok_reg, registry = pcall(require, "tab_workspace.registry")
	if ok_reg then
		health.info("saved workspaces: " .. #registry.list())
	end
end

return M
