local M = {}

function M.setup()
    local server = vim.fn.exepath("lua-language-server")
    if server == "" then server = vim.fn.stdpath("data") .. "/mason/bin/lua-language-server" end
    if vim.fn.executable(server) ~= 1 then
        vim.api.nvim_create_autocmd("FileType", { pattern = "lua", callback = function()
            vim.notify("LuaLS missing: run ~/dots/bin/install_nvim_servers.sh", vim.log.levels.WARN)
        end })
        return
    end

    local config_dir = vim.uv.fs_realpath(vim.fn.stdpath("config"))
    local cache = vim.fn.stdpath("cache") .. "/lua_ls"
    vim.lsp.config("lua_ls", {
        cmd = { server, "--logpath=" .. cache .. "/log", "--metapath=" .. cache .. "/meta" },
        filetypes = { "lua" },
        root_dir = function(bufnr, on_dir)
            local file = vim.api.nvim_buf_get_name(bufnr)
            local dir = vim.fs.dirname(file) or vim.fn.getcwd()
            dir = vim.uv.fs_realpath(dir) or dir
            local root = vim.fs.root(dir, { ".luarc.json", ".luarc.jsonc" })
            if not root and config_dir and vim.fs.relpath(config_dir, dir) then root = config_dir end
            root = root or vim.fs.root(dir, { ".luacheckrc", ".stylua.toml", "stylua.toml", ".git" })
            if not root or root == vim.uv.os_homedir() or root == "/" then root = dir end
            on_dir(root)
        end,
        before_init = function(_, config)
            if config.root_dir ~= config_dir then return end
            if vim.uv.fs_stat(config_dir .. "/.luarc.json") or vim.uv.fs_stat(config_dir .. "/.luarc.jsonc") then
                return
            end
            config.settings = { Lua = {
                runtime = { version = "LuaJIT" },
                workspace = { library = { vim.env.VIMRUNTIME }, checkThirdParty = false },
            } }
        end,
    })
    vim.lsp.enable("lua_ls")
end

return M
