-- Token bucket rate limiter, keyed by whatever you want (a player's
-- UserId, a string, anything hashable as a table key). Pure logic, no
-- Roblox dependency, so it's usable and testable outside Studio too.

local RateLimiter = {}
RateLimiter.__index = RateLimiter

function RateLimiter.new(maxTokens, refillPerSecond)
	assert(type(maxTokens) == "number" and maxTokens > 0, "maxTokens must be positive")
	assert(type(refillPerSecond) == "number" and refillPerSecond > 0, "refillPerSecond must be positive")
	return setmetatable({
		maxTokens = maxTokens,
		refillPerSecond = refillPerSecond,
		buckets = {},
	}, RateLimiter)
end

function RateLimiter:_bucket(key, now)
	local bucket = self.buckets[key]
	if not bucket then
		bucket = { tokens = self.maxTokens, lastRefill = now }
		self.buckets[key] = bucket
	end
	return bucket
end

function RateLimiter:_refill(bucket, now)
	local elapsed = now - bucket.lastRefill
	if elapsed > 0 then
		bucket.tokens = math.min(self.maxTokens, bucket.tokens + elapsed * self.refillPerSecond)
		bucket.lastRefill = now
	end
end

-- now: a monotonically increasing seconds value (os.clock() or tick() on
-- Roblox). Passed in rather than read internally so this stays testable
-- without sleeping in a test suite.
function RateLimiter:TryConsume(key, now, cost)
	now = now or os.clock()
	cost = cost or 1
	assert(cost >= 0, "cost must be non-negative")
	local bucket = self:_bucket(key, now)
	self:_refill(bucket, now)
	if bucket.tokens >= cost then
		bucket.tokens = bucket.tokens - cost
		return true
	end
	return false
end

function RateLimiter:Remaining(key, now)
	now = now or os.clock()
	local bucket = self.buckets[key]
	if not bucket then
		return self.maxTokens
	end
	self:_refill(bucket, now)
	return bucket.tokens
end

function RateLimiter:Reset(key)
	self.buckets[key] = nil
end

function RateLimiter:Clear()
	self.buckets = {}
end

return RateLimiter
