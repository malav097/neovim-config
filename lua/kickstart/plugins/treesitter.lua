return {
  { -- Highlight, edit, and navigate code
    'nvim-treesitter/nvim-treesitter',
    build = ':TSUpdate',
    main = 'nvim-treesitter', -- Sets main module to use for opts
    -- [[ Configure Treesitter ]] See `:help nvim-treesitter`
    opts = {
      ensure_installed = {
        'bash', 'c', 'diff', 'html', 'lua', 'luadoc', 'markdown', 'markdown_inline', 'query', 'vim', 'vimdoc',
        -- The languages the agent diff (custom/agent_diff.lua) shows most.
        'yaml', 'json', 'terraform', 'hcl', 'python', 'javascript', 'typescript', 'tsx', 'css', 'toml', 'dockerfile', 'sql', 'ruby', 'go',
      },
      -- Autoinstall languages that are not installed
      auto_install = true,
      highlight = {
        enable = true,
        -- Some languages depend on vim's regex highlighting system (such as Ruby) for indent rules.
        --  If you are experiencing weird indenting issues, add the language to
        --  the list of additional_vim_regex_highlighting and disabled languages for indent.
        additional_vim_regex_highlighting = { 'ruby' },
      },
      indent = { enable = true, disable = { 'ruby' } },
    },
    -- The main branch of nvim-treesitter ignores ensure_installed and
    -- auto_install: parsers are only installed by install(). Building them
    -- needs the tree-sitter CLI (brew install tree-sitter-cli).
    config = function(_, opts)
      local ts = require 'nvim-treesitter'
      ts.setup()
      if vim.fn.executable 'tree-sitter' == 1 then
        ts.install(opts.ensure_installed)
      end
    end,
    -- There are additional nvim-treesitter modules that you can use to interact
    -- with nvim-treesitter. You should go explore a few and see what interests you:
    --
    --    - Incremental selection: Included, see `:help nvim-treesitter-incremental-selection-mod`
    --    - Show your current context: https://github.com/nvim-treesitter/nvim-treesitter-context
    --    - Treesitter + textobjects: https://github.com/nvim-treesitter/nvim-treesitter-textobjects
  },
}
-- vim: ts=2 sts=2 sw=2 et
