-- What "jump to anything" asks of nvim: the symbols (classes, methods...) the language servers know by a name.
local M = {}

--- The workspace's symbols matching `query`, from every server that answers `workspace/symbol`: `{ name, kind, container,
--- path, line }` (line 1-based), at most `limit`. The answer is waited for a moment, not longer.
function M.symbols(query, limit)
  limit = limit or 40
  local found = {}
  if not query or query == '' then return found end
  for _, client in ipairs(vim.lsp.get_clients()) do
    if client.name:match('^trim_') and client:supports_method('workspace/symbol') then
      local reply = client:request_sync('workspace/symbol', { query = query }, 1200)
      for _, symbol in ipairs(reply and reply.result or {}) do
        local location = symbol.location or {}
        local uri = location.uri
        local start = location.range and location.range.start
        if uri and uri:match('^file:') then
          found[#found + 1] = {
            name = symbol.name, kind = vim.lsp.protocol.SymbolKind[symbol.kind] or 'Symbol',
            container = symbol.containerName or '', path = vim.uri_to_fname(uri), line = (start and start.line or 0) + 1,
          }
          if #found >= limit then return found end
        end
      end
    end
  end
  return found
end

return M
