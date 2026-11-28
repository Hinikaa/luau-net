-- Typed-in-spirit networking layer over RemoteEvent/RemoteFunction.
--
-- Sibling modules `Middleware.lua` and `RateLimiter.lua` hold the pipeline
-- and token-bucket logic. In Roblox Studio this binds to `game`, `Instance`,
-- and `task`; outside Studio (Lua 5.1 / LuaJIT / Luau CLI) call
-- `Net.Configure(env)` with a mock Remote adapter to run end-to-end offline.

local isRoblox = (script ~= nil)
local Middleware = isRoblox and require(script.Parent.Middleware) or require("Middleware")
local RateLimiter = isRoblox and require(script.Parent.RateLimiter) or require("RateLimiter")

local unpack_ = table.unpack or unpack

local function packArgs(...)
	return { n = select("#", ...), ... }
end

local Net = {}

local remotesFolder = nil
local env = {}

local function getGame()
	return env.game or game
end

local function getInstanceFactory()
	return env.Instance or Instance
end

local function getClock()
	local fn = env.clock or (os and os.clock)
	return fn()
end

local function getTaskLib()
	return env.task or task
end

local function getRunService()
	if env.RunService then
		return env.RunService
	end
	local g = getGame()
	assert(g ~= nil, "luau-net: Roblox `game` global not found; call Net.Configure(...) outside Studio")
	return g:GetService("RunService")
end

local function getReplicatedStorage()
	if env.ReplicatedStorage then
		return env.ReplicatedStorage
	end
	local g = getGame()
	assert(g ~= nil, "luau-net: Roblox `game` global not found; call Net.Configure(...) outside Studio")
	return g:GetService("ReplicatedStorage")
end

local function getRemotesFolder()
	if remotesFolder then
		return remotesFolder
	end
	local runService = getRunService()
	local replicatedStorage = getReplicatedStorage()
	if runService:IsServer() then
		local existing = replicatedStorage:FindFirstChild("NetRemotes")
		if existing then
			remotesFolder = existing
		else
			local inst = getInstanceFactory()
			local folder = inst.new("Folder")
			folder.Name = "NetRemotes"
			folder.Parent = replicatedStorage
			remotesFolder = folder
		end
	else
		remotesFolder = replicatedStorage:WaitForChild("NetRemotes")
	end
	return remotesFolder
end

local function startCall(fn, onDone)
	if env.runCall then
		return env.runCall(fn, onDone)
	end
	local taskLib = getTaskLib()
	if taskLib and taskLib.spawn then
		return taskLib.spawn(function()
			local packed = packArgs(pcall(fn))
			onDone(packed[1], packed, 2)
		end)
	end
	local packed = packArgs(pcall(fn))
	onDone(packed[1], packed, 2)
end

local function scheduleDelay(seconds, fn)
	if env.delay then
		return env.delay(seconds, fn)
	end
	local taskLib = getTaskLib()
	if taskLib and taskLib.delay then
		return taskLib.delay(seconds, fn)
	end
	error("luau-net: async timeout requires `task.delay` or `Net.Configure({ delay = ... })`", 2)
end

local function resumeThread(thread)
	if env.resume then
		return env.resume(thread)
	end
	local taskLib = getTaskLib()
	if taskLib and taskLib.spawn then
		return taskLib.spawn(thread)
	end
	local ok, err = coroutine.resume(thread)
	if not ok then
		error(err, 0)
	end
end

local function runWithTimeout(timeout, fn)
	if timeout ~= nil then
		assert(type(timeout) == "number" and timeout >= 0, "timeout must be a non-negative number")
	end

	local caller = coroutine.running()
	local settled = false
	local callOk = false
	local callResults = nil
	local resultStart = 2
	local waiting = false

	startCall(fn, function(ok, packed, startIdx)
		if settled then
			return
		end
		settled = true
		callOk = ok
		callResults = packed
		resultStart = startIdx or 2
		if waiting and caller then
			resumeThread(caller)
		end
	end)

	if settled then
		if callOk then
			return true, unpack_(callResults, resultStart, callResults.n)
		end
		return false, callResults[resultStart]
	end

	if timeout ~= nil then
		scheduleDelay(timeout, function()
			if settled then
				return
			end
			settled = true
			if waiting and caller then
				resumeThread(caller)
			end
		end)
	end

	if settled then
		if callResults ~= nil then
			if callOk then
				return true, unpack_(callResults, resultStart, callResults.n)
			end
			return false, callResults[resultStart]
		end
		return false, "timeout"
	end

	if not caller then
		error("luau-net: async Invoke requires running inside a coroutine or task", 2)
	end

	waiting = true
	coroutine.yield()
	waiting = false

	if callResults ~= nil then
		if callOk then
			return true, unpack_(callResults, resultStart, callResults.n)
		end
		return false, callResults[resultStart]
	end
	return false, "timeout"
end

-- Configures runtime environment hooks (intended for offline tests / custom adapters)
-- and resets the cached `NetRemotes` folder reference.
function Net.Configure(newEnv)
	env = newEnv or {}
	remotesFolder = nil
end

function Net.Reset(keepEnv)
	remotesFolder = nil
	if not keepEnv then
		env = {}
	end
end

local Endpoint = {}
Endpoint.__index = Endpoint

function Endpoint.new(remote)
	return setmetatable({
		_remote = remote,
		_middleware = {},
		_handler = nil,
	}, Endpoint)
end

-- middleware signature: function(next, player, payload, ...)
function Endpoint:Use(middleware)
	table.insert(self._middleware, middleware)
	return self
end

-- convenience: wraps a RateLimiter into a middleware that keys on player.UserId
function Endpoint:UseRateLimit(maxTokens, refillPerSecond, opts)
	local limiter = RateLimiter.new(maxTokens, refillPerSecond)
	local onLimited = opts and opts.onLimited
	return self:Use(function(next_, player, payload, ...)
		local key = ((type(player) == "table" or type(player) == "userdata") and player.UserId) or player
		if limiter:TryConsume(key, getClock()) then
			return next_(player, payload, ...)
		end
		if onLimited then
			return onLimited(player, payload, ...)
		end
		-- silently drop: an over-limit client gets no response, not an
		-- error that reveals the limiter's existence or thresholds
	end)
end

-- convenience: attaches `Middleware.validate(schema, opts)` to the endpoint
function Endpoint:UseValidate(schema, opts)
	return self:Use(Middleware.validate(schema, opts))
end

local function getOrCreateRemote(name, className)
	local folder = getRemotesFolder()
	local remote = folder:FindFirstChild(name)
	if not remote then
		local runService = getRunService()
		if not runService:IsServer() then
			remote = folder:WaitForChild(name)
		else
			local inst = getInstanceFactory()
			remote = inst.new(className)
			remote.Name = name
			remote.Parent = folder
		end
	end
	return remote
end

function Net.Event(name)
	local remote = getOrCreateRemote(name, "RemoteEvent")
	local endpoint = Endpoint.new(remote)

	function endpoint:OnServerEvent(handler)
		self._handler = handler
		local pipeline = Middleware.compose(self._middleware, handler)
		self._remote.OnServerEvent:Connect(pipeline)
		return self
	end

	function endpoint:OnClientEvent(handler)
		self._remote.OnClientEvent:Connect(handler)
		return self
	end

	function endpoint:FireServer(...)
		self._remote:FireServer(...)
	end

	function endpoint:FireClient(player, ...)
		self._remote:FireClient(player, ...)
	end

	function endpoint:FireAllClients(...)
		self._remote:FireAllClients(...)
	end

	return endpoint
end

function Net.Function(name, defaultOpts)
	local remote = getOrCreateRemote(name, "RemoteFunction")
	local endpoint = Endpoint.new(remote)
	local defaultTimeout = defaultOpts and defaultOpts.timeout

	function endpoint:OnServerInvoke(handler)
		self._handler = handler
		local pipeline = Middleware.compose(self._middleware, handler)
		self._remote.OnServerInvoke = pipeline
		return self
	end

	-- Backward-compatible direct invoke. If `defaultOpts.timeout` was provided
	-- when creating the Function, enforces that timeout and errors on timeout.
	function endpoint:InvokeServer(...)
		if defaultTimeout ~= nil then
			local args = packArgs(...)
			local res = packArgs(runWithTimeout(defaultTimeout, function()
				return self._remote:InvokeServer(unpack_(args, 1, args.n))
			end))
			if not res[1] then
				error("luau-net: InvokeServer failed: " .. tostring(res[2]), 2)
			end
			return unpack_(res, 2, res.n)
		end
		return self._remote:InvokeServer(...)
	end

	-- Structured invoke with optional timeout: `fn:Invoke({ timeout = 1.5 }, ...)`
	-- or `fn:Invoke(1.5, ...)`. Returns `(true, ...)` on response, or
	-- `(false, "timeout")` / `(false, err)` on timeout or error.
	function endpoint:Invoke(opts, ...)
		local timeout = defaultTimeout
		if type(opts) == "number" then
			timeout = opts
		elseif type(opts) == "table" then
			if opts.timeout ~= nil then
				timeout = opts.timeout
			end
		elseif opts ~= nil then
			error("Invoke options must be a table, number, or nil", 2)
		end
		local args = packArgs(...)
		return runWithTimeout(timeout, function()
			return self._remote:InvokeServer(unpack_(args, 1, args.n))
		end)
	end

	return endpoint
end

-- Batches multiple Push calls into one RemoteEvent firing per Heartbeat (or
-- explicit Flush()), for high-frequency client -> server traffic where per-call
-- remote overhead adds up.
-- `opts` may contain:
--   maxQueue = number (default 256; math.huge for unbounded)
--   overflow = "drop" (default) | "drop_oldest" | "flush"
function Net.BatchEvent(name, opts)
	local endpoint = Net.Event(name)
	local maxQueue = (opts and opts.maxQueue) or 256
	local overflow = (opts and opts.overflow) or "drop"
	assert(type(maxQueue) == "number" and maxQueue >= 1, "maxQueue must be >= 1")
	assert(
		overflow == "drop" or overflow == "drop_oldest" or overflow == "flush",
		"overflow must be 'drop', 'drop_oldest', or 'flush'"
	)

	local queue = {}
	local stats = {
		flushes = 0,
		itemsSent = 0,
		dropped = 0,
		lastBatchSize = 0,
		maxBatchSize = 0,
		lastFlushTime = nil,
	}

	local batch = {}
	local heartbeatConn = nil

	function batch:Use(middleware)
		endpoint:Use(middleware)
		return self
	end

	function batch:UseRateLimit(maxTokens, refillPerSecond, rlOpts)
		endpoint:UseRateLimit(maxTokens, refillPerSecond, rlOpts)
		return self
	end

	function batch:UseValidate(schema, vOpts)
		endpoint:Use(Middleware.validate(Middleware.array(schema, maxQueue, vOpts), vOpts))
		return self
	end

	function batch:Push(payload)
		if #queue >= maxQueue then
			if overflow == "drop" then
				stats.dropped = stats.dropped + 1
				return false, "queue_full"
			elseif overflow == "drop_oldest" then
				table.remove(queue, 1)
				stats.dropped = stats.dropped + 1
			elseif overflow == "flush" then
				self:Flush()
			end
		end
		table.insert(queue, payload)
		return true
	end

	function batch:Flush()
		local count = #queue
		if count == 0 then
			return 0
		end
		local payload = queue
		queue = {}
		stats.flushes = stats.flushes + 1
		stats.itemsSent = stats.itemsSent + count
		stats.lastBatchSize = count
		if count > stats.maxBatchSize then
			stats.maxBatchSize = count
		end
		stats.lastFlushTime = getClock()
		endpoint:FireServer(payload)
		return count
	end

	function batch:GetStats()
		return {
			queued = #queue,
			flushes = stats.flushes,
			itemsSent = stats.itemsSent,
			dropped = stats.dropped,
			lastBatchSize = stats.lastBatchSize,
			maxBatchSize = stats.maxBatchSize,
			lastFlushTime = stats.lastFlushTime,
		}
	end

	function batch:ResetStats()
		stats.flushes = 0
		stats.itemsSent = 0
		stats.dropped = 0
		stats.lastBatchSize = 0
		stats.maxBatchSize = 0
		stats.lastFlushTime = nil
	end

	function batch:OnServerEvent(handler)
		endpoint:OnServerEvent(function(player, items)
			if type(items) ~= "table" then
				return
			end
			for _, payload in ipairs(items) do
				handler(player, payload)
			end
		end)
		return self
	end

	function batch:Destroy()
		if heartbeatConn then
			heartbeatConn:Disconnect()
			heartbeatConn = nil
		end
	end

	local runService = getRunService()
	if not runService:IsServer() then
		heartbeatConn = runService.Heartbeat:Connect(function()
			batch:Flush()
		end)
	end

	return batch
end

-- Backward-compatible alias
Net.BufferedEvent = Net.BatchEvent

return Net
