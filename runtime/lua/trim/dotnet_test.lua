-- Run the test under the cursor, its class, the tests of the file, or those of the project, in the Run pane. The test is
-- found in the syntax tree (an attribute of a test framework on a method), the project from the nearest .csproj above
-- the file, and the command from the framework its packages say it uses: `dotnet test --filter` for the VSTest family
-- (xUnit, NUnit, MSTest) and `--treenode-filter` for TUnit, which runs on the Microsoft Testing Platform.
local M = {}
local api = vim.api

--- Attributes (the name, without `Attribute`, and without a namespace) that make a method a test.
local TESTS = {
  Fact = true, Theory = true, SkippableFact = true, SkippableTheory = true, -- xUnit
  Test = true, TestCase = true, TestCaseSource = true, -- NUnit, TUnit
  TestMethod = true, DataTestMethod = true, -- MSTest
}

local TYPES = { class_declaration = true, struct_declaration = true, record_declaration = true, record_struct_declaration = true }

local function text(node, buf) return vim.treesitter.get_node_text(node, buf) end

--- The name an attribute goes by: `Xunit.FactAttribute` is `Fact`.
local function attribute_name(node, buf)
  local name = node:field('name')[1]
  if not name then return nil end
  local last = text(name, buf):match('([%w_]+)%s*$')
  return last and last:gsub('Attribute$', '')
end

local function is_test(method, buf)
  for child in method:iter_children() do
    if child:type() == 'attribute_list' then
      for attribute in child:iter_children() do
        if attribute:type() == 'attribute' and TESTS[attribute_name(attribute, buf) or ''] then return true end
      end
    end
  end
  return false
end

local function name_of(node, buf)
  local name = node:field('name')[1]
  return name and text(name, buf) or nil
end

--- The namespace a node is in, from the block namespaces around it and a file-scoped one before it.
local function namespace_of(node, root, buf)
  local parts = {}
  local current = node:parent()
  while current do
    if current:type() == 'namespace_declaration' then table.insert(parts, 1, name_of(current, buf)) end
    current = current:parent()
  end
  for child in root:iter_children() do
    if child:type() == 'file_scoped_namespace_declaration' then table.insert(parts, 1, name_of(child, buf)) end
  end
  return table.concat(vim.tbl_filter(function(part) return part ~= nil end, parts), '.')
end

--- The types around a node, outermost first.
local function types_of(node, buf)
  local names = {}
  local current = node
  while current do
    if TYPES[current:type()] then table.insert(names, 1, name_of(current, buf)) end
    current = current:parent()
  end
  return names
end

local function ancestor(node, predicate)
  while node do
    if predicate(node) then return node end
    node = node:parent()
  end
end

--- The test methods of a type, in the order they are written.
local function tests_in(node, buf, found)
  for child in node:iter_children() do
    if child:type() == 'declaration_list' then
      for member in child:iter_children() do
        if member:type() == 'method_declaration' and is_test(member, buf) then found[#found + 1] = member end
        if TYPES[member:type()] then tests_in(member, buf, found) end
      end
    end
  end
  return found
end

--- What is at `row`, `col` (0-based) in `buf`: the namespace, the types, and the test method if there is one.
--- `{ namespace, types = { 'Outer', 'Inner' }, method = 'Name' | nil, file_types = { { namespace, types } ... } }`
function M.locate(buf, row, col)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, 'c_sharp')
  if not ok or not parser then return nil, 'no C# parser' end
  local root = parser:parse()[1]:root()
  local node = root:named_descendant_for_range(row, col, row, col)
  if not node then return nil, 'nothing here' end
  local method = ancestor(node, function(n) return n:type() == 'method_declaration' end)
  local type_node = ancestor(node, function(n) return TYPES[n:type()] end)
  local found = {
    namespace = namespace_of(node, root, buf), types = types_of(node, buf), file_types = {},
  }
  if method and is_test(method, buf) then found.method = name_of(method, buf) end
  -- Every type of the file that has tests, for running the whole file.
  local function walk(parent)
    for child in parent:iter_children() do
      if TYPES[child:type()] then
        if #tests_in(child, buf, {}) > 0 then
          found.file_types[#found.file_types + 1] = { namespace = namespace_of(child, root, buf), types = types_of(child, buf) }
        end
      elseif child:type() == 'namespace_declaration' or child:type() == 'declaration_list' then
        walk(child)
      end
    end
  end
  walk(root)
  found.in_type = type_node ~= nil
  return found
end

--- The project a file belongs to: the nearest .csproj above it.
function M.project(file)
  local found = vim.fs.find(function(name) return name:match('%.csproj$') ~= nil end, { upward = true, path = vim.fs.dirname(file), limit = 1 })
  return found[1]
end

--- The framework a project's packages say: 'tunit', or 'vstest' (xUnit, NUnit, MSTest), or nil when it has no tests.
function M.framework(project)
  local lines = vim.fn.readfile(project)
  local text_of = table.concat(lines, '\n'):lower()
  if text_of:find('tunit', 1, true) then return 'tunit' end
  if text_of:find('xunit', 1, true) or text_of:find('nunit', 1, true) or text_of:find('mstest', 1, true)
    or text_of:find('microsoft.net.test.sdk', 1, true) then
    return 'vstest'
  end
  return nil
end

local function quote(value) return "'" .. value:gsub("'", "'\\''") .. "'" end

--- The name VSTest knows a test by: the namespace, then the types (a nested one after a `+`), then the method.
local function full_name(namespace, types, method)
  local name = table.concat(types, '+')
  if namespace ~= '' then name = namespace .. '.' .. name end
  if method then name = name .. '.' .. method end
  return name
end

--- The command that runs `filters` (a list of `{ namespace, types, method }`; none is the whole project).
function M.command(project, framework, filters)
  if framework == 'tunit' then
    local command = 'dotnet run --project ' .. quote(project)
    if #filters == 0 then return command end
    -- A path of the tree is /assembly/namespace/class/test, and a level takes `(a|b)` for several: the classes of one
    -- namespace are one expression. (Of several namespaces, the first's: the classes of one file share it, nearly always.)
    local namespace = filters[1].namespace ~= '' and filters[1].namespace or '*'
    local classes, methods = {}, {}
    for _, filter in ipairs(filters) do
      classes[#classes + 1] = filter.types[#filter.types]
      methods[#methods + 1] = filter.method
    end
    local class = #classes == 1 and classes[1] or '(' .. table.concat(classes, '|') .. ')'
    local method = (#filters == 1 and methods[1]) or '*'
    return command .. ' -- --treenode-filter ' .. quote('/*/' .. namespace .. '/' .. class .. '/' .. method)
  end
  local command = 'dotnet test ' .. quote(project)
  if #filters == 0 then return command end
  local expressions = {}
  for _, filter in ipairs(filters) do
    local name = full_name(filter.namespace, filter.types, filter.method)
    if filter.method then
      expressions[#expressions + 1] = 'FullyQualifiedName~' .. name
    else
      -- A class: its tests (after a dot) and those of the classes nested in it (after a plus).
      expressions[#expressions + 1] = 'FullyQualifiedName~' .. name .. '.'
      expressions[#expressions + 1] = 'FullyQualifiedName~' .. name .. '+'
    end
  end
  return command .. ' --filter ' .. quote(table.concat(expressions, '|'))
end

--- What to run for `scope` ('nearest', 'class', 'file' or 'project') at the cursor of `buf`: `{ title, command,
--- directory }`, or nil and why not.
function M.plan(buf, scope, row, col)
  local file = api.nvim_buf_get_name(buf)
  local project = M.project(file)
  if not project then return nil, 'no .csproj above this file' end
  local framework = M.framework(project)
  if not framework then return nil, 'no test framework in ' .. vim.fs.basename(project) end
  local directory = vim.fs.dirname(project)
  if scope == 'project' then
    return { title = 'Tests: ' .. vim.fn.fnamemodify(project, ':t:r'), command = M.command(project, framework, {}), directory = directory }
  end
  local here, why = M.locate(buf, row, col)
  if not here then return nil, why end
  if scope == 'nearest' and here.method then
    local filter = { namespace = here.namespace, types = here.types, method = here.method }
    return {
      title = 'Test: ' .. here.types[#here.types] .. '.' .. here.method, command = M.command(project, framework, { filter }),
      directory = directory,
    }
  end
  if (scope == 'nearest' or scope == 'class') and here.in_type and #here.types > 0 then
    local filter = { namespace = here.namespace, types = here.types }
    return { title = 'Tests: ' .. here.types[#here.types], command = M.command(project, framework, { filter }), directory = directory }
  end
  if scope == 'file' or scope == 'nearest' or scope == 'class' then
    if #here.file_types == 0 then return nil, 'no tests in this file' end
    local filters = vim.tbl_map(function(t) return { namespace = t.namespace, types = t.types } end, here.file_types)
    return {
      title = 'Tests: ' .. vim.fn.fnamemodify(file, ':t'), command = M.command(project, framework, filters), directory = directory,
    }
  end
  return nil, 'nothing to run here'
end

--- Every test method of C# source: `{ namespace, types, method, row }` (row 0-based), in the order written.
function M.tests_of(source)
  local ok, parser = pcall(vim.treesitter.get_string_parser, source, 'c_sharp')
  if not ok or not parser then return {} end
  local root = parser:parse()[1]:root()
  local found = {}
  local function visit(node)
    for child in node:iter_children() do
      if child:type() == 'method_declaration' and is_test(child, source) then
        found[#found + 1] = {
          namespace = namespace_of(child, root, source), types = types_of(child, source), method = name_of(child, source),
          row = (child:start()),
        }
      end
      visit(child)
    end
  end
  visit(root)
  return found
end

--- `gT`: the tests of the project, as a list to jump to one.
function M.list()
  local root = vim.fn.getcwd()
  local files = vim.fn.systemlist({
    'git', '-C', root, 'grep', '-l', '-E', '--untracked', '-e',
    '\\[(Fact|Theory|Test|TestCase|TestCaseSource|TestMethod|DataTestMethod|SkippableFact|SkippableTheory)\\b', '--', '*.cs',
  })
  if vim.v.shell_error > 1 then
    -- Not a repository: grep walks the folder (what a build leaves is skipped).
    files = vim.fn.systemlist({
      'grep', '-rlE', '--include=*.cs', '--exclude-dir=bin', '--exclude-dir=obj', '--exclude-dir=.git', '-e',
      '\\[(Fact|Theory|Test|TestCase|TestCaseSource|TestMethod|DataTestMethod|SkippableFact|SkippableTheory)\\b', root,
    })
    for index, file in ipairs(files) do files[index] = file:sub(#root + 2) end
  end
  table.sort(files)
  local rows, targets = {}, {}
  for _, file in ipairs(files) do
    local lines = vim.fn.readfile(root .. '/' .. file)
    for _, test in ipairs(M.tests_of(table.concat(lines, '\n'))) do
      rows[#rows + 1] = {
        title = table.concat(test.types, '.') .. '.' .. test.method,
        detail = file .. ':' .. (test.row + 1), file = vim.fs.basename(file),
      }
      targets[#targets + 1] = { path = root .. '/' .. file, line = test.row + 1 }
    end
  end
  if #rows == 0 then return vim.notify('Tests: none found in this project', vim.log.levels.INFO) end
  require('trim.ui').pick('Tests (' .. #rows .. ')', rows, function(index)
    local target = index and targets[index]
    if not target then return end
    vim.cmd.edit(vim.fn.fnameescape(target.path))
    pcall(vim.api.nvim_win_set_cursor, 0, { target.line, 0 })
    vim.cmd('normal! zz')
  end)
end

M.last = nil

local function send(plan)
  M.last = plan
  local channel = vim.g.sill_channel
  if channel then
    pcall(vim.rpcnotify, channel, 'trim_editor_run', vim.json.encode({
      title = plan.title, command = plan.command, directory = plan.directory, kind = 'test',
    }))
  end
end

--- Runs a scope at the cursor in the Run pane.
function M.run(scope)
  local buf = api.nvim_get_current_buf()
  local row, col = unpack(api.nvim_win_get_cursor(0))
  local plan, why = M.plan(buf, scope, row - 1, col)
  if not plan then return vim.notify('Tests: ' .. why, vim.log.levels.WARN) end
  send(plan)
end

--- Runs the last again.
function M.again()
  if not M.last then return vim.notify('Tests: nothing has run yet', vim.log.levels.WARN) end
  send(M.last)
end

--- The keys, on C# buffers.
function M.setup()
  api.nvim_create_autocmd('FileType', {
    group = api.nvim_create_augroup('TrimDotnetTest', { clear = true }), pattern = 'cs',
    callback = function(event)
      local function map(lhs, fn, desc) vim.keymap.set('n', lhs, fn, { buffer = event.buf, desc = desc }) end
      map('<leader>rn', function() M.run('nearest') end, 'Run the test under the cursor (else its class)')
      map('<leader>rc', function() M.run('class') end, 'Run the tests of this class')
      map('<leader>rf', function() M.run('file') end, 'Run the tests of this file')
      map('<leader>ra', function() M.run('project') end, 'Run all the tests of this project')
      map('<leader>rl', M.again, 'Run the last tests again')
      map('gT', M.list, 'Tests of the project: jump to one')
    end,
  })
end

return M
