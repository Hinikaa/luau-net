-- Onion-style middleware pipeline (same shape as Express/Koa): each
-- middleware is `function(next, ...)`. Call `next(...)` to continue the
-- chain; don't call it to stop there -- a rate limiter or validator that
-- rejects a request just never calls next, and the handler never runs.

local Middleware = {}

function Middleware.compose(fns, finalHandler)
	return function(...)
		local index = 0
		local function dispatch(...)
			index = index + 1
			local fn = fns[index]
			if not fn then
				if finalHandler then
					return finalHandler(...)
				end
				return
			end
			return fn(dispatch, ...)
		end
		return dispatch(...)
	end
end

return Middleware
