local MiniTest = require("mini.test")

local toolresults = require("codecompanion_toolresults")
local display = require("codecompanion_toolresults.display")
local overview = require("codecompanion_toolresults.overview")

local T = MiniTest.new_set()

local function with_acp_chat(callback, adapter_type)
  local saved = {
    config = package.loaded["codecompanion.config"],
    codecompanion = package.loaded.codecompanion,
    show = display.show,
    open_overview = overview.open,
    close_overview = overview.close,
    notify = vim.notify,
    current_buf = vim.api.nvim_get_current_buf(),
  }
  local bufnr = vim.api.nvim_create_buf(false, true)
  local keymaps = {}
  local chat = {
    adapter = { type = adapter_type or "acp" },
    messages = {},
    tool_calls = { acp = {} },
    tool_call_marks = {},
    callbacks = {},
    add_callback = function(self, name, fn) self.callbacks[name] = fn end,
  }

  package.loaded["codecompanion.config"] = { interactions = { chat = { keymaps = keymaps } } }
  package.loaded.codecompanion = { buf_get_chat = function() return chat end }
  vim.notify = function() end
  vim.api.nvim_set_current_buf(bufnr)

  local ok, err = pcall(callback, {
    bufnr = bufnr,
    chat = chat,
    keymaps = keymaps,
    add_tool_call = function(call, line)
      chat.tool_calls.acp[call.toolCallId] = call
      local row = line - 1
      local namespace = vim.api.nvim_create_namespace("CodeCompanion-tool_calls")
      local mark = vim.api.nvim_buf_set_extmark(bufnr, namespace, row, 0, { right_gravity = false })
      chat.tool_call_marks[mark] = call.toolCallId
      vim.api.nvim_buf_set_lines(bufnr, row, row, false, { "**" .. call.kind .. "** " .. (call.title or "") })
    end,
  })

  display.show = saved.show
  overview.open = saved.open_overview
  overview.close = saved.close_overview
  vim.notify = saved.notify
  package.loaded["codecompanion.config"] = saved.config
  package.loaded.codecompanion = saved.codecompanion
  pcall(vim.api.nvim_set_current_buf, saved.current_buf)
  pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
  if not ok then error(err, 0) end
end

local function attach(context)
  toolresults.setup()
  vim.api.nvim_exec_autocmds("User", {
    pattern = "CodeCompanionChatCreated",
    data = { bufnr = context.bufnr },
  })
end

T["ACP shared UI integration"] = MiniTest.new_set()

T["ACP shared UI integration"]["gT resolves an ACP call under the cursor"] = function()
  with_acp_chat(function(context)
    local shown
    display.show = function(_, reference) shown = reference end
    context.add_tool_call({
      toolCallId = "read_call", kind = "read", title = "README.md", status = "in_progress",
    }, 1)
    attach(context)

    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    context.keymaps.display_toolresults.callback()
    MiniTest.expect.equality(shown and shown.call_id, "read_call")
    context.chat.callbacks.on_closed()
  end)
end

T["ACP shared UI integration"]["follows a chat that switches from HTTP to ACP"] = function()
  with_acp_chat(function(context)
    local shown
    display.show = function(_, reference) shown = reference end
    context.add_tool_call({
      toolCallId = "switched_call", kind = "read", title = "README.md", status = "completed",
    }, 1)
    attach(context)
    MiniTest.expect.equality(toolresults.state()[context.bufnr].provider.id, "http")

    context.chat.adapter = { type = "acp" }
    vim.api.nvim_exec_autocmds("User", {
      pattern = "CodeCompanionChatAdapter",
      data = { bufnr = context.bufnr, adapter = context.chat.adapter },
    })

    local state = toolresults.state()[context.bufnr]
    MiniTest.expect.equality(state.provider.id, "acp")
    MiniTest.expect.equality(#state.references, 1)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    context.keymaps.display_toolresults.callback()
    MiniTest.expect.equality(shown and shown.call_id, "switched_call")
    context.chat.callbacks.on_closed()
  end, "http")
end

T["ACP shared UI integration"]["recovers provider selection from the live chat on gO"] = function()
  with_acp_chat(function(context)
    local rows
    overview.open = function(args)
      rows = args.items
      return { context = args, closed = false, bufnr = -1, winnr = -1 }
    end
    context.add_tool_call({
      toolCallId = "recovered_call", kind = "read", title = "README.md", status = "completed",
    }, 1)
    attach(context)
    MiniTest.expect.equality(toolresults.state()[context.bufnr].provider.id, "http")

    -- Simulate a missed ChatAdapter notification: the chat is now ACP, but extension state is still HTTP.
    context.chat.adapter = { type = "acp" }
    context.keymaps.display_overview.callback()
    MiniTest.expect.equality(toolresults.state()[context.bufnr].provider.id, "acp")
    MiniTest.expect.equality(#rows, 1)
    MiniTest.expect.equality(rows[1].call_id, "recovered_call")
    context.chat.callbacks.on_closed()
  end, "http")
end

T["ACP shared UI integration"]["gO lists active ACP calls"] = function()
  with_acp_chat(function(context)
    local rows
    overview.open = function(args)
      rows = args.items
      return { context = args, closed = false, bufnr = -1, winnr = -1 }
    end
    context.add_tool_call({
      toolCallId = "read_call", kind = "read", title = "README.md", status = "in_progress",
      rawInput = { path = "README.md" },
    }, 1)
    attach(context)

    context.keymaps.display_overview.callback()
    MiniTest.expect.equality(#rows, 1)
    MiniTest.expect.equality(rows[1].call_id, "read_call")
    MiniTest.expect.equality(rows[1].outcome, "active")
    context.chat.callbacks.on_closed()
  end)
end

T["ACP shared UI integration"]["buffer edits reconcile new calls for gT"] = function()
  with_acp_chat(function(context)
    local shown
    display.show = function(_, reference) shown = reference end
    context.add_tool_call({
      toolCallId = "first", kind = "read", title = "README.md", status = "completed",
    }, 1)
    attach(context)

    context.add_tool_call({
      toolCallId = "later", kind = "edit", title = "init.lua", status = "completed",
    }, 2)
    MiniTest.expect.equality(vim.wait(1000, function()
      local state = toolresults.state()[context.bufnr]
      return state and state.tools.later ~= nil
    end), true)

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    context.keymaps.display_toolresults.callback()
    MiniTest.expect.equality(shown and shown.call_id, "later")
    context.chat.callbacks.on_closed()
  end)
end

T["ACP shared UI integration"]["next and previous navigation use reconciled ACP references"] = function()
  with_acp_chat(function(context)
    context.add_tool_call({
      toolCallId = "first", kind = "read", title = "README.md", status = "completed",
    }, 1)
    attach(context)

    context.add_tool_call({
      toolCallId = "later", kind = "edit", title = "init.lua", status = "completed",
    }, 2)
    MiniTest.expect.equality(vim.wait(1000, function()
      local state = toolresults.state()[context.bufnr]
      return state and state.tools.later ~= nil
    end), true)

    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    context.keymaps.next_toolresult.callback()
    MiniTest.expect.equality(vim.api.nvim_win_get_cursor(0)[1], 2)

    context.keymaps.previous_toolresult.callback()
    MiniTest.expect.equality(vim.api.nvim_win_get_cursor(0)[1], 1)
    context.chat.callbacks.on_closed()
  end)
end

return T
