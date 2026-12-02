local MiniTest = require("mini.test")
local renderers = require("codecompanion_toolresults.renderers.acp")

local T = MiniTest.new_set()
local reference = { call_id = "acp-1", provider = "acp", name = "execute" }

T["ACP call renderer"] = MiniTest.new_set()

T["ACP call renderer"]["renders minimal call input with structured input"] = function()
  local lines = renderers.render_call(reference, {
    toolCallId = "acp-1", title = "Run task", kind = "execute", status = "in_progress",
    rawInput = { command = "inspect" }, locations = { { uri = "file:///tmp/a.lua", range = { start = { line = 3 } } } },
  }, {})
  MiniTest.expect.equality(lines[1], "Tool: execute")
  MiniTest.expect.equality(lines[2], "Locations:")
  MiniTest.expect.equality(lines[3], "- file:///tmp/a.lua:3")
  MiniTest.expect.equality(lines[4], "Input:")
  MiniTest.expect.equality(table.concat(lines, "\n"):find('"command": "inspect"', 1, true) ~= nil, true)
  -- Call ID and status stay out of the call view; status is shown in the float winbar and overview.
end

T["ACP call renderer"]["shows kind when it differs from the tool name"] = function()
  local lines = renderers.render_call({ call_id = "acp-2", provider = "acp", name = "Read README" }, {
    toolCallId = "acp-2", title = "Read README", kind = "read", rawInput = { path = "README.md" },
  }, {})
  MiniTest.expect.equality(lines[1], "Tool: Read README")
  MiniTest.expect.equality(lines[2], "Kind: read")
end

T["ACP call renderer"]["shows minimal input with fallback to title when input absent"] = function()
  local lines = renderers.render_call(reference, {
    toolCallId = "acp-1", title = "Edit file", kind = "edit", status = "completed",
    rawInput = { filepath = "a.lua" },
  }, {})
  local rendered = table.concat(lines, "\n")
  -- Tool name comes from reference (execute in this case)
  MiniTest.expect.equality(rendered:find("Tool: execute", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find('"filepath": "a.lua"', 1, true) ~= nil, true)
end

T["ACP call renderer"]["shows title and status fallback when input is absent"] = function()
  local lines = renderers.render_call(reference, {
    toolCallId = "acp-1", title = "Inspect", status = "in_progress", locations = { { uri = "file:///x" } },
  }, {})
  MiniTest.expect.equality(lines[1], "Tool: execute")
  MiniTest.expect.equality(lines[2], "Title: Inspect")
  MiniTest.expect.equality(lines[3], "Status: in_progress")
  -- Input and locations are not shown in call view; metadata appears in result view.
end

T["ACP result renderer"] = MiniTest.new_set()

T["ACP result renderer"]["summarises process output and avoids duplicate output fields"] = function()
  MiniTest.expect.equality(renderers.render(reference, {
    rawOutput = {
      success = true, exit_code = 0, stdout = "raw copy", aggregated_output = "aggregated copy",
      formatted_output = "Useful output", stderr = "warning",
    },
  }, {}), {
    "Success: true", "Exit code: 0", "", "Output:", "Useful output", "", "Standard error:", "warning",
  })
end

T["ACP result renderer"]["keeps structured result fields readable"] = function()
  MiniTest.expect.equality(renderers.render(reference, {
    rawOutput = { count = 2, files = { "one.lua", "two.lua" }, truncated = false },
  }, {}), {
    "Count: 2", "Files (2):", "  - one.lua", "  - two.lua", "Truncated: false",
  })
end

T["ACP result renderer"]["shows edit content diff even when tool reports text output"] = function()
  local lines = renderers.render({ name = "edit", call_id = "edit-1" }, {
    kind = "edit", rawOutput = "Updated file successfully.",
    content = { { type = "diff", path = "a.lua", oldText = vim.NIL, newText = "new" } },
  }, {})
  local rendered = table.concat(lines, "\n")
  MiniTest.expect.equality(rendered:find("Updated file successfully.", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("Changes:", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("--- /dev/null", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("+++ b/a.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("+new", 1, true) ~= nil, true)
end

T["ACP result renderer"]["prefers raw output over duplicate typed text"] = function()
  MiniTest.expect.equality(renderers.render(reference, {
    rawOutput = "complete output", content = { { type = "text", text = "duplicate" } },
  }, {}), { "complete output" })
end

T["ACP result renderer"]["renders wrapped text, resources, diffs, and unknown blocks"] = function()
  MiniTest.expect.equality(renderers.render(reference, { content = {
    { type = "content", content = { type = "text", text = "hello" } },
    { type = "resource", resource = { uri = "file:///a", text = "resource body" } },
    { type = "resource_link", name = "manual", uri = "file:///manual", description = "help" },
    { type = "future" },
  } }, {}), {
    "hello", "", "Resource: file:///a", "resource body", "", "Resource: manual", "URI: file:///manual", "help", "",
    "Unsupported ACP content block: future",
  })
end

T["ACP result renderer"]["renders diff blocks and handles malformed content safely"] = function()
  local lines = renderers.render(reference, {
    content = { { type = "diff", path = "a.lua", oldText = "old\n", newText = "new\n" } },
  }, {})
  MiniTest.expect.equality(lines[1], "````diff")
  MiniTest.expect.equality(table.concat(lines, "\n"):find("-old", 1, true) ~= nil, true)
  MiniTest.expect.equality(renderers.render(reference, { content = { false } }, {}),
    { "Unsupported ACP content block: boolean" })
end

T["ACP call renderer"]["keeps multi-line titles single-line"] = function()
  local lines = renderers.render_call({ call_id = "acp-3", provider = "acp", name = "sed -n '1,2p' a\nsed -n '3p' b" }, {
    toolCallId = "acp-3", title = "sed -n '1,2p' a\nsed -n '3p' b", kind = "execute", rawInput = { command = "x" },
  }, {})
  for _, line in ipairs(lines) do
    MiniTest.expect.equality(line:find("\n", 1, true), nil)
  end
  MiniTest.expect.equality(lines[1], "Tool: execute")
  MiniTest.expect.equality(table.concat(lines, "\n"):find("title", 1, true), nil)
end

T["shared unified patch"] = MiniTest.new_set()

T["shared unified patch"]["joins absolute paths without a double slash"] = function()
  local common = require("codecompanion_toolresults.renderers.common")
  MiniTest.expect.equality(common.diff_path("/tmp/x", "a"), "a/tmp/x")
  MiniTest.expect.equality(common.diff_path("/tmp/x", "b"), "b/tmp/x")
  MiniTest.expect.equality(common.diff_path("rel/x", "a"), "a/rel/x")
end

T["ACP result renderer"]["uses single-slash headers for absolute diff paths"] = function()
  local lines = renderers.render({ name = "edit", call_id = "edit-abs" }, {
    kind = "edit", rawOutput = "ok",
    content = { { type = "diff", path = "/tmp/x.lua", oldText = "a\n", newText = "b\n" } },
  }, {})
  local rendered = table.concat(lines, "\n")
  MiniTest.expect.equality(rendered:find("--- a/tmp/x.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("+++ b/tmp/x.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("a//tmp", 1, true), nil)
end

T["shared unified patch"]["returns no lines for identical text"] = function()
  local common = require("codecompanion_toolresults.renderers.common")
  MiniTest.expect.equality(common.unified_patch("same\n", "same\n", "a/x", "b/x"), {})
end

T["shared unified patch"]["keeps caller-chosen headers and drops the trailing empty entry"] = function()
  local common = require("codecompanion_toolresults.renderers.common")
  local patch = common.unified_patch("old\n", "new\n", "/dev/null", "b//tmp/x")
  MiniTest.expect.equality(patch[1], "--- /dev/null")
  MiniTest.expect.equality(patch[2], "+++ b//tmp/x")
  MiniTest.expect.equality(patch[#patch], "+new")
end

T["ACP result renderer"]["does not duplicate create diffs from content fallback"] = function()
  local lines = renderers.render({ name = "create", call_id = "create-1" }, {
    kind = "create", status = "completed",
    content = { { type = "diff", path = "a.lua", oldText = vim.NIL, newText = "new\n" } },
  }, {})
  local count = 0
  for _, line in ipairs(lines) do
    if line == "--- /dev/null" then count = count + 1 end
  end
  MiniTest.expect.equality(count, 1)
end

T["ACP result renderer"]["finds edit diffs nested in content wrappers when raw output exists"] = function()
  local lines = renderers.render({ name = "edit", call_id = "edit-2" }, {
    kind = "edit", rawOutput = "Updated.",
    content = { { type = "content", content = { type = "diff", path = "b.lua", oldText = "a\n", newText = "b\n" } } },
  }, {})
  local rendered = table.concat(lines, "\n")
  MiniTest.expect.equality(rendered:find("File: b.lua", 1, true) ~= nil, true)
  MiniTest.expect.equality(rendered:find("+b", 1, true) ~= nil, true)
end

T["ACP result renderer"]["uses first non-empty process output field"] = function()
  MiniTest.expect.equality(renderers.render(reference, {
    rawOutput = { formatted_output = "", aggregated_output = "from aggregate" },
  }, {}), { "Output:", "from aggregate" })
end

T["ACP result renderer"]["keeps read header outside the fence and strips line numbers"] = function()
  local lines = renderers.render({ name = "read", call_id = "read-4" }, {
    kind = "read", status = "completed", rawInput = { path = "tests/a.lua" },
    content = { { type = "content", content = { type = "text",
      text = "Read file tests/a.lua, lines 1-2\n1: local x = 1\n2: return x" } } },
  }, {})
  MiniTest.expect.equality(lines, {
    "Read file tests/a.lua, lines 1-2", "````lua", "local x = 1", "return x", "````",
  })
end

T["ACP result renderer"]["leaves read text alone when lines are not numbered"] = function()
  local lines = renderers.render({ name = "read", call_id = "read-5" }, {
    kind = "read", status = "completed", rawInput = { path = "a.txt" },
    content = { { type = "content", content = { type = "text", text = "2024: a year\nplain" } } },
  }, {})
  MiniTest.expect.equality(lines, { "````text", "2024: a year", "plain", "````" })
end

T["ACP result renderer"]["fences read text with a language from the path"] = function()
  local lines = renderers.render({ name = "read", call_id = "read-1" }, {
    kind = "read", status = "completed",
    locations = { { path = "lua/a.lua", line = 1 } },
    content = { { type = "content", content = { type = "text", text = "local x = 1" } } },
  }, {})
  MiniTest.expect.equality(lines, { "````lua", "local x = 1", "````" })
end

T["ACP result renderer"]["uses rawInput path for read language when locations are absent"] = function()
  local lines = renderers.render({ name = "read", call_id = "read-2" }, {
    kind = "read", status = "completed", rawInput = { path = "README.md" },
    content = { { type = "content", content = { type = "text", text = "# Title" } } },
  }, {})
  MiniTest.expect.equality(lines[1], "````markdown")
end

T["ACP result renderer"]["fences read text as plain text when no path is known"] = function()
  local lines = renderers.render({ name = "read", call_id = "read-3" }, {
    kind = "read", status = "completed",
    content = { { type = "content", content = { type = "text", text = "plain" } } },
  }, {})
  MiniTest.expect.equality(lines, { "````text", "plain", "````" })
end

T["ACP result renderer"]["shows content text when execute rawOutput carries only metadata"] = function()
  local lines = renderers.render({ name = "execute", call_id = "exec-1" }, {
    kind = "execute", status = "completed",
    rawOutput = { metadata = { exit = 0, status = "completed", truncated = false } },
    content = { { type = "content", content = { type = "text", text = "hello\nworld" } } },
  }, {})
  MiniTest.expect.equality(lines, {
    "Exit: 0", "Status: completed", "Truncated: false", "", "Output:", "````text", "hello", "world", "````",
  })
end

T["ACP result renderer"]["distinguishes empty terminal results and missing active results"] = function()
  MiniTest.expect.equality(renderers.render(reference, { status = "completed", content = {} }, {}),
    { "Tool call completed with no displayable output." })
  MiniTest.expect.equality(renderers.render(reference, { status = "failed" }, {}),
    { "Tool call failed; no output content was provided." })
  MiniTest.expect.equality(renderers.render(reference, { status = "in_progress" }, {}), { "Tool result unavailable." })
end

return T
