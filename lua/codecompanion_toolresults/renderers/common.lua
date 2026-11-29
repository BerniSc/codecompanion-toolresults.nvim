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

return M
