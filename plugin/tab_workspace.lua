-- 命令入口：不自动 setup，配置由用户显式调用 require("tab_workspace").setup()
local function subcommands()
	return {
		"picker",
		"save",
		"new",
		"add",
		"close",
		"close-project",
		"delete",
		"rename",
		"edit",
		"reload",
		"attach",
		"detach",
		"pin",
		"tree",
	}
end

vim.api.nvim_create_user_command("TabWorkspace", function(args)
	local sub = args.fargs[1]
	local ws = require("tab_workspace")
	if sub == "picker" or sub == nil then
		ws.picker()
	elseif sub == "save" then
		ws.save_session({ notify = true })
	elseif sub == "new" then
		ws.new_workspace(args.fargs[2])
	elseif sub == "add" then
		ws.add_project(args.fargs[2])
	elseif sub == "close" then
		ws.close_workspace()
	elseif sub == "close-project" then
		ws.close_project()
	elseif sub == "delete" then
		ws.delete_workspace(args.fargs[2])
	elseif sub == "rename" then
		ws.rename_workspace()
	elseif sub == "edit" then
		ws.edit_local_settings()
	elseif sub == "reload" then
		ws.reload_local_settings()
	elseif sub == "attach" then
		ws.attach_root(args.fargs[2])
	elseif sub == "pin" then
		ws.toggle_root_pin()
	elseif sub == "detach" then
		ws.detach_root(args.fargs[2])
	elseif sub == "tree" then
		vim.cmd("Neotree workspace toggle")
	else
		vim.notify("TabWorkspace: unknown subcommand: " .. tostring(sub), vim.log.levels.ERROR)
	end
end, {
	nargs = "*",
	desc = "Tab workspace: picker/save/new/add/close/close-project/delete/rename/edit/reload/attach/detach/tree",
	complete = function()
		return subcommands()
	end,
})
