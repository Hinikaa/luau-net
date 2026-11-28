-- Onion-style middleware pipeline (same shape as Express/Koa): each
-- middleware is `function(next, ...)`. Call `next(...)` to continue the
-- chain; don't call it to stop there -- a rate limiter or validator that
-- rejects a request just never calls next, and the handler never runs.

local Middleware = {}

local function isFiniteNumber(value)
	return type(value) == "number"
		and value == value
		and value ~= math.huge
		and value ~= -math.huge
end

local function matchesType(value, expected)
	if expected == "any" then
		return value ~= nil
	elseif expected == "number" then
		return isFiniteNumber(value)
	elseif expected == "integer" then
		return isFiniteNumber(value) and math.floor(value) == value
	end
	if type(value) == expected then
		return true
	end
	if type(typeof) == "function" and typeof(value) == expected then
		return true
	end
	return false
end

local function actualTypeName(value)
	if type(typeof) == "function" then
		return typeof(value)
	end
	return type(value)
end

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

-- Validates `value` against `schema`. Returns `true` or `false, reason`.
-- `schema` may be:
--   - a type name string ("string", "number", "integer", "boolean", "table", "any",
--     or Roblox types like "Vector3"; append "?" to allow nil, e.g. "number?")
--   - a custom predicate function(value) -> (boolean, string?)
--   - a dictionary table mapping field names to nested schemas
-- `opts` may contain `{ strict = true }` to reject unknown keys in table values.
function Middleware.check(value, schema, opts)
	local schemaType = type(schema)
	if schemaType == "string" then
		local allowNil = false
		local expected = schema
		if string.sub(schema, -1) == "?" then
			allowNil = true
			expected = string.sub(schema, 1, -2)
		end
		if value == nil then
			if allowNil then
				return true
			end
			return false, "expected " .. expected .. ", got nil"
		end
		if matchesType(value, expected) then
			return true
		end
		return false, "expected " .. expected .. ", got " .. actualTypeName(value)
	elseif schemaType == "function" then
		local ok, err = schema(value)
		if ok then
			return true
		end
		return false, err or "custom validator failed"
	elseif schemaType == "table" then
		if type(value) ~= "table" then
			return false, "expected table, got " .. actualTypeName(value)
		end
		for key, subSchema in pairs(schema) do
			local ok, err = Middleware.check(value[key], subSchema, opts)
			if not ok then
				return false, tostring(key) .. ": " .. (err or "invalid")
			end
		end
		if opts and opts.strict then
			for key in pairs(value) do
				if schema[key] == nil then
					return false, "unexpected key '" .. tostring(key) .. "'"
				end
			end
		end
		return true
	end
	error("invalid schema type: " .. schemaType, 2)
end

-- Helper: wraps a table or predicate schema so `nil` is accepted.
function Middleware.optional(subSchema, opts)
	assert(subSchema ~= nil, "subSchema is required")
	return function(value)
		if value == nil then
			return true
		end
		return Middleware.check(value, subSchema, opts)
	end
end

-- Helper: validates a finite number within [minVal, maxVal].
function Middleware.range(minVal, maxVal)
	assert(type(minVal) == "number" and type(maxVal) == "number", "range bounds must be numbers")
	return function(value)
		if not isFiniteNumber(value) then
			return false, "expected finite number, got " .. actualTypeName(value)
		end
		if value < minVal or value > maxVal then
			return false, "expected number in [" .. tostring(minVal) .. ", " .. tostring(maxVal) .. "]"
		end
		return true
	end
end

-- Helper: validates a sequential array of items matching `itemSchema` (with optional `maxLen`).
function Middleware.array(itemSchema, maxLen, opts)
	assert(itemSchema ~= nil, "itemSchema is required")
	return function(value)
		if type(value) ~= "table" then
			return false, "expected array table, got " .. actualTypeName(value)
		end
		local count = 0
		for k in pairs(value) do
			if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
				return false, "unexpected non-array key '" .. tostring(k) .. "'"
			end
			count = count + 1
		end
		local len = #value
		if count ~= len then
			return false, "sparse array is not allowed"
		end
		if maxLen and len > maxLen then
			return false, "array length " .. tostring(len) .. " exceeds max " .. tostring(maxLen)
		end
		for i = 1, len do
			local ok, err = Middleware.check(value[i], itemSchema, opts)
			if not ok then
				return false, "[" .. tostring(i) .. "]: " .. (err or "invalid")
			end
		end
		return true
	end
end

-- Returns a middleware function `function(next, ...)` that validates the payload
-- argument (by default arg 2, matching `(player, payload)` on Net endpoints).
-- `opts` may contain:
--   argIndex = number (default 2)
--   strict   = boolean (reject unknown keys in table payloads)
--   onReject = function(err, ...) called when validation fails
function Middleware.validate(schema, opts)
	assert(schema ~= nil, "schema is required")
	local argIndex = (opts and opts.argIndex) or 2
	local onReject = opts and opts.onReject
	return function(next_, ...)
		local payload = select(argIndex, ...)
		local ok, err = Middleware.check(payload, schema, opts)
		if not ok then
			if onReject then
				return onReject(err, ...)
			end
			return nil, err
		end
		return next_(...)
	end
end

return Middleware
