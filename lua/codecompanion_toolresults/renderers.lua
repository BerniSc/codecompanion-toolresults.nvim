local http = require("codecompanion_toolresults.renderers.http")
local acp = require("codecompanion_toolresults.renderers.acp")

local M = {}

local function renderer_for(provider)
  if provider and provider.id == "acp" then
    return acp
  end
  return http
end

---@param provider CodeCompanionToolresults.Provider Provider adapter for current chat.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param call table Current provider-native call data.
---@param opts table Extension options.
---@return string[]
function M.render_call(provider, reference, call, opts)
  if provider and provider.id == "acp" then
    return acp.render_call(reference, call, opts)
  end
  return http.render_call(call, opts)
end

---@param provider CodeCompanionToolresults.Provider Provider adapter for current chat.
---@param reference CodeCompanionToolresults.ToolReference Tool reference.
---@param result table Current provider-native result data.
---@param opts table Extension options.
---@param context CodeCompanionToolresults.RendererContext Renderer dependencies.
---@return string[]
function M.render(provider, reference, result, opts, context)
  return renderer_for(provider).render(reference, result, opts, context)
end

return M
