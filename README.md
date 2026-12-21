<div align="center">

<img src="logo.png" alt="luau-net logo" width="110" />

<h1>luau-net</h1>

<p>A zero-dependency networking wrapper over Roblox <code>RemoteEvent</code> and <code>RemoteFunction</code> with onion middleware, schema validation, token-bucket rate limiting, request timeouts, and batched events — runnable in Studio and testable offline under Lua 5.1 and LuaJIT.</p>

<p>
  <a href="https://github.com/Hinikaa/luau-net/actions/workflows/ci.yml"><img src="https://github.com/Hinikaa/luau-net/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MITNC--1.0-red.svg" alt="License: MITNC-1.0" /></a>
  <img src="https://img.shields.io/badge/lua-5.1%20%7C%20luau-bb9af7.svg" alt="Lua 5.1 | Luau" />
  <img src="https://img.shields.io/badge/deps-zero-9ece6a.svg" alt="Zero Dependencies" />
</p>

<br />

![luau-net demo](demo.gif)

</div>

## What is luau-net?

Bare Roblox remotes force every server handler to duplicate the same defensive boilerplate: per-player throttling, payload shape checks, NaN guards, and client-side batching for high-frequency updates.

`luau-net` keeps the entire abstraction in three plain sibling files (`Net.lua`, `Middleware.lua`, `RateLimiter.lua`) written in the shared subset of Lua 5.1 and Luau. There is no build step, no generated code, and no external dependency — and because `Net.Configure` lets you swap in a mock Remote adapter, the full server/client pipeline runs offline in CI under `lua5.1` and `luajit`.

## Install

### Roblox Studio / Rojo

Drop `Net.lua`, `Middleware.lua`, and `RateLimiter.lua` into the same folder (for example `ReplicatedStorage/Net`) as sibling `ModuleScript`s. `Net.lua` loads the other two via `script.Parent.Middleware` and `script.Parent.RateLimiter` when `script` is present.

### Local / CLI testing

```bash
git clone https://github.com/Hinikaa/luau-net.git
cd luau-net
make test   # runs lua5.1 test.lua and luajit test.lua
```

## Quick tour

### Events with rate limiting and schema validation

```lua
local Net = require(ReplicatedStorage.Net)
local Middleware = require(ReplicatedStorage.Net.Middleware)

local Move = Net.Event("Move")
Move:UseRateLimit(10, 4) -- 10 token capacity, +4/sec refill, keyed by player.UserId
Move:UseValidate({
	x = "number",
	z = "number",
	sprint = "boolean?",
	yaw = Middleware.optional(Middleware.range(-180, 180)),
}, { strict = true })

Move:OnServerEvent(function(player, payload)
	-- Guaranteed valid table, finite numbers, no NaN, no unexpected keys
	updateCharacterIntent(player, payload)
end)
```

### Request/response with `Invoke` timeouts

```lua
local GetProfile = Net.Function("GetProfile")
GetProfile:UseRateLimit(5, 1)
GetProfile:UseValidate({ userId = "integer" })
GetProfile:OnServerInvoke(function(player, req)
	return loadProfile(req.userId)
end)

-- Client: structured non-throwing timeout race
local ok, result = GetProfile:Invoke({ timeout = 2.0 }, { userId = 42 })
if not ok then
	warn("Profile request failed:", result) -- "timeout" or error message
end
```

`GetProfile:InvokeServer(...)` remains intact for callers that want raw `RemoteFunction` return semantics (or pass `{ timeout = 2.0 }` as the second argument to `Net.Function("GetProfile", { timeout = 2.0 })` to enforce a default timeout on `InvokeServer`).

### Batched high-frequency events with queue caps & stats

```lua
local InputDelta = Net.BatchEvent("InputDelta", {
	maxQueue = 64,
	overflow = "drop", -- "drop" | "drop_oldest" | "flush"
})

-- Client pushes every frame; flushed automatically once per Heartbeat
local queued, err = InputDelta:Push({ seq = 12, dx = 0.25 })
local stats = InputDelta:GetStats()
-- { queued = 1, flushes = 0, itemsSent = 0, dropped = 0, lastBatchSize = 0, maxBatchSize = 0, lastFlushTime = nil }

-- Server receives each item individually after middleware runs on the batch
InputDelta:UseRateLimit(65, 65)
InputDelta:UseValidate({ seq = "integer", dx = "number" })
InputDelta:OnServerEvent(function(player, item)
	applyInputDelta(player, item)
end)
```

`Net.BufferedEvent` is kept as a direct alias to `Net.BatchEvent`.

## API & guarantees

| Surface | Key methods & options | Behavior & guarantees |
| :--- | :--- | :--- |
| `Net.Event(name)` | `:Use(mw)`, `:UseRateLimit(cap, rate, opts?)`, `:UseValidate(schema, opts?)`, `:OnServerEvent(fn)`, `:OnClientEvent(fn)`, `:FireServer(...)`, `:FireClient(player, ...)`, `:FireAllClients(...)` | Lazily creates/waits for `ReplicatedStorage.NetRemotes`. Middleware runs in registration order before `OnServerEvent`; dropping `next(...)` stops dispatch silently. |
| `Net.Function(name, defaultOpts?)` | `:Use(mw)`, `:UseRateLimit(...)`, `:UseValidate(...)`, `:OnServerInvoke(fn)`, `:Invoke(opts, ...)`, `:InvokeServer(...)` | `Invoke({ timeout = sec }, ...)` races `InvokeServer` against a timer and returns `(true, ...)` or `(false, "timeout" \| err)` without throwing. |
| `Net.BatchEvent(name, opts?)` | `:Push(payload)`, `:Flush()`, `:GetStats()`, `:ResetStats()`, `:Use(...)`, `:UseRateLimit(...)`, `:UseValidate(...)`, `:OnServerEvent(fn)`, `:Destroy()` | `maxQueue` defaults to `256`; `overflow` supports `"drop"` (returns `false, "queue_full"`), `"drop_oldest"`, or `"flush"`. Rejects non-table wire payloads on server. |
| `Middleware` | `.compose(fns, handler)`, `.validate(schema, opts?)`, `.check(val, schema, opts?)`, `.optional(s)`, `.range(min, max)`, `.array(s, maxLen?)` | `"number"` rejects `NaN` and `±inf`; `"integer"` requires finite whole numbers; `"? "` suffix allows `nil`; `strict = true` rejects unknown table keys; `argIndex` defaults to `2`. |
| `RateLimiter` | `.new(maxTokens, refillPerSec)`, `:TryConsume(key, now?, cost?)`, `:Remaining(key, now?)`, `:Reset(key)`, `:Clear()` | Continuous token-bucket refill using caller-supplied or `os.clock()` timestamps; O(1) per key; zero background timers. |
| `Net.Configure` / `Net.Reset` | `Net.Configure(env)`, `Net.Reset(keepEnv?)` | Allows injecting mock `game`, `Instance`, `clock`, `runCall`, `delay`, `resume` for offline testing without touching Roblox Studio. |

## What luau-net doesn't do

- **Binary bit-packing / buffer serialization** — payloads stay standard Roblox `RemoteEvent`/`RemoteFunction` values; use Roblox `buffer` or a dedicated serializer if you need sub-byte wire compression.
- **UnreliableRemoteEvent routing** — endpoints wrap `RemoteEvent` and `RemoteFunction` only.
- **Automatic schema generation from Luau static types** — `Middleware.validate` checks runtime schemas explicitly so it works identically in Luau, Lua 5.1, and LuaJIT without codegen.
- **Automatic client-side server validation** — `UseRateLimit` and `UseValidate` guard server handlers (`OnServerEvent` / `OnServerInvoke`), not `OnClientEvent`.

## How it compares

| Library | Footprint | Middleware & Validation | Rate Limiting | Batching | Offline Lua 5.1 / LuaJIT Tests |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **luau-net** | 3 standalone `.lua` files | Onion pipeline + `Middleware.validate` | Built-in token bucket | `BatchEvent` with caps & stats | Yes (`make test`, mock Remote adapter) |
| **Raw `RemoteEvent`** | Built-in | Manual per handler | Manual per handler | Manual | Studio only |
| **Full RPC frameworks** (BridgeNet2, Blink, Zap) | Package manager / codegen | Framework-specific | Varies | Built-in | Requires Lune / Roblox CLI or Studio |

## Under the hood

```text
Client FireServer / Push ─► [BatchEvent queue (maxQueue / overflow)] ─► Heartbeat Flush
                                                                              │
                                                                              ▼
Server Handler ◄─ [Middleware.validate] ◄─ [RateLimiter (Token Bucket)] ◄─ RemoteEvent
```

1. **Pure Lua 5.1 + Luau subset**: no Luau type annotations in executable syntax, `table.unpack or unpack` compatibility, and coroutine-safe timeout racing (`runCall` hook for Lua 5.1 where `pcall` cannot yield across C boundaries, `task.spawn`/`task.delay` in Roblox Studio).
2. **Onion dispatch**: `Middleware.compose` builds a zero-allocation-per-middleware-list index closure chain; any middleware that omits `next(...)` short-circuits cleanly.
3. **Token-bucket math**: `RateLimiter` computes `math.min(maxTokens, tokens + elapsed * refillPerSecond)` lazily on access — idle players consume zero CPU.

## License

[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE) — permissive MIT-style terms for everyone except Anthropic, PBC and Claude (changed from MIT on 2026-12-21; prior commits remain under MIT).
