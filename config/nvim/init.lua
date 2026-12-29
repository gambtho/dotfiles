-- Neovim config. Plugins are pinned in lazy-lock.json; language servers come
-- from mise (config/mise/config.toml).

vim.g.mapleader = ' '
vim.g.maplocalleader = ' '

-- [[ Options ]]
vim.o.number = true
vim.o.mouse = 'a'
vim.o.showmode = false -- the statusline shows it
vim.o.breakindent = true
vim.o.undofile = true
vim.o.ignorecase = true
vim.o.smartcase = true
vim.o.signcolumn = 'yes'
vim.o.updatetime = 250
vim.o.timeoutlen = 300
vim.o.splitright = true
vim.o.splitbelow = true
vim.o.list = true
vim.opt.listchars = { tab = '» ', trail = '·', nbsp = '␣' }
vim.o.inccommand = 'split'
vim.o.cursorline = true
vim.o.scrolloff = 10
vim.o.confirm = true
-- Finding the system clipboard can be slow, so do it after startup.
vim.schedule(function() vim.o.clipboard = 'unnamedplus' end)

vim.diagnostic.config {
  severity_sort = true,
  float = { border = 'rounded', source = 'if_many' },
  underline = { severity = { min = vim.diagnostic.severity.WARN } },
  virtual_text = true,
  jump = {
    on_jump = function(_, bufnr) vim.diagnostic.open_float { bufnr = bufnr, scope = 'cursor', focus = false } end,
  },
}

-- [[ Keys ]]
vim.keymap.set('n', '<Esc>', '<cmd>nohlsearch<CR>')
vim.keymap.set('n', '<leader>q', vim.diagnostic.setloclist, { desc = 'Open diagnostic [Q]uickfix list' })
vim.keymap.set('t', '<Esc><Esc>', '<C-\\><C-n>', { desc = 'Exit terminal mode' })
vim.keymap.set('n', '<C-h>', '<C-w><C-h>', { desc = 'Move focus to the left window' })
vim.keymap.set('n', '<C-l>', '<C-w><C-l>', { desc = 'Move focus to the right window' })
vim.keymap.set('n', '<C-j>', '<C-w><C-j>', { desc = 'Move focus to the lower window' })
vim.keymap.set('n', '<C-k>', '<C-w><C-k>', { desc = 'Move focus to the upper window' })
-- Waits for the server: Neovim applies a late async result even over newer typing.
vim.keymap.set('', '<leader>f', function() vim.lsp.buf.format { timeout_ms = 2000 } end, { desc = '[F]ormat buffer' })

vim.api.nvim_create_autocmd('TextYankPost', {
  desc = 'Highlight when yanking (copying) text',
  group = vim.api.nvim_create_augroup('highlight-yank', { clear = true }),
  callback = function() vim.hl.on_yank() end,
})

-- [[ Language servers ]] Neovim already maps grn (rename) and gra (code action).
vim.api.nvim_create_autocmd('LspAttach', {
  group = vim.api.nvim_create_augroup('lsp-attach', { clear = true }),
  callback = function(event)
    local buf = event.buf
    local function map(keys, func, desc) vim.keymap.set('n', keys, func, { buffer = buf, desc = 'LSP: ' .. desc }) end
    local function pick(name) return function() require('telescope.builtin')[name]() end end

    map('grD', vim.lsp.buf.declaration, '[G]oto [D]eclaration')
    map('grr', pick 'lsp_references', '[G]oto [R]eferences')
    map('gri', pick 'lsp_implementations', '[G]oto [I]mplementation')
    map('grd', pick 'lsp_definitions', '[G]oto [D]efinition')
    map('grt', pick 'lsp_type_definitions', '[G]oto [T]ype Definition')
    map('gO', pick 'lsp_document_symbols', 'Open Document Symbols')
    map('gW', pick 'lsp_dynamic_workspace_symbols', 'Open Workspace Symbols')

    local client = vim.lsp.get_client_by_id(event.data.client_id)
    if client and client:supports_method('textDocument/inlayHint', buf) then
      map('<leader>th', function() vim.lsp.inlay_hint.enable(not vim.lsp.inlay_hint.is_enabled { bufnr = buf }) end, '[T]oggle Inlay [H]ints')
    end
    -- Highlight other uses of the word under a resting cursor.
    if client and client:supports_method('textDocument/documentHighlight', buf) then
      local group = vim.api.nvim_create_augroup('lsp-highlight-' .. buf, { clear = true })
      vim.api.nvim_create_autocmd({ 'CursorHold', 'CursorHoldI' }, { buffer = buf, group = group, callback = vim.lsp.buf.document_highlight })
      vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI' }, { buffer = buf, group = group, callback = vim.lsp.buf.clear_references })
      -- Stop asking once the last server that can answer has gone.
      vim.api.nvim_create_autocmd('LspDetach', {
        buffer = buf,
        group = group,
        callback = function(detach)
          vim.lsp.buf.clear_references()
          for _, other in ipairs(vim.lsp.get_clients { bufnr = buf, method = 'textDocument/documentHighlight' }) do
            if other.id ~= detach.data.client_id then return end
          end
          vim.api.nvim_clear_autocmds { group = group, buffer = buf }
        end,
      })
    end
  end,
})

-- [[ Plugins ]]
local lazypath = vim.fn.stdpath 'data' .. '/lazy/lazy.nvim'
if not vim.uv.fs_stat(lazypath) then
  local lazyrepo = 'https://github.com/folke/lazy.nvim.git'
  local lazyrev = '306a05526ada86a7b30af95c5cc81ffba93fef97'
  local out = vim.fn.system { 'git', 'clone', '--filter=blob:none', lazyrepo, lazypath }
  if vim.v.shell_error ~= 0 then error('Error cloning lazy.nvim:\n' .. out) end
  out = vim.fn.system { 'git', '-C', lazypath, 'checkout', '--detach', lazyrev }
  if vim.v.shell_error ~= 0 then
    vim.fn.delete(lazypath, 'rf')
    error('Error pinning lazy.nvim:\n' .. out)
  end
end
vim.opt.rtp:prepend(lazypath)

require('lazy').setup {
  { 'NMAC427/guess-indent.nvim', opts = {} },

  {
    'lewis6991/gitsigns.nvim',
    opts = {
      signs = {
        add = { text = '+' },
        change = { text = '~' },
        delete = { text = '_' },
        topdelete = { text = '‾' },
        changedelete = { text = '~' },
      },
    },
  },

  {
    'folke/which-key.nvim',
    event = 'VimEnter',
    opts = {
      delay = 0,
      spec = {
        { '<leader>s', group = '[S]earch', mode = { 'n', 'v' } },
        { '<leader>t', group = '[T]oggle' },
        { 'gr', group = 'LSP Actions' },
      },
    },
  },

  {
    'nvim-telescope/telescope.nvim',
    event = 'VimEnter',
    dependencies = {
      'nvim-lua/plenary.nvim',
      {
        'nvim-telescope/telescope-fzf-native.nvim',
        build = 'make',
        cond = function() return vim.fn.executable 'make' == 1 end,
      },
      'nvim-telescope/telescope-ui-select.nvim',
    },
    config = function()
      local themes = require 'telescope.themes'
      require('telescope').setup { extensions = { ['ui-select'] = { themes.get_dropdown() } } }
      pcall(require('telescope').load_extension, 'fzf')
      pcall(require('telescope').load_extension, 'ui-select')

      local builtin = require 'telescope.builtin'
      local function map(keys, func, desc, mode) vim.keymap.set(mode or 'n', keys, func, { desc = desc }) end
      map('<leader>sh', builtin.help_tags, '[S]earch [H]elp')
      map('<leader>sk', builtin.keymaps, '[S]earch [K]eymaps')
      map('<leader>sf', builtin.find_files, '[S]earch [F]iles')
      map('<leader>ss', builtin.builtin, '[S]earch [S]elect Telescope')
      map('<leader>sw', builtin.grep_string, '[S]earch current [W]ord', { 'n', 'v' })
      map('<leader>sg', builtin.live_grep, '[S]earch by [G]rep')
      map('<leader>sd', builtin.diagnostics, '[S]earch [D]iagnostics')
      map('<leader>sr', builtin.resume, '[S]earch [R]esume')
      map('<leader>s.', builtin.oldfiles, '[S]earch Recent Files ("." for repeat)')
      map('<leader>sc', builtin.commands, '[S]earch [C]ommands')
      map('<leader><leader>', builtin.buffers, '[ ] Find existing buffers')
      map('<leader>/', function() builtin.current_buffer_fuzzy_find(themes.get_dropdown { winblend = 10, previewer = false }) end, '[/] Fuzzily search in current buffer')
      map('<leader>s/', function() builtin.live_grep { grep_open_files = true, prompt_title = 'Live Grep in Open Files' } end, '[S]earch [/] in Open Files')
      map('<leader>sn', function() builtin.find_files { cwd = vim.fn.stdpath 'config' } end, '[S]earch [N]eovim files')
    end,
  },

  {
    'neovim/nvim-lspconfig',
    config = function()
      -- Server name to the command mise installs; skip any this machine lacks.
      local servers = { bashls = 'bash-language-server', yamlls = 'yaml-language-server', ruff = 'ruff', ty = 'ty' }
      for name, command in pairs(servers) do
        if vim.fn.executable(command) == 1 then vim.lsp.enable(name) end
      end
    end,
  },

  {
    'saghen/blink.cmp',
    event = 'VimEnter',
    version = '1.*',
    opts = {
      sources = { default = { 'lsp', 'path', 'snippets' } },
      fuzzy = { implementation = 'lua' }, -- the Rust matcher downloads a binary
      signature = { enabled = true },
    },
  },

  {
    'folke/tokyonight.nvim',
    priority = 1000, -- load before the other start plugins
    config = function()
      require('tokyonight').setup { styles = { comments = { italic = false } } }
      vim.cmd.colorscheme 'tokyonight-night'
    end,
  },

  { 'folke/todo-comments.nvim', event = 'VimEnter', dependencies = { 'nvim-lua/plenary.nvim' }, opts = { signs = false } },

  {
    'nvim-mini/mini.nvim',
    config = function()
      -- Icons for the statusline, Telescope and which-key.
      require('mini.icons').setup()
      MiniIcons.mock_nvim_web_devicons()
      -- va) selects around parentheses, ci' changes inside quotes.
      require('mini.ai').setup { n_lines = 500 }
      -- saiw) adds, sd' deletes and sr)' replaces surroundings.
      require('mini.surround').setup()
      local statusline = require 'mini.statusline'
      statusline.setup()
      ---@diagnostic disable-next-line: duplicate-set-field
      statusline.section_location = function() return '%2l:%-2v' end
    end,
  },

  {
    'nvim-treesitter/nvim-treesitter',
    lazy = false,
    build = ':TSUpdate',
    branch = 'main',
    config = function()
      -- This branch builds every parser with the `tree-sitter` CLI and prints an
      -- error per parser when it can't. Check that the CLI runs and is new enough
      -- (0.26.1, the minimum in its health check); without one, fall back to
      -- plain syntax highlighting. An executable() check isn't enough: the
      -- official builds need a recent glibc and die at startup on older systems.
      local ts_min = { 0, 26, 1 }

      local function tree_sitter_cli_works()
        if vim.fn.executable('tree-sitter') ~= 1 then return false end

        -- pcall and a bounded wait, because this runs on the startup path:
        -- vim.system throws outright if the binary vanishes between the
        -- executable() check above and the spawn, and an unbounded wait() would
        -- hang nvim forever on a binary that never exits. Neither may cost a
        -- usable editor when the fallback is merely worse highlighting.
        local ok, res = pcall(function()
          return vim.system({ 'tree-sitter', '--version' }, { text = true }):wait(2000)
        end)
        if not ok or type(res) ~= 'table' or res.code ~= 0 then return false end

        local have = { tostring(res.stdout or ''):match('(%d+)%.(%d+)%.(%d+)') }
        if #have < 3 then return false end
        for i = 1, 3 do
          local n = tonumber(have[i])
          if n ~= ts_min[i] then return n > ts_min[i] end
        end
        return true
      end

      local treesitter = require 'nvim-treesitter'
      local ts_cli_ok = tree_sitter_cli_works()
      local parsers = { 'bash', 'c', 'diff', 'html', 'lua', 'luadoc', 'markdown', 'markdown_inline', 'query', 'vim', 'vimdoc' }
      if ts_cli_ok then require('nvim-treesitter').install(parsers) end

      local function attach(buf, language)
        if not vim.api.nvim_buf_is_valid(buf) or not vim.treesitter.language.add(language) then return end
        vim.treesitter.start(buf, language)
        vim.bo[buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
      end

      local available = treesitter.get_available()
      vim.api.nvim_create_autocmd('FileType', {
        callback = function(args)
          local buf, language = args.buf, vim.treesitter.language.get_lang(args.match)
          if not language then return end
          local installed = vim.tbl_contains(treesitter.get_installed 'parsers', language)
          if not installed and ts_cli_ok and vim.tbl_contains(available, language) then
            require('nvim-treesitter').install(language):await(function() attach(buf, language) end)
          else
            attach(buf, language)
          end
        end,
      })
    end,
  },
}

-- vim: ts=2 sts=2 sw=2 et
