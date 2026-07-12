# luau-net

A networking layer over `RemoteEvent`/`RemoteFunction` for Roblox: a
middleware pipeline, a token-bucket rate limiter, request/response over
`RemoteFunction`, and a buffered event for high-frequency traffic.

## Overview

Firing a bare `RemoteEvent` works until you need per-player rate limiting,
input validation, or logging on every endpoint, at which point most
projects end up copy-pasting the same three checks into every handler.
This wraps that pattern once:

```lua
local Net = require(ReplicatedStorage.Net)

local Ping = Net.Event("Ping")
Ping:UseRateLimit(10, 2) -- 10 tokens, refilling at 2/sec, per player
Ping:Use(function(next, player, payload)
	if typeof(payload) ~= "table" then
		return -- drop malformed payloads before they reach the handler
	end
	return next(player, payload)
end)
Ping:OnServerEvent(function(player, payload)
	print(player.Name, "pinged", payload)
end)
```

Request/response over `RemoteFunction`:

```lua
local GetInventory = Net.Function("GetInventory")
GetInventory:OnServerInvoke(function(player)
	return { items = {} }
end)

-- client
local inventory = GetInventory:InvokeServer()
```

Buffered events batch many `FireServer` calls into one firing per
`Heartbeat`, for high-frequency traffic like input deltas where per-call
remote overhead adds up:

```lua
local Movement = Net.BufferedEvent("Movement")
Movement:Push({ x = 1, z = 0 })  -- queued, not sent yet
-- flushes automatically once per Heartbeat on the client
```

## Install

Drop `Net.lua`, `Middleware.lua`, and `RateLimiter.lua` into the same
folder (e.g. `ReplicatedStorage.Net`) as sibling `ModuleScript`s -- `Net.lua`
requires the other two as `script.Parent.Middleware` /
`script.Parent.RateLimiter`.

## What's tested here, and what isn't

`RateLimiter.lua` and `Middleware.lua` hold all of the actual logic (token
bucket refill math, pipeline ordering, short-circuiting) and are pure
Lua with no Roblox dependency, so `test.lua` runs them for real under
plain Lua (`lua5.1 test.lua`).

`Net.lua` is the thin wrapper around `Instance.new`, `game:GetService`,
and `RemoteEvent`/`RemoteFunction`/`RunService.Heartbeat`. None of that
exists outside the engine, so this repo cannot execute it -- it's checked
for syntax validity only and otherwise Studio-tested.

## License

MIT, see `LICENSE`.
