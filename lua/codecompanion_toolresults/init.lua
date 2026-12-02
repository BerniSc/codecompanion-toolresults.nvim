local M = {}

local providers = require("codecompanion_toolresults.adapters.providers")
local diagnostics = require("codecompanion_toolresults.diagnostics")
local ui = require("codecompanion_toolresults.adapters.ui")

local position = require("codecompanion_toolresults.position")
local display = require("codecompanion_toolresults.display")
local redaction = require("codecompanion_toolresults.redaction")
local hover = require("codecompanion_toolresults.hover")
local overview = require("codecompanion_toolresults.overview")
local overview_model = require("codecompanion_toolresults.overview_model")
local renderers = require("codecompanion_toolresults.renderers")
local transient_preview = require("codecompanion_toolresults.transient_preview")
local acp_observer = require("codecompanion_toolresults.acp_observer")

---@type table<integer, CodeCompanionToolresults.ChatState>
local state_by_bufnr = {}
local configured = false

local valid_cursor_modes = {
  exact = true,
  nearest = true,
  above = true,
  below = true,
}

local function validate_hover_options(hoverOpts)
  assert(type(hoverOpts.enabled) == "boolean", "hover.enabled must be a boolean")

  for _, name in ipairs({ "delay", "max_lines", "max_width" }) do
    local value = hoverOpts[name]
    local minimum = name == "delay" and 0 or 1
    assert(type(value) == "number" and value >= minimum and value % 1 == 0,
           string.format("hover.%s must be an integer >= %d", name, minimum))
  end
end

local defaults = {
  debug = false,
  debug_buffer = false,
  keymaps = {
    chat = {
      show = "gT",
      next = "gtn",
      previous = "gtp",
      overview = "gO",
    },
    float = {
      next = "<Tab>",
      previous = "<S-Tab>",
      toggle_view = "K",
      clear_result = "r",
      close = "q",
      escape = "<Esc>",
      return_to_chat = "gT",
    },
    overview = {
      inspect = "<CR>",
      preview = "K",
      group = "<M-g>",
      return_to_chat = "gT",
      close = "q",
      escape = "<Esc>",
    },
  },
  float = {
    show_keymaps = true,
  },
  -- group_picker: optional function(choices, on_choice) replacing the default vim.ui.select grouping picker. nil keeps vim.ui.select.
  -- filetype: buffer filetype for the overview. The default is plain text because summaries are raw commands or
  -- paths; "codecompanion" enables Markdown rendering, which styles characters such as `*`, `~`, and `_`.
  overview = {
    group_picker = nil,
    filetype = "codecompanion-toolresults-overview",
  },
  cursor = {
    mode = "exact",
  },
  hover = {
    enabled = false,
    delay = 500,
    max_lines = 12,
    max_width = 80,
  },
  run_command_language = "bash", -- Display command snippets as bash; change label or set false to keep raw output.
}

--- --------------------
--- Logging
--- --------------------

---Notify a debug message when debugging is enabled or severity is high enough.
---@param message string Message to prefix and display.
---@param level? integer Neovim log level. Defaults to Info.
local function notify(message, level)
  level = level or vim.log.levels.INFO

  local important = level == vim.log.levels.ERROR or level == vim.log.levels.WARN
  -- exit early in case we dont want to log
  if not configured or (not M._opts.debug and not important) then
    return
  end

  vim.notify("codecompanion-toolresults: " .. message, level)
end

---Shorten a value for readable debug output.
---@param value any Value to convert and shorten.
---@param limit? integer Maximum output length. Defaults to 48.
---@return string
local function short(value, limit)
  if value == nil then
    return "?"
  end

  value = tostring(value)
  limit = limit or 48

  if #value <= limit then
    return value
  end

  -- keep first and last "half", replace chars in middle with "..."
  local prefix_length = math.floor((limit - 3) / 2)
  local suffix_length = limit - prefix_length - 3
  return value:sub(1, prefix_length) .. "..." .. value:sub(-suffix_length)
end

--- --------------------
--- /Logging
--- --------------------

--- --------------------
--- utils
--- --------------------

---Refresh rendered line positions for all current tool references.
---Should ensure that even if a user manually alters the chat by - for example - adding
---a new line before an existing toolout put can correctly be referenced.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@return nil
local function refresh_positions(chat_state)
  local lines_by_call_id, position_diagnostics = chat_state.provider.find_lines(
    chat_state.chat, chat_state.bufnr, chat_state.references)

  for call_id, reference in pairs(chat_state.tools) do
    reference.line = lines_by_call_id[call_id]
  end

  -- do not proceed in case of error
  if position_diagnostics.invalid_buffer then
    return
  end

  if #position_diagnostics.unresolved > 0 or position_diagnostics.ambiguous > 0 then
    notify(string.format("tool positions unresolved: %d missing, %d ambiguous; refusing unsafe lookup",
      #position_diagnostics.unresolved, position_diagnostics.ambiguous), vim.log.levels.WARN)
  end
end

---Reconcile current CodeCompanion messages into lightweight tool references.
---
---This reads the current message stack, but does not copy tool output into extension state.
---It can run after partial tool completion or a checkpoint.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@return nil
local function reconcile_messages(chat_state)
  local references = chat_state.provider.list_references(chat_state.chat)
  local tools_by_call_id = {}

  for _, reference in ipairs(references) do
    if reference.call_id then
      tools_by_call_id[reference.call_id] = reference
    end
  end

  chat_state.references = references
  chat_state.tools = tools_by_call_id
  refresh_positions(chat_state)
end

---Re-check the chat's adapter and switch provider-specific state if it changed.
---Used by the adapter-change event and before selection actions as a fallback if that event was missed.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
local function refresh_for_selection(chat_state)
  -- The selected provider is stable between adapter changes. This check does not refresh tool records itself.
  if chat_state.refresh_provider then
    chat_state.refresh_provider()
  end
  if chat_state.provider.id == "acp" then
    -- ACP calls live outside chat.messages, so callbacks that reconcile HTTP results cannot discover new ACP calls.
    reconcile_messages(chat_state)
  else
    -- HTTP references are maintained by callbacks; only their rendered positions may have changed.
    refresh_positions(chat_state)
  end
end

--- --------------------
--- /utils
--- --------------------

--- --------------------
--- Debugging
--- --------------------

---Format tool references for compact debug output.
---@param references table[] Tool references.
---@return string
local function serialize_references(references)
  local description = {}

  for _, reference in ipairs(references) do
    description[#description + 1] = string.format("%s:%s (message=%s, index=%s, line=%s)",
        reference.name or "?",
        short(reference.call_id),

        short(reference.message_id),
        short(reference.message_index),
        short(reference.line))
  end

  return table.concat(description, ", ")
end

---Format all lines in a buffer for compact debug output.
---@param bufnr integer Buffer to inspect.
---@return string
local function serialize_buffer(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return "buffer invalid"
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local description = {}

  for line_number, line in ipairs(lines) do
    description[#description + 1] = string.format("%d:%s", line_number, short(line, 80))
  end

  return table.concat(description, " | ")
end

---Log the rendered chat buffer after CodeCompanion updates it. Conditionbound on Buffer-
---Debbuging as well as regular debugging.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@return nil
local function dump_buffer(chat_state)
  if not M._opts.debug_buffer then
    return
  end

  if state_by_bufnr[chat_state.bufnr] ~= chat_state then
    return
  end

  -- ensure state is up to date before dumping it
  refresh_positions(chat_state)
  notify(string.format("buffer: bufnr=%d %s", chat_state.bufnr, serialize_buffer(chat_state.bufnr)))
  notify(string.format("positions: bufnr=%d [%s]", chat_state.bufnr, serialize_references(chat_state.references)))
end

--- --------------------
--- /Debugging
--- --------------------

---Write focused runtime state for diagnosing issues without restarting Neovim.
---@param opts? table Dump options.
---@return string? directory Created dump directory, or nil on failure.
---@return string? error Error message on failure.
function M.dump(opts)
  return diagnostics.dump(state_by_bufnr, opts)
end

--- --------------------
--- Display
--- --------------------

---Move the cursor to the next or previous rendered tool reference.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param direction integer 1 for next, -1 for previous.
---@return nil
local function navigate_tool_reference(chat_state, direction)
  refresh_for_selection(chat_state)

  -- TODO Consider wrapping at either end and centering the cursor on the destination.
  -- 1-based line coordinate of cursor in current window
  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local scroll_target

  -- Choose the closest line in the requested direction. Provider order is not reliable for ACP because calls are stored in a map.
  for _, reference in ipairs(chat_state.references) do
    if reference.line and direction > 0 and reference.line > cursor_line
      and (not scroll_target or reference.line < scroll_target.line)
    then
      scroll_target = reference
    elseif reference.line and direction < 0 and reference.line < cursor_line
      and (not scroll_target or reference.line > scroll_target.line)
    then
      scroll_target = reference
    end
  end

  if not scroll_target or not scroll_target.line then
    vim.notify(direction > 0 and "No next tool result" or "No previous tool result", vim.log.levels.INFO)
    return
  end

  vim.api.nvim_win_set_cursor(0, { scroll_target.line, 0 })
end

-- Forward declaration, later assigned in the Overview section. Renderer dependencies need
-- it to return from a result float.
local open_overview

---Create renderer dependencies for result display and clear actions.
---Bind current tool-call lookup to the originating chat, not Neovim's focused buffer.
---@param chat_state CodeCompanionToolresults.ChatState Originating chat state for this render.
---@return CodeCompanionToolresults.RendererContext
local function make_renderer_context(chat_state)
  return {
    remove_run_command_prefix = chat_state.provider.remove_run_command_prefix,
    normalize_result = chat_state.provider.normalize_result,
    find_tool_call = function(call_id)
      return chat_state.provider.find_call(chat_state.chat, call_id)
    end,
    open_overview = function(current_state)
      open_overview(current_state)
    end,
    clear_result = function(current_state, call_id, on_done)
      reconcile_messages(current_state)
      if current_state.provider.prepare_tool_result_clear then
        redaction.start(current_state, call_id, current_state.provider, nil, on_done)
      end
    end,
  }
end

---Refresh an open result float from CodeCompanion's current messages.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
local function refresh_managed_float(chat_state)
  local float = chat_state.float
  if not float then
    return
  end

  local index
  for i, reference in ipairs(chat_state.references) do
    if reference.call_id == float.call_id then
      index = i
      break
    end
  end
  if not index then
    return
  end

  display.show(chat_state, chat_state.references[index], index, M._opts, chat_state.provider, ui, reconcile_messages,
               make_renderer_context(chat_state), float.view, float.return_to_overview)
end

---Display a tool result selected by cursor position or call ID.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param hovered_call_id string? Stable tool identity supplied by an asynchronous hover callback.
---@return nil
local function display_tool_reference(chat_state, hovered_call_id)
  -- it is possible that the chat has changed since last "scan". For example a newline could have been added
  -- or a line deleted which moves the toolresults. We therefore should refresh the chatstate on tryin to
  -- display at a certain line to ensure there is in fact a toolcall there.
  -- ACP calls live outside chat.messages and have no per-tool callback. Re-read the provider on every explicit gT
  -- action so calls created after attachment can be found even if no checkpoint or buffer event was observed.
  -- For HTTP, preserve the existing callback-maintained references and only refresh their current positions.
  refresh_for_selection(chat_state)

  -- TODO Think about maybe sorting/persisting state. Maybe bad for refreshes, but sorting and persisting could improve
  -- O(n) lookup time on average. We are most likely to lookup tools that are close the the end of the chat and order is
  -- unlikely to change anyhow
  local mode = M._opts.cursor.mode
  local reference, index
  if hovered_call_id then
    -- When we have an active hovered_call_id we want to open its float, no matter the cursor.
    for reference_index, candidate in ipairs(chat_state.references) do
      if candidate.call_id == hovered_call_id then
        reference, index = candidate, reference_index
        break
      end
    end
  else
    -- Keypresses use the current cursor position.
    -- Hover callbacks use call ID because the cursor may move before they run.
    -- 1-based line coordinate of cursor in current window.
    local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
    reference, index = position.find_reference_at_cursor(chat_state.references, cursor_line, mode)
  end
  if not reference then
    -- Keep feedback mode-specific: exact mode should not imply that moving closer is sufficient.
    local messages = {
      exact = "No tool result on current line. Move to a tool label or use next/previous navigation.",
      nearest = "No tool results available to select.",
      above = "No tool result above the cursor.",
      below = "No tool result below the cursor.",
    }
    -- Always display directly; do not route this through debug logging.
    vim.notify(messages[mode], vim.log.levels.INFO)
    return
  end

  assert(index, "toolreference lookup returned no index")
  -- Resolve and render the current result through the display module.
  display.show(chat_state, reference, index, M._opts, chat_state.provider, ui, reconcile_messages, make_renderer_context(chat_state))
end

---Show the hovered tool result in a transient preview without focusing it.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param mouse CodeCompanionToolresults.MousePosition Mouse position from getmousepos().
local function preview_tool_reference(chat_state, mouse)
  refresh_for_selection(chat_state)
  -- mouse.line is a 1-based buffer line number.
  local reference = position.find_reference_at_cursor(chat_state.references, mouse.line, "exact")
  if not reference then
    chat_state.hovered_call_id = nil
    hover.close(chat_state)
    return
  end

  local result = chat_state.provider.find_result(chat_state.chat, reference.call_id)
  if not result then
    chat_state.hovered_call_id = nil
    hover.close(chat_state)
    return
  end

  local lines = renderers.render(chat_state.provider, reference, result, M._opts, make_renderer_context(chat_state))
  local keybind = M._opts.keymaps.chat.show
  chat_state.hovered_call_id = reference.call_id
  hover.show(chat_state, lines, mouse, M._opts.hover, reference.name, keybind, function()
    hover.open_full_result(chat_state, reference.call_id, function(call_id)
      display_tool_reference(chat_state, call_id)
    end)
  end)
end

--- --------------------
--- /Display
--- --------------------

--- --------------------
--- Overview
--- --------------------

---Close the chat's overview preview, if one is open.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
local function close_overview_preview(chat_state)
  transient_preview.close(chat_state.overview_preview)
  chat_state.overview_preview = nil
end

---Close the chat's overview and its preview. Safe when no overview is open.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
local function close_overview(chat_state)
  close_overview_preview(chat_state)
  overview.close(chat_state.overview)
  chat_state.overview = nil
end

---Open the managed result float for a call. Closing that float reopens the overview.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param call_id string Stable tool call identifier.
local function inspect_call(chat_state, call_id)
  refresh_for_selection(chat_state)
  local reference, index
  for reference_index, candidate in ipairs(chat_state.references) do
    if candidate.call_id == call_id then
      reference, index = candidate, reference_index
      break
    end
  end
  if not reference then
    vim.notify("Tool result unavailable: no result for this call in the current chat.", vim.log.levels.WARN)
    return
  end

  display.show(chat_state, reference, index, M._opts, chat_state.provider, ui, reconcile_messages,
               make_renderer_context(chat_state), nil, true)
end

---Show a transient preview of a call's result beside the overview row.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
---@param call_id string Stable tool call identifier.
---@param anchor CodeCompanionToolresults.Anchor Anchor in editor-grid coordinates.
local function preview_call(chat_state, call_id, anchor)
  close_overview_preview(chat_state)
  reconcile_messages(chat_state)

  local reference = chat_state.tools[call_id]
  local result = chat_state.provider.find_result(chat_state.chat, call_id)
  if not reference or not result then
    vim.notify("Tool result unavailable: no result for this call in the current chat.", vim.log.levels.WARN)
    return
  end

  local lines = renderers.render(chat_state.provider, reference, result, M._opts, make_renderer_context(chat_state))
  chat_state.overview_preview = transient_preview.open(lines, anchor, {
    max_lines = M._opts.hover.max_lines,
    max_width = M._opts.hover.max_width,
    title = reference.name,
    keybind = M._opts.keymaps.overview.inspect,
    on_view_more = function()
      close_overview(chat_state)
      inspect_call(chat_state, call_id)
    end,
    focusable = true,
    zindex = 60,
  })
end

---Open the tool overview for a chat. Items come from current messages on every open.
---@param chat_state CodeCompanionToolresults.ChatState Per-chat extension state.
open_overview = function(chat_state)
  close_overview(chat_state)
  refresh_for_selection(chat_state)
  -- Re-read provider-owned live state; callbacks are refresh signals, not the source of truth.
  reconcile_messages(chat_state)
  chat_state.overview_state = chat_state.overview_state or {}

  chat_state.overview = overview.open({
    items = chat_state.provider.overview_items(chat_state.chat, overview_model.summary),
    state = chat_state.overview_state,
    ui = ui,
    keymaps = M._opts.keymaps.overview,
    filetype = M._opts.overview.filetype,
    group_picker = M._opts.overview.group_picker,
    callbacks = {
      inspect = function(call_id)
        close_overview(chat_state)
        inspect_call(chat_state, call_id)
      end,
      preview = function(call_id, anchor)
        preview_call(chat_state, call_id, anchor)
      end,
      close_preview = function()
        close_overview_preview(chat_state)
      end,
      return_to_chat = function(call_id)
        close_overview(chat_state)
        display.return_to_chat(chat_state, call_id, reconcile_messages, function() end)
      end,
    },
  })
end

--- --------------------
--- /Overview
--- --------------------

--- --------------------
--- Callbacks
--- --------------------

---Attach lifecycle callbacks and state tracking to a CodeCompanion chat.
---@param chat table CodeCompanion chat instance.
---@param bufnr integer Chat buffer number.
---@return nil
local function attach_to_chat(chat, bufnr)
  if not chat or state_by_bufnr[bufnr] then
    return
  end

  local provider, provider_error = providers.for_chat(chat)
  if not provider then
    notify(provider_error .. "; tool result tracking skipped", vim.log.levels.WARN)
    return
  end

  ---@type CodeCompanionToolresults.ChatState
  local chat_state = {
    bufnr = bufnr,
    chat = chat,
    provider = provider,
    refresh_provider = nil,
    references = {},
    tools = {},
    float = nil,
    hover_preview = nil,
    hover_timer = nil,
    hover_mouse = nil,
    hovered_call_id = nil,
    overview = nil,
    overview_preview = nil,
    overview_state = {},
  }

  state_by_bufnr[bufnr] = chat_state

  local cleanup_hover
  if M._opts.hover.enabled then
    -- Attach hover handlers now; retain the returned teardown callback for chat closure.
    cleanup_hover = hover.attach(chat_state, bufnr, M._opts.hover, function(mouse)
      preview_tool_reference(chat_state, mouse)
    end)
  end

  local cleanup_acp_buffer_observer
  local adapter_augroup
  -- ACP records are updated outside chat.messages and have no per-call callback here.
  -- Use buffer edits only as a signal to re-read the selected provider's live state.
  local function observe_acp_buffer()
    if cleanup_acp_buffer_observer then
      cleanup_acp_buffer_observer()
      cleanup_acp_buffer_observer = nil
    end
    if chat_state.provider.id ~= "acp" then
      return
    end

    cleanup_acp_buffer_observer = acp_observer.attach(bufnr, function()
      if state_by_bufnr[bufnr] ~= chat_state then
        return
      end
      -- ACP updates its authoritative store before writing/updating the marked summary line.
      reconcile_messages(chat_state)
      refresh_managed_float(chat_state)
      dump_buffer(chat_state)
    end)
    if not cleanup_acp_buffer_observer then
      notify("could not observe ACP chat buffer changes", vim.log.levels.WARN)
    end
  end
  observe_acp_buffer()
  -- Reconcile immediately. Chats may be restored or attached after messages exist.
  reconcile_messages(chat_state)

  local function refresh_provider_if_changed()
    -- Resolve the adapter from the live chat; the adapter-change event may also be missed before attachment.
    local current_provider, error_message = providers.for_chat(chat_state.chat)
    if not current_provider then
      notify(error_message .. "; tool result tracking skipped", vim.log.levels.WARN)
      return
    end
    if current_provider.id == chat_state.provider.id then
      return
    end

    -- A chat can change adapters before it has tool state. Do not carry references or UI
    -- from the previous provider across that boundary, even if call IDs happen to match.
    if cleanup_acp_buffer_observer then
      cleanup_acp_buffer_observer()
      cleanup_acp_buffer_observer = nil
    end
    close_overview(chat_state)
    if chat_state.float then
      ui.close_float(chat_state.float.bufnr, chat_state.float.winnr)
      chat_state.float = nil
    end
    hover.close(chat_state)
    chat_state.hovered_call_id = nil
    chat_state.provider = current_provider
    chat_state.references = {}
    chat_state.tools = {}
    reconcile_messages(chat_state)
    observe_acp_buffer()
  end
  chat_state.refresh_provider = refresh_provider_if_changed

  -- Observe tool output so scheduled reconciliation can see its result after insertion.
  chat:add_callback("on_tool_output", function()

    -- on_tool_output runs before CodeCompanion inserts the result of the call. Schedule reconciliation 
    -- so partial results become visible before the full batch finishes and triggers on_checkpoint.
    -- This allows inspecting for example the first toolcall of three.
    --
    -- This however is not an exact post-insert event boundary. If CodeCompanion would complete several tools in one
    -- synchronous turn, scheduled callbacks may observe several new results together. Exact per-tool post-insert
    -- observation would require a public CodeCompanion callback that exposes the completed call ID or message.
    vim.schedule(function()
      if state_by_bufnr[bufnr] ~= chat_state then
        return
      end

      reconcile_messages(chat_state)
      refresh_managed_float(chat_state)
      dump_buffer(chat_state)
    end)
  end)

  -- Reconcile tool references with CodeCompanion's current message stack.
  -- on_checkpoint is public API and hooks on save points in message cycle, for example after batch of tools is
  -- finished (thats the important one for us) and before and after msgs with/without tools are sent.
  -- This ensures we always have a clean representation of the current buffer at one of those checkpoints.
  chat:add_callback("on_checkpoint", function(_, data)
    vim.schedule(function()
      if state_by_bufnr[bufnr] ~= chat_state then
        return
      end
      -- CodeCompanion runs context management after checkpoint callbacks return.
      -- Reconciliation reads the provider's live source state on every pass.
      reconcile_messages(chat_state)
      refresh_managed_float(chat_state)
      dump_buffer(chat_state)
    end)

    notify(string.format("checkpoint: bufnr=%d messages=%d estimated_tokens=%s tools=%d [%s]", bufnr, #(data.messages or {}), data.estimated_tokens or "?",
      #chat_state.references, serialize_references(chat_state.references)))
  end)

  -- Discard per-chat state when CodeCompanion permanently closes the chat.
  -- The callback closes over this chat's state object. This is intentional: the registry entry could
  -- be replaced or removed before the callback runs.
  chat:add_callback("on_closed", function()
    if adapter_augroup then
      pcall(vim.api.nvim_del_augroup_by_id, adapter_augroup)
      adapter_augroup = nil
    end
    if cleanup_acp_buffer_observer then
      cleanup_acp_buffer_observer()
      cleanup_acp_buffer_observer = nil
    end
    if cleanup_hover then
      cleanup_hover()
    end
    close_overview(chat_state)
    if chat_state.float then
      ui.close_float(chat_state.float.bufnr, chat_state.float.winnr)
      chat_state.float = nil
    end
    state_by_bufnr[bufnr] = nil
    notify(string.format("chat closed: bufnr=%d", bufnr))
  end)

  -- CodeCompanion may change a chat's adapter after creation; keep provider selection aligned with it.
  adapter_augroup = vim.api.nvim_create_augroup("CodeCompanionToolresultsAdapter:" .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd("User", {
    pattern = "CodeCompanionChatAdapter",
    group = adapter_augroup,
    callback = function(event)
      if event.data and event.data.bufnr == bufnr and state_by_bufnr[bufnr] == chat_state then
        refresh_provider_if_changed()
      end
    end,
    desc = "Update toolresults provider when CodeCompanion changes chat adapter",
  })

  notify(string.format("chat attached: bufnr=%d", bufnr))
end

---Resolve and attach to a newly created CodeCompanion chat.
---@param event table User autocmd event data.
---@return nil
local function on_chat_created(event)
  local bufnr = event.data and event.data.bufnr
  if not bufnr then
    notify("chat creation event has no buffer number", vim.log.levels.WARN)
    return
  end

  local ok, codecompanion = pcall(require, "codecompanion")
  if not ok then
    notify("could not load CodeCompanion", vim.log.levels.ERROR)
    return
  end

  ---already ensured cc is loaded correctly and "buf_get_chat" is documented public api
  ---@diagnostic disable-next-line: undefined-field
  local chat = codecompanion.buf_get_chat(bufnr)
  if not chat then
    notify(string.format("could not resolve chat for bufnr=%d", bufnr), vim.log.levels.WARN)
    return
  end

  attach_to_chat(chat, bufnr)
end

--- --------------------
--- /Callbacks
--- --------------------

---
---

---Configure the extension and register its CodeCompanion integrations.
---@param opts? table Extension options.
---@return nil
function M.setup(opts)
  -- merge with default options
  M._opts = vim.tbl_deep_extend("force", defaults, opts or {})
  assert(valid_cursor_modes[M._opts.cursor.mode], 'cursor.mode must be one of "exact", "nearest", "above", or "below"')
  validate_hover_options(M._opts.hover)
  assert(M._opts.overview.group_picker == nil or type(M._opts.overview.group_picker) == "function",
    "overview.group_picker must be a function when set")
  assert(type(M._opts.overview.filetype) == "string" and M._opts.overview.filetype ~= "",
    "overview.filetype must be a non-empty string")
  configured = true

  -- base keymaps
  local chat_keymaps = require("codecompanion.config").interactions.chat.keymaps

  -- if the main keymap is set merge it and set it up
  if M._opts.keymaps.chat.show then
    chat_keymaps.display_toolresults = {
      modes = { n = M._opts.keymaps.chat.show },
      description = "Display tool result under cursor",

      -- Resolve and display the tool result at the current cursor line.
      callback = function()
        local current_state = state_by_bufnr[vim.api.nvim_get_current_buf()]

        if current_state then
          -- Selects the hovered result or falls back to the cursor; handles a missing result gracefully.
          display_tool_reference(current_state, current_state.hovered_call_id)
          -- Close any preview; hover.close is safe when no preview is open.
          hover.close(current_state)
          current_state.hovered_call_id = nil
        else
          vim.notify("No tracked CodeCompanion chat", vim.log.levels.INFO)
        end
      end,
    }
  end

  if M._opts.keymaps.chat.overview then
    chat_keymaps.display_overview = {
      modes = { n = M._opts.keymaps.chat.overview },
      description = "Open tool overview",
      callback = function()
        local current_state = state_by_bufnr[vim.api.nvim_get_current_buf()]
        if current_state then
          open_overview(current_state)
        else
          vim.notify("No tracked CodeCompanion chat", vim.log.levels.INFO)
        end
      end,
    }
  end

  local navigation_keymaps = {
    next_toolresult = {
      keymap = M._opts.keymaps.chat.next,
      direction = 1,
      description = "Go to next tool result",
    },
    previous_toolresult = {
      keymap = M._opts.keymaps.chat.previous,
      direction = -1,
      description = "Go to previous tool result",
    },
  }

  -- setup every navigation keymap that is set
  for name, navigation in pairs(navigation_keymaps) do
    if navigation.keymap then
      chat_keymaps[name] = {
        modes = { n = navigation.keymap },
        description = navigation.description,
        callback = function()
          local current_state = state_by_bufnr[vim.api.nvim_get_current_buf()]

          if current_state then
            navigate_tool_reference(current_state, navigation.direction)
          else
            vim.notify("No tracked CodeCompanion chat", vim.log.levels.INFO)
          end
        end,
      }
    end
  end

  -- Attach monitoring to new chat instances
  local group = vim.api.nvim_create_augroup("CodeCompanionToolresults", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    pattern = "CodeCompanionChatCreated", callback = on_chat_created,
    desc = "Observe CodeCompanion chats for tool result references", group = group })
end

---Return current per-chat extension state.
---@return table<integer, table>
function M.state()
  return state_by_bufnr
end

return M
