local M = {}

local common = require("codecompanion_toolresults.renderers.common")

local split_lines = common.split_lines
local format_codeblock = common.format_codeblock
local format_value = common.format_value

-- This does not append to a fence, but instead adds a new fence.
local function append_fenced(target, content, language)
  vim.list_extend(target, split_lines(format_codeblock(content, language)))
end

local function render_input(call)
  if call.rawInput == nil then
    return nil
  end
  local content, language = format_value(call.rawInput)
  local rendered = { "Input:" }
  append_fenced(rendered, content, language)
  return rendered
end

local function render_locations(locations)
  if type(locations) ~= "table" or #locations == 0 then
    return {}
  end
  local rendered = { "Locations:" }
  for _, location in ipairs(locations) do
    if type(location) == "table" then
      local uri = location.uri or location.path or location.name or "unknown location"
      local range = location.range
      if type(range) == "table" then
        local start = range.start or range
        if type(start) == "table" and start.line then
          uri = string.format("%s:%s", tostring(uri), tostring(start.line))
        end
      end
      rendered[#rendered + 1] = "- " .. tostring(uri)
    else
      rendered[#rendered + 1] = "- " .. tostring(location)
    end
  end
  return rendered
end

---Render an ACP-native call record without adapting it into an HTTP tool call.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param call CodeCompanionToolresults.AcpToolCall Current native ACP record.
---@param opts table Extension options.
---@return string[]
function M.render_call(reference, call, opts)
  local name = reference.name or call.title or call.kind or "unknown"
  local lines_out = { "Tool: " .. tostring(name) }
  if call.title and call.title ~= name then
    lines_out[#lines_out + 1] = "Title: " .. tostring(call.title)
  end
  if call.kind then
    lines_out[#lines_out + 1] = "Kind: " .. tostring(call.kind)
  end
  if call.status then
    lines_out[#lines_out + 1] = "Status: " .. tostring(call.status)
  end
  local input = render_input(call)
  if input then
    vim.list_extend(lines_out, input)
  end
  vim.list_extend(lines_out, render_locations(call.locations))
  if #lines_out == 1 then
    lines_out[#lines_out + 1] = "No call input or location is available."
  end
  return lines_out
end

local function render_diff(block)
  local path = block.path or "file"
  local old_text = type(block.oldText) == "string" and block.oldText or ""
  local new_text = type(block.newText) == "string" and block.newText or ""
  local diff = vim.text.diff(old_text, new_text, { result_type = "unified", ctxlen = 3 })
  local patch = { "--- a/" .. tostring(path), "+++ b/" .. tostring(path) }
  if diff ~= "" then
    vim.list_extend(patch, split_lines(diff))
    if patch[#patch] == "" then
      table.remove(patch)
    end
  else
    patch[#patch + 1] = "(no differences)"
  end
  local rendered = {}
  append_fenced(rendered, table.concat(patch, "\n"), "diff")
  return rendered
end

local function render_block(block)
  local kind = block.type
  if kind == "text" and type(block.text) == "string" then
    return split_lines(block.text)
  elseif kind == "diff" then
    return render_diff(block)
  elseif kind == "resource" then
    local resource = type(block.resource) == "table" and block.resource or block
    local rendered = { "Resource: " .. tostring(resource.uri or "unknown URI") }
    if type(resource.text) == "string" then
      vim.list_extend(rendered, split_lines(resource.text))
    end
    return rendered
  elseif kind == "resource_link" then
    local rendered = { "Resource: " .. tostring(block.name or block.uri or "unknown resource") }
    if block.uri and block.name then
      rendered[#rendered + 1] = "URI: " .. tostring(block.uri)
    end
    if block.description then
      rendered[#rendered + 1] = tostring(block.description)
    end
    return rendered
  elseif kind == "image" or kind == "audio" then
    local mime = block.mimeType or block.mime_type or "unknown media type"
    return { string.format("%s content is not rendered (%s).", tostring(kind), tostring(mime)) }
  end
  return { "Unsupported ACP content block: " .. tostring(kind or "unknown") }
end

local function render_content(content)
  local output = {}
  for _, block in ipairs(content) do
    if #output > 0 then
      output[#output + 1] = ""
    end
    if type(block) == "table" then
      vim.list_extend(output, render_block(block))
    else
      output[#output + 1] = "Unsupported ACP content block: " .. type(block)
    end
  end
  return output
end

---Render current ACP output, preferring rawOutput to avoid duplicate typed text.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param result CodeCompanionToolresults.AcpToolCall Current native ACP record.
---@param opts table Extension options.
---@return string[]
function M.render(reference, result, opts)
  if result.rawOutput ~= nil then
    local content = type(result.rawOutput) == "string" and result.rawOutput or vim.inspect(result.rawOutput)
    return split_lines(content)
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

return M
