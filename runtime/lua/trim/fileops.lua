-- What nvim does when the tree has moved or removed files under it: the buffers follow. (The tree does the files.)
local M = {}
local api = vim.api

local function under(name, path) return name == path or name:sub(1, #path + 1) == path .. '/' end

--- `old` (a file or a folder) is now `new`: its buffers are opened again under the new name where they are shown, so
--- the language servers see a close and an open; a buffer with unsaved changes only takes the new name.
function M.renamed(old, new)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    local name = api.nvim_buf_get_name(buf)
    if name ~= '' and under(name, old) then
      local target = new .. name:sub(#old + 1)
      if vim.bo[buf].modified then
        api.nvim_buf_set_name(buf, target)
      else
        local shown = vim.fn.win_findbuf(buf)
        for _, win in ipairs(shown) do
          api.nvim_win_call(win, function() vim.cmd('silent! edit ' .. vim.fn.fnameescape(target)) end)
        end
        if api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) == 0 then
          pcall(api.nvim_buf_delete, buf, { force = true })
        end
      end
    end
  end
end

--- `path` is in the Trash: its buffers go, unless they hold changes that were not saved.
function M.removed(path)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    local name = api.nvim_buf_get_name(buf)
    if name ~= '' and under(name, path) and not vim.bo[buf].modified then
      -- A window that shows it shows something else first (a window is never closed for this).
      for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        api.nvim_win_call(win, function()
          local other = vim.fn.bufnr('#')
          if other > 0 and other ~= buf and api.nvim_buf_is_valid(other) and vim.bo[other].buflisted then
            vim.cmd('buffer ' .. other)
          else
            vim.cmd('enew')
          end
        end)
      end
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
end

return M
