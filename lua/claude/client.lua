-- One background `claude` process, spoken to with newline-delimited JSON.
local config = require("claude.config")

---@class claude.Client
local Client = {}
Client.__index = Client

local decode_opts = { luanil = { object = true } }

---@param opts {cwd:string, resume?:string, model?:string, mode?:string, on_message:fun(m:table), on_exit:fun(why:string, stderr:string)}
---@return claude.Client?, string?
function Client.start(opts)
  local self = setmetatable({ next_id = 0, callbacks = {}, alive = true }, Client)
  -- stylua: ignore
  local cmd = {
    config.values.cmd, "-p",
    "--input-format", "stream-json",
    "--output-format", "stream-json",
    "--verbose",
    "--include-partial-messages",
    "--permission-prompt-tool", "stdio",
    "--permission-mode", opts.mode or "default",
  }
  if opts.model then
    vim.list_extend(cmd, { "--model", opts.model })
  end
  if opts.resume then
    vim.list_extend(cmd, { "--resume", opts.resume })
  end

  local partial, stderr = {}, {}
  local function on_stdout(_, data)
    if not data then
      return
    end
    local messages, from = {}, 1
    while true do
      local nl = data:find("\n", from, true)
      if not nl then
        break
      end
      partial[#partial + 1] = data:sub(from, nl - 1)
      local line = table.concat(partial)
      partial, from = {}, nl + 1
      local ok, msg = pcall(vim.json.decode, line, decode_opts)
      if ok and type(msg) == "table" then
        messages[#messages + 1] = msg
      end
    end
    if from <= #data then
      partial[#partial + 1] = data:sub(from)
    end
    if #messages > 0 then
      vim.schedule(function()
        for _, msg in ipairs(messages) do
          self:_dispatch(msg, opts.on_message)
        end
      end)
    end
  end

  local ok, proc = pcall(vim.system, cmd, {
    cwd = opts.cwd,
    env = config.env(),
    clear_env = true,
    stdin = true,
    stdout = on_stdout,
    stderr = function(_, data)
      stderr[#stderr + 1] = data
    end,
  }, function(res)
    self.alive = false
    vim.schedule(function()
      if not self.stopped then
        opts.on_exit(res.signal ~= 0 and "signal " .. res.signal or "code " .. res.code, vim.trim(table.concat(stderr)))
      end
    end)
  end)
  if not ok then
    return nil, tostring(proc)
  end
  self.proc = proc
  return self
end

function Client:_dispatch(msg, on_message)
  if self.stopped then
    return
  end
  if msg.type == "control_response" then
    local r = msg.response or {}
    local cb = self.callbacks[r.request_id]
    self.callbacks[r.request_id or ""] = nil
    if cb then
      if r.subtype == "success" then
        cb(r.response or {})
      else
        cb(nil, r.error or "unknown error")
      end
    end
    return
  end
  on_message(msg)
end

function Client:_write(obj)
  if self.alive and not self.stopped then
    self.proc:write(vim.json.encode(obj) .. "\n")
  end
end

---@param text string
function Client:send(text)
  self:_write({ type = "user", message = { role = "user", content = text } })
end

---@param request table
---@param cb? fun(res?:table, err?:string)
function Client:request(request, cb)
  self.next_id = self.next_id + 1
  local id = "nvim-" .. self.next_id
  self.callbacks[id] = cb
  self:_write({ type = "control_request", request_id = id, request = request })
end

function Client:respond(request_id, response)
  self:_write({
    type = "control_response",
    response = { subtype = "success", request_id = request_id, response = response },
  })
end

function Client:respond_error(request_id, err)
  self:_write({
    type = "control_response",
    response = { subtype = "error", request_id = request_id, error = err },
  })
end

function Client:stop()
  if self.stopped then
    return
  end
  self.stopped = true
  if self.alive then
    self.proc:kill(15)
  end
end

return Client
