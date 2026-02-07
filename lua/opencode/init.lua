-- opencode.nvim - AI code operations via the `opencode` CLI
-- https://github.com/ko-karol/opencode-nvim

local M = {}
local config = {}

local default_config = {
  -- Path or name of the opencode binary
  opencode_cmd = 'opencode',
  -- Model override (nil = use opencode default)
  model = nil,
  -- Keymaps (set to false to disable all default keymaps)
  keymaps = true,
}

local function notify(msg, level)
  vim.schedule(function()
    vim.notify(msg, level or vim.log.levels.INFO, { title = 'OpenCode' })
  end)
end

--- Get the visual selection text and line range.
local function get_visual_selection()
  local start_line = vim.fn.line("'<")
  local end_line = vim.fn.line("'>")
  local lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
  return table.concat(lines, '\n'), start_line, end_line
end

--- Get function text under cursor using treesitter or fallback.
local function get_function_text()
  local bufnr = vim.api.nvim_get_current_buf()
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row = cursor[1] - 1

  -- Try treesitter first
  local ok_node, node = pcall(vim.treesitter.get_node)
  if ok_node and node then
    while node do
      local ntype = node:type()
      if
        ntype:match('function')
        or ntype:match('method')
        or ntype == 'function_definition'
        or ntype == 'function_declaration'
        or ntype == 'function_item'
      then
        local sr, _, er, _ = node:range()
        local lines = vim.api.nvim_buf_get_lines(bufnr, sr, er + 1, false)
        return table.concat(lines, '\n'), sr + 1, er + 1
      end
      node = node:parent()
    end
  end

  -- Fallback: regex-based function detection
  local all_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local fn_start = nil
  for i = row + 1, 1, -1 do
    local l = all_lines[i]
    if
      l:match('^%s*function%s')
      or l:match('^%s*local%s+function%s')
      or l:match('^%s*def%s')
      or l:match('^%s*async%s+def%s')
      or l:match('^%s*fn%s')
      or l:match('^%s*func%s')
    then
      fn_start = i
      break
    end
  end
  if not fn_start then
    return nil
  end

  local brace = 0
  local fn_end = fn_start
  local started = false
  for i = fn_start, #all_lines do
    local l = all_lines[i]
    for _ in l:gmatch('{') do
      brace = brace + 1
      started = true
    end
    for _ in l:gmatch('}') do
      brace = brace - 1
    end
    if started and brace <= 0 then
      fn_end = i
      break
    end
    if
      not started
      and (all_lines[fn_start]:match('^%s*def%s') or all_lines[fn_start]:match('^%s*async%s+def%s'))
    then
      if i > fn_start and l:match('^%S') then
        fn_end = i - 1
        break
      end
      fn_end = i
    end
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, fn_start - 1, fn_end, false)
  return table.concat(lines, '\n'), fn_start, fn_end
end

--- Parse JSON event stream from opencode, return concatenated text.
local function parse_output(stdout)
  local parts = {}
  for line in stdout:gmatch('[^\n]+') do
    local ok, decoded = pcall(vim.json.decode, line)
    if ok and decoded and decoded.type == 'text' and decoded.part and decoded.part.text then
      table.insert(parts, decoded.part.text)
    end
  end
  return table.concat(parts, '')
end

--- Extract code from markdown fenced block.
local function extract_code(text)
  local code = text:match('```%w*\n(.-)\n```')
  if code then
    return code
  end
  return text
end

--- Run opencode asynchronously via vim.system, call callback(text, err).
local function run_opencode(prompt, callback)
  local cmd = { config.opencode_cmd, 'run', '--format', 'json' }
  if config.model then
    vim.list_extend(cmd, { '-m', config.model })
  end
  table.insert(cmd, prompt)

  vim.system(cmd, { text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        callback(nil, 'opencode exited ' .. result.code .. ':\n' .. (result.stderr or ''))
        return
      end
      local text = parse_output(result.stdout or '')
      if text == '' then
        callback(nil, 'Empty response from opencode')
        return
      end
      callback(text, nil)
    end)
  end)
end

--- Show text in a floating window.
local function show_float(text, title)
  local lines = vim.split(text, '\n')
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

  local width = math.min(100, math.max(40, vim.o.columns - 20))
  local height = math.min(#lines + 2, vim.o.lines - 10)

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    width = width,
    height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines - height) / 2),
    border = 'rounded',
    title = ' ' .. (title or 'OpenCode') .. ' ',
    title_pos = 'center',
    style = 'minimal',
  })

  vim.bo[buf].filetype = 'markdown'
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = 'wipe'

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  vim.keymap.set('n', 'q', close, { buffer = buf })
  vim.keymap.set('n', '<Esc>', close, { buffer = buf })
end

--- Replace lines in a specific buffer.
local function replace_lines(bufnr, start_line, end_line, new_text)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    notify('Original buffer no longer valid', vim.log.levels.ERROR)
    return
  end
  local lines = vim.split(new_text, '\n')
  if #lines > 0 and lines[#lines] == '' then
    table.remove(lines)
  end
  vim.api.nvim_buf_set_lines(bufnr, start_line - 1, end_line, false, lines)
end

local function build_prompt(instruction, code)
  local ft = vim.bo.filetype
  local fname = vim.fn.expand('%:t')
  return string.format('%s\n\nFiletype: %s\nFilename: %s\n\nCode:\n```%s\n%s\n```', instruction, ft, fname, ft, code)
end

local function build_code_prompt(instruction, code)
  local ft = vim.bo.filetype
  local fname = vim.fn.expand('%:t')
  return string.format(
    '%s\n\nFiletype: %s\nFilename: %s\n\nIMPORTANT: Reply with ONLY the replacement code inside a single fenced code block. No explanation, no commentary.\n\nCode:\n```%s\n%s\n```',
    instruction,
    ft,
    fname,
    ft,
    code
  )
end

-- ── Public API ──────────────────────────────────────────────────────

function M.rework_visual()
  local bufnr = vim.api.nvim_get_current_buf()
  local code, sl, el = get_visual_selection()
  if not code or code == '' then
    notify('No selection', vim.log.levels.WARN)
    return
  end

  vim.ui.input({ prompt = 'Rework instruction (empty = general improve): ' }, function(input)
    if input == nil then
      return
    end
    local instruction = (input ~= '') and input
      or 'Improve and rework this code. Fix any issues, improve readability and follow best practices.'

    notify('Sending to opencode...')
    run_opencode(build_code_prompt(instruction, code), function(result, err)
      if err then
        notify('Error: ' .. err, vim.log.levels.ERROR)
        return
      end
      replace_lines(bufnr, sl, el, extract_code(result))
      notify('Code replaced (lines ' .. sl .. '-' .. el .. ')')
    end)
  end)
end

function M.rework_function()
  local bufnr = vim.api.nvim_get_current_buf()
  local code, sl, el = get_function_text()
  if not code then
    notify('No function found under cursor', vim.log.levels.WARN)
    return
  end

  vim.ui.input({ prompt = 'Rework instruction (empty = general improve): ' }, function(input)
    if input == nil then
      return
    end
    local instruction = (input ~= '') and input
      or 'Improve and rework this function. Fix any issues, improve readability and follow best practices.'

    notify('Sending to opencode...')
    run_opencode(build_code_prompt(instruction, code), function(result, err)
      if err then
        notify('Error: ' .. err, vim.log.levels.ERROR)
        return
      end
      replace_lines(bufnr, sl, el, extract_code(result))
      notify('Function replaced')
    end)
  end)
end

function M.explain_visual()
  local code = get_visual_selection()
  if not code or code == '' then
    notify('No selection', vim.log.levels.WARN)
    return
  end

  notify('Sending to opencode...')
  run_opencode(build_prompt('Explain this code clearly and concisely.', code), function(result, err)
    if err then
      notify('Error: ' .. err, vim.log.levels.ERROR)
      return
    end
    show_float(result, 'Explanation')
  end)
end

function M.explain_function()
  local code = get_function_text()
  if not code then
    notify('No function found under cursor', vim.log.levels.WARN)
    return
  end

  notify('Sending to opencode...')
  run_opencode(build_prompt('Explain this function clearly and concisely.', code), function(result, err)
    if err then
      notify('Error: ' .. err, vim.log.levels.ERROR)
      return
    end
    show_float(result, 'Explanation')
  end)
end

function M.ask_visual()
  local code = get_visual_selection()
  if not code or code == '' then
    notify('No selection', vim.log.levels.WARN)
    return
  end

  vim.ui.input({ prompt = 'Ask about this code: ' }, function(input)
    if not input or input == '' then
      return
    end

    notify('Sending to opencode...')
    run_opencode(build_prompt(input, code), function(result, err)
      if err then
        notify('Error: ' .. err, vim.log.levels.ERROR)
        return
      end
      show_float(result, 'OpenCode')
    end)
  end)
end

function M.ask_buffer()
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local code = table.concat(lines, '\n')

  vim.ui.input({ prompt = 'Ask about this buffer: ' }, function(input)
    if not input or input == '' then
      return
    end

    notify('Sending to opencode...')
    run_opencode(build_prompt(input, code), function(result, err)
      if err then
        notify('Error: ' .. err, vim.log.levels.ERROR)
        return
      end
      show_float(result, 'OpenCode')
    end)
  end)
end

function M.generate_tests_visual()
  local code = get_visual_selection()
  if not code or code == '' then
    notify('No selection', vim.log.levels.WARN)
    return
  end

  notify('Sending to opencode...')
  run_opencode(
    build_prompt('Generate comprehensive tests for this code. Return only the test code in a fenced code block.', code),
    function(result, err)
      if err then
        notify('Error: ' .. err, vim.log.levels.ERROR)
        return
      end
      show_float(result, 'Generated Tests')
    end
  )
end

function M.generate_tests_function()
  local code = get_function_text()
  if not code then
    notify('No function found under cursor', vim.log.levels.WARN)
    return
  end

  notify('Sending to opencode...')
  run_opencode(
    build_prompt(
      'Generate comprehensive tests for this function. Return only the test code in a fenced code block.',
      code
    ),
    function(result, err)
      if err then
        notify('Error: ' .. err, vim.log.levels.ERROR)
        return
      end
      show_float(result, 'Generated Tests')
    end
  )
end

-- ── Setup ───────────────────────────────────────────────────────────

function M.setup(user_config)
  config = vim.tbl_deep_extend('force', default_config, user_config or {})

  if vim.fn.executable(config.opencode_cmd) ~= 1 then
    notify('opencode not found in PATH', vim.log.levels.WARN)
    return
  end

  -- Register keymaps unless disabled
  if config.keymaps ~= false then
    -- Visual mode
    vim.keymap.set('v', '<leader>cr', ':<C-u>lua require("opencode").rework_visual()<CR>', {
      desc = '[C]ode [R]ework selection',
      silent = true,
    })
    vim.keymap.set('v', '<leader>ce', ':<C-u>lua require("opencode").explain_visual()<CR>', {
      desc = '[C]ode [E]xplain selection',
      silent = true,
    })
    vim.keymap.set('v', '<leader>ca', ':<C-u>lua require("opencode").ask_visual()<CR>', {
      desc = '[C]ode [A]sk about selection',
      silent = true,
    })
    vim.keymap.set('v', '<leader>ct', ':<C-u>lua require("opencode").generate_tests_visual()<CR>', {
      desc = '[C]ode [T]ests for selection',
      silent = true,
    })

    -- Normal mode
    vim.keymap.set('n', '<leader>crf', M.rework_function, {
      desc = '[C]ode [R]ework [F]unction',
      silent = true,
    })
    vim.keymap.set('n', '<leader>cef', M.explain_function, {
      desc = '[C]ode [E]xplain [F]unction',
      silent = true,
    })
    vim.keymap.set('n', '<leader>ctf', M.generate_tests_function, {
      desc = '[C]ode [T]ests for [F]unction',
      silent = true,
    })
    vim.keymap.set('n', '<leader>cab', M.ask_buffer, {
      desc = '[C]ode [A]sk about [B]uffer',
      silent = true,
    })
  end

  -- User commands
  vim.api.nvim_create_user_command('OpenCodeRework', function()
    M.rework_visual()
  end, { range = true, desc = 'Rework selected code with AI' })

  vim.api.nvim_create_user_command('OpenCodeExplain', function()
    M.explain_visual()
  end, { range = true, desc = 'Explain selected code with AI' })

  vim.api.nvim_create_user_command('OpenCodeAsk', function()
    M.ask_buffer()
  end, { desc = 'Ask AI about current buffer' })

  vim.api.nvim_create_user_command('OpenCodeTests', function()
    M.generate_tests_visual()
  end, { range = true, desc = 'Generate tests for selected code' })
end

return M
