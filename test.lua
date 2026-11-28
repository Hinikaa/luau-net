-- End-to-end test suite for RateLimiter, Middleware, and Net (via an offline
-- mock Roblox Remote adapter). Valid under Lua 5.1, LuaJIT, and Luau:
--   lua5.1 test.lua
--   luajit test.lua

local RateLimiter = require("RateLimiter")
local Middleware = require("Middleware")
local Net = require("Net")

local unpack_ = table.unpack or unpack

local function packArgs(...)
	return { n = select("#", ...), ... }
end

local passed = 0
local total = 0

local function runTest(name, fn)
	total = total + 1
	fn()
	passed = passed + 1
	print(string.format("[PASS] %s", name))
end

--------------------------------------------------------------------------------
-- 1. RateLimiter unit tests (original + extended)
--------------------------------------------------------------------------------

local function test_rate_limiter_allows_up_to_capacity()
	local limiter = RateLimiter.new(3, 1)
	assert(limiter:TryConsume("a", 0) == true)
	assert(limiter:TryConsume("a", 0) == true)
	assert(limiter:TryConsume("a", 0) == true)
	assert(limiter:TryConsume("a", 0) == false, "expected 4th request with no elapsed time to be rejected")
end

local function test_rate_limiter_refills_over_time()
	local limiter = RateLimiter.new(1, 2) -- 1 token capacity, refills at 2/sec
	assert(limiter:TryConsume("a", 0) == true)
	assert(limiter:TryConsume("a", 0.1) == false, "expected no refill after only 0.1s at 2/sec with 1 capacity")
	assert(limiter:TryConsume("a", 1.0) == true, "expected a full second to have refilled the bucket")
end

local function test_rate_limiter_keys_are_independent()
	local limiter = RateLimiter.new(1, 1)
	assert(limiter:TryConsume("a", 0) == true)
	assert(limiter:TryConsume("b", 0) == true, "expected a different key to have its own bucket")
end

local function test_rate_limiter_reset()
	local limiter = RateLimiter.new(1, 1)
	assert(limiter:TryConsume("a", 0) == true)
	assert(limiter:TryConsume("a", 0) == false)
	limiter:Reset("a")
	assert(limiter:TryConsume("a", 0) == true, "expected Reset to refill the bucket to capacity")
end

local function test_rate_limiter_remaining_and_clear()
	local limiter = RateLimiter.new(4, 2)
	assert(limiter:Remaining("u1", 0) == 4)
	assert(limiter:TryConsume("u1", 0, 3) == true)
	assert(limiter:Remaining("u1", 0) == 1)
	assert(limiter:Remaining("u1", 0.5) == 2)
	limiter:Clear()
	assert(limiter:Remaining("u1", 0.5) == 4)
end

--------------------------------------------------------------------------------
-- 2. Middleware unit tests (original + schema validation)
--------------------------------------------------------------------------------

local function test_middleware_runs_in_order()
	local order = {}
	local fns = {
		function(next_, x) table.insert(order, "a"); return next_(x) end,
		function(next_, x) table.insert(order, "b"); return next_(x) end,
	}
	local pipeline = Middleware.compose(fns, function(x)
		table.insert(order, "handler")
		return x * 2
	end)
	local result = pipeline(21)
	assert(result == 42, "expected the final handler's return value to propagate")
	assert(order[1] == "a" and order[2] == "b" and order[3] == "handler", "expected a, b, handler order")
end

local function test_middleware_can_short_circuit()
	local handlerRan = false
	local fns = {
		function(next_, allowed)
			if not allowed then
				return "rejected"
			end
			return next_(allowed)
		end,
	}
	local pipeline = Middleware.compose(fns, function()
		handlerRan = true
	end)
	local result = pipeline(false)
	assert(result == "rejected")
	assert(handlerRan == false, "expected the final handler to never run when middleware doesn't call next")
end

local function test_middleware_empty_list_calls_handler_directly()
	local pipeline = Middleware.compose({}, function(x) return x + 1 end)
	assert(pipeline(1) == 2)
end

local function test_middleware_validate_schema_and_helpers()
	local schema = {
		action = "string",
		amount = Middleware.range(1, 100),
		note = "string?",
		tags = Middleware.optional(Middleware.array("string", 3)),
		meta = Middleware.optional({ seq = "integer" }),
	}

	local handlerCalls = 0
	local rejectedErr = nil
	local pipeline = Middleware.compose({
		Middleware.validate(schema, {
			argIndex = 2,
			strict = true,
			onReject = function(err)
				rejectedErr = err
				return false, err
			end,
		}),
	}, function(player, payload)
		handlerCalls = handlerCalls + 1
		return payload.action .. ":" .. tostring(payload.amount)
	end)

	local player = { UserId = 1, Name = "Test" }

	local res = pipeline(player, {
		action = "buy",
		amount = 25,
		tags = { "vip", "sale" },
		meta = { seq = 7 },
	})
	assert(res == "buy:25" and handlerCalls == 1)

	-- NaN rejected
	local ok1, err1 = pipeline(player, { action = "buy", amount = 0 / 0 })
	assert(ok1 == false and err1 ~= nil and rejectedErr == err1 and handlerCalls == 1)

	-- Out-of-range rejected
	local ok2 = pipeline(player, { action = "buy", amount = 500 })
	assert(ok2 == false and handlerCalls == 1)

	-- Strict unknown key rejected
	local ok3, err3 = pipeline(player, { action = "buy", amount = 10, cheat = true })
	assert(ok3 == false and string.find(err3, "unexpected key", 1, true) ~= nil and handlerCalls == 1)

	-- Non-integer nested field rejected
	local ok4 = pipeline(player, { action = "buy", amount = 10, meta = { seq = 1.5 } })
	assert(ok4 == false and handlerCalls == 1)
end

--------------------------------------------------------------------------------
-- 3. Mock Roblox Remote adapter for offline Net.lua end-to-end testing
--------------------------------------------------------------------------------

local function createMockRoblox()
	local sim = {
		now = 0,
		isServer = true,
		timers = {},
		callbacks = {},
		activePlayer = { UserId = 101, Name = "Alice" },
		clientListeners = {}, -- [userId] -> { [remote] -> handler }
	}

	local function createSignal()
		local listeners = {}
		local signal = {}
		function signal:Connect(fn)
			table.insert(listeners, fn)
			local active = true
			return {
				Disconnect = function()
					if not active then
						return
					end
					active = false
					for i = #listeners, 1, -1 do
						if listeners[i] == fn then
							table.remove(listeners, i)
							break
						end
					end
				end,
			}
		end
		function signal:Fire(...)
			local snapshot = {}
			for i = 1, #listeners do
				snapshot[i] = listeners[i]
			end
			for i = 1, #snapshot do
				snapshot[i](...)
			end
		end
		return signal
	end

	local function makeInstanceBase(className)
		local inst = {
			ClassName = className,
			Name = className,
			Parent = nil,
			_children = {},
		}
		function inst:FindFirstChild(name)
			for _, child in ipairs(self._children) do
				if child.Name == name then
					return child
				end
			end
			return nil
		end
		function inst:WaitForChild(name)
			local child = self:FindFirstChild(name)
			assert(child ~= nil, "Mock WaitForChild missing child: " .. tostring(name))
			return child
		end
		return setmetatable(inst, {
			__newindex = function(t, k, v)
				if k == "Parent" then
					local oldParent = rawget(t, "_parent")
					if oldParent and oldParent._children then
						for i = #oldParent._children, 1, -1 do
							if oldParent._children[i] == t then
								table.remove(oldParent._children, i)
								break
							end
						end
					end
					rawset(t, "_parent", v)
					if v and v._children then
						table.insert(v._children, t)
					end
					return
				end
				rawset(t, k, v)
			end,
			__index = function(t, k)
				if k == "Parent" then
					return rawget(t, "_parent")
				end
				return rawget(t, k)
			end,
		})
	end

	local InstanceFactory = {}
	function InstanceFactory.new(className)
		local obj = makeInstanceBase(className)
		if className == "RemoteEvent" then
			obj.OnServerEvent = createSignal()
			obj.OnClientEvent = createSignal()
			function obj:FireServer(...)
				obj.OnServerEvent:Fire(sim.activePlayer, ...)
			end
			function obj:FireClient(player, ...)
				local map = sim.clientListeners[player.UserId]
				if map and map[obj] then
					map[obj](...)
				end
			end
			function obj:FireAllClients(...)
				obj.OnClientEvent:Fire(...)
				for _, map in pairs(sim.clientListeners) do
					if map[obj] then
						map[obj](...)
					end
				end
			end
		elseif className == "RemoteFunction" then
			obj.OnServerInvoke = nil
			function obj:InvokeServer(...)
				assert(obj.OnServerInvoke ~= nil, "Mock RemoteFunction has no OnServerInvoke handler")
				return obj.OnServerInvoke(sim.activePlayer, ...)
			end
		end
		return obj
	end

	local replicatedStorage = InstanceFactory.new("ReplicatedStorage")
	local heartbeatSignal = createSignal()
	sim.heartbeat = heartbeatSignal
	local runService = {
		Heartbeat = heartbeatSignal,
	}
	function runService:IsServer()
		return sim.isServer
	end

	local gameMock = {
		_services = {
			RunService = runService,
			ReplicatedStorage = replicatedStorage,
		},
	}
	function gameMock:GetService(name)
		local svc = self._services[name]
		assert(svc ~= nil, "Unknown mock service: " .. tostring(name))
		return svc
	end

	function sim.delay(seconds, fn)
		table.insert(sim.timers, {
			fireAt = sim.now + seconds,
			fn = fn,
		})
	end

	function sim.advanceTime(dt)
		local target = sim.now + dt
		while true do
			local nextIdx = nil
			local nextTime = target + 1
			for i, timer in ipairs(sim.timers) do
				if timer.fireAt <= target and timer.fireAt < nextTime then
					nextTime = timer.fireAt
					nextIdx = i
				end
			end
			if not nextIdx then
				break
			end
			local timer = table.remove(sim.timers, nextIdx)
			if timer.fireAt > sim.now then
				sim.now = timer.fireAt
			end
			timer.fn()
		end
		sim.now = target
	end

	function sim.stepCoroutine(co, ...)
		local onDone = sim.callbacks[co]
		local res = packArgs(coroutine.resume(co, ...))
		if not res[1] then
			sim.callbacks[co] = nil
			if onDone then
				onDone(false, packArgs(res[2]), 1)
			else
				error(res[2], 0)
			end
			return
		end
		if coroutine.status(co) == "dead" then
			sim.callbacks[co] = nil
			if onDone then
				onDone(true, res, 2)
			end
		end
	end

	function sim.runCall(fn, onDone)
		local co = coroutine.create(fn)
		sim.callbacks[co] = onDone
		sim.stepCoroutine(co)
	end

	function sim.spawnTask(fn)
		local co = coroutine.create(fn)
		sim.stepCoroutine(co)
		return co
	end

	function sim.resume(thread)
		sim.stepCoroutine(thread)
	end

	function sim.bindClientListener(player, endpoint, handler)
		sim.clientListeners[player.UserId] = sim.clientListeners[player.UserId] or {}
		sim.clientListeners[player.UserId][endpoint._remote] = handler
	end

	function sim.configureNet()
		Net.Configure({
			game = gameMock,
			Instance = InstanceFactory,
			clock = function()
				return sim.now
			end,
			runCall = sim.runCall,
			delay = sim.delay,
			resume = sim.resume,
		})
	end

	return sim
end

--------------------------------------------------------------------------------
-- 4. End-to-end Net.lua tests over MockRoblox
--------------------------------------------------------------------------------

local function test_net_event_rate_limiting_and_client_delivery()
	local sim = createMockRoblox()
	sim.configureNet()

	sim.isServer = true
	local serverPing = Net.Event("Ping")
	local received = {}
	serverPing:UseRateLimit(2, 1)
	serverPing:OnServerEvent(function(player, payload)
		table.insert(received, { user = player.UserId, seq = payload.seq })
	end)

	sim.isServer = false
	local alice = { UserId = 101, Name = "Alice" }
	local bob = { UserId = 202, Name = "Bob" }
	local clientPing = Net.Event("Ping")

	local aliceClientInbox = {}
	sim.bindClientListener(alice, clientPing, function(msg)
		table.insert(aliceClientInbox, msg)
	end)

	-- Alice sends 3 events at t=0; capacity is 2 so the 3rd is dropped
	sim.activePlayer = alice
	clientPing:FireServer({ seq = 1 })
	clientPing:FireServer({ seq = 2 })
	clientPing:FireServer({ seq = 3 })
	assert(#received == 2, "expected 3rd burst event from Alice to be rate-limited")

	-- Bob has an independent bucket
	sim.activePlayer = bob
	clientPing:FireServer({ seq = 10 })
	assert(#received == 3 and received[3].user == 202)

	-- Advance 1.0s so Alice refills 1 token
	sim.advanceTime(1.0)
	sim.activePlayer = alice
	clientPing:FireServer({ seq = 4 })
	assert(#received == 4 and received[4].seq == 4)

	-- Server -> specific client delivery
	serverPing:FireClient(alice, "pong")
	assert(#aliceClientInbox == 1 and aliceClientInbox[1] == "pong")

	Net.Reset()
end

local function test_net_event_middleware_validate_rejection()
	local sim = createMockRoblox()
	sim.configureNet()

	sim.isServer = true
	local move = Net.Event("Move")
	local accepted = {}
	local rejectedReasons = {}

	move:Use(Middleware.validate({
		x = "number",
		z = "number",
		sprint = "boolean?",
	}, {
		strict = true,
		onReject = function(err)
			table.insert(rejectedReasons, err)
		end,
	}))
	move:OnServerEvent(function(player, payload)
		table.insert(accepted, { player = player.Name, x = payload.x, z = payload.z })
	end)

	sim.isServer = false
	local clientMove = Net.Event("Move")
	sim.activePlayer = { UserId = 7, Name = "Runner" }

	clientMove:FireServer("bad-payload")
	clientMove:FireServer({ x = 1 }) -- missing z
	clientMove:FireServer({ x = 0 / 0, z = 2 }) -- NaN
	clientMove:FireServer({ x = 1, z = 2, extra = 99 }) -- strict violation
	assert(#accepted == 0, "expected all invalid payloads to be rejected before handler")
	assert(#rejectedReasons == 4)

	clientMove:FireServer({ x = 3, z = -4, sprint = true })
	assert(#accepted == 1 and accepted[1].x == 3 and accepted[1].z == -4)

	Net.Reset()
end

local function test_net_function_invoke_response_and_timeout()
	local sim = createMockRoblox()
	sim.configureNet()

	sim.isServer = true
	local getProfile = Net.Function("GetProfile")
	getProfile:UseRateLimit(5, 1)
	getProfile:UseValidate({ userId = "integer" })
	getProfile:OnServerInvoke(function(_player, req)
		return { id = req.userId, level = 12 }
	end)

	local slowQuery = Net.Function("SlowQuery")
	slowQuery:OnServerInvoke(function(_player, req)
		local co = coroutine.running()
		sim.delay(1.0, function()
			sim.stepCoroutine(co)
		end)
		coroutine.yield()
		return "done:" .. tostring(req.item)
	end)

	local strictDefaultFn = Net.Function("StrictDefault", { timeout = 0.25 })
	strictDefaultFn:OnServerInvoke(function()
		local co = coroutine.running()
		sim.delay(1.0, function()
			sim.stepCoroutine(co)
		end)
		coroutine.yield()
		return "too-late"
	end)

	sim.isServer = false
	local clientProfile = Net.Function("GetProfile")
	local clientSlow = Net.Function("SlowQuery")
	local clientDefault = Net.Function("StrictDefault", { timeout = 0.25 })

	-- 1. Fast validated response
	local ok, profile = clientProfile:Invoke({ timeout = 1.0 }, { userId = 42 })
	assert(ok == true and profile.id == 42 and profile.level == 12)

	-- 2. Middleware validation blocks invalid request (returns nil, err)
	local okBad, badRes, badErr = clientProfile:Invoke({ timeout = 1.0 }, { userId = "not-an-int" })
	assert(okBad == true and badRes == nil and badErr ~= nil)

	-- 3. Slow server times out at 0.2s
	local timedOutResult
	sim.spawnTask(function()
		local callOk, val = clientSlow:Invoke({ timeout = 0.2 }, { item = "sword" })
		timedOutResult = { ok = callOk, val = val }
	end)
	sim.advanceTime(0.25)
	assert(timedOutResult ~= nil and timedOutResult.ok == false and timedOutResult.val == "timeout")
	-- Finish remaining timer cleanly
	sim.advanceTime(1.0)

	-- 4. Slow server succeeds when timeout (1.5s) exceeds latency (1.0s)
	local successResult
	sim.spawnTask(function()
		local callOk, val = clientSlow:Invoke({ timeout = 1.5 }, { item = "shield" })
		successResult = { ok = callOk, val = val }
	end)
	sim.advanceTime(1.1)
	assert(successResult ~= nil and successResult.ok == true and successResult.val == "done:shield")

	-- 5. Function-level default timeout on InvokeServer raises error on timeout
	local defaultErr
	sim.runCall(function()
		return clientDefault:InvokeServer()
	end, function(callOk, packed)
		if not callOk then
			defaultErr = packed[1]
		end
	end)
	sim.advanceTime(0.3)
	assert(defaultErr ~= nil and string.find(tostring(defaultErr), "timeout", 1, true) ~= nil)
	sim.advanceTime(1.0)

	Net.Reset()
end

local function test_net_batch_event_full()
	assert(Net.BufferedEvent == Net.BatchEvent, "BufferedEvent must remain an alias for BatchEvent")

	local sim = createMockRoblox()
	sim.configureNet()

	sim.isServer = true
	local serverBatch = Net.BatchEvent("InputDelta")
	local delivered = {}
	local wireFires = 0
	serverBatch:Use(function(next_, player, items)
		wireFires = wireFires + 1
		return next_(player, items)
	end)
	serverBatch:UseValidate({ seq = "integer", dx = "number" })
	serverBatch:OnServerEvent(function(player, item)
		table.insert(delivered, { user = player.UserId, seq = item.seq, dx = item.dx })
	end)

	sim.isServer = false
	local clientBatch = Net.BatchEvent("InputDelta", { maxQueue = 3, overflow = "drop" })
	assert(clientBatch:Push({ seq = 1, dx = 0.5 }) == true)
	assert(clientBatch:Push({ seq = 2, dx = 1.0 }) == true)
	assert(clientBatch:Push({ seq = 3, dx = 1.5 }) == true)
	local qOk, qErr = clientBatch:Push({ seq = 4, dx = 2.0 })
	assert(qOk == false and qErr == "queue_full")

	local pre = clientBatch:GetStats()
	assert(pre.queued == 3 and pre.dropped == 1 and pre.flushes == 0)

	-- Heartbeat fires automatic flush of all 3 items in a single wire firing
	sim.now = 0.016
	sim.heartbeat:Fire()
	assert(wireFires == 1 and #delivered == 3)
	assert(delivered[1].seq == 1 and delivered[2].seq == 2 and delivered[3].seq == 3)

	local post = clientBatch:GetStats()
	assert(post.queued == 0)
	assert(post.flushes == 1)
	assert(post.itemsSent == 3)
	assert(post.dropped == 1)
	assert(post.lastBatchSize == 3)
	assert(post.maxBatchSize == 3)
	assert(post.lastFlushTime == 0.016)

	-- Test overflow = "drop_oldest"
	local oldestBatch = Net.BatchEvent("InputDelta", { maxQueue = 2, overflow = "drop_oldest" })
	oldestBatch:Push({ seq = 10, dx = 1 })
	oldestBatch:Push({ seq = 11, dx = 2 })
	oldestBatch:Push({ seq = 12, dx = 3 })
	assert(oldestBatch:Flush() == 2)
	assert(oldestBatch:GetStats().dropped == 1)
	assert(delivered[4].seq == 11 and delivered[5].seq == 12)

	-- Test overflow = "flush"
	local autoFlushBatch = Net.BatchEvent("InputDelta", { maxQueue = 2, overflow = "flush" })
	autoFlushBatch:Push({ seq = 20, dx = 1 })
	autoFlushBatch:Push({ seq = 21, dx = 2 })
	autoFlushBatch:Push({ seq = 22, dx = 3 }) -- auto-flushes {20, 21}, queues 22
	local s = autoFlushBatch:GetStats()
	assert(s.flushes == 1 and s.itemsSent == 2 and s.queued == 1)
	assert(autoFlushBatch:Flush() == 1)
	assert(autoFlushBatch:GetStats().flushes == 2 and autoFlushBatch:GetStats().itemsSent == 3)

	clientBatch:Destroy()
	oldestBatch:Destroy()
	autoFlushBatch:Destroy()
	Net.Reset()
end

--------------------------------------------------------------------------------
-- Run all tests
--------------------------------------------------------------------------------

runTest("RateLimiter allows up to bucket capacity", test_rate_limiter_allows_up_to_capacity)
runTest("RateLimiter refills tokens over elapsed time", test_rate_limiter_refills_over_time)
runTest("RateLimiter isolates keys into separate buckets", test_rate_limiter_keys_are_independent)
runTest("RateLimiter Reset restores full capacity", test_rate_limiter_reset)
runTest("RateLimiter Remaining and Clear track state", test_rate_limiter_remaining_and_clear)
runTest("Middleware executes in onion order", test_middleware_runs_in_order)
runTest("Middleware short-circuits when next is omitted", test_middleware_can_short_circuit)
runTest("Middleware compose handles empty list", test_middleware_empty_list_calls_handler_directly)
runTest("Middleware.validate checks schemas, ranges, arrays, NaN, and strict keys", test_middleware_validate_schema_and_helpers)
runTest("Net.Event enforces per-player rate limits and delivers client events", test_net_event_rate_limiting_and_client_delivery)
runTest("Net.Event rejects malformed payloads via Middleware.validate", test_net_event_middleware_validate_rejection)
runTest("Net.Function Invoke handles responses and timeouts", test_net_function_invoke_response_and_timeout)
runTest("Net.BatchEvent batches flushes, enforces maxQueue, and records stats", test_net_batch_event_full)

print(string.format("\n%d/%d tests passed", passed, total))
