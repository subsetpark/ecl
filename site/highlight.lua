-- Highlight a code snippet on stdin with Neovim's TOhtml and the repository's
-- runtime/syntax/ecl.vim, writing the inner <pre> HTML to stdout.
--
-- Usage:
--   nvim --headless --clean --noplugin -l site/highlight.lua <lang>

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(arg[0], ':p'))))
vim.opt.runtimepath:prepend(root .. '/runtime')
vim.cmd('packadd nvim.tohtml')
vim.cmd('syntax on')

local ft_aliases = {
  shell = 'sh',
  bash = 'sh',
  zsh = 'sh',
  console = 'sh',
  ['c++'] = 'cpp',
  text = '',
  plain = '',
  txt = '',
}

local function escape_html(s)
  return (s:gsub('&', '&amp;'):gsub('<', '&lt;'):gsub('>', '&gt;'):gsub('"', '&quot;'))
end

local lang = (arg[1] or ''):lower()
local code = (io.stdin:read('a') or ''):gsub('\r\n', '\n')
if code:sub(-1) == '\n' then
  code = code:sub(1, -2)
end
if code == '' then
  return
end

local ft = ft_aliases[lang]
if ft == nil then ft = lang end
if ft == '' then
  io.stdout:write(escape_html(code))
  return
end

local lines = vim.split(code, '\n', { plain = true })
vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
if not pcall(function() vim.bo.filetype = ft end) then
  io.stdout:write(escape_html(code))
  return
end

local html = require('tohtml').tohtml(0, { title = false })
local first, last
for i, line in ipairs(html) do
  if line == '<pre>' then
    first = i + 1
  elseif line == '</pre>' then
    last = i - 1
    break
  end
end
assert(first and last, 'TOhtml output has no <pre> block')

-- TOhtml emits one trailing blank line before </pre>.
if (last - first + 1) == (#lines + 1) and html[last] == '' then
  last = last - 1
end

if last >= first then
  io.stdout:write(table.concat(html, '\n', first, last))
end
