--[[
    Cookie Farmer - standalone rewrite of the Cookie Factory logic from above.lua
    No hub, no key system, no UI library. Edit Config below (or change it live
    through getgenv().CookieFarmer.Config) and run.

    What changed vs. the hub version
      * Buying no longer freezes for up to 6s after every purchase. After a buy it
        asks for a fresh snapshot after 0.25s and carries on the moment it arrives.
      * Several different things can be bought per snapshot (cookies are tracked
        locally), and workers can be bought in bulk.
      * Buying is planned over the WHOLE run, not one step at a time. On every new
        snapshot it simulates the route to the rebirth target: each possible first
        move (worker bundle, upgrade, recipe - affordable or not, or just waiting)
        is followed by a simulated run of sensible follow-up buys until the goal.
        The first move with the shortest simulated total time wins, so cheap
        purchases that compound beat saving for something big, and vice versa.
        It buys everything in the route that is already affordable in one go.
        No fixed timers or thresholds are involved.
      * Daily orders / modifier picks only run when a new snapshot arrives.
      * Clicks are spread evenly every frame instead of in bursts.
      * Golden cookies are claimed faster.

    Stop it with:  getgenv().CookieFarmer.Stop()
]]

local Config = {
    Clicking        = true,   -- send cookie clicks
    ClicksPerSecond = 29,     -- 1-30 (hard-capped at 30 like the hub)
    CatchGolden     = true,   -- claim golden cookies
    ClaimDaily      = true,   -- claim completed daily orders

    AutoBuy         = true,   -- master switch for buying
    BuyRecipes      = true,
    BuyUpgrades     = true,
    BuyWorkers      = true,
    MaxBulk         = 25,     -- largest worker bundle the planner may consider (1 = never bulk)

    PickModifier    = "Off",  -- modifier id to pick when offered, or "Off"

    AutoRebirth     = true,   -- resets the factory (irreversible) - also defines the planner's goal
    StopAtRebirth   = 0,      -- 0 = no limit

    ShowStatus      = true,   -- small status box in the top-left
}

------------------------------------------------------------------------------
-- Setup
------------------------------------------------------------------------------
if game.GameId ~= 10769787444 then
    warn("[CookieFarmer] This script is for a different game.")
    return
end
if not game:IsLoaded() then
    game.Loaded:Wait()
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local player = Players.LocalPlayer
local env = (type(getgenv) == "function" and getgenv()) or _G

if type(env.CookieFarmer) == "table" and type(env.CookieFarmer.Stop) == "function" then
    pcall(env.CookieFarmer.Stop)
end
if type(env.CookieFarmerConfig) == "table" then
    for k, v in pairs(env.CookieFarmerConfig) do
        Config[k] = v
    end
end

local function waitPath(root, ...)
    local node = root
    for _, name in ipairs({ ... }) do
        node = node and node:WaitForChild(name, 10)
    end
    return node
end

local function safeRequire(inst)
    if not inst then
        return nil
    end
    local ok, res = pcall(require, inst)
    return ok and res or nil
end

local sharedFolder = ReplicatedStorage:WaitForChild("Shared")
local Remotes = safeRequire(sharedFolder:WaitForChild("Remotes"))
if not Remotes then
    warn("[CookieFarmer] Could not load Remotes.")
    return
end
local CookieConfig = safeRequire(waitPath(sharedFolder, "Config", "CookieConfig"))
local CookieRules = safeRequire(waitPath(player, "PlayerScripts", "Client", "Controllers", "CookieRules"))
if type(CookieConfig) ~= "table" or type(CookieRules) ~= "table" then
    warn("[CookieFarmer] CookieConfig/CookieRules missing - buying and daily orders are disabled.")
    CookieConfig, CookieRules = nil, nil
end

local remoteCache = {}
local function remote(name)
    local cached = remoteCache[name]
    if cached then
        return cached
    end
    local ok, r = pcall(function()
        return Remotes.get(Remotes[name])
    end)
    if ok and r then
        remoteCache[name] = r
        return r
    end
    return nil
end

local function short(n)
    n = tonumber(n) or 0
    local units = { { 1e12, "T" }, { 1e9, "B" }, { 1e6, "M" }, { 1e3, "K" } }
    for _, u in ipairs(units) do
        if n >= u[1] then
            return string.format("%.2f%s", n / u[1], u[2])
        end
    end
    return tostring(math.floor(n))
end

local function listOf(section)
    return type(section) == "table" and type(section.List) == "table" and section.List or {}
end

------------------------------------------------------------------------------
-- State
------------------------------------------------------------------------------
local running = true
local conns = {}

local snap = nil           -- latest CookieState snapshot from the server
local snapAt = 0           -- os.clock() when it arrived
local clicksSince = 0      -- clicks sent since that snapshot
local used = {}            -- items already bought this snapshot (prices are stale)
local dirty = false        -- new snapshot arrived: run logic immediately
local awaiting = false     -- bought something, waiting for a fresh snapshot
local buyAt = 0
local nextOpen = 0
local nextDaily = 0
local nextModifier = 0
local nextRebirth = 0
local dailySent = {}
local lastError, lastErrorAt = nil, 0

local stats = { Clicks = 0, Bought = 0, Golden = 0, Rebirths = 0 }
local workerMult, learnedOnce, learn = 1, false, nil  -- learned effective multiplier on worker cps
local saveInfo = nil       -- text about what we're saving for
local rebirthWhy = nil

local MIN_ROUNDTRIP = 0.1  -- a snapshot received sooner than this after a buy is probably older than the buy

local function cookiesNow(now)
    if not snap then
        return 0
    end
    return (snap.cookies or 0) + (snap.cps or 0) * (now - snapAt) + clicksSince * (snap.clickValue or 1)
end

local function income()
    if not snap then
        return 0
    end
    local perClick = 0
    if Config.Clicking then
        perClick = math.clamp(Config.ClicksPerSecond, 1, 30) * (snap.clickValue or 1)
    end
    return (snap.cps or 0) + perClick
end

local function openFactory(now, gap)
    local r = remote("CookieOpen")
    if r and now >= nextOpen then
        nextOpen = now + gap
        r:FireServer()
    end
end

------------------------------------------------------------------------------
-- Server events
------------------------------------------------------------------------------
local function listen(name, fn)
    local r = remote(name)
    if r then
        conns[#conns + 1] = r.OnClientEvent:Connect(fn)
    end
end

listen("CookieState", function(state)
    if type(state) ~= "table" then
        return
    end
    local now = os.clock()
    if learn and awaiting and now - buyAt >= MIN_ROUNDTRIP and type(state.cps) == "number" and learn.base > 0 then
        local ratio = (state.cps - learn.preCps) / learn.base
        if ratio > 0 and ratio < 1e7 then
            workerMult = learnedOnce and (workerMult * 0.5 + ratio * 0.5) or ratio
            learnedOnce = true
        end
        learn = nil
    end
    snap, snapAt, clicksSince = state, now, 0
    used = {}
    dirty = true
    if awaiting and now - buyAt >= MIN_ROUNDTRIP then
        awaiting = false
    end
end)

listen("CookieOpenResult", function(ok, _, message)
    if ok ~= true and type(message) == "string" then
        local now = os.clock()
        if message ~= lastError or now - lastErrorAt > 10 then
            warn("[CookieFarmer] " .. message)
        end
        lastError, lastErrorAt = message, now
    end
end)

listen("CookieBoostSpawn", function(id, lifetime)
    if not (Config.CatchGolden and type(id) == "number") then
        return
    end
    local delay = math.min(0.4 + math.random() * 0.8, math.max(0.3, (tonumber(lifetime) or 13) - 1))
    task.delay(delay, function()
        if not running then
            return
        end
        local claim = remote("CookieBoostClaim")
        if claim then
            claim:FireServer(id)
            stats.Golden = stats.Golden + 1
        end
    end)
end)

------------------------------------------------------------------------------
-- Clicking
------------------------------------------------------------------------------
-- The game's own CookieState controller has a "live" click function. Same
-- lookup the hub used: require the module, then find the *other* table in the
-- GC that has the same function names (that is the game's real instance).
local liveState, liveTried = nil, false
local function getLive()
    if liveTried then
        return liveState
    end
    liveTried = true
    local ok, found = pcall(function()
        local controllers = waitPath(player, "PlayerScripts", "Client", "Controllers")
        local mod = controllers and controllers:WaitForChild("CookieState", 5)
        if not mod then
            return nil
        end
        local okReq, req = pcall(require, mod)
        if not okReq or type(req) ~= "table" then
            req = nil
        end
        local best = req
        if type(getgc) == "function" then
            local sig = { "click", "rebirthReady", "workbenchAllowsRebirth", "cookies" }
            for _, t in ipairs(getgc(true)) do
                if type(t) == "table" and t ~= req then
                    local match = true
                    for _, fname in ipairs(sig) do
                        if type(rawget(t, fname)) ~= "function" then
                            match = false
                            break
                        end
                    end
                    if match then
                        best = t
                        break
                    end
                end
            end
        end
        return best
    end)
    if ok and type(found) == "table" and type(rawget(found, "click")) == "function" and type(rawget(found, "get")) == "function" then
        liveState = found
    end
    return liveState
end

local function doClick()
    local live = getLive()
    local fallback = true
    if live then
        local ok, haveState, result = pcall(function()
            if live.get() == nil then
                return false, false
            end
            return true, live.click()
        end)
        if ok and haveState then
            fallback = false
            if result then
                stats.Clicks = stats.Clicks + 1
                clicksSince = clicksSince + 1
            end
            -- result == false: the game throttled this click itself, send nothing
        end
    end
    if fallback then
        local r = remote("CookieClick")
        if r then
            r:FireServer()
            stats.Clicks = stats.Clicks + 1
            clicksSince = clicksSince + 1
        end
    end
end

task.spawn(function()
    local budget, last = 0, os.clock()
    while running do
        task.wait()
        local now = os.clock()
        local dt = now - last
        last = now
        if Config.Clicking and snap then
            local cps = math.clamp(Config.ClicksPerSecond, 1, 30)
            budget = math.min(budget + dt * cps, math.max(4, cps))
            local n = math.floor(budget)
            if n > 0 then
                budget = budget - n
                for _ = 1, n do
                    if not running then
                        break
                    end
                    doClick()
                end
            end
        else
            budget = 0
        end
    end
end)

------------------------------------------------------------------------------
-- Buying
------------------------------------------------------------------------------
local BULK_LADDER = { 1, 2, 5, 10, 25, 50 }
local PLAN_UNITS = 40       -- how many future units of each worker are priced exactly
local MAX_SIM_STEPS = 250   -- follow-up purchases simulated after the first move
local TOP_FIRST_MOVES = 14  -- first moves that get a full simulation

local plan = nil

local function numField(def, ...)
    for _, name in ipairs({ ... }) do
        local v = tonumber(def[name])
        if v then
            return v
        end
    end
    return nil
end

local function clickIncome()
    if not (Config.Clicking and snap) then
        return 0
    end
    return math.clamp(Config.ClicksPerSecond, 1, 30) * (snap.clickValue or 1)
end

-- Goal = cookies still to bake this run before a rebirth is possible.
local function goalRemaining(now)
    if not (Config.AutoRebirth and snap) then
        return nil
    end
    local need = CookieConfig and CookieConfig.Game and CookieConfig.Game.RebirthMinWorkbenchTier or 2
    if (tonumber(player:GetAttribute("WorkbenchTier")) or 0) < need then
        return nil
    end
    if Config.StopAtRebirth > 0 and (snap.rebirths or 0) >= Config.StopAtRebirth then
        return nil
    end
    if type(snap.rebirthNeed) ~= "number" then
        return nil
    end
    local earned = (snap.runEarned or 0) + math.max(0, cookiesNow(now) - (snap.cookies or 0))
    return snap.rebirthNeed - earned
end

-- Price of the i-th next unit of a worker; beyond the priced range it keeps
-- extending with the last observed growth ratio.
local function unitCost(P, i)
    local m = P.marg
    while #m < i do
        local n = #m
        local r = 1.15
        if n >= 2 and m[n - 1] > 0 then
            r = math.max(1, m[n] / m[n - 1])
        end
        m[n + 1] = m[n] * r
    end
    return m[i]
end

-- Prices come from the game's own rules with unlimited cookies, so unaffordable
-- items are priced too. Marginal price of unit k = total(k) - total(k-1).
local function buildProducer(def)
    local ok, st, _, p1 = pcall(CookieRules.producer, snap, def, math.huge, 1)
    if not (ok and st == "buy" and type(p1) == "number" and p1 > 0 and (def.cps or 0) > 0) then
        return nil
    end
    local ok2, st2, _, p2 = pcall(CookieRules.producer, snap, def, math.huge, 2)
    local perUnit = not (ok2 and st2 == "buy" and type(p2) == "number" and p2 >= 1.5 * p1)
    local totals = { [0] = 0, p1 }
    for k = 2, PLAN_UNITS do
        local okk, stk, _, pk = pcall(CookieRules.producer, snap, def, math.huge, k)
        if not (okk and stk == "buy" and type(pk) == "number") then
            break
        end
        totals[k] = perUnit and pk * k or pk
    end
    local marg = {}
    for k = 1, #totals do
        marg[k] = math.max(totals[k] - totals[k - 1], 1e-9)
    end
    return { def = def, id = def.id, key = "producer:" .. tostring(def.id), marg = marg }
end

-- Upgrade/recipe effect: {mult=} multiplies worker output, {flat=} adds cps.
-- Unlisted effects are assumed as good per cookie as the best worker.
local function itemEffect(def, price, bestRatio)
    local m = numField(def, "cpsMult", "cpsMultiplier", "cpsMul", "mult", "multiplier", "mul")
    if m and m > 1 then
        return { mult = m }
    end
    local flat = numField(def, "cps", "addCps")
    if flat and flat > 0 then
        return { flat = flat * workerMult }
    end
    local cm = numField(def, "clickMult", "clickMultiplier", "clickMul")
    if cm and cm > 1 and Config.Clicking then
        return { flat = clickIncome() * (cm - 1) }
    end
    return { flat = math.max(price * bestRatio, 1e-6) }
end

local function itemGain(it, cpsPart)
    if it.mult then
        return cpsPart * (it.mult - 1)
    end
    return it.flat
end

-- Simulate the run: do `first`, then keep making the buy with the shortest
-- payback (as long as it still gets us to the goal sooner) until the goal.
-- Returns total time to goal and, if asked, the list of purchases made.
local function rollout(world, first, cookies, cpsPart, clickRate, remaining, wm, record)
    local t = 0
    local rate = cpsPart + clickRate
    local idx, taken = {}, {}
    local steps = record and {} or nil
    for pi = 1, #world.producers do
        idx[pi] = 0
    end

    local function spend(cost)
        local wait = 0
        if cost > cookies then
            wait = (cost - cookies) / rate
        end
        if remaining <= rate * wait then
            t = t + remaining / rate
            remaining = 0
            return false
        end
        t = t + wait
        remaining = remaining - rate * wait
        cookies = cookies + rate * wait - cost
        return true
    end

    local function buyProducer(pi, n)
        local P = world.producers[pi]
        local cost = 0
        for k = idx[pi] + 1, idx[pi] + n do
            cost = cost + unitCost(P, k)
        end
        if not spend(cost) then
            return false
        end
        idx[pi] = idx[pi] + n
        cpsPart = cpsPart + P.def.cps * n * wm
        rate = cpsPart + clickRate
        if steps then
            steps[#steps + 1] = { kind = "producer", P = P, qty = n, cost = cost }
        end
        return true
    end

    local function buyItem(ii)
        local it = world.items[ii]
        if not spend(it.cost) then
            return false
        end
        taken[ii] = true
        if it.mult then
            cpsPart = cpsPart * it.mult
            wm = wm * it.mult
        else
            cpsPart = cpsPart + it.flat
        end
        rate = cpsPart + clickRate
        if steps then
            steps[#steps + 1] = { kind = it.kind, id = it.id, key = it.key, def = it.def, cost = it.cost, qty = 1 }
        end
        return true
    end

    local alive = true
    if first.type == "prod" then
        alive = buyProducer(first.pi, first.n)
    elseif first.type == "item" then
        alive = buyItem(first.ii)
    end

    local step = 0
    while alive and remaining > 0 and step < MAX_SIM_STEPS do
        step = step + 1
        local tNo = remaining / rate
        local bestScore, bpi, bii
        for pi, P in ipairs(world.producers) do
            local cost = unitCost(P, idx[pi] + 1)
            local gain = P.def.cps * wm
            local wait = cost > cookies and (cost - cookies) / rate or 0
            local left = remaining - rate * wait
            if left > 0 and wait + left / (rate + gain) < tNo then
                local score = wait + cost / gain
                if not bestScore or score < bestScore then
                    bestScore, bpi, bii = score, pi, nil
                end
            end
        end
        for ii, it in ipairs(world.items) do
            if not taken[ii] then
                local gain = itemGain(it, cpsPart)
                if gain > 0 then
                    local wait = it.cost > cookies and (it.cost - cookies) / rate or 0
                    local left = remaining - rate * wait
                    if left > 0 and wait + left / (rate + gain) < tNo then
                        local score = wait + it.cost / gain
                        if not bestScore or score < bestScore then
                            bestScore, bpi, bii = score, nil, ii
                        end
                    end
                end
            end
        end
        if not bestScore then
            break
        end
        if bpi then
            alive = buyProducer(bpi, 1)
        else
            alive = buyItem(bii)
        end
    end
    if alive and remaining > 0 then
        t = t + remaining / rate
    end
    return t, steps
end

local function makePlan(now)
    local cookies = cookiesNow(now)
    local clickRate = clickIncome()
    local cpsPart = snap.cps or 0
    local rate = cpsPart + clickRate
    local remaining = goalRemaining(now)
    local result = { snap = snap, steps = {}, at = now }

    local world = { producers = {}, items = {} }
    local bestRatio = 0
    if Config.BuyWorkers then
        for _, def in ipairs(listOf(CookieConfig.Producers)) do
            if not used["producer:" .. tostring(def.id)] then
                local P = buildProducer(def)
                if P then
                    world.producers[#world.producers + 1] = P
                    bestRatio = math.max(bestRatio, def.cps * workerMult / P.marg[1])
                end
            end
        end
    end
    local function addItems(kind, section, fn, flag)
        if not flag then
            return
        end
        for _, def in ipairs(listOf(section)) do
            local key = kind .. ":" .. tostring(def.id)
            local price = tonumber(def.price) or tonumber(def.cost)
            if price and not used[key] then
                local ok, st = pcall(fn, snap, def, math.huge)
                if ok and st == "buy" then
                    local eff = itemEffect(def, price, bestRatio)
                    world.items[#world.items + 1] = {
                        kind = kind, id = def.id, key = key, def = def, cost = price,
                        mult = eff.mult, flat = eff.flat,
                    }
                end
            end
        end
    end
    addItems("recipe", CookieConfig.Recipes, CookieRules.recipe, Config.BuyRecipes)
    addItems("upgrade", CookieConfig.Upgrades, CookieRules.upgrade, Config.BuyUpgrades)

    if rate <= 0 then
        return result
    end

    -- every possible first move
    local firsts = {}
    for pi, P in ipairs(world.producers) do
        local cost = 0
        local prev = 0
        for _, n in ipairs(BULK_LADDER) do
            if n <= math.max(1, Config.MaxBulk) then
                for k = prev + 1, n do
                    cost = cost + unitCost(P, k)
                end
                prev = n
                firsts[#firsts + 1] = { type = "prod", pi = pi, n = n, cost = cost, gain = P.def.cps * n * workerMult }
            end
        end
    end
    for ii, it in ipairs(world.items) do
        firsts[#firsts + 1] = { type = "item", ii = ii, cost = it.cost, gain = itemGain(it, cpsPart) }
    end

    if not remaining then
        -- no goal available (rebirth off / locked): just take the best payback
        local best, bestScore
        for _, f in ipairs(firsts) do
            if f.gain > 0 then
                local wait = f.cost > cookies and (f.cost - cookies) / rate or 0
                local score = wait + f.cost / f.gain
                if not bestScore or score < bestScore then
                    best, bestScore = f, score
                end
            end
        end
        if best then
            local _, steps = rollout(world, best, cookies, cpsPart, clickRate, math.huge, workerMult, true)
            -- only the first move is meaningful without a goal
            result.steps = { steps and steps[1] }
        end
        return result
    end

    local baseline = remaining / rate
    result.total = baseline
    -- cheap pre-ranking so only the promising first moves get a full simulation
    local ranked = {}
    for _, f in ipairs(firsts) do
        if f.gain > 0 then
            local wait = f.cost > cookies and (f.cost - cookies) / rate or 0
            local left = remaining - rate * wait
            if left > 0 then
                f.quick = wait + left / (rate + f.gain)
                if f.quick < baseline then
                    ranked[#ranked + 1] = f
                end
            end
        end
    end
    table.sort(ranked, function(a, b)
        return a.quick < b.quick
    end)

    local best, bestTotal = nil, baseline
    for i = 1, math.min(TOP_FIRST_MOVES, #ranked) do
        local f = ranked[i]
        local total = rollout(world, f, cookies, cpsPart, clickRate, remaining, workerMult, false)
        if total < bestTotal - 1e-9 then
            best, bestTotal = f, total
        end
    end
    if best then
        local total, steps = rollout(world, best, cookies, cpsPart, clickRate, remaining, workerMult, true)
        result.steps = steps or {}
        result.total = total
    end
    return result
end

local function stepLabel(st)
    if st.kind == "producer" then
        return string.format("%dx %s", st.qty, tostring(st.P.id))
    end
    return st.kind .. " " .. tostring(st.id)
end

local function checkBuy(a, cookies)
    local ok, status
    if a.kind == "producer" then
        ok, status = pcall(CookieRules.producer, snap, a.def, cookies, a.qty)
    elseif a.kind == "upgrade" then
        ok, status = pcall(CookieRules.upgrade, snap, a.def, cookies)
    else
        ok, status = pcall(CookieRules.recipe, snap, a.def, cookies)
    end
    return ok and status == "buy"
end

local function buyTick(now)
    saveInfo = nil
    if not (Config.AutoBuy and CookieConfig and CookieRules) then
        return
    end
    local buy = remote("CookieBuy")
    if not buy then
        return
    end
    local remaining = goalRemaining(now)
    if remaining and remaining <= 0 then
        return -- rebirth is ready, don't waste cookies
    end

    -- items with no listed price can't be scored: take them as soon as they're allowed
    local function priceless(kind, section, fn, flag)
        if not flag then
            return false
        end
        for _, def in ipairs(listOf(section)) do
            local key = kind .. ":" .. tostring(def.id)
            if not used[key] and not (tonumber(def.price) or tonumber(def.cost)) then
                local ok, st = pcall(fn, snap, def, cookiesNow(now))
                if ok and st == "buy" then
                    buy:FireServer(kind, def.id, nil)
                    used[key] = true
                    stats.Bought = stats.Bought + 1
                    buyAt, awaiting, learn, plan = now, true, nil, nil
                    return true
                end
            end
        end
        return false
    end
    if priceless("recipe", CookieConfig.Recipes, CookieRules.recipe, Config.BuyRecipes) then
        return
    end
    if priceless("upgrade", CookieConfig.Upgrades, CookieRules.upgrade, Config.BuyUpgrades) then
        return
    end

    if not plan or plan.snap ~= snap then
        plan = makePlan(now)
    end
    local cookies = cookiesNow(now)

    -- the route's opening purchases that are affordable right now
    local take, spent, pos = {}, 0, 1
    while plan.steps[pos] and #take < 12 do
        local st = plan.steps[pos]
        if spent + st.cost > cookies then
            break
        end
        spent = spent + st.cost
        take[#take + 1] = st
        pos = pos + 1
    end
    if plan.steps[pos] then
        local eta = plan.total and math.max(0, plan.total - (now - plan.at)) or nil
        saveInfo = "saving for " .. stepLabel(plan.steps[pos]) .. " (" .. short(plan.steps[pos].cost) .. ")"
        if eta then
            saveInfo = saveInfo .. string.format(", route ends in ~%ds", math.ceil(eta))
        end
    elseif #plan.steps == 0 and remaining then
        saveInfo = "no purchase beats waiting for the rebirth"
    end
    if #take == 0 then
        return
    end

    -- merge repeated worker buys into single calls
    local order, agg = {}, {}
    for _, st in ipairs(take) do
        if st.kind == "producer" then
            local a = agg[st.P.key]
            if not a then
                a = { kind = "producer", id = st.P.id, key = st.P.key, def = st.P.def, qty = 0, cost = 0 }
                agg[st.P.key] = a
                order[#order + 1] = a
            end
            a.qty = a.qty + st.qty
            a.cost = a.cost + st.cost
        else
            order[#order + 1] = { kind = st.kind, id = st.id, key = st.key, def = st.def, qty = 1, cost = st.cost }
        end
    end

    local left = cookies
    local fired, onlyWorkers, baseGain = 0, true, 0
    for _, a in ipairs(order) do
        if not checkBuy(a, left) then
            break
        end
        buy:FireServer(a.kind, a.id, a.kind == "producer" and a.qty or nil)
        used[a.key] = true
        fired = fired + 1
        stats.Bought = stats.Bought + a.qty
        left = left - a.cost
        if a.kind == "producer" then
            baseGain = baseGain + (a.def.cps or 0) * a.qty
        else
            onlyWorkers = false
        end
    end
    if fired > 0 then
        buyAt, awaiting = now, true
        learn = onlyWorkers and baseGain > 0 and { preCps = snap.cps or 0, base = baseGain } or nil
        plan = nil -- replanned from the fresh snapshot
    end
end

------------------------------------------------------------------------------
-- Rebirth, daily orders, modifiers
------------------------------------------------------------------------------
local function rebirthReady(now)
    local need = CookieConfig and CookieConfig.Game and CookieConfig.Game.RebirthMinWorkbenchTier or 2
    if (tonumber(player:GetAttribute("WorkbenchTier")) or 0) < need then
        return false, "needs Workbench tier " .. need
    end
    if Config.StopAtRebirth > 0 and (snap.rebirths or 0) >= Config.StopAtRebirth then
        return false, "reached " .. Config.StopAtRebirth .. " rebirths"
    end
    local earned = math.max(0, cookiesNow(now) - (snap.cookies or 0))
    local ready
    if CookieRules and CookieRules.rebirthReady then
        local ok, r = pcall(CookieRules.rebirthReady, snap, earned)
        if ok then
            ready = r
        end
    end
    if ready == nil then
        ready = type(snap.runEarned) == "number" and type(snap.rebirthNeed) == "number" and snap.runEarned + earned >= snap.rebirthNeed
    end
    if not ready then
        return false, string.format("%s / %s baked this run", short((snap.runEarned or 0) + earned), short(snap.rebirthNeed or 0))
    end
    return true, "ready"
end

local function rebirthTick(now)
    if now < nextRebirth then
        return false
    end
    local ready, why = rebirthReady(now)
    rebirthWhy = why
    if not ready then
        return false
    end
    local r = remote("CookieRebirth")
    if not r then
        rebirthWhy = "CookieRebirth remote missing"
        return false
    end
    r:FireServer()
    stats.Rebirths = stats.Rebirths + 1
    nextRebirth = now + 5
    buyAt, awaiting = now, true
    return true
end

local function dailyTick(now)
    if not (Config.ClaimDaily and CookieRules and CookieConfig) or now < nextDaily then
        return
    end
    nextDaily = now + 2
    local claim = remote("CookieClaimDaily")
    local orders = CookieConfig.Progression and CookieConfig.Progression.DailyOrders or {}
    if not claim then
        return
    end
    for _, def in ipairs(orders) do
        local ok, complete, claimed = pcall(CookieRules.order, snap, def)
        if ok and complete and not claimed and dailySent[def.id] ~= snap then
            dailySent[def.id] = snap
            claim:FireServer(def.id)
        end
    end
end

local function modifierTick(now)
    if Config.PickModifier == "Off" or now < nextModifier then
        return
    end
    local offer = snap.modifierOffer
    if type(offer) ~= "table" or #offer == 0 then
        return
    end
    nextModifier = now + 5
    local choice = table.find(offer, Config.PickModifier) and Config.PickModifier or offer[1]
    local r = remote("CookiePickModifier")
    if r and choice then
        r:FireServer(choice)
    end
end

------------------------------------------------------------------------------
-- Main loop
------------------------------------------------------------------------------
local function tick(now)
    -- keep the factory session open and the snapshot fresh
    if not snap or now - snapAt > 10 then
        openFactory(now, 3)
    elseif awaiting then
        if now - buyAt > 3 then
            awaiting = false -- no answer: carry on (already-bought items stay blocked via `used`)
        elseif now - buyAt >= 0.25 then
            openFactory(now, 1)
        end
    end
    if not snap or awaiting then
        return
    end

    dailyTick(now)
    modifierTick(now)

    if Config.AutoRebirth and rebirthTick(now) then
        return
    end
    buyTick(now)
end

local nextTick = 0
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
    local now = os.clock()
    if not dirty and now < nextTick then
        return
    end
    dirty = false
    nextTick = now + 0.1
    pcall(tick, now)
end)

------------------------------------------------------------------------------
-- Status box
------------------------------------------------------------------------------
local gui, label
if Config.ShowStatus then
    pcall(function()
        gui = Instance.new("ScreenGui")
        gui.Name = "CookieFarmerStatus"
        gui.ResetOnSpawn = false
        label = Instance.new("TextLabel")
        label.Size = UDim2.fromOffset(330, 104)
        label.Position = UDim2.fromOffset(10, 10)
        label.BackgroundColor3 = Color3.new(0, 0, 0)
        label.BackgroundTransparency = 0.35
        label.TextColor3 = Color3.new(1, 1, 1)
        label.TextXAlignment = Enum.TextXAlignment.Left
        label.TextYAlignment = Enum.TextYAlignment.Top
        label.Font = Enum.Font.Code
        label.TextSize = 14
        label.Text = "Cookie Farmer: opening the factory..."
        label.Parent = gui
        local parented = false
        if type(gethui) == "function" then
            parented = pcall(function()
                gui.Parent = gethui()
            end)
        end
        if not parented then
            parented = pcall(function()
                gui.Parent = game:GetService("CoreGui")
            end)
        end
        if not parented then
            gui.Parent = player:WaitForChild("PlayerGui")
        end
    end)
end

task.spawn(function()
    while running do
        task.wait(1)
        if label and snap then
            local now = os.clock()
            local lines = {
                string.format("Cookies: %s  |  %s/s", short(cookiesNow(now)), short(income())),
                string.format("Clicks %d  Bought %d  Golden %d  Rebirths %d", stats.Clicks, stats.Bought, stats.Golden, snap.rebirths or 0),
            }
            if saveInfo then
                lines[#lines + 1] = saveInfo
            end
            if Config.AutoRebirth and rebirthWhy then
                lines[#lines + 1] = "Rebirth: " .. tostring(rebirthWhy)
            end
            pcall(function()
                label.Text = table.concat(lines, "\n")
            end)
        end
    end
end)

------------------------------------------------------------------------------
-- Stop
------------------------------------------------------------------------------
local api = { Config = Config }
function api.Stop()
    if not running then
        return
    end
    running = false
    for _, c in ipairs(conns) do
        pcall(function()
            c:Disconnect()
        end)
    end
    local close = remote("CookieClose")
    if close then
        pcall(close.FireServer, close)
    end
    if gui then
        pcall(function()
            gui:Destroy()
        end)
    end
    if env.CookieFarmer == api then
        env.CookieFarmer = nil
    end
end
env.CookieFarmer = api

openFactory(os.clock(), 3)

-- ABOVE SLIME FARMER
-- Stop at any time: getgenv().AboveFarmerStop()

local env = (getgenv and getgenv()) or _G
if env.AboveFarmerStop then pcall(env.AboveFarmerStop) end

repeat task.wait() until game:IsLoaded()

-- ─── SERVICES ────────────────────────────────
local Players        = game:GetService("Players")
local CS             = game:GetService("CollectionService")
local PFS            = game:GetService("PathfindingService")
local RS             = game:GetService("RunService")
local VIM            = game:GetService("VirtualInputManager")
local VU             = game:GetService("VirtualUser")
local Lighting       = game:GetService("Lighting")

local player = Players.LocalPlayer

-- ─── CONFIG ──────────────────────────────────
local SPAWN_POS       = Vector3.new(26.71, 213.26, -128.53)
local FORBIDDEN_POS   = Vector3.new(47.25, 216.85, -171.46)
local FORBIDDEN_DIST  = 10
local ZONE_LOAD_WAIT  = 10       -- seconds after portal teleport
local ORBIT_DIST      = 6        -- preferred distance from enemy
local MIN_DIST        = 6        -- hard floor (CFrame push)
local EQUIP_INTERVAL  = 60       -- seconds between 3→1 equip
local CHASE_TIMEOUT   = 10       -- skip enemy after this long stuck
local SKIP_TIME       = 15       -- seconds to skip failed enemy
local RESPAWN_DIST    = 150      -- if respawn further than this → redo startup
local FPS_CAP         = 30

-- ─── STATE ───────────────────────────────────
local running      = false
local stopSignal   = false
local sprintHeld   = false
local sprintWanted = false
local sprintChar   = nil
local conns        = {}

local function connect(sig, fn)
    local c = sig:Connect(fn)
    conns[#conns + 1] = c
    return c
end

env.AboveFarmerStop = function()
    stopSignal  = true
    running     = false
    sprintWanted = false
    if sprintHeld then
        VIM:SendKeyEvent(false, Enum.KeyCode.LeftShift, false, game)
        sprintHeld = false
    end
    local hum = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
    if hum then hum.AutoRotate = true end
    for _, c in ipairs(conns) do pcall(function() c:Disconnect() end) end
    print("[AboveFarmer] Stopped")
end

-- ─── HELPERS ─────────────────────────────────
local cChar, cHRP, cHum

local function syncChar()
    local c = player.Character
    if c ~= cChar then cChar, cHRP, cHum = c, nil, nil end
    if c then
        if not cHRP or not cHRP.Parent then cHRP = c:FindFirstChild("HumanoidRootPart") end
        if not cHum or not cHum.Parent then cHum = c:FindFirstChildOfClass("Humanoid") end
    end
end
local function getHRP()  syncChar() return cHRP end
local function getHum()  syncChar() return cHum end
local function isAlive()
    local h = getHum()
    return getHRP() ~= nil and h ~= nil and h.Health > 0
end
local function distFlat(a, b)
    return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
end
local function setSprint(on)
    if on == sprintHeld then return end
    sprintHeld = on
    VIM:SendKeyEvent(on, Enum.KeyCode.LeftShift, false, game)
end
local function tapKey(key, hold)
    VIM:SendKeyEvent(true,  key, false, game)
    task.wait(hold or 0.05)
    VIM:SendKeyEvent(false, key, false, game)
    task.wait(0.05)
end

-- ─── ANTI LAG ────────────────────────────────
do
    local function try(fn) pcall(fn) end
    try(function()
        Lighting.GlobalShadows = false
        Lighting.FogEnd = 9e9
        Lighting.Brightness = 0
        Lighting.Ambient = Color3.fromRGB(255,255,255)
        Lighting.Technology = Enum.Technology.Compatibility
        Lighting.ShadowSoftness = 0
        Lighting.EnvironmentDiffuseScale = 0
        Lighting.EnvironmentSpecularScale = 0
    end)
    try(function()
        settings().Rendering.QualityLevel        = Enum.QualityLevel.Level01
        settings().Rendering.MeshPartDetailLevel = Enum.MeshPartDetailLevel.Level01
        settings().Rendering.EditQualityLevel    = Enum.QualityLevel.Level01
        settings().Rendering.EnableFRM           = false
        settings().Rendering.EagerBulkExecution  = false
        settings().Physics.AllowSleep            = true
        settings().Physics.PhysicsEnvironmentalThrottle = Enum.EnviromentalPhysicsThrottle.Always
    end)
    try(function() setfpscap(FPS_CAP) end)
    try(function()
        local t = workspace.Terrain
        t.Decoration       = false
        t.WaterWaveSize    = 0
        t.WaterWaveSpeed   = 0
        t.WaterReflectance = 0
        t.WaterTransparency = 0
    end)

    local DESTROY = { ParticleEmitter=true, Trail=true, Smoke=true, Fire=true, Sparkles=true,
                      BlurEffect=true, BloomEffect=true, ColorCorrectionEffect=true,
                      DepthOfFieldEffect=true, SunRaysEffect=true, Atmosphere=true, Clouds=true,
                      Decal=true, Texture=true, SurfaceAppearance=true }
    local DISABLE = { Beam=true, PointLight=true, SpotLight=true, SurfaceLight=true,
                      Highlight=true, BillboardGui=true, SurfaceGui=true }
    local PERF    = Enum.RenderFidelity.Performance
    local canFid  = true
    local function cleanInst(d)
        if not d or not d.Parent then return end
        local cn = d.ClassName
        if DESTROY[cn] then d:Destroy()
        elseif DISABLE[cn] then if d.Enabled then d.Enabled = false end
        elseif cn == "Sound" then if d.Volume ~= 0 then d.Volume = 0 end
        elseif d:IsA("BasePart") then
            if d.CastShadow then d.CastShadow = false end
            if d.Reflectance ~= 0 then d.Reflectance = 0 end
            if cn == "MeshPart" then
                if canFid and d.RenderFidelity ~= PERF then
                    canFid = pcall(function() d.RenderFidelity = PERF end)
                end
                if d.TextureID ~= "" then pcall(function() d.TextureID = "" end) end
            end
        end
    end

    local queue, qH, qT = {}, 1, 0
    local function enq(d) qT=qT+1; queue[qT]=d end
    for _, d in ipairs(workspace:GetDescendants()) do enq(d) end
    for _, d in ipairs(Lighting:GetDescendants())  do enq(d) end
    connect(workspace.DescendantAdded, enq)
    connect(Lighting.DescendantAdded,  enq)

    task.spawn(function()
        while not stopSignal do
            local n = 0
            while qH <= qT and n < 400 do
                local d = queue[qH]; queue[qH] = nil; qH = qH+1; n = n+1
                pcall(cleanInst, d)
            end
            if qH > qT then qH, qT = 1, 0 end
            task.wait()
        end
    end)

    -- hide other players
    task.spawn(function()
        while not stopSignal do
            for _, plr in ipairs(Players:GetPlayers()) do
                if plr ~= player and plr.Character then
                    pcall(function()
                        for _, d in ipairs(plr.Character:GetDescendants()) do
                            if d:IsA("BasePart") and d.LocalTransparencyModifier ~= 1 then
                                d.LocalTransparencyModifier = 1
                            end
                        end
                    end)
                end
            end
            task.wait(2)
        end
    end)
end

-- ─── ANTI AFK ────────────────────────────────
connect(player.Idled, function()
    VU:Button2Down(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
    task.wait(0.1)
    VU:Button2Up(Vector2.new(0,0), workspace.CurrentCamera.CFrame)
end)

-- ─── SPRINT KEEPER ───────────────────────────
-- Re-presses shift fresh on each new character so the game sees a new key event
task.spawn(function()
    while not stopSignal do
        local char = player.Character
        if char ~= sprintChar then
            if sprintHeld then setSprint(false); task.wait(0.05) end
            sprintChar = char
        end
        setSprint(sprintWanted and isAlive())
        task.wait(0.25)
    end
    setSprint(false)
end)

-- ─── ENEMY DETECTION ─────────────────────────
-- Uses CollectionService "Enemy" tag, validates attributes
local JELLY_NAMES = { GreenSlime=true, BlueSlime=true, PinkSlime=true, OrangeSlime=true }

local enemyCache    = {}
local lastCacheTime = 0
local CACHE_RATE    = 0.2

local function isValidEnemy(part)
    if not part or not part:IsA("BasePart") or not part:IsDescendantOf(workspace) then return false end
    if part.Position.Y < -100 then return false end
    if not CS:HasTag(part, "Enemy") then return false end
    if part:GetAttribute("Died") ~= nil then return false end
    if part:GetAttribute("Dead") == true then return false end
    local id  = part:GetAttribute("EnemyId") or part.Name
    local hp  = part:GetAttribute("Health") or part:GetAttribute("HP")
    local hop = part:GetAttribute("Hop")
    if not JELLY_NAMES[id] then return false end
    if type(hop) ~= "number" then return false end
    if hp ~= nil and type(hp) == "number" and hp <= 0 then return false end
    return true
end

local function refreshEnemies()
    local list = {}
    for _, part in ipairs(CS:GetTagged("Enemy")) do
        if isValidEnemy(part) then
            list[#list+1] = { part = part, id = part:GetAttribute("EnemyId") or part.Name }
        end
    end
    enemyCache    = list
    lastCacheTime = os.clock()
end

local function getEnemies()
    if os.clock() - lastCacheTime >= CACHE_RATE then refreshEnemies() end
    return enemyCache
end

local skipUntil = setmetatable({}, { __mode = "k" })

-- Pick the closest valid slime
local function pickTarget()
    local hrp = getHRP()
    if not hrp then return nil, math.huge end
    local now = os.clock()
    local best, bestDist = nil, math.huge
    for _, e in ipairs(getEnemies()) do
        if e.part and e.part.Parent then
            local su = skipUntil[e.part]
            if not su or su < now then
                local d = (hrp.Position - e.part.Position).Magnitude
                if d < bestDist then bestDist = d; best = e end
            end
        end
    end
    return best, bestDist
end

-- ─── HOTBAR / WEAPON ─────────────────────────
-- Simple: always use slot 1 (sword). No GUI reading, no weapon detection.
local function equipSword()
    tapKey(Enum.KeyCode.One, 0.05)
end

-- ─── ATTACKING ───────────────────────────────
-- Uses the game's own InputController.actOnce — no GUI clicks, no mouse movement.
-- Sets the internal aim point to the enemy's viewport position first so the
-- swing registers on the correct target, then fires actOnce.
local inputCtrl = nil

local function getInputController()
    if inputCtrl then return inputCtrl end
    -- try live module first (same approach as above.lua)
    local ok, ctrl = pcall(function()
        local controllers = player.PlayerScripts.Client.Controllers
        return require(controllers:WaitForChild("InputController", 5))
    end)
    if ok and type(ctrl) == "table" and type(ctrl.actOnce) == "function" then
        inputCtrl = ctrl
        return inputCtrl
    end
    return nil
end

local nextSwing = 0

local function swingSword(targetPart)
    local now = os.clock()
    if now < nextSwing then return false end

    local cam = workspace.CurrentCamera
    if not cam or not targetPart or not targetPart.Parent then return false end

    -- move internal aim point to enemy (no OS cursor move, no GUI interaction)
    local worldPos = targetPart.Position + Vector3.new(0, targetPart.Size.Y * 0.2, 0)
    local vp, onScreen = cam:WorldToViewportPoint(worldPos)
    if onScreen and vp.Z > 0 then
        VIM:SendMouseMoveEvent(vp.X, vp.Y, game)
    end

    -- fire actOnce if we have the controller, otherwise fall back to Button1
    local ctrl = getInputController()
    if ctrl and type(ctrl.actOnce) == "function" then
        pcall(ctrl.actOnce)
    else
        -- fallback: fire Button1Down/Up at the aimed position (not at a fixed screen coord)
        if onScreen and vp.Z > 0 then
            VIM:SendMouseButtonEvent(vp.X, vp.Y, 0, true,  game, 1)
            task.wait(0.03)
            VIM:SendMouseButtonEvent(vp.X, vp.Y, 0, false, game, 1)
        end
    end

    nextSwing = now + 0.25  -- sword cooldown
    return true
end

-- ─── FACING ──────────────────────────────────
-- Only faces enemy when in attack range and standing still
local function faceEnemy(enemyPart)
    local hrp = getHRP()
    local hum = getHum()
    if not hrp or not hum or not enemyPart or not enemyPart.Parent then return end
    local flat = Vector3.new(enemyPart.Position.X - hrp.Position.X, 0, enemyPart.Position.Z - hrp.Position.Z)
    if flat.Magnitude < 0.5 then return end
    -- disable AutoRotate only when stationary and attacking
    if hum.AutoRotate then hum.AutoRotate = false end
    local look = hrp.CFrame.LookVector
    local lookFlat = Vector3.new(look.X, 0, look.Z)
    if lookFlat.Magnitude < 0.001 or lookFlat.Unit:Dot(flat.Unit) < 0.9995 then
        hrp.CFrame = CFrame.lookAt(hrp.Position, hrp.Position + flat)
    end
end

local function restoreAutoRotate()
    local hum = getHum()
    if hum and not hum.AutoRotate then
        hum.AutoRotate = true
    end
end

local isWalking = false

-- ─── HEARTBEAT SAFETY ────────────────────────
-- Forbidden zone + minimum gap from any enemy — runs every frame
local lastHBPos        = nil
local teleportDetected = false

connect(RS.Heartbeat, function(dt)
    local hrp = getHRP()
    local hum = getHum()
    if not hrp or not hum or hum.Health <= 0 then lastHBPos = nil return end

    -- teleport detection
    if lastHBPos and running then
        local limit = 20 + hum.WalkSpeed * math.min(dt, 2)
        if (hrp.Position - lastHBPos).Magnitude > limit then
            teleportDetected = true
        end
    end
    lastHBPos = hrp.Position

    if not running then return end

    -- forbidden zone
    local fv = hrp.Position - FORBIDDEN_POS
    local fd = fv.Magnitude
    if fd < FORBIDDEN_DIST then
        if fd < 0.01 then fv = Vector3.new(1,0,0) end
        hrp.CFrame = hrp.CFrame + fv.Unit * (FORBIDDEN_DIST + 0.25 - fd)
        return
    end

    -- hard minimum gap from closest enemy
    local closest, closestDist = nil, math.huge
    for _, e in ipairs(getEnemies()) do
        if e.part and e.part.Parent then
            local d = (hrp.Position - e.part.Position).Magnitude
            if d < closestDist then closestDist = d; closest = e end
        end
    end
    if closest and closestDist < MIN_DIST then
        local ev = hrp.Position - closest.part.Position
        local flat = Vector3.new(ev.X, 0, ev.Z)
        if flat.Magnitude < 0.01 then flat = Vector3.new(1,0,0) end
        local need = math.sqrt(math.max(MIN_DIST * MIN_DIST - ev.Y * ev.Y, 0))
        local push = need - flat.Magnitude + 0.05
        if push > 0 then hrp.CFrame = hrp.CFrame + flat.Unit * push end
    end
end)

-- respawn detection via CharacterAdded
connect(player.CharacterAdded, function()
    if running then teleportDetected = true end
end)

-- ─── PATHFINDING ─────────────────────────────
-- Multi-radius: tries 4 → 2.5 → 1.25, picks first success
local PATH_BASE = {
    AgentHeight        = 5,
    AgentCanJump       = true,
    AgentCanClimb      = true,
    WaypointSpacing    = 3,
    Costs              = { Water = math.huge },
}

local function computePath(from, to)
    for _, radius in ipairs({ 4, 2.5, 1.25 }) do
        local params = {}
        for k, v in pairs(PATH_BASE) do params[k] = v end
        params.AgentRadius = radius
        local path = PFS:CreatePath(params)
        local ok = pcall(function() path:ComputeAsync(from, to) end)
        if ok and path.Status == Enum.PathStatus.Success then
            return path:GetWaypoints()
        end
    end
    return nil
end

-- Blocking pathfind (used for startup — always uses pathfinder, never straight-line)
local function forcedWalkTo(goal, arriveDist, timeout)
    local char  = player.Character
    local t0    = os.clock()
    isWalking   = true

    while (os.clock() - t0) < timeout and not stopSignal do
        local hrp, hum = getHRP(), getHum()
        if not hrp or not hum or hum.Health <= 0 or player.Character ~= char then
            isWalking = false; return false
        end

        -- teleport mid-walk
        if lastHBPos and (hrp.Position - lastHBPos).Magnitude > 25 then
            isWalking = false; return "teleported"
        end

        local flatDist = distFlat(hrp.Position, goal)
        if flatDist <= arriveDist then isWalking = false; return true end

        local wps = computePath(hrp.Position, goal)
        if wps then
            for _, wp in ipairs(wps) do
                if stopSignal then isWalking = false; return false end
                hrp, hum = getHRP(), getHum()
                if not hrp or not hum or hum.Health <= 0 then isWalking = false; return false end
                if lastHBPos and (hrp.Position - lastHBPos).Magnitude > 25 then
                    isWalking = false; return "teleported"
                end
                if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
                hum:MoveTo(wp.Position)
                local done = false
                local conn = hum.MoveToFinished:Connect(function() done = true end)
                local wt = os.clock()
                while not done and (os.clock() - wt) < 4 and not stopSignal do
                    task.wait(0.05)
                    local h2 = getHRP()
                    if h2 and lastHBPos and (h2.Position - lastHBPos).Magnitude > 25 then
                        conn:Disconnect(); isWalking = false; return "teleported"
                    end
                end
                conn:Disconnect()
            end
        else
            -- pathfind failed, direct MoveTo as fallback
            local hum2 = getHum()
            if hum2 then hum2:MoveTo(goal) end
            task.wait(2)
        end

        task.wait(0.1)
    end
    isWalking = false
    return false
end

-- Non-blocking steer tick (used during farming)
local pathWps, pathIdx, pathGoal, pathTime = nil, 2, nil, 0
local lastPathTry   = 0
local stuckPos, stuckT = nil, 0
local forcePathUntil = 0
local jumpedIdx      = 0
local wedgeCount     = 0
local wedgeUntil, wedgeDir = 0, nil

local function steerTo(goal)
    local hrp, hum = getHRP(), getHum()
    if not hrp or not hum then return end
    local pos = hrp.Position
    local now = os.clock()
    isWalking = true

    -- wedge recovery: move in wedge direction until timer expires
    if wedgeDir and now < wedgeUntil then
        hum:MoveTo(pos + wedgeDir * 4)
        return
    elseif wedgeDir and now >= wedgeUntil then
        wedgeDir = nil
        pathWps  = nil
    end

    -- ground check at destination to avoid void walking
    local function groundOk(p)
        local rp = RaycastParams.new()
        rp.FilterType = Enum.RaycastFilterType.Exclude
        rp.FilterDescendantsInstances = { player.Character }
        local hit = workspace:Raycast(Vector3.new(p.X, p.Y+5, p.Z), Vector3.new(0,-20,0), rp)
        return hit ~= nil
    end

    local function lineClear(from, to)
        local rp = RaycastParams.new()
        rp.FilterType = Enum.RaycastFilterType.Exclude
        rp.FilterDescendantsInstances = { player.Character }
        rp.RespectCanCollide = true
        local flatTo = Vector3.new(to.X, from.Y, to.Z)
        if workspace:Raycast(from, flatTo - from, rp) then return false end
        return groundOk(to)
    end

    -- straight line shortcut if clear
    if now >= forcePathUntil and math.abs(goal.Y - pos.Y) < 4 and lineClear(pos, goal) then
        pathWps = nil
        hum:MoveTo(goal)
        return
    end

    -- compute or reuse path
    local needNew = not pathWps or not pathGoal
        or (goal - pathGoal).Magnitude > 8 or (now - pathTime) > 3
    if needNew and (now - lastPathTry) >= 0.35 then
        lastPathTry = now
        local wps = computePath(pos, goal)
        hrp, hum = getHRP(), getHum()
        if not hrp or not hum or hum.Health <= 0 then isWalking = false; return end
        if wps then
            pathWps  = wps
            pathIdx  = 2
            pathGoal = goal
            pathTime = now
            jumpedIdx = 0
        else
            pathWps = nil
        end
        pos = hrp.Position
    end

    if not pathWps then hum:MoveTo(goal); return end

    -- advance past close waypoints
    while pathIdx <= #pathWps do
        local p = pathWps[pathIdx].Position
        if distFlat(p, pos) < 3 and math.abs(p.Y - pos.Y) < 6 then
            pathIdx = pathIdx + 1
        else break end
    end

    local wp = pathWps[pathIdx]
    if not wp then pathWps = nil; hum:MoveTo(goal); return end
    if wp.Action == Enum.PathWaypointAction.Jump and jumpedIdx ~= pathIdx then
        jumpedIdx = pathIdx; hum.Jump = true
    end
    hum:MoveTo(wp.Position)
end

-- stuck detection: called each main loop tick
local function trackStuck(goal)
    local hrp = getHRP()
    local hum = getHum()
    if not goal or not hrp or not hum or distFlat(hrp.Position, goal) < 2.5 then
        stuckPos = nil; return
    end
    local now = os.clock()
    if not stuckPos then stuckPos, stuckT = hrp.Position, now; return end
    if now - stuckT >= 0.7 then
        if (hrp.Position - stuckPos).Magnitude < 1 then
            -- check if moving but zero velocity (wedged)
            local vel = hrp.AssemblyLinearVelocity
            if vel and Vector3.new(vel.X, 0, vel.Z).Magnitude < 1 then
                wedgeCount = wedgeCount + 1
                local angle = math.rad(wedgeCount % 2 == 0 and 50 or -50)
                local look  = hrp.CFrame.LookVector
                local dir   = Vector3.new(
                    look.X * math.cos(angle) - look.Z * math.sin(angle),
                    0,
                    look.X * math.sin(angle) + look.Z * math.cos(angle)
                )
                wedgeDir   = dir.Unit
                wedgeUntil = now + 0.5
                hum.Jump   = true
            end
            pathWps       = nil
            forcePathUntil = now + 2
        end
        stuckPos, stuckT = hrp.Position, now
    end
end

-- ─── STARTUP SEQUENCE ────────────────────────
local function startup()
    sprintWanted = true

    -- wait for character
    local t0 = os.clock()
    while not isAlive() and (os.clock()-t0) < 15 do task.wait(0.2) end
    if not isAlive() then return false end

    -- find island
    local userId     = tostring(player.UserId)
    local islandName = "Island_" .. userId .. ":1"
    local island
    t0 = os.clock()
    while not island and (os.clock()-t0) < 15 do
        island = workspace:FindFirstChild(islandName)
        if not island then task.wait(0.5) end
    end
    if not island then
        warn("[AboveFarmer] Island not found: " .. islandName)
        return false
    end

    -- find HB inside HUB
    local hub = island:FindFirstChild("HUB")
    local hb  = hub and hub:FindFirstChild("HB")
    if not hb then
        warn("[AboveFarmer] HUB>HB not found on island")
        return false
    end

    -- get HB position
    local hbPos
    if hb:IsA("BasePart") then
        hbPos = hb.Position
    elseif hb.PrimaryPart then
        hbPos = hb.PrimaryPart.Position
    else
        for _, v in ipairs(hb:GetDescendants()) do
            if v:IsA("BasePart") then hbPos = v.Position; break end
        end
    end
    if not hbPos then
        warn("[AboveFarmer] HB has no BasePart")
        return false
    end

    print("[AboveFarmer] Walking to HB portal at " .. tostring(hbPos))

    -- forced pathfind to HB (never takes straight-line shortcut)
    local result = forcedWalkTo(hbPos, 3, 60)
    local teleported = (result == "teleported")

    -- wait for teleport if we arrived on foot
    if not teleported then
        local startPos = getHRP() and getHRP().Position
        t0 = os.clock()
        while (os.clock()-t0) < 15 do
            task.wait(0.2)
            local hrp = getHRP()
            if hrp and startPos and (hrp.Position - startPos).Magnitude > 20 then
                teleported = true; break
            end
        end
    end

    if not teleported then
        print("[AboveFarmer] No teleport detected, continuing anyway")
    end

    -- wait for zone to load
    print("[AboveFarmer] Waiting for zone to load (" .. ZONE_LOAD_WAIT .. "s)")
    task.wait(ZONE_LOAD_WAIT)

    -- release shift, press 1
    sprintWanted = false
    setSprint(false)
    task.wait(0.1)
    tapKey(Enum.KeyCode.One, 0.1)
    task.wait(0.5)

    return true
end

-- ─── RESPAWN HANDLING ────────────────────────
local function handleRespawn()
    -- wait up to 10s for new character
    local t0 = os.clock()
    while (os.clock()-t0) < 10 and not stopSignal do
        local c = player.Character
        if c and c:FindFirstChild("HumanoidRootPart") and c:FindFirstChildOfClass("Humanoid") then break end
        task.wait(0.2)
    end
    task.wait(1.5)
    if not isAlive() then return end

    teleportDetected = false
    lastCacheTime    = 0
    pathWps          = nil
    isWalking        = false
    restoreAutoRotate()

    -- Player ALWAYS respawns in the hub, never back on the start island.
    -- Just walk to SPAWN_POS (the farming spot) directly — no startup needed.
    print("[AboveFarmer] Respawned — walking to spawn pos")
    sprintWanted = true
    forcedWalkTo(SPAWN_POS, 4, 45)
    teleportDetected = false
end

-- ─── EQUIP LOOP ──────────────────────────────
-- Presses 3 then 1 every 60 seconds to guarantee sword is out
local function startEquipLoop()
    task.wait(EQUIP_INTERVAL)
    while not stopSignal do
        if running and isAlive() then
            tapKey(Enum.KeyCode.Three, 0.05)
            task.wait(1)
            equipSword()
        end
        task.wait(EQUIP_INTERVAL)
    end
end

-- ─── MAIN FARMING LOOP ───────────────────────
local function farmLoop()
    local chaseRoot, chaseSince = nil, 0
    local currentEnemy          = nil
    local lastTargetPos         = nil

    while not stopSignal do

        -- handle teleport / respawn
        if teleportDetected then
            teleportDetected = false
            currentEnemy     = nil
            chaseRoot        = nil
            lastTargetPos    = nil
            pathWps          = nil
            isWalking        = false
            handleRespawn()
            task.wait(0.1)
            continue
        end

        if not isAlive() then task.wait(0.2); continue end

        local hrp, hum = getHRP(), getHum()
        if not hrp or not hum then task.wait(0.1); continue end

        local enemy, d = pickTarget()

        if not enemy then
            -- no targets — restore natural rotation, walk to spawn and wait
            restoreAutoRotate()
            currentEnemy  = nil
            chaseRoot     = nil
            lastTargetPos = nil
            isWalking     = true
            if distFlat(hrp.Position, SPAWN_POS) > 4 then
                steerTo(SPAWN_POS)
                trackStuck(SPAWN_POS)
            else
                isWalking = false
                if not hum.SeatPart then hum:MoveTo(hrp.Position) end
            end
            task.wait(0.1)
            continue
        end

        local ePos = enemy.part.Position

        if d <= ORBIT_DIST + 1.5 then
            -- in attack range — stand still, face enemy, attack
            isWalking  = false
            chaseRoot  = nil
            currentEnemy = enemy
            if not hum.SeatPart then hum:MoveTo(hrp.Position) end
            faceEnemy(enemy.part)
            swingSword(enemy.part)

        else
            -- walking — restore natural rotation
            restoreAutoRotate()
            currentEnemy = enemy

            -- stuck / chase timeout
            if chaseRoot ~= enemy.part then
                chaseRoot, chaseSince = enemy.part, os.clock()
            elseif (os.clock() - chaseSince) > CHASE_TIMEOUT then
                skipUntil[enemy.part] = os.clock() + SKIP_TIME
                chaseRoot     = nil
                currentEnemy  = nil
                lastTargetPos = nil
                pathWps       = nil
                task.wait(0.1)
                continue
            end

            -- recompute path only when target moved significantly
            local needPath = lastTargetPos == nil
                or (ePos - lastTargetPos).Magnitude > 6
                or d > ORBIT_DIST + 2
            if needPath then
                lastTargetPos = ePos
                local dir = (ePos - hrp.Position)
                if dir.Magnitude < 0.01 then dir = Vector3.new(1,0,0) end
                local approachPos = ePos - dir.Unit * ORBIT_DIST
                steerTo(approachPos)
                trackStuck(approachPos)
            else
                steerTo(ePos - (ePos - hrp.Position).Unit * ORBIT_DIST)
            end
        end

        task.wait(0.03)
    end

    isWalking = false
    running   = false
end

-- ─── ENTRY POINT ─────────────────────────────
task.spawn(function()
    task.wait(2)

    print("[AboveFarmer] Running startup sequence…")
    local ok, err = pcall(startup)
    if stopSignal then return end

    if not ok or err == false then
        warn("[AboveFarmer] Startup failed — " .. tostring(err))
        sprintWanted = false
        return
    end

    sprintWanted = true
    running      = true
    task.spawn(startEquipLoop)
    print("[AboveFarmer] Startup done — farming")
    farmLoop()
end)

print("[AboveFarmer] Loaded. Stop with: getgenv().AboveFarmerStop()")

