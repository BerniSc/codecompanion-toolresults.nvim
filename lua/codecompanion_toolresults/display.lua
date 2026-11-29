local M = {}

local navigation = require("codecompanion_toolresults.navigation")
local renderers = require("codecompanion_toolresults.renderers")

---@param opts table Extension options.
---@return string? winbar Formatted winbar, or nil when disabled.
local function build_winbar(opts, view, can_clear_results)
  if not opts.float.show_keymaps then
    return nil
  end

  local mappings = {}
  local function add(key, label)
    if key then
      mappings[#mappings + 1] = string.format("%s %s", key, label)
    end
  end

  add(opts.keymaps.float.toggle_view, view == "call" and "Result" or "Tool call")
  if view == "result" and can_clear_results ~= false then
    add(opts.keymaps.float.clear_result, "Clear result")
  end
  add(opts.keymaps.float.next, "Next")
  add(opts.keymaps.float.previous, "Previous")
  add(opts.keymaps.float.return_to_chat, "Return")
  add(opts.keymaps.float.close, "Close")
  add(opts.keymaps.float.escape, "Close")

  -- Center the result, make sure to escape keymaps containing % signs.
  local text = table.concat(mappings, "   ")
  return "%=" .. text:gsub("%%", "%%%%") .. "%="
end

---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param lines string[] Rendered result lines.
---@param opts table Extension options.
---@return boolean
local function should_position_cursor(reference, lines, opts)
  return reference.provider ~= "acp" and reference.name == "run_command" and reference.command ~= nil
    and opts.run_command_language ~= nil and opts.run_command_language ~= false
    and #lines > 0
end

---@param winnr integer Float window number.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param lines string[] Rendered result lines.
---@param opts table Extension options.
local function position_cursor(winnr, reference, lines, opts, view)
  if view ~= "result" or not should_position_cursor(reference, lines, opts) then
    return
  end

  -- Avoid placing cursor in fence, this feels annoying in render-markdown as it disables hiding the fences.
  vim.api.nvim_win_set_cursor(winnr, { math.min(2, #lines), 0 })
end

---@param result { name: string?, estimated_tokens: number? } Title data; unavailable results may only include a name.
---@param index integer Reference index.
---@param reference_count integer Number of ordered references.
---@param view string Current float view.
---@return string
local function build_title(result, index, reference_count, view)
  local label = view == "call" and "Tool Call" or "Tool Result"
  local title = string.format("%s: %s [%d/%d]", label, result.name or "unknown", index, reference_count)
  -- a ? b : c
  local estimate = type(result.estimated_tokens) == "number"
    and string.format("~%d tokens", result.estimated_tokens) or "estimate unavailable"
  return string.format("%s (%s)", title, estimate)
end

---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param view string Current float view.
---@param lines string[] Rendered display lines.
---@param title string Float title.
---@param opts table Extension options.
---@param ui table UI adapter.
---@param return_to_overview? boolean Whether closing the float returns to the overview.
---@param can_clear_results boolean Whether this provider supports clearing results.
---@return boolean updated Whether an existing float was updated.
local function update_float(chat_state, reference, view, lines, title, opts, ui, return_to_overview, can_clear_results)
  local float = chat_state.float
  -- Return false when no managed float exists or its window/buffer was manually closed. The caller then closes stale
  -- state and recreates the managed float.
  local winbar = build_winbar(opts, view, can_clear_results)
  if not float or not ui.update_float(float.bufnr, float.winnr, lines, { title = title, winbar = winbar }) then
    return false
  end

  local view_changed = float.view ~= view
  local call_changed = float.call_id ~= reference.call_id
  float.call_id = reference.call_id
  float.view = view
  float.return_to_overview = return_to_overview == true
  -- Reset reused cursor on view/call change, might be changed again by positioning logic.
  if view_changed or call_changed then
    vim.api.nvim_win_set_cursor(float.winnr, { 1, 0 })
  end
  position_cursor(float.winnr, reference, lines, opts, view)
  return true
end

-- Shared with the overview, which returns to a chat tool line without a float via init.lua.
---Return from the managed result float to its originating chat tool line.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param call_id string Tool call identifier.
---@param reconcile fun(chat_state: CodeCompanionToolresults.ChatState) Reconcile current chat messages.
---@param close fun() Close this managed float.
function M.return_to_chat(chat_state, call_id, reconcile, close)
  reconcile(chat_state)

  local reference = chat_state.tools[call_id]
  if not reference or not reference.line then
    close()
    vim.notify("Tool call location unavailable in the current chat.", vim.log.levels.WARN)
    return
  end

  local chat_window
  for _, candidate in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(candidate) == chat_state.bufnr then
      chat_window = candidate
      break
    end
  end

  close()
  if not chat_window then
    vim.notify("CodeCompanion chat window unavailable", vim.log.levels.WARN)
    return
  end

  vim.api.nvim_set_current_win(chat_window)
  vim.api.nvim_win_set_cursor(chat_window, { reference.line, 0 })
end

---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param view string Current view.
---@param lines string[] Rendered result lines.
---@param title string Float title.
---@param opts table Extension options.
---@param ui table UI adapter.
---@param adapter table Provider adapter.
---@param reconcile fun(chat_state: CodeCompanionToolresults.ChatState) Reconcile current CodeCompanion messages.
---@param renderer_context table Display dependencies, including "open_overview" for overview returns.
---@param return_to_overview? boolean Whether "q" and "<Esc>" reopen the originating overview.
local function create_float(chat_state, reference, view, lines, title, opts, ui, adapter, reconcile, renderer_context, return_to_overview)
  if chat_state.float then
    ui.close_float(chat_state.float.bufnr, chat_state.float.winnr)
  end

  local bufnr, winnr = ui.create_float(lines, { title = title, winbar = build_winbar(opts, view, adapter.can_clear_results) })
  local float = {
    bufnr = bufnr,
    winnr = winnr,
    call_id = reference.call_id,
    view = view,
    return_to_overview = return_to_overview == true,
  }
  chat_state.float = float

  local function close()
    if chat_state.float == float then
      chat_state.float = nil
    end
    ui.close_float(bufnr, winnr)
  end

  local function current_index()
    for reference_index, current_reference in ipairs(chat_state.references) do
      if current_reference.call_id == float.call_id then
        return reference_index
      end
    end
  end

  local function move(direction)
    if chat_state.float ~= float then
      return
    end

    reconcile(chat_state)
    local index = current_index()
    if not index then
      vim.notify("Tool call unavailable in the current chat.", vim.log.levels.WARN)
      return
    end
    local next_index = navigation.next_index(chat_state.references, index, direction)
    if next_index then
      -- Keep the injected dependencies explicit for testability. If this list grows,
      -- group them into a display context rather than hiding them in global state.
      M.show(chat_state, chat_state.references[next_index], next_index, opts, adapter, ui, reconcile, renderer_context, float.view, float.return_to_overview)
    end
  end

  local function toggle_view()
    if chat_state.float ~= float then
      return
    end
    reconcile(chat_state)
    local index = current_index()
    if not index then
      vim.notify("Tool call unavailable in the current chat.", vim.log.levels.WARN)
      return
    end
    local next_view = float.view == "call" and "result" or "call"
    M.show(chat_state, chat_state.references[index], index, opts, adapter, ui, reconcile, renderer_context, next_view, float.return_to_overview)
  end

  local function clear_result()
    if float.view ~= "result" or not renderer_context.clear_result then
      return
    end

    local call_id = float.call_id
    renderer_context.clear_result(chat_state, call_id, function(changed)
      if not changed or chat_state.float ~= float or float.call_id ~= call_id then
        return
      end
      reconcile(chat_state)
      local index = current_index()
      if index then
        M.show(chat_state, chat_state.references[index], index, opts, adapter, ui, reconcile, renderer_context, float.view, float.return_to_overview)
      end
    end)
  end

  -- Close the float. When it was opened from the overview, reopen the overview with its prior selection.
  local function dismiss()
    local should_return = float.return_to_overview
    close()
    if should_return and renderer_context.open_overview then
      renderer_context.open_overview(chat_state)
    end
  end

  local mappings = {
    { mode = "n", key = opts.keymaps.float.toggle_view, action = toggle_view, desc = "Toggle tool call/result" },
    { mode = "n", key = opts.keymaps.float.clear_result, action = clear_result, desc = "Clear tool result from future local context", enabled = adapter.can_clear_results ~= false },
    { mode = "n", key = opts.keymaps.float.next, action = function() move(1) end, desc = "Next tool result" },
    { mode = "n", key = opts.keymaps.float.previous, action = function() move(-1) end, desc = "Previous tool result" },
    { mode = "n", key = opts.keymaps.float.close, action = dismiss, desc = "Close tool result" },
    { mode = "n", key = opts.keymaps.float.escape, action = dismiss, desc = "Close tool result" },
    { mode = "n", key = opts.keymaps.float.return_to_chat, action = function() M.return_to_chat(chat_state, float.call_id, reconcile, close) end, desc = "Return to tool call" },
  }
  for _, mapping in ipairs(mappings) do
    if mapping.key and mapping.enabled ~= false then
      vim.keymap.set(mapping.mode, mapping.key, mapping.action, { buffer = bufnr, silent = true, desc = mapping.desc })
    end
  end

  position_cursor(winnr, reference, lines, opts, view)
end

---Display one tool result, reusing the chat's managed float when possible.
---
---The explicit dependencies keep CodeCompanion integration at the call boundary
---and make this module straightforward to test without global plugin state.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param index integer Reference index.
---@param opts table Extension options.
---@param adapter table Provider adapter.
---@param ui table UI adapter.
---@param reconcile fun(chat_state: table) Reconcile current chat messages.
---@param renderer_context table Renderer and display dependencies.
---@param view? "call"|"result" View to display; defaults to the current float view, then the last chat view, then result.
---@param return_to_overview? boolean Whether closing the float reopens the originating overview.
---@return boolean displayed Whether the result was displayed.
function M.show(chat_state, reference, index, opts, adapter, ui, reconcile, renderer_context, view, return_to_overview)
  view = view or (chat_state.float and chat_state.float.view) or chat_state.view or "result"
  local lines
  local title
  -- Resolve the current result once per display by call_id, so checkpoint/context-edit metadata refreshes with content.
  local result = adapter.find_result(chat_state.chat, reference.call_id)
  if view == "call" then
    local call = adapter.find_call(chat_state.chat, reference.call_id)
    if not call then
      vim.notify(string.format("Tool call unavailable: %s (%s)", reference.name or "?", tostring(reference.call_id or "?")), vim.log.levels.WARN)
      return false
    end
    lines = renderers.render_call(adapter, reference, call, opts)
    title = build_title(result or { name = call.name or call.title or call.kind }, index, #chat_state.references, view)
  else
    if not result and reference.outcome == "active" then
      local unavailable_title = build_title({ name = reference.name }, index, #chat_state.references, view)
      local unavailable_lines = {
        "Tool call is " .. tostring(reference.provider_status or "active") .. ". Result is not available yet.",
      }
      if chat_state.float and chat_state.float.call_id == reference.call_id then
        update_float(chat_state, reference, view, unavailable_lines, unavailable_title, opts, ui,
          return_to_overview, adapter.can_clear_results)
      else
        create_float(chat_state, reference, view, unavailable_lines, unavailable_title, opts, ui, adapter,
          reconcile, renderer_context, return_to_overview)
      end
      chat_state.view = view
      return true
    end
    if not result then
      local unavailable_title = build_title({ name = reference.name }, index, #chat_state.references, view)
      local unavailable_lines = { "Tool result unavailable." }
      if chat_state.float and chat_state.float.call_id == reference.call_id then
        update_float(chat_state, reference, view, unavailable_lines, unavailable_title, opts, ui,
          return_to_overview, adapter.can_clear_results)
      end
      vim.notify(string.format("Tool result unavailable: %s (%s)", reference.name or "?", tostring(reference.call_id or "?")), vim.log.levels.WARN)
      return false
    end
    lines = renderers.render(adapter, reference, result, opts, renderer_context)
    title = build_title(result, index, #chat_state.references, view)
  end

  if not update_float(chat_state, reference, view, lines, title, opts, ui, return_to_overview, adapter.can_clear_results) then
    create_float(chat_state, reference, view, lines, title, opts, ui, adapter, reconcile, renderer_context, return_to_overview)
  end

  -- Result view is the initial default; retain the last successful choice across float closure within this chat.
  chat_state.view = view
  return true
end

-- Test seam for the winbar formatter; float lifecycle remains private.
M._build_winbar = build_winbar

return M
