local M = {}

---Observe ACP chat-buffer edits and coalesce them into one scheduled refresh.
---@param bufnr integer Chat buffer.
---@param on_change fun() Re-read provider state after CodeCompanion updates it.
---@return fun()? cleanup Disable the observer and release its callback.
function M.attach(bufnr, on_change)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end

  local observer = { active = true, scheduled = false, on_change = on_change }
  local attached = vim.api.nvim_buf_attach(bufnr, false, {
    on_lines = function(_, changed_buf)
      if not observer.active then
        return true
      end
      if observer.scheduled then
        -- CodeCompanion can make several buffer edits for one ACP update; one refresh after the burst is enough.
        return
      end

      observer.scheduled = true
      vim.schedule(function()
        observer.scheduled = false
        -- Run after CodeCompanion finishes the buffer callback, then let the caller re-read authoritative ACP state.
        if observer.active and changed_buf == bufnr and observer.on_change then
          observer.on_change()
        end
      end)
    end,
    on_detach = function()
      observer.active = false
      observer.on_change = nil
    end,
  })
  if not attached then
    return nil
  end

  return function()
    -- Lua buffer attachments detach by returning true from a notification callback, not through nvim_buf_detach.
    -- Disable and release the captured refresh callback now; the next buffer notification self-detaches if still attached.
    observer.active = false
    observer.on_change = nil
  end
end

return M
