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



-- ABOVE COOKIE FACTORY
-- Auto click, golden cookies, daily orders, auto buy, auto rebirth
-- Stop: getgenv().AboveCookieStop()

local env = (getgenv and getgenv()) or _G
if env.AboveCookieStop then pcall(env.AboveCookieStop) end

repeat task.wait() until game:IsLoaded()

local Players = game:GetService("Players")
local RS      = game:GetService("RunService")
local player  = Players.LocalPlayer

-- ─── CONFIG ──────────────────────────────────
local CPS = 25

-- ─── STATE ───────────────────────────────────
local running     = true
local cookieState = nil
local cookieAt    = 0
local clickBudget = 0
local clickAt     = 0
local buyAt       = 0
local buyWait     = 0
local nextRebirth = 0
local nextOpen    = 0
local nextDaily   = 0
local nextModifier = 0
local liveState   = nil

-- ─── REMOTES ─────────────────────────────────
local shared  = game:GetService("ReplicatedStorage"):WaitForChild("Shared")
local Remotes = require(shared.Remotes)

local function getRemote(name)
    local ok, r = pcall(function() return Remotes.get(Remotes[name]) end)
    return ok and r or nil
end

-- ─── MODULES ─────────────────────────────────
local CookieConfig, CookieRules
pcall(function() CookieConfig = require(shared.Config.CookieConfig) end)
pcall(function()
    CookieRules = require(player.PlayerScripts.Client.Controllers:WaitForChild("CookieRules", 10))
end)

-- ─── LIVE MODULE ─────────────────────────────
local function getLiveState()
    if liveState ~= nil then return liveState or nil end
    local ok, m = pcall(function()
        local ctrl = player.PlayerScripts.Client.Controllers:FindFirstChild("CookieState")
        return ctrl and require(ctrl)
    end)
    local valid = ok and type(m) == "table"
        and type(rawget(m, "click")) == "function"
        and type(rawget(m, "get"))   == "function"
    liveState = valid and m or false
    return valid and m or nil
end

-- ─── COOKIE STATE LISTENER ───────────────────
local stateConn
pcall(function()
    stateConn = Remotes.get(Remotes.CookieState).OnClientEvent:Connect(function(s)
        if type(s) == "table" then
            cookieState = s
            cookieAt    = os.clock()
        end
    end)
end)

-- ─── HELPERS ─────────────────────────────────
local function cookieCount()
    local s = cookieState
    if not s then return 0 end
    return (s.cookies or 0) + (s.cps or 0) * (os.clock() - cookieAt)
end

local function Short(n)
    n = tonumber(n) or 0
    for _, t in ipairs({ {1e12,"T"},{1e9,"B"},{1e6,"M"},{1e3,"K"} }) do
        if n >= t[1] then return string.format("%.2f%s", n/t[1], t[2]) end
    end
    return tostring(math.floor(n))
end

-- ─── OPEN FACTORY ────────────────────────────
local function openFactory(now)
    local r = getRemote("CookieOpen")
    if r and now >= nextOpen then
        nextOpen = now + 3
        pcall(r.FireServer, r)
    end
end

-- ─── CLICK COOKIES ───────────────────────────
local clickBusy = false

local function clickCookies(now)
    local r = getRemote("CookieClick")
    if not r then return end

    clickBudget = math.min(math.max(4, CPS),
        clickBudget + (now - clickAt) * math.clamp(CPS, 1, 30))
    clickAt = now

    local n = math.floor(clickBudget)
    if n <= 0 or clickBusy then return end
    clickBudget = clickBudget - n
    clickBusy   = true

    task.spawn(function()
        local live = getLiveState()
        for _ = 1, n do
            if not running then break end
            local clicked = false
            if live then
                local ok, a, b = pcall(function()
                    if live.get() == nil then return false, false end
                    return true, live.click()
                end)
                if ok and a and b then clicked = true end
            end
            if not clicked then pcall(r.FireServer, r) end
        end
        clickBusy = false
    end)
end

-- ─── GOLDEN COOKIES ──────────────────────────
local boostConn
pcall(function()
    boostConn = Remotes.get(Remotes.CookieBoostSpawn).OnClientEvent:Connect(function(id, timeLeft)
        if not running or not cookieState then return end
        local delay = math.min(1 + math.random() * 1.5, math.max(0.3, (tonumber(timeLeft) or 13) - 1))
        task.delay(delay, function()
            if not running then return end
            local r = getRemote("CookieBoostClaim")
            if r then pcall(r.FireServer, r, id) end
        end)
    end)
end)

-- ─── MODIFIER ────────────────────────────────
local function catchModifier(s, now)
    if type(s.modifierOffer) ~= "table" or #s.modifierOffer == 0 then return end
    if now < nextModifier then return end
    nextModifier = now + 5
    local r = getRemote("CookiePickModifier")
    if r then pcall(r.FireServer, r, s.modifierOffer[1]) end
end

-- ─── DAILY ORDERS ────────────────────────────
local function claimDaily(s, now)
    if not CookieConfig or not CookieRules then return end
    if now < nextDaily then return end
    nextDaily = now + 5
    local r = getRemote("CookieClaimDaily")
    if not r then return end
    for _, order in ipairs(CookieConfig.Progression and CookieConfig.Progression.DailyOrders or {}) do
        local ok, ready, claimed = pcall(CookieRules.order, s, order)
        if ok and ready and not claimed then
            pcall(r.FireServer, r, order.id)
        end
    end
end

-- ─── AUTO BUY ────────────────────────────────
local function autoBuy(s, now)
    if not CookieConfig or not CookieRules then return end
    if now < buyWait then return end
    if buyAt and cookieAt < buyAt and now - buyAt < 6 then return end

    local coins = cookieCount()
    local cps   = math.max(s.cps or 0, 0.001)
    local r     = getRemote("CookieBuy")
    if not r then return end

    local function buy(kind, id, amount)
        pcall(r.FireServer, r, kind, id, amount)
        buyAt, buyWait = now, now + 0.5
        nextOpen = math.min(nextOpen, now + 0.5)
    end

    -- 1. recipes first (one-time unlocks, always buy immediately)
    for _, rec in ipairs(CookieConfig.Recipes and CookieConfig.Recipes.List or {}) do
        local ok, state = pcall(CookieRules.recipe, s, rec, coins)
        if ok and state == "buy" then buy("recipe", rec.id, nil); return end
    end

    -- build a scored list of upgrades and workers
    -- score = CPS gained per coin spent (higher = better ROI)
    -- also track how long until affordable at current CPS

    local options = {}

    -- upgrades
    for _, upg in ipairs(CookieConfig.Upgrades and CookieConfig.Upgrades.List or {}) do
        local price = tonumber(upg.price) or math.huge
        if price < math.huge then
            local ok, state = pcall(CookieRules.upgrade, s, upg, coins)
            if ok and (state == "buy" or state == "wait") then
                local gain     = cps * 0.1
                local secsAway = price <= coins and 0 or (price - coins) / cps
                options[#options+1] = {
                    kind      = "upgrade",
                    id        = upg.id,
                    amount    = nil,
                    price     = price,
                    score     = gain / price,
                    canAfford = (state == "buy"),
                    secsAway  = secsAway,
                }
            end
        end
    end

    -- workers
    -- only consider workers at or above the highest tier already owned
    local highestTierOwned = 0
    for i, prod in ipairs(CookieConfig.Producers and CookieConfig.Producers.List or {}) do
        local count = s.producers and s.producers[prod.id]
        if type(count) == "number" and count > 0 then
            if i > highestTierOwned then highestTierOwned = i end
        end
    end

    local prodList = CookieConfig.Producers and CookieConfig.Producers.List or {}
    for i, prod in ipairs(prodList) do
        if i >= highestTierOwned then
            local ok1, st1, _, cost1 = pcall(CookieRules.producer, s, prod, coins, 1)
            -- also get price when unaffordable by checking with huge coins
            local price = cost1
            if not (ok1 and type(cost1) == "number" and cost1 > 0) then
                local ok2, _, _, c2 = pcall(CookieRules.producer, s, prod, math.huge, 1)
                if ok2 and type(c2) == "number" and c2 > 0 then price = c2 else price = nil end
            end
            if price then
                local gain = prod.cps or 0
                if gain > 0 then
                    local canAfford = ok1 and st1 == "buy"
                    local secsAway  = price <= coins and 0 or (price - coins) / cps
                    options[#options+1] = {
                        kind      = "producer",
                        id        = prod.id,
                        prod      = prod,
                        amount    = 1,
                        price     = price,
                        score     = gain / price,
                        canAfford = canAfford,
                        secsAway  = secsAway,
                    }
                end
            end
        end
    end

    if #options == 0 then return end

    -- sort by score descending (best ROI first)
    table.sort(options, function(a, b) return a.score > b.score end)

    -- find best overall (highest score, affordable or not)
    local bestOverall = options[1]

    -- find best affordable right now
    local bestAffordable
    for _, opt in ipairs(options) do
        if opt.canAfford then bestAffordable = opt; break end
    end

    -- if best overall is affordable → buy it
    if bestOverall.canAfford then
        if bestOverall.kind == "producer" then
            for _, amt in ipairs({100, 10, 1}) do
                local ok, state = pcall(CookieRules.producer, s, bestOverall.prod, coins, amt)
                if ok and state == "buy" then buy("producer", bestOverall.id, amt); return end
            end
        else
            buy(bestOverall.kind, bestOverall.id, bestOverall.amount)
        end
        return
    end

    -- best overall not affordable — can we get it within 10 minutes?
    local TEN_MINS = 180
    if bestOverall.secsAway <= TEN_MINS then
        -- worth saving for — don't spend on anything else
        return
    end

    -- takes more than 10 minutes → buy the best thing we can afford right now
    if bestAffordable then
        if bestAffordable.kind == "producer" then
            for _, amt in ipairs({100, 10, 1}) do
                local ok, state = pcall(CookieRules.producer, s, bestAffordable.prod, coins, amt)
                if ok and state == "buy" then buy("producer", bestAffordable.id, amt); return end
            end
        else
            buy(bestAffordable.kind, bestAffordable.id, bestAffordable.amount)
        end
    end
end

-- ─── AUTO REBIRTH ────────────────────────────
local rebirthWhy = "checking..."

local function rebirthReady(s, now)
    if not CookieConfig or not CookieRules then return false, "modules not loaded" end
    local minTier = CookieConfig.Game and CookieConfig.Game.RebirthMinWorkbenchTier or 2
    if (tonumber(player:GetAttribute("WorkbenchTier")) or 0) < minTier then
        return false, "need Workbench " .. minTier
    end
    local earned = math.max(0, cookieCount() - (s.cookies or 0))
    local ready
    local ok, r = pcall(CookieRules.rebirthReady, s, earned)
    if ok then ready = r end
    if ready == nil then
        ready = type(s.runEarned) == "number"
            and type(s.rebirthNeed) == "number"
            and s.runEarned + earned >= s.rebirthNeed
    end
    if not ready then
        return false, string.format("%s / %s baked",
            Short((s.runEarned or 0) + earned), Short(s.rebirthNeed or 0))
    end
    return true, "ready"
end

local function doRebirth(s, now)
    if now < nextRebirth then return end
    local ok, why = rebirthReady(s, now)
    rebirthWhy = why
    if not ok then return end
    local r = getRemote("CookieRebirth")
    if not r then rebirthWhy = "remote missing"; return end
    pcall(r.FireServer, r)
    nextRebirth = now + 5
    buyAt = now
    nextOpen = math.min(nextOpen, now + 1)
    print("[Cookie] Rebirth triggered!")
end

-- ─── MAIN LOOP ───────────────────────────────
local conn = RS.Heartbeat:Connect(function()
    if not running then return end
    local now = os.clock()

    -- keep factory open
    local stale = not cookieState or now - cookieAt > 10 or (buyAt and cookieAt < buyAt)
    if stale then openFactory(now) end
    if not cookieState then return end

    local s = cookieState

    doRebirth(s, now)
    clickCookies(now)
    catchModifier(s, now)
    claimDaily(s, now)
    autoBuy(s, now)
end)

-- ─── STOP ────────────────────────────────────
env.AboveCookieStop = function()
    running = false
    if conn       then conn:Disconnect() end
    if stateConn  then pcall(stateConn.Disconnect,  stateConn)  end
    if boostConn  then pcall(boostConn.Disconnect,   boostConn)  end
    local r = getRemote("CookieClose")
    if r then pcall(r.FireServer, r) end
    print("[Cookie] Stopped")
end

print("[Cookie] Running at " .. CPS .. " CPS. Stop: getgenv().AboveCookieStop()")
