local M = {}

local common = require("codecompanion_toolresults.renderers.common")

local split_lines = common.split_lines
local format_codeblock = common.format_codeblock
local format_value = common.format_value
local one_line = common.one_line

---Append a fenced code block to "lines", splitting it into separate buffer lines.
---Does not append TO a fence, but does append a fenced content TO LINES.
local function append_fenced(lines, content, language)
  vim.list_extend(lines, split_lines(format_codeblock(content, language)))
end

---Keys of a table sorted by their string form, so structured output is stable between renders.
local function sorted_keys(value)
  local keys = vim.tbl_keys(value)
  table.sort(keys, function(left, right)
    return tostring(left) < tostring(right)
  end)
  return keys
end

---First string argument that is not empty, or nil.
---Used instead of "a or b" because Lua treats "" as truthy, so an empty field would hide later fallbacks.
---@return string|nil
local function first_non_empty(...)
  for index = 1, select("#", ...) do
    local value = select(index, ...)
    if type(value) == "string" and value ~= "" then
      return value
    end
  end
  return nil
end

---Collect diff blocks from content, unwrapping "content" wrappers at any depth.
---Edit and create results need diffs even when "rawOutput" takes over the main text.
---@param content any ACP content array.
---@return table[] diffs
local function collect_diffs(content)
  local diffs = {}
  local function visit(blocks)
    for _, block in ipairs(type(blocks) == "table" and blocks or {}) do
      if type(block) == "table" then
        if block.type == "diff" then
          diffs[#diffs + 1] = block
        elseif block.type == "content" and type(block.content) == "table" then
          -- Wrapper block: the real block sits in "content", so visit it as a one-item list.
          visit({ block.content })
        end
      end
    end
  end
  visit(content)
  return diffs
end

---Format one ACP location as "path" or "path:line".
---Locations come as "line", or as "range.start.line" (possibly with "range" itself being the start).
local function render_location(location)
  if type(location) ~= "table" then
    return one_line(location)
  end
  -- Fall back through several field names, since providers name the path differently.
  local path = location.path or location.uri or location.name or "unknown location"
  local line = location.line
  local range = location.range
  if type(range) == "table" then
    -- "range.start" is the usual shape; some providers put "line" directly on "range".
    local start = range.start or range
    if type(start) == "table" then
      line = line or start.line
    end
  end
  return one_line(line and string.format("%s:%s", tostring(path), tostring(line)) or tostring(path))
end

---Render a "Locations:" section, or nothing when there are no locations.
local function render_locations(locations)
  if type(locations) ~= "table" or #locations == 0 then
    return {}
  end
  local lines = { "Locations:" }
  for _, location in ipairs(locations) do
    lines[#lines + 1] = "- " .. render_location(location)
  end
  return lines
end

---Render an ACP diff block as a fenced unified patch.
---Missing old or new text means the file is created or deleted, so that side's header is "/dev/null".
local function render_diff(block)
  local path = tostring(block.path or "file")
  local old_text = type(block.oldText) == "string" and block.oldText or ""
  local new_text = type(block.newText) == "string" and block.newText or ""
  local old_path = old_text == "" and "/dev/null" or common.diff_path(path, "a")
  local new_path = new_text == "" and "/dev/null" or common.diff_path(path, "b")

  local patch = common.unified_patch(old_text, new_text, old_path, new_path)
  if #patch == 0 then
    -- Identical text: say so instead of showing a bare header.
    patch = { "--- " .. old_path, "+++ " .. new_path, "(no differences)" }
  end

  local lines = {}
  append_fenced(lines, table.concat(patch, "\n"), "diff")
  return lines
end

---Render one ACP content block to lines. Unknown or non-text types get a short placeholder instead of failing.
-- Recursive through "content" wrappers, so "local function" can refer to itself.
local function render_content_block(block)
  if block.type == "content" then
    -- Wrapper block: render the block it contains.
    if type(block.content) == "table" then
      return render_content_block(block.content)
    end
    return { "Unsupported ACP content block: content" }
  elseif block.type == "text" and type(block.text) == "string" then
    return split_lines(block.text)
  elseif block.type == "diff" then
    return render_diff(block)
  elseif block.type == "resource" then
    -- Embedded resources may nest their fields under "resource"; fall back to the block itself.
    local resource = type(block.resource) == "table" and block.resource or block
    local lines = { "Resource: " .. one_line(resource.uri or "unknown URI") }
    if type(resource.text) == "string" then
      vim.list_extend(lines, split_lines(resource.text))
    end
    return lines
  elseif block.type == "resource_link" then
    -- Links carry no content, only a name, URI, and optional description.
    local lines = { "Resource: " .. one_line(block.name or block.uri or "unknown resource") }
    if block.uri and block.name then
      lines[#lines + 1] = "URI: " .. one_line(block.uri)
    end
    if block.description then
      lines[#lines + 1] = one_line(block.description)
    end
    return lines
  elseif block.type == "image" or block.type == "audio" or block.type == "terminal" then
    -- Binary or terminal content is not displayable here; show its type and any identifying detail.
    local detail = block.mimeType or block.mime_type or block.terminalId
    local suffix = detail and (" (" .. one_line(detail) .. ")") or ""
    return { tostring(block.type) .. " content is not rendered" .. suffix .. "." }
  end
  return { "Unsupported ACP content block: " .. one_line(block.type or "unknown") }
end

---Render a list of content blocks, separated by blank lines.
local function render_content(content)
  local lines = {}
  for _, block in ipairs(content) do
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    if type(block) == "table" then
      vim.list_extend(lines, render_content_block(block))
    else
      -- Malformed entry (e.g. a boolean in the array): report its type rather than crash.
      lines[#lines + 1] = "Unsupported ACP content block: " .. type(block)
    end
  end
  return lines
end

---Render a structured Lua value as indented "Label: value" lines, with keys sorted.
---A "patch" string is shown as a diff-fence instead of a one-line value.
local function render_structured_fields(value)
  local lines = {}
  local function add_field(key, field, depth)
    local indent = string.rep("  ", depth)
    -- Turn "exit_code" into the label "Exit code".
    local label = tostring(key):gsub("_", " ")
    label = label:sub(1, 1):upper() .. label:sub(2)
    if key == "patch" and type(field) == "string" then
      lines[#lines + 1] = indent .. "Patch:"
      append_fenced(lines, field, "diff")
    elseif type(field) ~= "table" then
      lines[#lines + 1] = indent .. label .. ": " .. one_line(field)
    elseif vim.islist(field) then
      -- Lists show their length; table items recurse with their index as the label.
      lines[#lines + 1] = string.format("%s%s (%d):", indent, label, #field)
      for index, item in ipairs(field) do
        if type(item) == "table" then
          add_field(index, item, depth + 1)
        else
          lines[#lines + 1] = string.rep("  ", depth + 1) .. "- " .. one_line(item)
        end
      end
    else
      lines[#lines + 1] = indent .. label .. ":"
      for _, child_key in ipairs(sorted_keys(field)) do
        add_field(child_key, field[child_key], depth + 1)
      end
    end
  end

  if vim.islist(value) then
    for index, field in ipairs(value) do
      add_field(index, field, 0)
    end
  else
    for _, key in ipairs(sorted_keys(value)) do
      add_field(key, value[key], 0)
    end
  end
  return #lines > 0 and lines or { "No structured output." }
end

---Render "rawOutput". Strings show as-is. Process-style objects get a summary and one output field.
---Other objects are shown as structured fields.
local function render_raw_output(raw_output)
  if type(raw_output) == "string" then
    return split_lines(raw_output)
  end
  if type(raw_output) ~= "table" then
    return split_lines(one_line(raw_output))
  end

  -- ACP process outputs commonly repeat equivalent text in formatted, aggregated, and stdout fields.
  local process_fields = {
    isError = true,
    success = true,
    exit_code = true,
    duration = true,
    formatted_output = true,
    aggregated_output = true,
    stdout = true,
    stderr = true,
  }
  local is_process_output = false
  for key in pairs(process_fields) do
    if raw_output[key] ~= nil then
      is_process_output = true
      break
    end
  end
  if not is_process_output then
    return render_structured_fields(raw_output)
  end

  local lines = {}
  if raw_output.isError == true then
    lines[#lines + 1] = "Tool error: true"
  end
  if raw_output.success ~= nil then
    lines[#lines + 1] = "Success: " .. one_line(raw_output.success)
  end
  if raw_output.exit_code ~= nil then
    lines[#lines + 1] = "Exit code: " .. one_line(raw_output.exit_code)
  end
  if raw_output.duration ~= nil then
    -- Durations can be tables such as { secs, nanos }; format them as text first.
    lines[#lines + 1] = "Duration: " .. one_line((format_value(raw_output.duration)))
  end

  -- Show only one of the equivalent output fields, preferring the formatted one.
  local output = first_non_empty(raw_output.formatted_output, raw_output.aggregated_output, raw_output.stdout)
  if output then
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "Output:"
    vim.list_extend(lines, split_lines(output))
  end
  local stderr = first_non_empty(raw_output.stderr)
  if stderr then
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "Standard error:"
    vim.list_extend(lines, split_lines(stderr))
  end

  -- Keep provider-specific fields that the summary does not cover, so nothing is silently dropped.
  local additional = {}
  for key, value in pairs(raw_output) do
    if not process_fields[key] and key ~= "call_id" then
      additional[key] = value
    end
  end
  if next(additional) then
    if #lines > 0 then
      lines[#lines + 1] = ""
      lines[#lines + 1] = "Additional details:"
    end
    vim.list_extend(lines, render_structured_fields(additional))
  end
  return #lines > 0 and lines or { "No displayable output." }
end

---Render the ACP call view: tool name, kind (when it adds information), locations, then input.
---Title and status appear only when there is no input, since they are redundant otherwise.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param call CodeCompanionToolresults.AcpToolCall Current native ACP record.
---@return string[]
local function render_call_input(reference, call)
  -- Titles can be whole multi-line commands; labels must stay single-line for buffer lines.
  -- Shell titles are the full command, which the input JSON already shows; use the kind instead.
  local label = call.kind == "execute" and "execute" or reference.name
  local name = one_line(label or call.title or call.kind or "unknown")
  local lines = { "Tool: " .. name }
  -- Kind is shown only when it adds information beyond the tool name.
  if call.kind and one_line(call.kind) ~= name then
    lines[#lines + 1] = "Kind: " .. one_line(call.kind)
  end

  local has_input = call.rawInput ~= nil
  if not has_input then
    if call.title and one_line(call.title) ~= name then
      lines[#lines + 1] = "Title: " .. one_line(call.title)
    end
    -- A completed status is the normal case, so only show unusual statuses.
    if call.status and call.status ~= "completed" then
      lines[#lines + 1] = "Status: " .. one_line(call.status)
    end
  end

  vim.list_extend(lines, render_locations(call.locations))

  if has_input then
    local input, language = format_value(call.rawInput)
    lines[#lines + 1] = "Input:"
    append_fenced(lines, input, language)
  elseif #lines == 1 then
    -- Only the tool name was produced, so say that input is missing.
    lines[#lines + 1] = "No input available."
  end
  return lines
end

---Return the raw output of a result, accepting both "rawOutput" and "raw_output" spellings. Nil when absent.
local function raw_output_of(result)
  local raw_output = result.rawOutput
  if raw_output == nil then
    raw_output = result.raw_output
  end
  -- JSON null arrives as vim.NIL, which is not real output.
  if raw_output == nil or raw_output == vim.NIL then
    return nil
  end
  return raw_output
end

---Generic result renderer. Output-Order on failure is raw output first, then content blocks, then a status message.
local function render_default_result(_, result)
  local raw_output = raw_output_of(result)
  if raw_output ~= nil then
    return render_raw_output(raw_output)
  end
  if type(result.content) == "table" and #result.content > 0 then
    return render_content(result.content)
  end
  if result.status == "failed" then
    return { "Tool call failed; no output content was provided." }
  end
  if result.status == "completed" then
    return { "Tool call completed with no displayable output." }
  end
  return { "Tool result unavailable." }
end

---Edit result: generic output plus a diff section for the changed files.
local function render_edit_result(reference, result)
  local lines = render_default_result(reference, result)
  -- Without raw output, the default renderer already showed content blocks, including diffs.
  -- Adding them again here would duplicate the patch.
  if raw_output_of(result) == nil then
    return lines
  end

  local diffs = collect_diffs(result.content)
  if #diffs > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "Changes:"
    for _, block in ipairs(diffs) do
      lines[#lines + 1] = "File: " .. one_line(block.path or "unknown")
      vim.list_extend(lines, render_diff(block))
    end
  end
  return lines
end

---Create result: output followed by the new file content diff.
---Like edit, create has diffs in content blocks; this keeps them visible.
local function render_create_result(reference, result)
  local lines = render_default_result(reference, result)
  -- Same duplication guard as edit: without raw output, the default renderer already showed the diffs.
  if raw_output_of(result) == nil then
    return lines
  end

  local diffs = collect_diffs(result.content)
  if #diffs > 0 then
    if #lines > 0 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "File content:"
    for _, block in ipairs(diffs) do
      lines[#lines + 1] = "Path: " .. one_line(block.path or "unknown")
      vim.list_extend(lines, render_diff(block))
    end
  end
  return lines
end

local TEXT_OUTPUT_FIELDS = { "formatted_output", "aggregated_output", "stdout", "output", "text" }

---True when a raw output already contains displayable text in one of the known text fields.
local function has_text_output(raw_output)
  if type(raw_output) == "string" then
    return raw_output ~= ""
  end
  if type(raw_output) ~= "table" then
    return false
  end
  for _, key in ipairs(TEXT_OUTPUT_FIELDS) do
    if first_non_empty(raw_output[key]) then
      return true
    end
  end
  return false
end

---Join the text of all text content blocks (through wrappers) with newlines. Nil when there is no text.
local function content_text(content)
  local texts = {}
  for _, block in ipairs(type(content) == "table" and content or {}) do
    if type(block) == "table" then
      -- Unwrap a "content" wrapper so the text inside it is found.
      local inner = block.type == "content" and type(block.content) == "table" and block.content or block
      if inner.type == "text" and first_non_empty(inner.text) then
        texts[#texts + 1] = inner.text
      end
    end
  end
  return #texts > 0 and table.concat(texts, "\n") or nil
end

---Path the call refers to: first location's path, or "path"/"filepath" from the input. Nil when unknown.
---@param call table Native ACP record.
---@return string|nil
local function call_path(call)
  local first = type(call.locations) == "table" and call.locations[1] or nil
  if type(first) == "table" then
    local path = first_non_empty(first.path)
    if path then
      return path
    end
  end
  local input = call.rawInput
  if type(input) == "table" then
    -- Read and edit inputs name the file as "path" or "filepath", depending on the tool.
    return first_non_empty(input.path, input.filepath)
  end
  return nil
end

---Execute result: process output, with text content used when raw output only holds metadata.
local function render_execute_result(reference, result)
  local lines = {}

  -- Prefer raw output (the main result)
  local raw_output = raw_output_of(result)
  if raw_output ~= nil then
    -- Some shell results put only "metadata" in rawOutput while the real text sits in content.
    -- Show the metadata, then that text in a fence.
    local text = type(raw_output) == "table" and not has_text_output(raw_output) and content_text(result.content)
    if text then
      -- Copy first so removing "metadata" does not change the native record.
      local copy = vim.deepcopy(raw_output)
      local metadata = copy.metadata
      copy.metadata = nil
      if type(metadata) == "table" and next(metadata) then
        vim.list_extend(lines, render_structured_fields(metadata))
      end
      if next(copy) then
        vim.list_extend(lines, render_structured_fields(copy))
      end
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = "Output:"
      append_fenced(lines, text, "text")
      return lines
    end
    vim.list_extend(lines, render_raw_output(raw_output))
    return lines
  end

  -- Fall back to content blocks if no raw output
  if type(result.content) == "table" and #result.content > 0 then
    vim.list_extend(lines, render_content(result.content))
    return lines
  end

  -- Fallback if nothing is available
  if result.status == "failed" then
    lines[#lines + 1] = "Tool call failed; no output content was provided."
  elseif result.status == "completed" then
    lines[#lines + 1] = "Tool call completed with no displayable output."
  else
    lines[#lines + 1] = "Tool result unavailable."
  end

  return lines
end

---Read result: file text in a fence whose language comes from the file path, like HTTP read_file.
---Falls back to plain content when no text is present or no path is known.
local function render_read_result(reference, result)
  local text = content_text(result.content)
  if text then
    local lines = {}
    local body = split_lines(text)
    -- The tool's summary header stays outside the fence so the fence holds only file content.
    if body[1] and body[1]:match("^Read file ") then
      lines[#lines + 1] = table.remove(body, 1)
    end
    -- Tool output numbers each line as "N: text". Strip the numbers only when every non-empty line has one,
    -- so text that just happens to start with a number (e.g. "2024: a year") is kept.
    -- This way TreeSitter highlighting still works.
    local numbered = false
    for _, line in ipairs(body) do
      if line ~= "" then
        numbered = line:match("^%d+: ") ~= nil
        if not numbered then
          break
        end
      end
    end
    if numbered then
      for index, line in ipairs(body) do
        body[index] = (line:gsub("^%d+: ", "", 1))
      end
    end

    -- Language from the path so the fence gets syntax highlighting. Unknown paths use plain text.
    local path = call_path(result)
    local language = path and vim.filetype.match({ filename = path }) or nil
    append_fenced(lines, table.concat(body, "\n"), language or "text")
    return lines
  end

  if type(result.content) == "table" and #result.content > 0 then
    return render_content(result.content)
  end

  local raw_output = raw_output_of(result)
  if raw_output ~= nil then
    return render_raw_output(raw_output)
  end

  if result.status == "completed" then
    return { "File read completed with no content displayed." }
  end
  return { "Tool result unavailable." }
end

-- Registry maps ACP tool kinds to specialized result renderers.
-- Keys are ACP native "kind" values or fallback reference names.
-- Renderers show preferred output format for each tool type while keeping the display focused.
-- Fallback: render_default_result (generic handling of content blocks, raw output, and status).
local registry = {
  edit = render_edit_result,
  create = render_create_result,
  execute = render_execute_result,
  read = render_read_result,
}

---Render an ACP-native call record for the float's K view.
---Shows tool name, kind (when it adds information), locations, and input; title/status appear only when input is absent.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param call CodeCompanionToolresults.AcpToolCall Current native ACP record.
---@param opts table Extension options.
---@return string[]
function M.render_call(reference, call, opts)
  return render_call_input(reference, call)
end

---Render current ACP output using native tool kind registry or generic fallback.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param result CodeCompanionToolresults.AcpToolCall Current native ACP record.
---@param opts table Extension options.
---@return string[]
function M.render(reference, result, opts)
  local renderer = registry[result.kind or reference.name] or render_default_result
  return renderer(reference, result)
end

return M
