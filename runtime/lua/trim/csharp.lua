-- C# through Roslyn's language server: what the server asks of its client (commands that come back in code actions, code
-- lenses and completions, and the settings it asks for) and what is shown of what it offers (inlay hints, code lens).
-- nvim's own client does the rest: this is what roslyn.nvim and the VS Code extension do for the server, which leaves
-- these to the editor.
local M = {}
local api = vim.api

--- What the person set in `[csharp]` of the settings file, and what was changed since by the keys that toggle.
local function configured() return (vim.g.trim_settings or {}).csharp or {} end
M.runtime = {}

local function flag(name, default)
  local value = M.runtime[name]
  if value == nil then value = configured()[name] end
  if value == nil then return default end
  return value
end

M.inlay_hints = function() return flag('inlay_hints', false) end
M.code_lens = function() return flag('code_lens', false) end

local HINTS = {
  'dotnet_enable_inlay_hints_for_parameters', 'dotnet_enable_inlay_hints_for_literal_parameters',
  'dotnet_enable_inlay_hints_for_indexer_parameters', 'dotnet_enable_inlay_hints_for_object_creation_parameters',
  'dotnet_enable_inlay_hints_for_other_parameters', 'csharp_enable_inlay_hints_for_types',
  'csharp_enable_inlay_hints_for_implicit_variable_types', 'csharp_enable_inlay_hints_for_lambda_parameter_types',
  'csharp_enable_inlay_hints_for_implicit_object_creation',
}

--- The settings Roslyn asks the client for (`workspace/configuration`, by section and name). Whatever it is not given it
--- takes its own default for, which leaves out what an editor wants: types of namespaces not yet imported in the
--- completion (the using is added when one is taken), the hints and lenses (always answered: whether they are shown is
--- the editor's), and the whole solution analysed, not just the files that are open.
function M.options()
  local options = {
    ['csharp|background_analysis.dotnet_analyzer_diagnostics_scope'] = 'fullSolution',
    ['csharp|background_analysis.dotnet_compiler_diagnostics_scope'] = 'fullSolution',
    ['csharp|completion.dotnet_show_completion_items_from_unimported_namespaces'] = flag('auto_import', true),
    ['csharp|completion.dotnet_show_name_completion_suggestions'] = true,
    ['csharp|symbol_search.dotnet_search_reference_assemblies'] = true,
    ['csharp|code_lens.dotnet_enable_references_code_lens'] = M.code_lens(),
    ['csharp|code_lens.dotnet_enable_tests_code_lens'] = false,
  }
  for _, name in ipairs(HINTS) do options['csharp|inlay_hints.' .. name] = true end
  return options
end

--- Answers a `workspace/configuration` request.
function M.configuration(_, params)
  local options = M.options()
  local answer = {}
  M.answered = M.answered or {}
  for index, item in ipairs(params.items or {}) do
    local value = options[item.section]
    M.answered[item.section or ''] = value
    if value == nil then value = vim.NIL end
    answer[index] = value
  end
  return answer
end

-- What the server's commands do for the client -------------------------------------------------------------------------

local function apply(client, action, bufnr)
  if action.edit then vim.lsp.util.apply_workspace_edit(action.edit, client.offset_encoding) end
  if action.command then client:exec_cmd(action.command, { bufnr = bufnr }) end
end

--- Does what an action says: its edit, its own command (a further choice, a fix all), or the edit it resolves to.
local function perform(client, action, bufnr)
  if action.edit then return apply(client, action, bufnr) end
  if action.command and not action.data then return client:exec_cmd(action.command, { bufnr = bufnr }) end
  client:request('codeAction/resolve', action, function(err, resolved)
    if err then return vim.notify('C#: ' .. (err.message or 'the action could not be resolved'), vim.log.levels.WARN) end
    apply(client, resolved or action, bufnr)
  end, bufnr)
end

local function scope_name(scope)
  return (scope:gsub('(%l)(%u)', '%1 %2'):lower():gsub('^%l', string.upper))
end

--- Handlers for the commands Roslyn puts in what it answers (`vim.lsp.commands`, found by name when an action,
--- a lens or a completion with one is taken).
function M.commands()
  --- A code action that has more actions under it (Introduce local, Suppress or configure): they are chosen from.
  vim.lsp.commands['roslyn.client.nestedCodeAction'] = function(command, ctx)
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    local arg = command.arguments and command.arguments[1]
    if not client or not arg then return end
    vim.ui.select(arg.NestedCodeActions or {}, {
      prompt = command.title or arg.UniqueIdentifier or 'Code action', format_item = function(action) return action.title end,
    }, function(choice)
      if choice then perform(client, choice, ctx.bufnr) end
    end)
  end

  --- Fix all occurrences of a problem: where (the file, the project, the solution...) is chosen, and the server works out
  --- the edit (`codeAction/resolveFixAll`).
  vim.lsp.commands['roslyn.client.fixAllCodeAction'] = function(command, ctx)
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    local arg = command.arguments and command.arguments[1]
    if not client or not arg then return end
    vim.ui.select(arg.FixAllFlavors or {}, {
      prompt = (command.title or 'Fix all') .. ' in', format_item = scope_name,
    }, function(scope)
      if not scope then return end
      local data = vim.deepcopy(arg)
      data.FixAllFlavors = nil
      client:request('codeAction/resolveFixAll', {
        title = command.title or arg.UniqueIdentifier, data = data, scope = scope,
      }, function(err, resolved)
        if err then return vim.notify('C#: ' .. (err.message or 'fix all failed'), vim.log.levels.WARN) end
        if resolved and resolved.edit then apply(client, resolved, ctx.bufnr) end
      end, ctx.bufnr)
    end)
  end

  --- A completion whose text is more than one edit at the place (an override with its body): the edit is made, and the
  --- cursor goes where the server says.
  vim.lsp.commands['roslyn.client.completionComplexEdit'] = function(command, ctx)
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    local args = command.arguments or {}
    -- The file, the edit, whether its text is a snippet, and where the cursor goes once it is made: an offset into the new text
    -- of the file, in characters, or none.
    local target, edit, snippet, offset = args[1], args[2], args[3], args[4]
    if not client or not target or not edit then return end
    local bufnr = vim.uri_to_bufnr(target.uri)
    if not api.nvim_buf_is_loaded(bufnr) then return end
    if snippet then
      -- The range is removed and the text expanded as a snippet at its start.
      vim.lsp.util.apply_text_edits({ { range = edit.range, newText = '' } }, bufnr, client.offset_encoding)
      api.nvim_win_set_cursor(0, { edit.range.start.line + 1, edit.range.start.character })
      vim.snippet.expand(edit.newText)
    else
      vim.lsp.util.apply_text_edits({ edit }, bufnr, client.offset_encoding)
      if type(offset) == 'number' and offset >= 0 and api.nvim_get_current_buf() == bufnr then
        local remaining = offset
        for number, line in ipairs(api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
          local length = vim.fn.strchars(line)
          if remaining <= length then
            local byte = vim.str_byteindex(line, 'utf-32', remaining, false)
            pcall(api.nvim_win_set_cursor, 0, { number, byte })
            break
          end
          remaining = remaining - length - 1
        end
      end
    end
  end

  --- The "N references" lens: the references of the symbol, in Trim's own list.
  vim.lsp.commands['roslyn.client.peekReferences'] = function(command, ctx)
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    local uri, position = command.arguments and command.arguments[1], command.arguments and command.arguments[2]
    if not client or not uri or not position then return end
    client:request('textDocument/references', {
      textDocument = { uri = uri }, position = position, context = { includeDeclaration = false },
    }, function(err, result)
      if err or not result or #result == 0 then return vim.notify('C#: no references found') end
      local items = vim.lsp.util.locations_to_items(result, client.offset_encoding)
      require('trim.usages').show('References', { items = items })
    end, ctx.bufnr)
  end
end

-- What is shown ---------------------------------------------------------------------------------------------------------

--- Hints and lenses are asked for by nvim (`textDocument/inlayHint`, `textDocument/codeLens`) while they are on for a
--- buffer; the settings above let the server answer.
local function show_hints(buf, on) pcall(vim.lsp.inlay_hint.enable, on, { bufnr = buf }) end
local function show_lens(buf, on) pcall(vim.lsp.codelens.enable, on, { bufnr = buf }) end

--- A buffer of a C# client has come up.
function M.attach(client, buf)
  if M.inlay_hints() and client:supports_method('textDocument/inlayHint', buf) then show_hints(buf, true) end
  if M.code_lens() and client:supports_method('textDocument/codeLens', buf) then show_lens(buf, true) end
end

--- Tells the servers the settings changed (Roslyn asks for them again).
local function settings_changed()
  for _, client in ipairs(vim.lsp.get_clients({ name = 'trim_csharp' })) do
    client:notify('workspace/didChangeConfiguration', { settings = vim.empty_dict() })
  end
end

--- `<leader>lh`: inlay hints on or off, in every buffer.
function M.toggle_hints()
  M.runtime.inlay_hints = not M.inlay_hints()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then show_hints(buf, M.runtime.inlay_hints) end
  end
  vim.notify('Inlay hints ' .. (M.runtime.inlay_hints and 'on' or 'off'))
end

--- `<leader>lc`: code lens (the references of each declaration) on or off.
function M.toggle_lens()
  M.runtime.code_lens = not M.code_lens()
  settings_changed()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then show_lens(buf, M.runtime.code_lens) end
  end
  vim.notify('Code lens ' .. (M.runtime.code_lens and 'on' or 'off'))
end

function M.setup() M.commands() end

return M
