-- Covers RateLimiter and Middleware, the two engine-independent pieces.
-- Net.lua touches Instance.new/game:GetService/RunService and can only be
-- exercised inside Roblox Studio -- it is not covered here.
-- Runnable under lua5.1 or luau: lua5.1 test.lua

local RateLimiter = require("RateLimiter")
local Middleware = require("Middleware")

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

test_rate_limiter_allows_up_to_capacity()
test_rate_limiter_refills_over_time()
test_rate_limiter_keys_are_independent()
test_rate_limiter_reset()
test_middleware_runs_in_order()
test_middleware_can_short_circuit()
test_middleware_empty_list_calls_handler_directly()

print("ok")
