-- Token bucket rate limiter, keyed by whatever you want (a player's
-- UserId, a string, anything hashable as a table key). Pure logic, no
-- Roblox dependency, so it's usable and testable outside Studio too.

local RateLimiter = {}
RateLimiter.__index = RateLimiter

function RateLimiter.new(maxTokens, refillPerSecond)
	assert(maxTokens > 0, "maxTokens must be positive")
	assert(refillPerSecond > 0, "refillPerSecond must be positive")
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

-- now: a monotonically increasing seconds value (os.clock() or tick() on
-- Roblox). Passed in rather than read internally so this stays testable
-- without sleeping in a test suite.
function RateLimiter:TryConsume(key, now, cost)
	cost = cost or 1
	local bucket = self:_bucket(key, now)
	local elapsed = now - bucket.lastRefill
	if elapsed > 0 then
		bucket.tokens = math.min(self.maxTokens, bucket.tokens + elapsed * self.refillPerSecond)
		bucket.lastRefill = now
	end
	if bucket.tokens >= cost then
		bucket.tokens = bucket.tokens - cost
		return true
	end
	return false
end

function RateLimiter:Reset(key)
	self.buckets[key] = nil
end

return RateLimiter
