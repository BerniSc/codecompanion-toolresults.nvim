local M = {}

---Format content as a fenced Markdown code block.
---Use at least four backticks and grow fence length around embedded backtick runs.
---@param content any Content to format.
---@param language? string Optional fence language label.
---@return string Markdown code block.
function M.format_codeblock(content, language)
  content = tostring(content)
  language = type(language) == "string" and language:match("^[^\r\n]*") or ""

  local longest_fence = 0
  for backticks in content:gmatch("`+") do
    longest_fence = math.max(longest_fence, #backticks)
  end

  local fence = string.rep("`", math.max(4, longest_fence + 1))
  local suffix = content:sub(-1) == "\n" and "" or "\n"
  return string.format("%s%s\n%s%s%s", fence, language, content, suffix, fence)
end

---@param content any Value to display.
---@return string content, string language
function M.format_value(content)
  if type(content) == "string" then
    return content, "text"
  end
  local ok, encoded = pcall(vim.json.encode, content, { indent = "  ", sort_keys = true })
  if ok then
    return encoded, "json"
  end
  return vim.inspect(content), "text"
end

---@param content string Content to split.
---@return string[] Lines.
function M.split_lines(content)
  return vim.split(content, "\n", { plain = true })
end

---Build a unified patch (file headers, hunks, no fence) from two texts.
---Each side is normalised to end in a newline so vim.text.diff does not mark the last line as missing one.
---Callers choose the header paths, so each provider keeps its own path rules.
---@param old_text string Previous text; "" means the file is created.
---@param new_text string Replacement text; "" means the file is deleted.
---@param old_path string Header for the old side, e.g. "a/file" or "/dev/null".
---@param new_path string Header for the new side, e.g. "b/file" or "/dev/null".
---@return string[] Patch lines, or `{}` when the texts are identical.
function M.unified_patch(old_text, new_text, old_path, new_path)
  if old_text ~= "" and old_text:sub(-1) ~= "\n" then
    old_text = old_text .. "\n"
  end
  if new_text ~= "" and new_text:sub(-1) ~= "\n" then
    new_text = new_text .. "\n"
  end

  local diff = vim.text.diff(old_text, new_text, { result_type = "unified", ctxlen = 3 })
  if type(diff) ~= "string" or diff == "" then
    return {}
  end

  local patch = { "--- " .. old_path, "+++ " .. new_path }
  vim.list_extend(patch, M.split_lines(diff))
  -- vim.text.diff ends with a newline, which leaves an empty trailing entry after splitting.
  if patch[#patch] == "" then
    table.remove(patch)
  end
  return patch
end

---Git-style diff header path for a file: `a/` or `b/` prefixed, with absolute paths joined without a double slash.
---@param filepath string File path as supplied by the tool.
---@param side "a"|"b" Which side of the patch the header is for.
---@return string
function M.diff_path(filepath, side)
  if filepath:sub(1, 1) == "/" then
    return side .. filepath
  end
  return side .. "/" .. filepath
end

---Flatten a value into one display line for labels, such as a multi-line command used as a title.
---@param value any Value to flatten.
---@return string
function M.one_line(value)
  return (tostring(value):gsub("[\r\n]+", " "))
end

return M
