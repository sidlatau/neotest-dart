local async = require('neotest.async')
local Path = require('plenary.path')
local lib = require('neotest.lib')
local utils = require('neotest-dart.utils')
local parser = require('neotest-dart.parser')
local outline_parser = require('neotest-dart.lsp_outline_parser')

---@type neotest.Adapter
local adapter = { name = 'neotest-dart' }

adapter.root = lib.files.match_root_pattern('pubspec.yaml')

--- Command to use for running tests. Value is set from config
local command = 'flutter'
local custom_test_method_names = {}
local additional_args = {}
local use_lsp = true

local outline = {}
local lsp_autocmd_registered = false
local wrapped_outline_clients = {}

local function flatten(list)
  local result = {}

  local function visit(value)
    if type(value) == 'table' then
      for _, item in ipairs(value) do
        visit(item)
      end
      return
    end

    table.insert(result, value)
  end

  visit(list)
  return result
end

local function uses_flutter(command_to_check)
  return command_to_check:find('flutter', 1, true) ~= nil
end

local function uses_fvm(command_to_check)
  return vim.startswith(command_to_check, 'fvm ')
end

local function resolve_dap_command(project_root)
  local dap_command = uses_flutter(command) and 'flutter' or 'dart'

  if uses_fvm(command) then
    local fvm_root = project_root and vim.fs.root(project_root, '.fvm') or vim.loop.cwd()
    local dap_bin_symlink = utils.join_path(fvm_root, '.fvm', 'flutter_sdk', 'bin', dap_command)
    return vim.loop.fs_realpath(dap_bin_symlink) or dap_command
  end

  return dap_command
end

function adapter.is_test_file(file_path)
  if not vim.endswith(file_path, '.dart') then
    return false
  end
  local elems = vim.split(file_path, Path.path.sep)
  local file_name = elems[#elems]
  local is_test = vim.endswith(file_name, 'test.dart')
  return is_test
end

--- Dart LSP has all the correct test names - they should take precedence if available
local function on_outline_changed(data)
  local new_outline = outline_parser.parse(data)
  if new_outline then
    for key, value in pairs(new_outline) do
      outline[key] = value
    end
  end
end

---@async
---@return neotest.Tree| nil
function adapter.discover_positions(path)
  local names = vim.tbl_map(function(name)
    return '"' .. name .. '"'
  end, custom_test_method_names)
  local names_string = table.concat(names, ' ')

  local query = [[
  ;; group blocks
  (expression_statement
    (identifier) @group (#eq? @group "group")
    (selector (argument_part (arguments . (argument (_) @namespace.name )))))
    @namespace.definition

  ;; tests blocks
  (expression_statement
    (identifier) @testFunc (#any-of? @testFunc "test" "testWidgets" ]] .. names_string .. [[)
    (selector (argument_part (arguments (argument (string_literal) @test.name)))))
    @test.definition
  ]]
  local tree = lib.treesitter.parse_positions(path, query, {
    require_namespaces = false,
  })
  for _, position in tree:iter() do
    if position.type == 'test' or position.type == 'namespace' then
      local outline_test_name = utils.get_test_name_from_outline(position, outline)
      if outline_test_name then
        local parts = vim.split(position.id, '::')
        -- last component is test name
        parts[#parts] = outline_test_name
        position.id = table.concat(parts, '::')
        position.name = outline_test_name
      else
        position.name = utils.remove_surrounding_quates(position.name, true)
      end
    end
  end
  return tree
end

local function construct_test_argument(position, strategy)
  local test_argument = {}
  if uses_flutter(command) then
    table.insert(test_argument, '--no-pub')
  end

  return test_argument
end

---@return table?
local function get_strategy_config(strategy, path, script_args, project_root)
  local config = {
    dap = function()
      local status_ok, dap = pcall(require, 'dap')
      if not status_ok then
        return
      end
      local dap_command = resolve_dap_command(project_root)
      dap.adapters.dart_test = {
        type = 'executable',
        command = dap_command,
        args = { uses_flutter(command) and 'debug-adapter' or 'debug_adapter', '--test' },
        options = { -- Dartls is slow to start so avoid warnings from nvim-dap
          initialize_timeout_sec = 30,
        },
      }
      return {
        type = 'dart_test',
        name = 'Neotest Debugger',
        request = 'launch',
        program = path,
        args = script_args,
        evaluateToStringInDebugViews = true,
      }
    end,
  }
  if config[strategy] then
    return config[strategy]()
  end
end

---@async
---@param args neotest.RunArgs
---@return neotest.RunSpec
function adapter.build_spec(args)
  local partial_output = {}
  local results_path = async.fn.tempname()
  local tree = args.tree
  if not tree then
    return {}
  end

  local position = tree:data()

  local command_parts = {}

  if position.type == 'dir' then
    if string.sub(position.path, -#'/test') == '/test' then
      command_parts = {
        command,
        'test',
        position.path,
        '--reporter',
        'json',
      }
    else
      command_parts = {
        command,
        'test',
        string.format('%s/%s', position.path, 'test'),
        '--reporter',
        'json',
      }
    end
  end

  local project_root = vim.fs.root(position.path, 'pubspec.yaml')
  local test_argument = construct_test_argument(position, args.strategy)
  local test_target = utils.position_target(position)

  if position.type == 'test' or position.type == 'file' or position.type == 'namespace' then
    command_parts = {
      command,
      'test',
      args.strategy == 'dap' and position.path or string.format('"%s"', test_target),
      test_argument,
      '--reporter',
      'json',
    }
  end

  local extra_args = args.extra_args or {}
  if type(extra_args) == 'string' then
    extra_args = { extra_args }
  else
    for _, arg in ipairs(additional_args) do
      table.insert(extra_args, arg)
    end
  end
  vim.list_extend(command_parts, extra_args)

  local strategy_target = args.strategy == 'dap' and test_target or position.path
  local strategy_config =
    get_strategy_config(args.strategy, strategy_target, test_argument, project_root)
  local full_command = table.concat(vim.iter(command_parts):flatten():totable(), ' ')

  return {
    command = full_command,
    context = {
      results_path = results_path,
      file = position.path,
    },
    cwd = project_root,
    strategy = strategy_config,
    stream = function(data)
      return function()
        local lines = data()
        for _, line in ipairs(lines) do
          table.insert(partial_output, line)
        end
        local tests = parser.parse_lines(tree, partial_output, outline, { write_output = false })
        return tests
      end
    end,
  }
end

local function register_lsp_outline_handler()
  if lsp_autocmd_registered then
    return
  end

  lsp_autocmd_registered = true
  vim.api.nvim_create_autocmd('LspAttach', {
    callback = function(args)
      if not use_lsp then
        return
      end

      local client_id = args.data and args.data.client_id
      local client = client_id and vim.lsp.get_client_by_id(client_id) or nil
      if not client or client.name ~= 'dartls' or not adapter.is_test_file(args.file) then
        return
      end

      if wrapped_outline_clients[client.id] then
        return
      end

      wrapped_outline_clients[client.id] = true
      local original_outline = client.handlers['dart/textDocument/publishOutline']
      client.handlers['dart/textDocument/publishOutline'] = function(_, data)
        if original_outline then
          original_outline(_, data)
        end
        on_outline_changed(data)
      end
    end,
  })
end

---@async
---@param _ neotest.RunSpec
---@param result neotest.StrategyResult
---@param tree neotest.Tree
---@return table<string, neotest.Result[]>
function adapter.results(_, result, tree)
  local success, data = pcall(lib.files.read, result.output)
  if not success then
    return {}
  end
  local lines = vim.split(data, '\n')
  local tests = parser.parse_lines(tree, lines, outline)
  return tests
end

setmetatable(adapter, {
  __call = function(_, config)
    config = config or {}
    if config.command then
      command = config.command
    end
    if config.custom_test_method_names then
      custom_test_method_names = config.custom_test_method_names
    end
    if config.additional_args then
      additional_args = config.additional_args
    end
    if config.use_lsp ~= nil then
      use_lsp = config.use_lsp
    end
    register_lsp_outline_handler()
    return adapter
  end,
})

return adapter
