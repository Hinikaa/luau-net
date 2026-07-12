-- Typed-in-spirit networking layer over RemoteEvent/RemoteFunction.
--
-- Roblox-only: this module touches Instance.new, game:GetService, and
-- RunService.Heartbeat, none of which exist outside the engine, so it
-- cannot be exercised by the plain-Lua test suite in this repo. RateLimiter
-- and Middleware, which hold the actual logic, are tested separately and
-- required by this file. Treat this file as Studio-tested only.

local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

-- Net.lua, Middleware.lua, and RateLimiter.lua are siblings: drop all
-- three ModuleScripts into the same folder (e.g. ReplicatedStorage.Net).
local Middleware = require(script.Parent.Middleware)
local RateLimiter = require(script.Parent.RateLimiter)

local Net = {}

local remotesFolder

local function getRemotesFolder()
	if remotesFolder then
		return remotesFolder
	end
	if RunService:IsServer() then
		local folder = Instance.new("Folder")
		folder.Name = "NetRemotes"
		folder.Parent = ReplicatedStorage
		remotesFolder = folder
	else
		remotesFolder = ReplicatedStorage:WaitForChild("NetRemotes")
	end
	return remotesFolder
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

-- middleware signature: function(next, player, payload)
function Endpoint:Use(middleware)
	table.insert(self._middleware, middleware)
	return self
end

-- convenience: wraps a RateLimiter into a middleware that keys on player.UserId
function Endpoint:UseRateLimit(maxTokens, refillPerSecond)
	local limiter = RateLimiter.new(maxTokens, refillPerSecond)
	return self:Use(function(next_, player, payload)
		if limiter:TryConsume(player.UserId, os.clock()) then
			return next_(player, payload)
		end
		-- silently drop: an over-limit client gets no response, not an
		-- error that reveals the limiter's existence or thresholds
	end)
end

function Net.Event(name)
	local folder = getRemotesFolder()
	local remote = folder:FindFirstChild(name)
	if not remote then
		if not RunService:IsServer() then
			remote = folder:WaitForChild(name)
		else
			remote = Instance.new("RemoteEvent")
			remote.Name = name
			remote.Parent = folder
		end
	end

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

function Net.Function(name)
	local folder = getRemotesFolder()
	local remote = folder:FindFirstChild(name)
	if not remote then
		if not RunService:IsServer() then
			remote = folder:WaitForChild(name)
		else
			remote = Instance.new("RemoteFunction")
			remote.Name = name
			remote.Parent = folder
		end
	end

	local endpoint = Endpoint.new(remote)

	function endpoint:OnServerInvoke(handler)
		local pipeline = Middleware.compose(self._middleware, handler)
		self._remote.OnServerInvoke = pipeline
		return self
	end

	function endpoint:InvokeServer(...)
		return self._remote:InvokeServer(...)
	end

	return endpoint
end

-- Batches multiple FireServer calls into one remote firing per Heartbeat,
-- for high-frequency client -> server traffic (movement ticks, input
-- deltas) where per-call remote overhead adds up.
function Net.BufferedEvent(name)
	local endpoint = Net.Event(name)
	local queue = {}

	local buffered = {}

	function buffered:Push(payload)
		table.insert(queue, payload)
	end

	function buffered:Flush()
		if #queue == 0 then
			return
		end
		endpoint:FireServer(queue)
		queue = {}
	end

	function buffered:OnServerEvent(handler)
		endpoint:OnServerEvent(function(player, batch)
			for _, payload in ipairs(batch) do
				handler(player, payload)
			end
		end)
		return self
	end

	if not RunService:IsServer() then
		RunService.Heartbeat:Connect(function()
			buffered:Flush()
		end)
	end

	return buffered
end

return Net
