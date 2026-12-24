if _G.RivalsSpoof and _G.RivalsSpoof.stop then pcall(_G.RivalsSpoof.stop) end

local PREV = _G.RivalsSkins
if PREV and PREV.stop then
    pcall(PREV.stop)
end

-- Unique per execution. Two loads can overlap (queued teleport reload + a manual/duplicate
-- run); a dying older instance must never stop the newer instance's spoof backend.
local LOAD_TOKEN = {}

local CFG = {
    toggleKey = 0x2D, -- Insert; rebindable in the UI, saved in ui.txt
    dir = "rivals_skins",
    allowMisfit = true,
    rows = 14,
    startOpen = true,
    -- Seconds to wait after the world (datamodel + asset root + viewmodels root, same values
    -- that worldQuiet fingerprints) is first seen before the first memory write. The arena
    -- keeps building its viewmodels/models right after a join, and writing while the roots
    -- are still changing is what used to crash the client. Previously this was 12 s and it
    -- also restarted on every character respawn, which pushed the first apply 30-40 s after
    -- the teleport. 6 s of a stable asset/viewmodels root plus the per-write world guards is
    -- the same protection without the long stall.
    writeHold = 6,
}

local Players = game:GetService("Players")

-- loaded = 0x130 was found at runtime by deriveLoaded on this build (log "module-loaded field moved: 150 -> 130"); heuristic, still re-derived if it stops matching
-- build version-70bb79661b974de9: scale moved 0x134 -> 0x144 (the only float slot in 0x80..0x380 that varies per weapon model, same +0x10 shift as the other float slots; derived from probe, not confirmed against an API value). PRIMARY_SLOT stays off: no model slot holds a PrimaryPart, so the primary swap is skipped
local O = { children = 0x70, parent = 0x60, name = 0x68, primary = 0x240, scale = 0x144, loaded = 0x130 }
local PRIMARY_SLOT = false
-- Luau layout. gcTT, strLen, strText, tLsz and tMask come from the getgc probe in the 2026-12-16 diag (Roblox build not recorded there).
-- They are byte offsets inside a GC object. tNode and tArr start unset (nil) and are confirmed against live tables before use.
local L = { gcTT = 0, strLen = 0x14, strText = 0x18, tLsz = 4, tMask = 5, tSizeArr = 8, tArr = nil, tNode = nil }
local NODE_OFFSETS = { 0x20, 0x10, 0x18, 0x28 }
local ARRAY_OFFSETS = { 0x28, 0x18, 0x10, 0x20 }

local S = {
    running = true,
    dead = false,
    stopReq = false,
    inTick = false,
    tickSig = nil,
    inTickAbort = false,
    inTickSoft = false,
    tickChar = nil,
    tickHrp = nil,
    tickHum = nil,
    enabled = true,
    wasEnabled = false,
    status = "starting",
    statusOk = true,
    uiDirty = true,
    desired = {},
    desiredChanged = false,
    picksPending = false,
    queue = {},
    applied = {},
    over = {},
    retry = {},
    defRetry = {},
    defFails = {},
    unsafe = {},
    equipped = {},
    invWeapons = {},
    weapons = {},
    skins = {},
    skinIndex = {},
    skinsByWeapon = {},
    folders = {},
    root = nil,
    offsetsOk = false,
    loadedOk = false,
    world = 0,
    journalChecked = false,
    fpB = 0,
    fpE = 0,
    donors = nil,
    donorSearched = nil,
    donorsAt = 0,
    catalogGrew = false,
    verifyAt = nil,
    learned = {},
    ownersTried = false,
    log = {},
}

local Core = {}
local Cos = {}
S.cos = {
    desired = { charm = {}, finisher = {} },
    applied = { charm = {}, finisher = {} },
    lists = { charm = {}, finisher = {} },
    cache = {},
    retry = {},
}
local Defs = {}
local UI = { items = {}, buttons = {}, x = 240, y = 120, open = true, accentItems = {}, kbSkin = 1, kbWpn = 1, kbFocus = "skin", kbShow = false, tipName = nil, wPages = 1, sPages = 1, rowsVis = 14, bottomItems = {}, bottomBtns = {}, winH = 432 }

local function log(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = tostring(fmt) end
    local t = S.log
    t[#t + 1] = string.format("%.1f %s", os.clock(), msg)
    if #t > 300 then table.remove(t, 1) end
end

-- ===== Spoof backend: SetControls input spoof (server side, Hybrid Mode) + local-only Level/Streak =====
    -- Spoof backend: SetControls input spoof (server side, Hybrid Mode) + local-only Level/Streak.
        local function buildSP()
            local CFG = {
                dir = "rivals_spoof", keepEvery = 2,
            }
        -- SetControls remote and its four options, from the snippet supplied 2026-12-16
        local CONTROLS_PATH = { "Remotes", "Replication", "Fighter", "SetControls" }
        local CONTROLS = { "Gamepad", "Touch", "VR", "MouseKeyboard" }

        -- Local-only stats: same names the old rivals_spoof used, read by the game's own UI.
        local STATS = {
            level = { attrs = { "Level" }, values = { "CustomLeaderstats/Level" } },
            streak = { attrs = { "StatisticDuelsWinStreak" }, values = { "CustomLeaderstats/Win Streak" } },
        }


        local Players = game:GetService("Players")

        local S = {
            running = true, open = true, status = "ready",
            enabled = false, -- spoof on/off (saved)
            input = "Gamepad", -- option sent to SetControls (saved)
            level = "", -- digits, "" = original (saved)
            streak = "", -- digits, "" = original (saved)
            sent = nil, -- option the server currently has from us; nil = not spoofed
            lastSend = nil, -- os.clock() of the last attempt
            lastErr = nil, -- last send error, so a retry loop does not notify every time
            edit = nil, -- stat key being edited on the overlay
            buffer = "", -- digits typed so far while editing
        }

        local Failed, Held = {}, {}
        local StatRecs = {} -- id -> { key, orig, new, set, world }

        local function worldNow()
            return game.Address or 0
        end

        local function child(root, path)
            local node = root
            for part in string.gmatch(path, "[^/]+") do
                node = node and node:FindFirstChild(part)
            end
            return node
        end

        local function say(msg)
            S.status = msg
            if type(notify) == "function" then pcall(notify, msg, "Rivals Spoof", 2.5) end
        end

        local function digitsOf(raw)
            return string.sub((string.gsub(tostring(raw or ""), "%D", "")), 1, 9)
        end

        local function save()
            pcall(writefile, CFG.dir .. "/settings.txt", table.concat({
                "enabled=" .. tostring(S.enabled),
                "input=" .. tostring(S.input),
                "level=" .. tostring(S.level),
                "streak=" .. tostring(S.streak),
            }, "\n"))
        end

        local function load()
            local ok, text = pcall(readfile, CFG.dir .. "/settings.txt")
            if not ok or type(text) ~= "string" then return end
            for k, v in string.gmatch(text, "([%w_]+)=([^\n]*)") do
                if k == "enabled" then
                    S.enabled = (v == "true")
                elseif k == "input" and table.find(CONTROLS, v) then
                    S.input = v
                elseif k == "level" or k == "streak" then
                    S[k] = digitsOf(v)
                end
            end
        end

        -- SetControls (server side)

        local function setControlsRemote()
            local rs = game:GetService("ReplicatedStorage")
            return child(rs, table.concat(CONTROLS_PATH, "/"))
        end

        -- Returns true, or false plus a short reason.
        local function sendInput(option)
            if worldNow() == 0 then
                return false, "loading game"
            end
            if not (ishybridenabled and ishybridenabled()) then
                return false, "needs Hybrid Mode (Pro)"
            end
            local remote = setControlsRemote()
            if not remote then return false, "SetControls remote not found" end
            local ok, err = pcall(function() remote:FireServer(option) end)
            if not ok then return false, "send failed: " .. tostring(err) end
            return true
        end

        -- Called every tick: sends now, then re-sends every CFG.keepEvery seconds while enabled.
        local function keep()
            if not S.enabled or S.input == "MouseKeyboard" then return end
            local now = os.clock()
            if S.lastSend and now - S.lastSend < CFG.keepEvery then return end
            S.lastSend = now
            local ok, err = sendInput(S.input)
            if ok then
                if S.sent ~= S.input then say("sent: " .. S.input) end
                S.sent, S.lastErr = S.input, nil
            elseif S.lastErr ~= err then
                S.lastErr = err
                say("input: " .. tostring(err))
            end
        end

        -- Local-only stats (attributes + CustomLeaderstats values)

        local function statSlot(id, key, get, set)
            local okRead, cur = pcall(get)
            if not okRead or cur == nil then return nil end
            if type(cur) ~= "number" then return nil, "type " .. type(cur) .. " not supported" end
            local rec = StatRecs[id]
            if not rec then
                rec = { key = key, orig = cur, set = set, world = worldNow() }
                StatRecs[id] = rec
            elseif cur ~= rec.new then
                rec.orig, rec.set = cur, set
            end
            return rec, nil, cur
        end

        -- Returns nil when at least one target got the value, or the first reason otherwise.
        local function applyStat(key)
            local cfg = STATS[key]
            local want = tonumber(S[key])
            if not cfg or not want then return nil end
            if worldNow() == 0 then return "loading game" end
            local lp = Players.LocalPlayer
            if not lp then return "no local player" end
            local applied, firstErr = false, nil
            for _, name in ipairs(cfg.attrs) do
                local id = key .. ":attr:" .. name
                local rec, err, cur = statSlot(id, key,
                    function() return lp:GetAttribute(name) end,
                    function(v) lp:SetAttribute(name, v) end)
                if rec then
                    rec.new = want
                    if cur ~= want then
                        local okWrite, e = pcall(rec.set, want)
                        if okWrite then applied = true else firstErr = firstErr or (name .. ": " .. tostring(e)) end
                    else
                        applied = true
                    end
                elseif err then
                    firstErr = firstErr or err
                end
            end
            for _, path in ipairs(cfg.values) do
                local inst = child(lp, path)
                if inst then
                    local id = key .. ":val:" .. path
                    local rec, err, cur = statSlot(id, key,
                        function() return inst.Value end,
                        function(v) inst.Value = v end)
                    if rec then
                        rec.new = want
                        if cur ~= want then
                            local okWrite, e = pcall(rec.set, want)
                            if okWrite then applied = true else firstErr = firstErr or (path .. ": " .. tostring(e)) end
                        else
                            applied = true
                        end
                    elseif err then
                        firstErr = firstErr or err
                    end
                end
            end
            if applied then
                if Failed[key] then
                    Failed[key] = nil
                    say(key .. " = " .. tostring(want) .. " (local only)")
                end
                Held[key] = true
            elseif firstErr then
                Failed[key] = true
                S.status = key .. ": " .. firstErr
            end
            return firstErr
        end

        local function restoreStat(key)
            for id, rec in pairs(StatRecs) do
                if rec.key == key then
                    if rec.world == worldNow() then pcall(rec.set, rec.orig) end
                    StatRecs[id] = nil
                end
            end
            Held[key], Failed[key] = nil, nil
        end

        local function restoreStats()
            for id, rec in pairs(StatRecs) do
                -- A record from a previous server points at dead instances; never touch it.
                if rec.world == worldNow() then pcall(rec.set, rec.orig) end
                StatRecs[id] = nil
            end
            Held, Failed = {}, {}
        end

        local setEnabled -- forward, setStat turns the spoof on

        local function setStat(key, raw)
            local digits = digitsOf(raw)
            if digits == S[key] then return end
            S[key] = digits
            if digits == "" then
                restoreStat(key)
                say(key .. ": original")
            else
                if not S.enabled then setEnabled(true) end
                Failed[key] = nil
                say(key .. " = " .. digits .. " (local only)")
            end
            save()
        end

        -- toggles

        function setEnabled(on)
            S.enabled = on == true
            if S.enabled then
                S.lastSend = nil
                if S.input ~= "MouseKeyboard" then say("console spoof on") end
            else
                if S.sent and S.sent ~= "MouseKeyboard" then sendInput("MouseKeyboard") end
                S.sent = nil
                restoreStats()
                say("off")
            end
            save()
        end

        local function setInput(option)
            if S.input == option then return true end
            S.input = option
            S.lastSend = nil
            if S.enabled then
                if option == "MouseKeyboard" then
                    if S.sent and S.sent ~= "MouseKeyboard" then sendInput("MouseKeyboard") end
                    S.sent = nil
                    say("mouse/keyboard (no spoof)")
                else
                    say("input: " .. option)
                end
            end
            save()
            return true
        end

        -- UI-facing helpers: edit commit/cancel, digit keys, row clicks.
        local function commitEdit()
            local key = S.edit
            if not key then return end
            S.edit = nil
            setStat(key, S.buffer)
        end

        local function cancelEdit()
            if not S.edit then return end
            S.edit = nil
            S.status = "edit cancelled"
        end

        local keyHeld = {}
        local function resetHeld()
            for vk in pairs(keyHeld) do keyHeld[vk] = false end
        end

        local function keyEdge(vk)
            local down = iskeypressed(vk) == true
            local hit = down and not keyHeld[vk]
            keyHeld[vk] = down
            return hit
        end

        local function beginEdit(key)
            if S.edit then commitEdit() end
            S.edit, S.buffer = key, S[key] or ""
            resetHeld()
        end

        local function keyInput()
            if not S.edit then return end
            for vk = 0x30, 0x39 do
                if keyEdge(vk) and #S.buffer < 9 then S.buffer = S.buffer .. string.char(vk) end
            end
            for vk = 0x60, 0x69 do
                if keyEdge(vk) and #S.buffer < 9 then S.buffer = S.buffer .. string.char(vk - 0x60 + 0x30) end
            end
            if keyEdge(0x08) then S.buffer = string.sub(S.buffer, 1, -2) end
            if keyEdge(0x0D) then commitEdit() end
            if keyEdge(0x1B) then
                S.edit = nil
                S.status = "edit cancelled"
            end
        end

        -- row kinds by index: 1 input, 2 enabled, 3 level, 4 streak
        local function clickRow(row)
            if row ~= 3 and row ~= 4 then commitEdit() end
            if row == 1 then
                local at = table.find(CONTROLS, S.input) or 1
                setInput(CONTROLS[at % #CONTROLS + 1])
            elseif row == 2 then
                setEnabled(not S.enabled)
            elseif row == 3 then
                beginEdit("level")
            elseif row == 4 then
                beginEdit("streak")
            end
        end

        local function stop()
            if not S.running then return end
            S.running = false
            S.edit = nil
            if S.sent and S.sent ~= "MouseKeyboard" then sendInput("MouseKeyboard") end
            S.sent = nil
            restoreStats()
        end

        pcall(makefolder, CFG.dir)
        load()
        if S.enabled then S.status = "resumed" end

        task.spawn(function()
            local statWorld = worldNow()
            while S.running do
                local ok, err = pcall(function()
                    local dm = worldNow()
                    if dm ~= statWorld then
                        -- New server: the old LocalPlayer/leaderstats instances are dead, so their
                        -- originals cannot be restored. Start fresh on the new world's objects.
                        statWorld = dm
                        StatRecs, Held, Failed = {}, {}, {}
                        S.sent = nil
                        S.lastSend = nil
                        S.status = "world changed: reapplying"
                    end
                    if dm ~= 0 then
                        keep()
                        if S.enabled then
                            for key in pairs(STATS) do
                                if S[key] ~= "" then applyStat(key) end
                            end
                        end
                    end
                end)
                if not ok then S.status = tostring(err) end
                task.wait(0.1)
            end
        end)

        return {
            state = S, config = CFG, stop = stop, setEnabled = setEnabled, setInput = setInput, setStat = setStat,
            commitEdit = commitEdit, cancelEdit = cancelEdit, keyInput = keyInput, clickRow = clickRow,
            isFailed = function(key) return Failed[key] == true end,
            isHeld = function(key) return Held[key] == true end,
        }
        end

        local SP = buildSP()
        _G.RivalsSpoof = {
            owner = LOAD_TOKEN,
            state = SP.state, config = SP.config, stop = SP.stop, setEnabled = SP.setEnabled,
            setInput = SP.setInput, setStat = SP.setStat,
        }


local function setStatus(ok, fmt, ...)
    local good, msg = pcall(string.format, fmt, ...)
    if not good then msg = tostring(fmt) end
    if S.status ~= msg or S.statusOk ~= ok then
        S.status = msg
        S.statusOk = ok
        S.uiDirty = true
        log("status: %s", msg)
    end
end

local function rp(a)
    return memory_read("uintptr", a) or 0
end

local checkWorld
local function wp(a, v)
    checkWorld()
    memory_write("uintptr", a, v)
end

local function rb(a)
    return memory_read("byte", a) or 0
end

local function okp(p)
    return p ~= nil and p > 0x10000 and p < 0x7FFFFFFFFFFF
end

local stillValid

-- pcall(game:IsLoaded()) is false while Roblox is switching servers / loading the next match.
local function gameLoading()
    local okT, t = pcall(function() return type(game.IsLoaded) end)
    if not okT or t ~= "function" then return false end
    local ok, v = pcall(function() return game:IsLoaded() end)
    if not ok then return true end
    return v == false
end


-- Fingerprint of the live session (DataModel, job, place, workspace, local player, loaded state).
-- A tick captures it once; if it changes during a yield or right before a memory write, the
-- tick aborts instead of touching addresses that belonged to the old server.
local function worldSig()
    local ok, s = pcall(function()
        local lp = Players.LocalPlayer
        local ws = game:GetService("Workspace")
        local rs = game:GetService("ReplicatedStorage")
        return string.format("%x|%s|%s|%x|%x|%x|%s",
            game.Address or 0,
            tostring(game.JobId or "?"),
            tostring(game.PlaceId or "?"),
            ws and ws.Address or 0,
            rs and rs.Address or 0,
            lp and lp.Address or 0,
            (game:IsLoaded() == true) and "loaded" or "loading")
    end)
    if ok and type(s) == "string" then return s end
    return nil
end

local function sigNow()
    local ok, s = pcall(worldSig)
    if ok and type(s) == "string" and s ~= "" then return s end
    return nil
end

local function characterChanged()
    local ch = S.tickChar
    if not ch then return false end
    local lp = Players.LocalPlayer
    local now = lp and lp.Character
    if now ~= ch then return true end
    if not ch.Parent then return true end
    local hrp, hum = S.tickHrp, S.tickHum
    if not hrp or not hum then return false end
    if hrp.Parent ~= ch or hum.Parent ~= ch then return true end
    if (hum.Health or 0) <= 0 then return true end
    return false
end

checkWorld = function(deep)
    if not (S.inTick and S.tickSig ~= nil) then return end
    local sig = sigNow()
    if sig == nil or sig ~= S.tickSig then
        S.inTickAbort = true
        error("world changed during tick", 0)
    end
    if S.root ~= nil and stillValid and not stillValid(S.root) then
        S.inTickAbort = true
        error("asset root changed during tick", 0)
    end
    if deep and S.tickChar then
        local okc, gone = pcall(characterChanged)
        if not okc or gone then
            S.inTickSoft = true
            error("character changed during tick", 0)
        end
    end
end

-- Yield inside tick. Matcha's task.wait can leave a thread suspended forever (found stuck with
-- debug.traceback), which froze the whole skin loop mid-scan: inTick stayed true, weapons 0.
-- The tick thread now parks itself with coroutine.yield and a RunService.Heartbeat callback
-- resumes it, so waiting never depends on Matcha's sleep scheduler.
local tickThread = nil
local tickResume = { active = false, at = 0 }
local function tickYield(seconds)
    if tickThread ~= nil and coroutine.running() == tickThread then
        tickResume.active = true
        tickResume.at = os.clock() + (seconds or 0)
        coroutine.yield()
        tickResume.active = false
        return
    end
    if seconds then task.wait(seconds) else task.wait() end
end

-- Yield inside tick: stop the tick immediately if the world changed while waiting.
local function pause(seconds)
    tickYield(seconds)
    checkWorld(true)
end

local function ptrOrZero(p)
    return p == 0 or okp(p)
end

local function ru32slow(a)
    return rb(a) + rb(a + 1) * 256 + rb(a + 2) * 65536 + rb(a + 3) * 16777216
end

-- Matcha's memory_read has no "uint": "int" is the signed 32-bit type, so normalize it back to 0..2^32-1.
local FAST32 = false
do
    local dm = game.Address or 0
    if dm > 0x10000 then
        local same, nonzero = true, false
        for k = 0, 7 do
            local a = dm + k * 8
            local ok, v = pcall(memory_read, "int", a)
            if ok and type(v) == "number" then v = v % 4294967296 end
            if not ok or type(v) ~= "number" or v ~= ru32slow(a) then
                same = false
                break
            end
            if v ~= 0 then nonzero = true end
        end
        FAST32 = same and nonzero
    end
    S.fast32 = FAST32
    log("fast 32-bit reads: %s", tostring(FAST32))
end

local function ru32(a)
    if FAST32 then return (memory_read("int", a) or 0) % 4294967296 end
    return ru32slow(a)
end

local function gctt(p)
    return rb(p + L.gcTT)
end

local function tlsz(t)
    local v = rb(t + L.tLsz)
    if v > 10 or rb(t + L.tMask) ~= math.min(2 ^ v - 1, 255) then return nil end
    return v
end

local function bytes(a, n)
    local t = table.create(n)
    local i = 0
    if FAST32 then
        while i + 4 <= n do
            local w = (memory_read("int", a + i) or 0) % 4294967296
            t[i + 1] = string.char(w % 256)
            t[i + 2] = string.char(math.floor(w / 256) % 256)
            t[i + 3] = string.char(math.floor(w / 65536) % 256)
            t[i + 4] = string.char(math.floor(w / 16777216) % 256)
            i += 4
        end
    end
    while i < n do
        t[i + 1] = string.char(rb(a + i))
        i += 1
    end
    return table.concat(t)
end

local sliceAt = os.clock()
local function breathe()
    if S.inTick and os.clock() - sliceAt > 0.004 then
        tickYield()
        checkWorld(true)
        sliceAt = os.clock()
    end
end

local CATEGORY = {}
local CATEGORIES = { "All", "Rifles", "Marksman", "Shotguns", "Pistols", "Heavy", "Melee", "Utility", "Charms", "Finishers" }

do
    local function cat(name, list)
        for w in string.gmatch(list, "[^|]+") do
            CATEGORY[w] = name
        end
    end
    cat("Rifles", "Assault Rifle|Burst Rifle|Energy Rifle|Permafrost|Wildcat|Distortion|Gunblade|Paintball Gun|Flamethrower")
    cat("Marksman", "Sniper|Bow|Crossbow")
    cat("Shotguns", "Shotgun|Shorty")
    cat("Pistols", "Handgun|Energy Pistols|Revolver|Uzi|Spray|Flare Gun|Exogun|Slingshot|Warper|Daggers|Glass Cannon")
    cat("Heavy", "Minigun|RPG|Grenade Launcher")
    cat("Melee", "Knife|Katana|Fists|Battle Axe|Maul|Chainsaw|Scythe|Spear|Trowel|Riot Shield")
end

local nameCache = {}
local nameCacheAt = os.clock()

local function stdstr(p)
    local size = rp(p + 0x10)
    local cap = rp(p + 0x18)
    if size == 0 or size > 128 or cap < size then return nil end
    local d = p
    if cap > 15 then
        d = rp(p)
        if not okp(d) then return nil end
    end
    return bytes(d, size)
end

local function nameFresh(inst)
    if not okp(inst) then return "" end
    local np = rp(inst + O.name)
    if not okp(np) then return "" end
    return stdstr(np) or ""
end

local function nameOf(inst)
    if not okp(inst) then return "" end
    local np = rp(inst + O.name)
    if not okp(np) then return "" end
    local c = nameCache[np]
    if c then return c end
    local s = stdstr(np) or ""
    if s ~= "" then nameCache[np] = s end
    return s
end

local function readVec(parent)
    if not okp(parent) then return nil end
    local start = rp(parent + O.children)
    if not okp(start) then return nil end
    local b, e, c = rp(start), rp(start + 8), rp(start + 16)
    if not okp(b) or e < b or c < e or (e - b) % 16 ~= 0 then return nil end
    local n = (e - b) / 16
    if n > 4096 then return nil end
    return { start = start, b = b, e = e, n = n }
end

local function kids(parent)
    local h = readVec(parent)
    if not h then return nil end
    local t = {}
    for i = 0, h.n - 1 do
        local p = rp(h.b + i * 16)
        if okp(p) then t[#t + 1] = p end
    end
    return t, h
end

local function children(parent)
    local out = {}
    local list = kids(parent)
    if not list then return out end
    for i = 1, #list do
        local n = nameOf(list[i])
        if n ~= "" then out[#out + 1] = { addr = list[i], name = n } end
    end
    return out
end

local function findChild(parent, name)
    local list = kids(parent)
    if not list then return 0 end
    for i = 1, #list do
        if nameOf(list[i]) == name then return list[i] end
    end
    return 0
end

local function parentOf(inst)
    if not okp(inst) then return 0 end
    return rp(inst + O.parent)
end

local function swapContents(a, b)
    if not okp(a) or not okp(b) or a == b then return false end
    local qa, qb = parentOf(a), parentOf(b)
    if not okp(qa) or not okp(qb) or qa == qb then return false end
    local cs = O.children
    local ca0, ca1 = rp(a + cs), rp(a + cs + 8)
    local cb0, cb1 = rp(b + cs), rp(b + cs + 8)
    if not okp(ca0) or not okp(cb0) or not ptrOrZero(ca1) or not ptrOrZero(cb1) then return false end
    local sa = kids(a)
    local sb = kids(b)
    if not sa or not sb then return false end

    wp(a + cs, cb0)
    wp(a + cs + 8, cb1)
    wp(b + cs, ca0)
    wp(b + cs + 8, ca1)
    for i = 1, #sb do wp(sb[i] + O.parent, a) end
    for i = 1, #sa do wp(sa[i] + O.parent, b) end

    local pp = O.primary
    local pa0, pa1 = rp(a + pp), rp(a + pp + 8)
    local pb0, pb1 = rp(b + pp), rp(b + pp + 8)
    if PRIMARY_SLOT and ptrOrZero(pa0) and ptrOrZero(pa1) and ptrOrZero(pb0) and ptrOrZero(pb1) then
        wp(a + pp, pb0)
        wp(a + pp + 8, pb1)
        wp(b + pp, pa0)
        wp(b + pp + 8, pa1)
    end
    local fa = memory_read("float", a + O.scale) or 0
    local fb = memory_read("float", b + O.scale) or 0
    if fa > 0 and fb > 0 and fa ~= fb then
        checkWorld()
        memory_write("float", a + O.scale, fb)
        checkWorld()
        memory_write("float", b + O.scale, fa)
    end
    return true
end

local function swapNames(a, b)
    if not okp(a) or not okp(b) or a == b then return false end
    local na, nb = rp(a + O.name), rp(b + O.name)
    if not okp(na) or not okp(nb) then return false end
    wp(a + O.name, nb)
    wp(b + O.name, na)
    return true
end

local function swapKids(a, b)
    if not okp(a) or not okp(b) or a == b then return nil end
    local cs = O.children
    local a0, a1 = rp(a + cs), rp(a + cs + 8)
    local b0, b1 = rp(b + cs), rp(b + cs + 8)
    if not okp(a0) or not okp(b0) or a0 == b0 or not ptrOrZero(a1) or not ptrOrZero(b1) then return nil end
    local ka, kb = kids(a), kids(b)
    if not ka or not kb or #ka == 0 or #kb == 0 then return nil end
    wp(a + cs, b0)
    wp(a + cs + 8, b1)
    wp(b + cs, a0)
    wp(b + cs + 8, a1)
    for i = 1, #kb do wp(kb[i] + O.parent, a) end
    for i = 1, #ka do wp(ka[i] + O.parent, b) end
    return { a = a, b = b, ka = a0, kb = b0, ea = a1, eb = b1 }
end

local function undoKids(a, b, ka, kb, ea, eb)
    if not okp(a) or not okp(b) or not okp(ka) or not okp(kb) or not ptrOrZero(ea) or not ptrOrZero(eb) then return false end
    local cs = O.children
    if rp(a + cs) ~= kb or rp(b + cs) ~= ka then return false end
    local la, lb = kids(a) or {}, kids(b) or {}
    wp(a + cs, ka)
    wp(a + cs + 8, ea)
    wp(b + cs, kb)
    wp(b + cs + 8, eb)
    for i = 1, #la do wp(la[i] + O.parent, b) end
    for i = 1, #lb do wp(lb[i] + O.parent, a) end
    return true
end

local function validateOffsets(r)
    if parentOf(r.weapons) ~= r.viewmodels or parentOf(r.viewmodels) ~= r.assets then return false, "parent" end
    local lp = Players.LocalPlayer
    local ps = lp and lp:FindFirstChild("PlayerScripts")
    if not r.fallback and ps and ps.Address ~= r.scripts then return false, "children" end
    local list = kids(r.weapons)
    if not list or #list == 0 then return false, "weapons" end
    local seen = 0
    for i = 1, #list do
        local m = list[i]
        if nameOf(m) ~= "Unobtainable" then
            local sc = memory_read("float", m + O.scale) or 0
            local p0, p1 = rp(m + O.primary), rp(m + O.primary + 8)
            local c0, c1 = rp(m + O.children), rp(m + O.children + 8)
            if sc < 0.01 or sc > 100 or (PRIMARY_SLOT and (not ptrOrZero(p0) or not ptrOrZero(p1))) or not okp(c0) or not ptrOrZero(c1) then
                return false, "model " .. nameOf(m)
            end
            if PRIMARY_SLOT and p0 ~= 0 then
                local p = p0
                local found = false
                for _ = 1, 8 do
                    p = parentOf(p)
                    if p == m then found = true break end
                    if not okp(p) then break end
                end
                if not found then return false, "primary part " .. nameOf(m) end
            end
            seen += 1
            if seen >= 16 then break end
        end
    end
    return seen > 0
end

local function deriveLoaded(r)
    local vms = findChild(findChild(r.scripts, "Modules"), "ViewModels")
    local list = kids(vms)
    if not list or #list == 0 then return false end
    local function test(off)
        local zero, non, val = 0, 0, nil
        for i = 1, #list do
            local v = rp(list[i] + off)
            if v == 0 then
                zero += 1
            elseif val == nil or v == val then
                val = v
                non += 1
            else
                return false, 0, 0
            end
        end
        return true, zero, non
    end
    local ok, zero, non = test(O.loaded)
    if ok and zero > 0 and non > 0 then return true end
    local found = nil
    for off = 0x100, 0x200, 8 do
        local good, z, n = test(off)
        if good and z > 0 and n > 0 then
            if found then return false end
            found = off
        end
    end
    if found then
        log("module-loaded field moved: %x -> %x", O.loaded, found)
        O.loaded = found
        return true
    end
    return ok and (non == 0 or zero > 0)
end

local function isLoaded(module)
    return S.loadedOk and okp(module) and rp(module + O.loaded) ~= 0
end

local function resolve()
    local r = { datamodel = game.Address or 0, player = 0, scripts = 0, assets = 0, viewmodels = 0, weapons = 0, fallback = false, starter = 0 }
    local lp = Players.LocalPlayer
    r.player = lp and lp.Address or 0
    local sp = game:GetService("StarterPlayer")
    local spa = sp and sp.Address or 0
    if okp(r.player) then
        r.scripts = findChild(r.player, "PlayerScripts")
        r.assets = findChild(r.scripts, "Assets")
        if r.assets ~= 0 then r.starter = findChild(spa, "StarterPlayerScripts") end
    end
    if r.assets == 0 then
        r.scripts = findChild(spa, "StarterPlayerScripts")
        r.assets = findChild(r.scripts, "Assets")
        r.fallback = true
    end
    r.viewmodels = findChild(r.assets, "ViewModels")
    r.weapons = findChild(r.viewmodels, "Weapons")
    return r
end

local function rootValid(r)
    return r ~= nil and r.viewmodels ~= 0 and r.weapons ~= 0
end

stillValid = function(r)
    if not rootValid(r) then return false end
    local lp = Players.LocalPlayer
    if r.datamodel ~= (game.Address or 0) or r.player ~= (lp and lp.Address or 0) then return false end
    if parentOf(r.weapons) ~= r.viewmodels then return false end
    if parentOf(r.viewmodels) ~= r.assets then return false end
    if parentOf(r.assets) ~= r.scripts then return false end
    if nameFresh(r.viewmodels) ~= "ViewModels" then return false end
    if r.fallback and okp(r.player) and findChild(findChild(r.player, "PlayerScripts"), "Assets") ~= 0 then return false end
    return true
end

-- Per-instance liveness. The world guards only cover DataModel/JobId/asset-root changes; the
-- arena can destroy and rebuild a single viewmodel while every one of those stays identical.
-- A freed block usually still reads back its old parent pointer, so the chain has to land
-- exactly on root within maxDepth, or the instance is treated as gone and never written to.
local function underRoot(inst, root, maxDepth)
    if not okp(inst) or not okp(root) then return false end
    local p = inst
    for _ = 1, maxDepth or 6 do
        if p == root then return true end
        p = rp(p + O.parent)
        if not okp(p) then return false end
    end
    return p == root
end

local function journalPath()
    return CFG.dir .. "/journal.txt"
end

-- True once the game world those addresses belong to is gone (server change, rejoin, teleport).
-- Writing to a dead address can corrupt the new world and crash the client, so every undo path
-- checks this before touching memory.
local function worldGone()
    local dm = game.Address or 0
    if (S.world ~= 0 and dm ~= S.world) or gameLoading() then return true end
    if not S.inTick or S.tickSig == nil then return false end
    local sig = sigNow()
    return sig == nil or sig ~= S.tickSig
end

local function writeJournal()
    if worldGone() then
        if isfile(journalPath()) then pcall(delfile, journalPath()) end
        return
    end
    local lines = {}
    for _, ov in pairs(S.over) do
        for i = 1, #ov.writes do
            local w = ov.writes[i]
            lines[#lines + 1] = string.format("W %x %x %x", w.slot, w.orig, w.value)
        end
    end
    for _, ap in pairs(S.applied) do
        if ap.a ~= 0 then
            lines[#lines + 1] = string.format("C %x %x %x %x", ap.a, ap.b, ap.va, ap.vb)
        end
        for i = 1, #ap.names do
            local n = ap.names[i]
            lines[#lines + 1] = string.format("N %x %x %x %x", n.a, n.b, n.pa, n.pb)
        end
    end
    for _, set in pairs(S.cos.applied) do
        for _, rec in pairs(set) do
            if rec.ka then
                lines[#lines + 1] = string.format("K %x %x %x %x %x %x", rec.a, rec.b, rec.ka, rec.kb, rec.ea, rec.eb)
            end
            if rec.na then
                lines[#lines + 1] = string.format("N %x %x %x %x", rec.ma, rec.mb, rec.na, rec.nb)
            end
        end
    end
    if #lines == 0 then
        if isfile(journalPath()) then pcall(delfile, journalPath()) end
        return
    end
    local head = string.format("%s\nA %x\nO %x %x %x %x %x\n", tostring(game.JobId), game.Address or 0, O.children, O.parent, O.name, O.primary, O.scale)
    pcall(writefile, journalPath(), head .. table.concat(lines, "\n") .. "\n")
end

local function undoJournal()
    if not isfile(journalPath()) then return end
    local ok, text = pcall(readfile, journalPath())
    pcall(delfile, journalPath())
    if not ok or type(text) ~= "string" then return end
    local lines = {}
    for line in string.gmatch(text, "[^\r\n]+") do lines[#lines + 1] = line end
    if #lines < 3 or lines[1] ~= tostring(game.JobId) then return end
    local at = 2
    if string.sub(lines[2], 1, 2) == "A " then
        local a = tonumber(string.match(lines[2], "^A%s+(%x+)") or "", 16) or 0
        if a == 0 or a ~= (game.Address or 0) then return end
        at = 3
    end
    if #lines < at + 1 then return end
    local o = {}
    for v in string.gmatch(lines[at], "%x+") do o[#o + 1] = tonumber(v, 16) end
    if string.sub(lines[at], 1, 2) ~= "O " or #o ~= 5 then return end
    local keep = { children = O.children, parent = O.parent, name = O.name, primary = O.primary, scale = O.scale }
    O.children, O.parent, O.name, O.primary, O.scale = o[1], o[2], o[3], o[4], o[5]
    local undone = 0
    for i = #lines, at + 1, -1 do
        local kind = string.sub(lines[i], 1, 1)
        local p = {}
        for v in string.gmatch(string.sub(lines[i], 3), "%x+") do p[#p + 1] = tonumber(v, 16) end
        if kind == "W" and #p == 3 then
            if okp(p[1]) and rp(p[1]) == p[3] then
                wp(p[1], p[2])
                undone += 1
            end
        elseif kind == "C" and #p == 4 then
            if okp(p[1]) and okp(p[2]) and rp(p[1] + O.children) == p[4] and rp(p[2] + O.children) == p[3] then
                if swapContents(p[1], p[2]) then undone += 1 end
            end
        elseif kind == "N" and #p == 4 then
            if okp(p[1]) and okp(p[2]) and rp(p[1] + O.name) == p[4] and rp(p[2] + O.name) == p[3] then
                if swapNames(p[1], p[2]) then undone += 1 end
            end
        elseif kind == "K" and #p == 6 then
            if undoKids(p[1], p[2], p[3], p[4], p[5], p[6]) then undone += 1 end
        end
    end
    for k, v in pairs(keep) do O[k] = v end
    log("undid %d changes left by an earlier session", undone)
end

local function savePicks()
    local names = {}
    for w in pairs(S.desired) do names[#names + 1] = w end
    table.sort(names)
    local parts = {}
    for i = 1, #names do parts[#parts + 1] = names[i] .. ":" .. S.desired[names[i]] end
    pcall(writefile, CFG.dir .. "/picks.txt", table.concat(parts, "|"))
end

local function loadPicks()
    if not isfile(CFG.dir .. "/picks.txt") then return end
    local ok, text = pcall(readfile, CFG.dir .. "/picks.txt")
    if not ok or type(text) ~= "string" then return end
    for item in string.gmatch(text, "[^|]+") do
        local c = string.find(item, ":", 1, true)
        if c and c > 1 and c < #item then
            S.desired[string.sub(item, 1, c - 1)] = string.sub(item, c + 1)
        end
    end
    if next(S.desired) then S.desiredChanged = true end
end

local function saveCos()
    local lines = {}
    for kind, set in pairs(S.cos.desired) do
        for from, to in pairs(set) do
            lines[#lines + 1] = kind .. "\t" .. from .. "\t" .. to
        end
    end
    table.sort(lines)
    pcall(writefile, CFG.dir .. "/cosmetics.txt", table.concat(lines, "\n"))
end

local function loadCos()
    if not isfile(CFG.dir .. "/cosmetics.txt") then return end
    local ok, text = pcall(readfile, CFG.dir .. "/cosmetics.txt")
    if not ok or type(text) ~= "string" then return end
    for line in string.gmatch(text, "[^\r\n]+") do
        local kind, from, to = string.match(line, "^(%a+)\t([^\t]+)\t([^\t]+)$")
        if kind and S.cos.desired[kind] and from ~= to then
            S.cos.desired[kind][from] = to
            S.desiredChanged = true
        end
    end
end

function Core.scan()
    S.scanAt = os.clock()
    local r = S.root
    local weapons = {}
    local skins = {}
    if rootValid(r) then
        local wk = children(r.weapons)
        for i = 1, #wk do
            if wk[i].name ~= "Unobtainable" then weapons[#weapons + 1] = wk[i].name end
        end
        table.sort(weapons)
        local wset = {}
        for i = 1, #weapons do wset[weapons[i]] = true end

        local seen = {}
        local folders = children(r.viewmodels)
        for f = 1, #folders do
            local folder = folders[f]
            if folder.name ~= "Weapons" and folder.name ~= "WIP" and folder.name ~= "Unobtainable" then
                local h = readVec(folder.addr)
                if h then
                    local fc = S.folders[folder.addr]
                    if not (fc and fc.b == h.b and fc.e == h.e) then
                        fc = { b = h.b, e = h.e, names = {} }
                        local list = children(folder.addr)
                        for i = 1, #list do fc.names[#fc.names + 1] = list[i].name end
                        breathe()
                    end
                    for i = 1, #fc.names do
                        local n = fc.names[i]
                        local si = { name = n, folder = folder.name, weapon = "" }
                        if wset[folder.name] then
                            si.weapon = folder.name
                        elseif S.learned[n] and wset[S.learned[n]] then
                            si.weapon = S.learned[n]
                        else
                            local best = 0
                            for k = 1, #weapons do
                                local w = weapons[k]
                                if #n > #w + 1 and #w > best and string.sub(n, -#w) == w and string.sub(n, -#w - 1, -#w - 1) == " " then
                                    si.weapon = w
                                    best = #w
                                end
                            end
                        end
                        skins[#skins + 1] = si
                    end
                    seen[folder.addr] = fc
                end
            end
        end
        S.folders = seen
    end

    table.sort(skins, function(a, b)
        if a.name ~= b.name then return a.name < b.name end
        local x = a.folder == a.weapon and 1 or 0
        local y = b.folder == b.weapon and 1 or 0
        return x > y
    end)
    local uniq = {}
    for i = 1, #skins do
        if i == 1 or skins[i].name ~= skins[i - 1].name then uniq[#uniq + 1] = skins[i] end
    end
    skins = uniq

    local changed = #weapons ~= #S.weapons or #skins ~= #S.skins
    if not changed then
        for i = 1, #weapons do
            if weapons[i] ~= S.weapons[i] then changed = true break end
        end
    end
    if not changed then
        for i = 1, #skins do
            if skins[i].name ~= S.skins[i].name or skins[i].folder ~= S.skins[i].folder then changed = true break end
        end
    end
    if not changed then return end

    local index = {}
    local byWeapon = {}
    for i = 1, #skins do
        index[skins[i].name] = skins[i]
        local w = skins[i].weapon
        if w ~= "" then
            local t = byWeapon[w]
            if not t then t = {} byWeapon[w] = t end
            t[#t + 1] = skins[i].name
        end
    end
    S.weapons = weapons
    S.skins = skins
    S.skinIndex = index
    S.skinsByWeapon = byWeapon
    S.catalogGrew = true
    S.uiDirty = true
    log("catalog: %d weapons, %d skins", #weapons, #skins)
end

local EFFECT_FOLDERS = {
    "Misc/MuzzleFlashes", "Misc/SmokeClouds", "Misc/BurningEffects", "Misc/MolotovExplosionEffects",
    "Misc/FlamethrowerFlames", "Misc/FlamethrowerAirblasts", "Misc/DeflectHitEffects",
    "Misc/DeflectActiveEffects", "Misc/BlipEffects", "Misc/ChainsawParticles", "Misc/WarHornEffects",
    "Projectiles", "Throwables",
}

local function effectFolder(path)
    local at = S.root.assets
    for part in string.gmatch(path, "[^/]+") do
        if at == 0 then break end
        at = findChild(at, part)
    end
    return at
end

local cfCache = {}

local function codeVms()
    local r = S.root
    local c = cfCache.vms
    if c and c.root == r and okp(c.addr) and os.clock() - c.at < 5 and nameFresh(c.addr) == "ViewModels" then
        return c.addr
    end
    local addr = findChild(findChild(r.scripts, "Modules"), "ViewModels")
    cfCache.vms = { root = r, addr = addr, at = os.clock() }
    return addr
end

local function codeFolder(weapon)
    local vms = codeVms()
    if vms == 0 then return 0 end
    local r = S.root
    local now = os.clock()
    local c = cfCache[weapon]
    if c and c.root == r and c.vms == vms and now - c.at < 1.5 and okp(c.addr)
        and parentOf(c.addr) == vms and nameFresh(c.addr) == c.name then
        return c.addr
    end
    local name = "Base" .. weapon
    local addr = findChild(vms, name)
    if addr == 0 then
        name = weapon
        addr = findChild(vms, name)
    end
    cfCache[weapon] = { root = r, vms = vms, addr = addr, name = name, at = now }
    return addr
end

-- Donors are spare instances anywhere under starter whose Name can be lent to a folder that
-- has no child with the wanted name (effect folders missing a skin slot). This used to be a
-- full 60k-instance walk of starter run on EVERY reconcile before any pick: 14 seconds before
-- a single swap could happen. Now it is a single lazy walk (run during the settling hold as
-- a prewarm, or on first donor() call), and only looks at the tree once per world.
local function buildDonorIndex()
    local r = S.root
    if not r or r.starter == 0 or r.fallback then
        S.donors = {}
        S.donorsAt = os.clock()
        return
    end
    local t0 = os.clock()
    local idx = {}
    local budget = 60000
    local count = 0
    local visits = 0
    local function walk(inst, depth)
        if depth > 8 or budget < 0 or S.stopReq then return end
        local list = kids(inst)
        if not list then return end
        for i = 1, #list do
            budget -= 1
            visits = visits + 1
            if budget < 0 or S.stopReq then return end
            local c = list[i]
            local n = nameOf(c)
            if n ~= "" then
                local t = idx[n]
                if not t then
                    t = {}
                    idx[n] = t
                    count += 1
                end
                t[#t + 1] = c
                walk(c, depth + 1)
            end
        end
    end
    walk(r.starter, 0)
    S.donors = idx
    S.donorsAt = os.clock()
    S.donorMissed = false
    log("%d donor names indexed in %.2fs", count, os.clock() - t0)
end

local function donorInUse(inst)
    for _, ap in pairs(S.applied) do
        for i = 1, #ap.names do
            if ap.names[i].a == inst or ap.names[i].b == inst then return true end
        end
    end
    return false
end

local function donor(name, pending)
    local r = S.root
    if not r or r.starter == 0 or r.fallback then return 0 end
    if not S.donors then buildDonorIndex() end
    local list = S.donors[name]
    if list then
        for i = 1, #list do
            local d = list[i]
            local busy = donorInUse(d)
            if not busy then
                for k = 1, #pending do
                    if pending[k].a == d or pending[k].b == d then busy = true break end
                end
            end
            if not busy and nameFresh(d) == name then
                local p, chain = d, true
                for _ = 1, 12 do
                    if p == 0 or p == r.starter then break end
                    local q = parentOf(p)
                    if not okp(q) then chain = false break end
                    p = q
                end
                if chain and p == r.starter then return d end
            end
        end
    end
    return 0
end

local function recordSwap(a, b, out)
    local pa, pb = rp(a + O.name), rp(b + O.name)
    local qa, qb = parentOf(a), parentOf(b)
    if not swapNames(a, b) then return false end
    out[#out + 1] = { a = a, b = b, pa = pa, pb = pb, qa = qa, qb = qb }
    return true
end

local function redirectName(folder, key, pick, toDefault, out, missed)
    if folder == 0 or key == pick then return false end
    local k, p = findChild(folder, key), findChild(folder, pick)
    if k ~= 0 and p ~= 0 then return recordSwap(k, p, out) end
    local want = p ~= 0 or (k ~= 0 and toDefault and findChild(folder, "Default") ~= 0)
    if not want then return false end
    local d = donor(p ~= 0 and key or pick, out)
    if d == 0 then
        missed[#missed + 1] = nameOf(folder)
        log("%s: no spare \"%s\" name left to lend, %s keeps its own here", nameOf(folder), p ~= 0 and key or pick, key)
        return false
    end
    return recordSwap(p ~= 0 and p or k, d, out)
end

local function isDefaultCodeFolder(folder, weapon, key)
    return folder ~= 0 and key == weapon and nameOf(folder) == weapon and findChild(folder, key) == 0
end

local function redirectCode(folder, weapon, key, pick, out, missed)
    if folder == 0 or key == pick then return false, false end
    if not isDefaultCodeFolder(folder, weapon, key) then
        local k, p = findChild(folder, key), findChild(folder, pick)
        if k ~= 0 and p == 0 and key ~= weapon then
            local d = donor(pick, out)
            if d == 0 then
                missed[#missed + 1] = nameOf(folder)
                log("%s: no spare \"%s\" name left to lend, %s keeps its own code", nameOf(folder), pick, key)
                return false, false
            end
            return recordSwap(k, d, out), false
        end
        return redirectName(folder, key, pick, false, out, missed), false
    end
    local p = findChild(folder, pick)
    if p == 0 then return false, false end
    if not isLoaded(p) then
        log("%s code is not loaded by the game yet; the default %s keeps its own code until it is", pick, weapon)
        return false, true
    end
    return recordSwap(folder, p, out), false
end

local function missingNeededPart(weapon, base, pick)
    if weapon == "Flare Gun" then
        if findChild(findChild(base, "ItemVisual"), "Shell") ~= 0 and findChild(findChild(pick, "ItemVisual"), "Shell") == 0 then
            return true
        end
    end
    return false
end

local function templates(weapon, skin)
    local si = S.skinIndex[skin]
    if not si then return 0, 0 end
    local base = findChild(S.root.weapons, weapon)
    local pick = findChild(findChild(S.root.viewmodels, si.folder), skin)
    local ap = S.applied[weapon]
    if ap and ap.skin == skin and ap.a ~= 0 and rp(ap.a + O.children) == ap.vb then
        base = ap.b
        pick = ap.a
    end
    return base, pick
end

local function missingNeededPartByName(weapon, skin)
    local base, pick = templates(weapon, skin)
    return base ~= 0 and pick ~= 0 and missingNeededPart(weapon, base, pick)
end

local UNNAMED = { MeshPart = true, Primary = true, Part = true, _charm_attachment_model = true }

local function modelFits(weapon, skin)
    if not S.skinIndex[skin] then return false end
    local base, pick = templates(weapon, skin)
    if base == 0 or pick == 0 then return false end
    if weapon == "Medkit" then
        local tops = children(base)
        for i = 1, #tops do
            if not UNNAMED[tops[i].name] and findChild(pick, tops[i].name) == 0 then return false end
        end
    end
    if missingNeededPart(weapon, base, pick) then return false end
    return skin ~= "Keynade"
end

function Core.restoreOverride(weapon)
    local ov = S.over[weapon]
    if not ov then return end
    if not worldGone() and stillValid(S.root) then Defs.restore(ov.writes) end
    S.over[weapon] = nil
end

-- A swap record is only restorable while both models still hang under the folders they were
-- applied to. Once the arena rebuilds a model, its address can belong to freed or reused
-- heap; restoring it then corrupts the allocator and takes the client down a match later.
function Core.swapAlive(ap)
    if not ap then return false end
    if ap.a == 0 or ap.b == 0 then return true end
    local r = S.root
    if not r or not rootValid(r) then return false end
    if not ap.qa or parentOf(ap.a) ~= ap.qa then return false end
    if not ap.qb or parentOf(ap.b) ~= ap.qb then return false end
    if not underRoot(ap.qa, r.viewmodels, 4) or not underRoot(ap.qb, r.viewmodels, 4) then return false end
    return true
end

function Core.restoreSwaps(weapon)
    local ap = S.applied[weapon]
    if not ap then return end
    if worldGone() or not stillValid(S.root) or not Core.swapAlive(ap) then
        if not worldGone() then log("%s: swap record dropped, its models are gone (no write)", weapon) end
        S.applied[weapon] = nil
        return
    end
    if ap.a ~= 0 and rp(ap.a + O.children) == ap.vb and rp(ap.b + O.children) == ap.va then
        swapContents(ap.a, ap.b)
    end
    for i = #ap.names, 1, -1 do
        local n = ap.names[i]
        local parentsOk = (not n.qa or parentOf(n.a) == n.qa) and (not n.qb or parentOf(n.b) == n.qb)
        if parentsOk and rp(n.a + O.name) == n.pb and rp(n.b + O.name) == n.pa then
            swapNames(n.a, n.b)
        end
        if rp(n.a + O.name) ~= n.pa or rp(n.b + O.name) ~= n.pb then
            log("%s: names not back after undo: %s / %s", weapon, nameFresh(n.a), nameFresh(n.b))
        end
    end
    S.applied[weapon] = nil
end

function Core.restore(weapon)
    Core.restoreOverride(weapon)
    Core.restoreSwaps(weapon)
end

function Core.restoreAll()
    if worldGone() or not stillValid(S.root) then
        S.over = {}
        S.applied = {}
        S.retry = {}
        S.defRetry = {}
        S.defFails = {}
        S.cos.applied = { charm = {}, finisher = {} }
        S.cos.retry = {}
        S.cos.cache = {}
        if isfile(journalPath()) then pcall(delfile, journalPath()) end
        log("world changed: old swaps dropped (cannot be undone here)")
        return
    end
    local names = {}
    for w in pairs(S.applied) do names[#names + 1] = w end
    for w in pairs(S.over) do names[#names + 1] = w end
    for i = 1, #names do Core.restore(names[i]) end
    Cos.undoAll()
end

local function undoNames(list)
    for i = #list, 1, -1 do swapNames(list[i].a, list[i].b) end
end

function Core.apply(weapon, skinName)
    local info = S.skinIndex[skinName]
    if not info then
        setStatus(false, "%s is not loaded yet", skinName)
        return false
    end

    local base = ""
    local eq = S.equipped[weapon]
    if eq and eq ~= "" and S.skinIndex[eq] then base = eq end

    if base == skinName then
        Core.restoreSwaps(weapon)
        S.applied[weapon] = { weapon = weapon, skin = skinName, base = base, a = 0, b = 0, va = 0, vb = 0, names = {}, missed = {}, code = false, codeWait = false, codePrime = false, codeModule = 0 }
        setStatus(true, "%s is already equipped on %s", skinName, weapon)
        return true
    end

    local cur = S.applied[weapon]
    if cur and cur.skin == skinName and cur.base == base then return true end

    local kick = {}
    for w, ap in pairs(S.applied) do
        if ap.skin == skinName and w ~= weapon then kick[#kick + 1] = w end
    end
    for i = 1, #kick do Core.restoreSwaps(kick[i]) end
    Core.restoreSwaps(weapon)

    local r = S.root
    local wep
    if base == "" then
        wep = findChild(r.weapons, weapon)
    else
        wep = findChild(findChild(r.viewmodels, S.skinIndex[base].folder), base)
    end
    if wep == 0 then
        setStatus(false, "%s template not found", base == "" and weapon or base)
        return false
    end
    local skin = findChild(findChild(r.viewmodels, info.folder), skinName)
    if skin == 0 then
        setStatus(false, "%s is not loaded yet", skinName)
        return false
    end

    local rec = { weapon = weapon, skin = skinName, base = base, a = 0, b = 0, va = 0, vb = 0, names = {}, missed = {}, code = false, codeWait = false, codePrime = false, codeModule = 0 }
    local key = base == "" and weapon or base
    local folder = codeFolder(weapon)
    local codeModule = findChild(folder, skinName)
    local defaultFolder = isDefaultCodeFolder(folder, weapon, key)
    local keyModule = not defaultFolder and key ~= weapon and findChild(folder, key) ~= 0

    local okCode, wait = redirectCode(folder, weapon, key, skinName, rec.names, rec.missed)
    rec.codeWait = wait
    if okCode then
        rec.code = true
        log("%s code runs as %s", skinName, key)
    end
    if (codeModule ~= 0 or keyModule) and not rec.code and not (defaultFolder and rec.codeWait) then
        undoNames(rec.names)
        S.unsafe[weapon] = true
        log("%s -> %s: its code cannot run as %s, so nothing is applied (no half sets)", weapon, skinName, key)
        setStatus(false, "%s: its code cannot run as %s here - not applied (a half set can remove the weapon)", skinName, key)
        return false
    end
    S.unsafe[weapon] = nil
    rec.codePrime = base ~= "" and codeModule ~= 0 and not isLoaded(codeModule) and isDefaultCodeFolder(folder, weapon, weapon)
    if rec.codeWait or rec.codePrime then rec.codeModule = codeModule end

    local va = rp(wep + O.children)
    local vb = rp(skin + O.children)
    rec.qa = parentOf(wep)
    rec.qb = parentOf(skin)
    if not swapContents(wep, skin) then
        undoNames(rec.names)
        setStatus(false, "%s: the client refused the swap", skinName)
        return false
    end
    rec.a = wep
    rec.b = skin
    rec.va = va
    rec.vb = vb
    S.applied[weapon] = rec
    writeJournal()

    local effects = 0
    for i = 1, #EFFECT_FOLDERS do
        if redirectName(effectFolder(EFFECT_FOLDERS[i]), key, skinName, true, rec.names, rec.missed) then
            effects += 1
            log("%s: %s effects follow %s", EFFECT_FOLDERS[i], key, skinName)
        end
    end
    local missed = #rec.missed
    writeJournal()

    local via = base == "" and weapon or base
    if rec.codeWait then
        setStatus(true, "%s on the default %s - respawn to see it", skinName, weapon)
    elseif S.equipped[weapon] == nil then
        setStatus(true, "%s on %s - hold %s once, then re-equip", skinName, weapon, weapon)
    elseif missed > 0 then
        setStatus(true, "%s via %s (%d effect sets, %d kept as %s: no spare name) - respawn to see it", skinName, via, effects, missed, via)
    else
        setStatus(true, "%s via %s (%d effect sets) - respawn to see it", skinName, via, effects)
    end
    return true
end

function Core.checkSwaps()
    local dead = {}
    for w, ap in pairs(S.applied) do
        if not Core.swapAlive(ap) then dead[#dead + 1] = w end
    end
    for i = 1, #dead do
        S.applied[dead[i]] = nil
        S.retry[dead[i]] = nil
        log("self-check: %s swap record dropped, its models are gone - applying fresh", dead[i])
    end
    local stale = {}
    for w, ap in pairs(S.applied) do
        local what = nil
        if ap.a ~= 0 and (rp(ap.a + O.children) ~= ap.vb or rp(ap.b + O.children) ~= ap.va) then what = "model" end
        if not what then
            for i = 1, #ap.names do
                local n = ap.names[i]
                if rp(n.a + O.name) ~= n.pb or rp(n.b + O.name) ~= n.pa then what = "name" break end
            end
        end
        if what == "model" and (rp(ap.a + O.children) == 0 or rp(ap.b + O.children) == 0) then what = nil end
        if what then
            log("self-check: %s -> %s: a %s swap is no longer in place, redoing", w, ap.skin, what)
            stale[#stale + 1] = w
        end
    end
    for i = 1, #stale do
        Core.restoreSwaps(stale[i])
        S.retry[stale[i]] = nil
    end
    local loaded = {}
    for w, ap in pairs(S.applied) do
        if ap.codeWait and ap.codeModule ~= 0 and isLoaded(ap.codeModule) then loaded[#loaded + 1] = w end
    end
    for i = 1, #loaded do
        log("self-check: %s code is loaded now, redoing %s", S.applied[loaded[i]].skin, loaded[i])
        Core.restoreSwaps(loaded[i])
        S.retry[loaded[i]] = nil
    end
    for w, ap in pairs(S.applied) do
        if ap.codePrime and ap.codeModule ~= 0 and isLoaded(ap.codeModule) then
            ap.codePrime = false
            setStatus(true, "%s code is loaded - switch back to the default %s now (it stays loaded until you leave this server)", ap.skin, w)
        end
    end
    return #dead > 0 or #stale > 0 or #loaded > 0
end

local function defKey(weapon)
    local eq = S.equipped[weapon]
    if eq and eq ~= "" then return eq end
    return weapon
end

local SKIN_CODED = { Daggers = true, Crossbow = true, Chainsaw = true, RPG = true, Slingshot = true, Gunblade = true }

local function blocked(weapon, skin, force)
    local eq = defKey(weapon)
    local ap = S.applied[weapon]
    local swapped = ap and ap.skin == skin and ap.code
    if swapped or eq == skin then return false end
    local folder = codeFolder(weapon)
    local pick = findChild(folder, skin)
    if not SKIN_CODED[weapon] then
        if not CFG.allowMisfit and missingNeededPartByName(weapon, skin) and not (pick ~= 0 and isLoaded(pick)) then
            if force then
                setStatus(false, "%s can't go on the default %s: the default code waits for a part it doesn't have. It works over a %s skin you own once its code is loaded", skin, weapon, weapon)
            end
            return true
        end
        if pick == 0 or not isDefaultCodeFolder(folder, weapon, eq) or isLoaded(pick) or CFG.allowMisfit or modelFits(weapon, skin) then
            return false
        end
        if force then
            setStatus(false, "%s needs its code loaded first: equip an owned %s skin with it picked, hold it once, then go back to the default", skin, weapon)
        end
        return true
    end
    if pick == 0 or not isDefaultCodeFolder(folder, weapon, eq) or isLoaded(pick) then return false end
    if force then
        setStatus(false, "%s needs its code loaded first: equip an owned %s skin with %s picked, hold it once, then go back to the default %s", skin, weapon, skin, weapon)
    end
    return true
end

function Core.applyDefs(weapon, skin)
    local from = defKey(weapon)
    Core.restoreOverride(weapon)
    if from == skin then
        S.over[weapon] = { skin = skin, from = from, writes = {}, verifiedAt = os.clock() }
        return true, false
    end
    setStatus(true, "loading %s animations and sounds (the menu pauses for a few seconds)...", skin)
    S.uiDirty = true
    pause(0.05)
    local writes, why = Defs.redirect(from, skin)
    if not writes then
        setStatus(false, "%s: %s", skin, why)
        log("definition redirect %s -> %s failed: %s", from, skin, why)
        return false, why == "definitions not loaded yet"
    end
    log("definition redirect %s -> %s (%d entries)", from, skin, #writes)
    S.over[weapon] = { skin = skin, from = from, writes = writes, verifiedAt = os.clock() }
    writeJournal()
    setStatus(true, "%s is on %s with its animations and sounds - respawn to see it", skin, weapon)
    return true, false
end

function Core.reconcile(force)
    local changed = force
    local desired = {}
    for w, s in pairs(S.desired) do desired[w] = s end

    local drop = {}
    for w, ap in pairs(S.applied) do
        if desired[w] ~= ap.skin then drop[w] = true end
    end
    for w, ov in pairs(S.over) do
        if desired[w] ~= ov.skin then drop[w] = true end
    end
    for w in pairs(drop) do
        Core.restore(w)
        changed = true
    end

    -- Donor names are searched lazily inside donor(); no full tree walk before applying.

    local now = os.clock()
    for w, skin in pairs(desired) do
        if blocked(w, skin, force) then
            if S.applied[w] or S.over[w] then
                Core.restore(w)
                changed = true
            end
        elseif not S.applied[w] then
            local r = S.retry[w]
            if not r then
                r = { attempts = 0, next = now }
                S.retry[w] = r
            end
            if force or (r.attempts < 10 and now >= r.next) then
                if Core.apply(w, skin) then
                    S.retry[w] = { attempts = 0, next = now }
                else
                    r.attempts += 1
                    r.next = now + 1.5
                end
                if S.unsafe[w] and S.retry[w] then S.retry[w].attempts = 10 end
                changed = true
            end
        end
    end

    for w, skin in pairs(desired) do
        if S.stopReq then break end
        if not blocked(w, skin, false) then
            local ap = S.applied[w]
            if not ap or ap.skin ~= skin then
                if S.over[w] then
                    Core.restoreOverride(w)
                    changed = true
                end
            else
                local ov = S.over[w]
                local on = ov ~= nil and ov.skin == skin and ov.from == defKey(w) and Defs.stillApplied(ov.writes)
                if on and ov.stale then on = false end
                if not on then
                    local fails = S.defFails[w] or 0
                    local due = S.defRetry[w] or now
                    if (force and fails == 0) or now >= due then
                        local ok, soon = Core.applyDefs(w, skin)
                        if ok then
                            S.defFails[w] = 0
                            S.defRetry[w] = now
                        else
                            S.defFails[w] = fails + 1
                            S.defRetry[w] = os.clock() + (fails >= 2 and 120 or (soon and 10 or 30))
                        end
                        changed = true
                    end
                end
            end
        end
    end

    if changed then
        writeJournal()
        S.uiDirty = true
    end
end

function Core.reset(why)
    -- Called when the asset root stopped validating mid-session: the game rebuilt or
    -- replaced its ViewModels. Those objects may already be freed, so restoring them
    -- by address can corrupt the heap. Forget the old swaps and never write to them.
    S.cos.applied = { charm = {}, finisher = {} }
    S.cos.cache = {}
    S.cos.retry = {}
    S.applied = {}
    S.over = {}
    S.retry = {}
    S.defRetry = {}
    S.defFails = {}
    S.folders = {}
    S.fpB, S.fpE = 0, 0
    S.donors = nil
    S.donorSearched = nil
    S.donorsAt = 0
    S.unsafe = {}
    S.equipped = {}
    S.root = nil
    S.offsetsOk = false
    S.loadedOk = false
    nameCache = {}
    strCache = {}
    if isfile(journalPath()) then pcall(delfile, journalPath()) end
    S.uiDirty = true
    log("asset root reset (%s) - old swaps dropped", why)
end

function Cos.folders(kind)
    if kind == "charm" then
        local r = S.root
        return findChild(r.assets, "Charms"), findChild(findChild(r.scripts, "Modules"), "Charms")
    end
    local rs = game:GetService("ReplicatedStorage")
    return findChild(findChild(rs and rs.Address or 0, "Modules"), "Finishers"), 0
end

function Cos.scan()
    for _, kind in ipairs({ "charm", "finisher" }) do
        local folder = Cos.folders(kind)
        local h = readVec(folder)
        local c = S.cos.cache[kind]
        if h and not (c and c.b == h.b and c.e == h.e) then
            local names = {}
            local list = children(folder)
            for i = 1, #list do names[#names + 1] = list[i].name end
            table.sort(names)
            S.cos.cache[kind] = { b = h.b, e = h.e }
            S.cos.lists[kind] = names
            S.uiDirty = true
            log("%d %ss found", #names, kind)
            breathe()
        end
    end
end

function Cos.inPlace(rec)
    if rec.qa and parentOf(rec.a) ~= rec.qa then return false end
    if rec.qb and parentOf(rec.b) ~= rec.qb then return false end
    if rec.qma and rec.ma ~= 0 and parentOf(rec.ma) ~= rec.qma then return false end
    if rec.qmb and rec.mb ~= 0 and parentOf(rec.mb) ~= rec.qmb then return false end
    if rec.ka and (rp(rec.a + O.children) ~= rec.kb or rp(rec.b + O.children) ~= rec.ka) then return false end
    if rec.na and (rp(rec.ma + O.name) ~= rec.nb or rp(rec.mb + O.name) ~= rec.na) then return false end
    return true
end

function Cos.undo(kind, from)
    local rec = S.cos.applied[kind][from]
    if not rec then return end
    if worldGone() or not stillValid(S.root) or not Cos.inPlace(rec) then
        S.cos.applied[kind][from] = nil
        return
    end
    if rec.ka then undoKids(rec.a, rec.b, rec.ka, rec.kb, rec.ea, rec.eb) end
    if rec.na and rp(rec.ma + O.name) == rec.nb and rp(rec.mb + O.name) == rec.na then
        swapNames(rec.ma, rec.mb)
    end
    S.cos.applied[kind][from] = nil
end

function Cos.undoAll()
    for kind, set in pairs(S.cos.applied) do
        local names = {}
        for from in pairs(set) do names[#names + 1] = from end
        for i = 1, #names do Cos.undo(kind, names[i]) end
    end
end

function Cos.busy(kind, from, to)
    for f, rec in pairs(S.cos.applied[kind]) do
        if f ~= from and (f == to or rec.to == from or rec.to == to) then return true end
    end
    return false
end

function Cos.apply(kind, from, to)
    local folder, mods = Cos.folders(kind)
    if folder == 0 then return false, "the " .. kind .. " folder is not loaded yet" end
    local a, b = findChild(folder, from), findChild(folder, to)
    if a == 0 or b == 0 then return false, (a == 0 and from or to) .. " is not loaded yet" end
    local rec = { to = to }
    if kind == "finisher" then
        local na, nb = rp(a + O.name), rp(b + O.name)
        if not swapNames(a, b) then return false, "the client refused the swap" end
        rec.ma, rec.mb, rec.na, rec.nb = a, b, na, nb
        rec.qa, rec.qb = parentOf(a), parentOf(b)
    else
        if mods ~= 0 then
            local ma, mb = findChild(mods, from), findChild(mods, to)
            if ma ~= 0 and mb ~= 0 then
                local na, nb = rp(ma + O.name), rp(mb + O.name)
                if swapNames(ma, mb) then
                    rec.ma, rec.mb, rec.na, rec.nb = ma, mb, na, nb
                    rec.qma, rec.qmb = parentOf(ma), parentOf(mb)
                end
            end
        end
        local k = swapKids(a, b)
        if not k then
            if rec.na then swapNames(rec.ma, rec.mb) end
            return false, "the client refused the swap"
        end
        rec.a, rec.b, rec.ka, rec.kb, rec.ea, rec.eb = k.a, k.b, k.ka, k.kb, k.ea, k.eb
        rec.qa, rec.qb = parentOf(a), parentOf(b)
    end
    S.cos.applied[kind][from] = rec
    return true
end

function Cos.reconcile(force)
    local changed = false
    local now = os.clock()
    for _, kind in ipairs({ "charm", "finisher" }) do
        local desired = S.cos.desired[kind]
        local applied = S.cos.applied[kind]
        local drop = {}
        for from, rec in pairs(applied) do
            if desired[from] ~= rec.to or not Cos.inPlace(rec) then drop[#drop + 1] = from end
        end
        for i = 1, #drop do
            Cos.undo(kind, drop[i])
            if desired[drop[i]] == nil then setStatus(true, "%s restored", drop[i]) end
            changed = true
        end
        for from, to in pairs(desired) do
            local key = kind .. "\t" .. from
            if not applied[from] and (force or now >= (S.cos.retry[key] or 0)) then
                if Cos.busy(kind, from, to) then
                    S.cos.retry[key] = now + 2
                    if force then setStatus(false, "%s or %s is already part of another %s swap - clear that one first", from, to, kind) end
                else
                    local ok, why = Cos.apply(kind, from, to)
                    if ok then
                        changed = true
                        S.cos.retry[key] = nil
                        if kind == "charm" then
                            setStatus(true, "%s now shows as %s - respawn to see it", from, to)
                        else
                            setStatus(true, "%s now plays as %s on your next elimination", from, to)
                        end
                    else
                        S.cos.retry[key] = now + 2
                        if force then setStatus(false, "%s -> %s: %s", from, to, tostring(why)) end
                    end
                end
            end
        end
    end
    if changed then S.uiDirty = true end
    return changed
end

local strCache = {}
local strCacheAt = os.clock()

local function tstr(p)
    if not okp(p) then return nil end
    local c = strCache[p]
    if c then return c end
    local len = ru32(p + L.strLen)
    if len == 0 or len > 64 then return nil end
    local s = bytes(p + L.strText, len)
    strCache[p] = s
    return s
end

local function tfind(t, key)
    if not L.tNode or not okp(t) then return nil end
    local lsz = tlsz(t)
    if not lsz then return nil end
    local node = rp(t + L.tNode)
    if not okp(node) then return nil end
    for i = 0, 2 ^ lsz - 1 do
        local n = node + i * 32
        local kp = rp(n + 16)
        if okp(kp) then
            local ktt = rb(n + 28) % 16
            if gctt(kp) == ktt and tstr(kp) == key then
                return n, rp(n), rb(n + 12) % 16, ktt
            end
        end
    end
    return nil
end

local function tfindString(t, key)
    local n, v, vtt, ktt = tfind(t, key)
    if not n or vtt ~= ktt or not okp(v) or gctt(v) ~= vtt then return nil end
    return tstr(v)
end

local function tfindTable(t, key)
    local n, v, vtt, ktt = tfind(t, key)
    if not n or vtt == ktt or not okp(v) or gctt(v) ~= vtt or gctt(v) ~= gctt(t) then return nil end
    return v
end

-- Skin definition kind from the keys the game reads: 1 Image, +2 Animations, +4 Rarity.
-- A valid table with none of those keys is a placeholder the game resolves as "no skin
-- definition" (War Horn is one on current builds): kind 0. nil means "not a definition table".
function Defs.defKind(t)
    if not okp(t) or not L.tNode or gctt(t) ~= 6 then return nil end
    local lsz = tlsz(t)
    if not lsz then return nil end
    local node = rp(t + L.tNode)
    if not okp(node) then return nil end
    local img, anim, rar, any = false, false, false, false
    for i = 0, 2 ^ lsz - 1 do
        local kp = rp(node + i * 32 + 16)
        if okp(kp) and gctt(kp) == rb(node + i * 32 + 28) % 16 then
            local s = tstr(kp)
            if s == "Image" then img = true
            elseif s == "Animations" then anim = true
            elseif s == "Rarity" then rar = true
            elseif s == "ItemName" then any = true end
        end
    end
    if not img then
        -- ItemName + Rarity tables are the shop/display registry, not skin definitions.
        if any or rar or anim then return nil end
        return 0
    end
    return 1 + (anim and 2 or 0) + (rar and 4 or 0)
end

function Defs.calibrate(t, key)
    if L.tNode then return tfind(t, key) ~= nil end
    for _, off in ipairs(NODE_OFFSETS) do
        L.tNode = off
        if tfind(t, key) then
            log("table node pointer confirmed at +0x%x (key %s)", off, key)
            return true
        end
    end
    L.tNode = nil
    return false
end

local function keysOf(t)
    if not L.tNode then return "" end
    local lsz = tlsz(t)
    local node = rp(t + L.tNode)
    local names = {}
    if lsz and lsz <= 10 and okp(node) then
        for i = 0, 2 ^ lsz - 1 do
            local kp = rp(node + i * 32 + 16)
            if okp(kp) and gctt(kp) == rb(node + i * 32 + 28) % 16 then
                local s = tstr(kp)
                if s then names[#names + 1] = s end
                if #names >= 24 then break end
            end
        end
    end
    return table.concat(names, ",")
end

function Defs.slots(name)
    local out = {}
    local ok, hits = pcall(getgc, name)
    if not ok or type(hits) ~= "table" then return out end
    local seen = {}
    for i = 1, #hits do
        local h = hits[i]
        local node = type(h) == "table" and h.addr or nil
        if type(node) == "number" and okp(node) and node % 8 == 0 and not seen[node] then
            seen[node] = true
            local kp = rp(node + 16)
            local ktt = rb(node + 28) % 16
            if okp(kp) and gctt(kp) == ktt and tstr(kp) == name then
                local val = rp(node)
                local vtt = rb(node + 12) % 16
                if okp(val) and vtt ~= ktt and gctt(val) == vtt then
                    if not L.tNode then Defs.calibrate(val, "Image") end
                    local kind = Defs.defKind(val)
                    if kind ~= nil then out[#out + 1] = { slot = node, value = val, kind = kind, vtt = vtt } end
                end
            end
        end
    end
    return out
end

local nodeOk = {}
local nodeOkAt = os.clock()

function Defs.sameArray(a, b)
    local lo, hi = math.min(a, b), math.max(a, b)
    local n = (hi - lo) / 32
    if n > 8192 then return true end
    local now = os.clock()
    if now - nodeOkAt > 8 then
        nodeOk = {}
        nodeOkAt = now
    end
    local ktt = rb(a + 28) % 16
    for i = 1, n - 1 do
        local node = lo + i * 32
        if nodeOk[node] ~= ktt then
            local kt = rb(node + 28) % 16
            if kt ~= 0 then
                local kp = rp(node + 16)
                if kt ~= ktt or not okp(kp) or gctt(kp) ~= ktt then return false end
            end
            nodeOk[node] = ktt
        end
    end
    return true
end

function Defs.fastSlots(name)
    local e = S.defIndex and S.defIndex[name]
    if not e then return nil end
    local node = e.slot
    if not okp(node) or rp(node) ~= e.value or rb(node + 12) % 16 ~= e.vtt then return nil end
    local kp = rp(node + 16)
    local ktt = rb(node + 28) % 16
    if not okp(kp) or gctt(kp) ~= ktt or tstr(kp) ~= name then return nil end
    local val = e.value
    if not okp(val) or ktt == e.vtt or gctt(val) ~= e.vtt then return nil end
    local kind = e.kind
    if kind == nil then kind = Defs.defKind(val) end
    if kind == nil then return nil end
    return { { slot = node, value = val, kind = kind, vtt = e.vtt } }
end

-- A GC slot is only safe to touch while its key is still the same GC string: a collected
-- table's block can be handed to new data, and rp(slot) can still equal the old value
-- pointer by luck. The key has to decode to the expected name before any write lands.
function Defs.slotIs(node, name)
    if not okp(node) then return false end
    local kp = rp(node + 16)
    local ktt = rb(node + 28) % 16
    if not okp(kp) or gctt(kp) ~= ktt then return false end
    return tstr(kp) == name
end

function Defs.pair(fs, ts, fromName, toName)
    local writes = {}
    local used = {}
    for i = 1, #fs do
        local f = fs[i]
        local kindF = Defs.defKind(f.value)
        if not used[f.slot] and kindF ~= nil then
            local best, bestD = nil, math.huge
            -- A placeholder `from` (kind 0: a valid empty table with no definition keys, like
            -- War Horn on current builds) still swaps with the target's real definition; the
            -- swap keeps both tables referenced by the registry so Luau's GC never frees the
            -- target's table while we hold the override, and restoring stays safe.
            for k = 1, #ts do
                local d = ts[k]
                local kindOk = kindF > 0 and d.kind == kindF or kindF == 0 and d.kind > 0
                if kindOk and d.vtt == f.vtt and not used[d.slot] then
                    local dist = math.abs(d.slot - f.slot)
                    if dist % 32 == 0 and dist <= 32 * 65536 and dist < bestD then
                        bestD = dist
                        best = d
                    end
                end
            end
            if best and not Defs.sameArray(f.slot, best.slot) then best = nil end
            if best and best.value ~= f.value and rp(f.slot) == f.value and rp(best.slot) == best.value
                and rb(f.slot + 12) % 16 == f.vtt and rb(best.slot + 12) % 16 == best.vtt
                and Defs.slotIs(f.slot, fromName) and Defs.slotIs(best.slot, toName) then
                used[f.slot] = true
                used[best.slot] = true
                wp(f.slot, best.value)
                wp(best.slot, f.value)
                writes[#writes + 1] = { slot = f.slot, orig = f.value, value = best.value, name = fromName }
                writes[#writes + 1] = { slot = best.slot, orig = best.value, value = f.value, name = toName }
            end
        end
    end
    return writes
end

function Defs.indexAround(ref, wanted, lens, idx, seen)
    local ktt = rb(ref + 28) % 16
    local vtt = rb(ref + 12) % 16
    local function visit(n)
        seen[n] = true
        local kt = rb(n + 28) % 16
        local vt = rb(n + 12) % 16
        if kt == 0 or vt == 0 then return 0 end
        local kp = rp(n + 16)
        if kt ~= ktt or vt ~= vtt or not okp(kp) or gctt(kp) ~= ktt then return -1 end
        local val = rp(n)
        if not okp(val) or gctt(val) ~= vt then return -1 end
        if lens[math.floor(rp(kp + 0x10) / 4294967296)] then
            local name = tstr(kp)
            if name and wanted[name] and not idx[name] then
                idx[name] = { slot = n, value = val, vtt = vt }
            end
        end
        return 1
    end
    for dir = -1, 1, 2 do
        local empty = 0
        for i = (dir == 1 and 0 or 1), 8192 do
            local r = visit(ref + dir * i * 32)
            if r < 0 then break end
            if r == 0 then
                empty += 1
                if empty > 64 then break end
            else
                empty = 0
            end
            if i % 64 == 0 then breathe() end
        end
    end
end

function Defs.remember(from, to, writes)
    S.defIndex = S.defIndex or {}
    S.defIndex[from] = { slot = writes[1].slot, value = writes[1].orig, vtt = rb(writes[1].slot + 12) % 16 }
    S.defIndex[to] = { slot = writes[2].slot, value = writes[2].orig, vtt = rb(writes[2].slot + 12) % 16 }
end

function Defs.preload(a, b, extraFrom, extraTo)
    S.defRefs = { a, b }
    local wanted, lens, total = {}, {}, 0
    local function want(nm)
        if nm and not S.defIndex[nm] and not wanted[nm] then
            wanted[nm] = true
            lens[#nm] = true
            total += 1
        end
    end
    for w, skin in pairs(S.desired) do
        want(w)
        want(skin)
    end
    want(extraFrom)
    want(extraTo)
    if total == 0 then return end
    local t0 = os.clock()
    local seen = {}
    Defs.indexAround(a, wanted, lens, S.defIndex, seen)
    if not seen[b] then Defs.indexAround(b, wanted, lens, S.defIndex, seen) end
    local found = 0
    for nm in pairs(wanted) do
        if S.defIndex[nm] then found += 1 end
    end
    log("definition index preloaded: %d of %d names in %.2fs", found, total, os.clock() - t0)
end

function Defs.redirect(from, to)
    strCache = {}
    local t0 = os.clock()
    if S.defIndex then
        local qf = Defs.fastSlots(from)
        local qt = qf and Defs.fastSlots(to)
        if (not qf or not qt) and S.defRefs and (not S.defIndex[from] or not S.defIndex[to]) then
            Defs.preload(S.defRefs[1], S.defRefs[2], from, to)
            qf = Defs.fastSlots(from)
            qt = qf and Defs.fastSlots(to)
        end
        if qf and qt then
            local quick = Defs.pair(qf, qt, from, to)
            if #quick > 0 then
                log("definition timing %s -> %s: indexed, %.2fs", from, to, os.clock() - t0)
                return quick
            end
        end
    end
    local fs = Defs.slots(from)
    local t1 = os.clock()
    pause(0.05)
    if S.stopReq then return nil, "stopped" end
    local t2 = os.clock()
    -- Find `to` in the same definition node array as `from` instead of paying a second full
    -- getgc heap scan (slots(to) was ~1.5 s). Same check slots() does, with slots(to) kept as
    -- the fallback if the neighbor walk does not find it.
    local ts = nil
    if #fs > 0 then
        local idxTo = {}
        local wantTo, lensTo = { [to] = true }, { [#to] = true }
        local maxTry = math.min(#fs, 16)
        for fi = 1, maxTry do
            idxTo = {}
            Defs.indexAround(fs[fi].slot, wantTo, lensTo, idxTo, {})
            local e = idxTo[to]
            if e and okp(e.value) and gctt(e.value) == e.vtt and Defs.calibrate(e.value, "Image") then
                local kind = 1
                if tfind(e.value, "Animations") then kind += 2 end
                if tfind(e.value, "Rarity") then kind += 4 end
                ts = { { slot = e.slot, value = e.value, kind = kind, vtt = e.vtt } }
                log("definition timing %s -> %s: neighbor index %.2fs (anchor %d/%d)", from, to, os.clock() - t2, fi, #fs)
                break
            end
        end
    end
    if not ts then ts = Defs.slots(to) end
    local t3 = os.clock()
    if #fs == 0 or #ts == 0 then
        log("definition slots found: %s=%d %s=%d", from, #fs, to, #ts)
        return nil, "definitions not loaded yet"
    end
    local writes = Defs.pair(fs, ts, from, to)
    log("definition timing %s -> %s: slots(from) %.2fs, slots(to) %.2fs, match %.2fs", from, to, t1 - t0, t3 - t2, os.clock() - t3)
    if #writes == 0 then return nil, "no definitions to redirect from " .. from .. " to " .. to end
    if #writes == 2 then
        Defs.remember(from, to, writes)
        if not S.defPreloaded then
            S.defPreloaded = true
            Defs.preload(writes[1].slot, writes[2].slot)
        end
    end
    return writes
end

function Defs.stillApplied(writes)
    for i = 1, #writes do
        local w = writes[i]
        if rp(w.slot) ~= w.value then return false end
        if w.name and not Defs.slotIs(w.slot, w.name) then return false end
    end
    return true
end

function Defs.restore(writes)
    for i = #writes, 1, -1 do
        local w = writes[i]
        if rp(w.slot) == w.value and (not w.name or Defs.slotIs(w.slot, w.name)) then
            wp(w.slot, w.orig)
        end
    end
end

function Defs.rebuilt(ov)
    strCache = {}
    local mine = {}
    for i = 1, #ov.writes do mine[ov.writes[i].slot] = true end
    local slots = Defs.slots(ov.from)
    for i = 1, #slots do
        if slots[i].kind % 4 >= 2 and not mine[slots[i].slot] then return true end
    end
    return false
end

function Defs.harvestOwners(seed)
    strCache = {}
    local slots = Defs.slots(seed)
    local start, defStart = nil, nil
    for i = 1, #slots do
        local k = slots[i].kind
        if k >= 4 then start = slots[i] end
        -- Skin definitions carry Animations (kind 3 or 7); the shop/display registry (5) does not.
        if k > 0 and k % 4 >= 2 then defStart = slots[i] end
    end
    if not start then
        log("harvest: no skin definition slot for %s (%d candidates)", seed, #slots)
        return 0
    end
    local ktt = rb(start.slot + 28) % 16
    local count = 0
    local function walk(anchor, visit)
        local aktt = rb(anchor.slot + 28) % 16
        local function step(n)
            local kp = rp(n + 16)
            local kt = rb(n + 28) % 16
            local vt = rb(n + 12) % 16
            if kt == 0 or vt == 0 then return 0 end
            if kt ~= aktt or not okp(kp) or gctt(kp) ~= kt then return -1 end
            local val = rp(n)
            if vt ~= anchor.vtt or not okp(val) or gctt(val) ~= vt then return -1 end
            local name = tstr(kp)
            if name then visit(n, name, val, vt) end
            return 1
        end
        for dir = -1, 1, 2 do
            local empty = 0
            for i = (dir == 1 and 0 or 1), 8192 do
                local r = step(anchor.slot + dir * i * 32)
                if r < 0 then break end
                if r == 0 then
                    empty += 1
                    if empty > 64 then break end
                else
                    empty = 0
                end
                if i % 64 == 0 then breathe() end
            end
        end
    end
    -- Pass 1: shop registry -> skin owner map (name -> weapon).
    walk(start, function(n, name, val)
        local item = tfindString(val, "ItemName")
        if item then
            S.learned[name] = item
            count += 1
        end
    end)
    -- Pass 2: weapon definition registry -> flat index of every key (weapon defaults and
    -- skins alike), so picks never pay a getgc heap scan (~1.5 s) on click. Stale entries
    -- are rejected by Defs.fastSlots and fall back to a fresh scan.
    if defStart then
        S.defIndex = S.defIndex or {}
        S.defRefs = { defStart.slot, defStart.slot }
        walk(defStart, function(n, name, val, vt)
            if not S.defIndex[name] then
                local kind = Defs.defKind(val)
                if kind ~= nil and L.tNode then S.defIndex[name] = { slot = n, value = val, vtt = vt, kind = kind } end
            end
        end)
        S.defPreloaded = true
    end
    if count == 0 then log("harvest: %s definition keys: %s", seed, keysOf(start.value)) end
    return count
end

local Inv = { list = 0, searchedAt = -1000, wait = 30, suspect = false, ok = false, entries = {} }

local function readEntries()
    local list = Inv.list
    if not okp(list) or not L.tArr then return nil end
    local n = ru32(list + L.tSizeArr)
    local arr = rp(list + L.tArr)
    if n == 0 or n > 512 or not okp(arr) then return nil end
    local tt = gctt(list)
    local out = {}
    for i = 0, n - 1 do
        local c = arr + i * 16
        if rb(c + 12) % 16 == tt then
            local entry = rp(c)
            if not okp(entry) or gctt(entry) ~= tt then return nil end
            local weapon = tfindString(entry, "Name")
            if not weapon then return nil end
            local e = { weapon = weapon, skin = "" }
            local skin = tfindTable(entry, "Skin")
            if skin then e.skin = tfindString(skin, "Name") or "" end
            out[#out + 1] = e
        end
    end
    if #out == 0 then return nil end
    return out
end

local function calibrateArray(list)
    if L.tArr then return end
    local tt = gctt(list)
    for _, off in ipairs(ARRAY_OFFSETS) do
        local arr = rp(list + off)
        if okp(arr) and arr % 8 == 0 and rb(arr + 12) % 16 == tt then
            local entry = rp(arr)
            if okp(entry) and gctt(entry) == tt and Defs.calibrate(entry, "Name") then
                L.tArr = off
                if readEntries() then
                    log("table array pointer confirmed at +0x%x", off)
                    return
                end
                L.tArr = nil
            end
        end
    end
end

local function findInventory()
    Inv.list = 0
    strCache = {}
    local ok, hits = pcall(getgc, "WeaponInventory")
    if not ok or type(hits) ~= "table" then return false end
    for i = 1, #hits do
        local h = hits[i]
        local node = type(h) == "table" and h.addr or nil
        if type(node) == "number" and okp(node) then
            local kp = rp(node + 16)
            local val = rp(node)
            local vtt = rb(node + 12) % 16
            if okp(kp) and tstr(kp) == "WeaponInventory" and okp(val) and gctt(val) == vtt and vtt ~= rb(node + 28) % 16 then
                Inv.list = val
                calibrateArray(val)
                if readEntries() then return true end
            end
        end
    end
    Inv.list = 0
    log("inventory search: %d WeaponInventory candidates, none readable", #hits)
    return false
end

local function readInventory(allowSearch)
    local entries = readEntries()
    local since = os.clock() - Inv.searchedAt
    if allowSearch and ((not entries and since >= Inv.wait) or (Inv.suspect and since >= 15)) then
        Inv.searchedAt = os.clock()
        Inv.suspect = false
        if findInventory() then
            entries = readEntries()
            Inv.wait = 30
        else
            entries = nil
            Inv.wait = math.min(Inv.wait * 2, 300)
        end
    end
    Inv.ok = entries ~= nil
    Inv.entries = entries or {}
    return Inv.ok
end

local function setEquipped(weapon, cosmetic, changed, source)
    if S.equipped[weapon] == cosmetic then return end
    S.equipped[weapon] = cosmetic
    changed[#changed + 1] = weapon
    S.uiDirty = true
    log("%s has %s equipped (%s)", weapon, cosmetic == "" and "the default" or cosmetic, source)
end

local function observeInventory(changed)
    local wset = {}
    for i = 1, #S.weapons do wset[S.weapons[i]] = true end
    local inv = {}
    for i = 1, #Inv.entries do
        local e = Inv.entries[i]
        if wset[e.weapon] then
            inv[e.weapon] = true
            local cosmetic = e.skin
            if cosmetic == e.weapon then cosmetic = "" end
            setEquipped(e.weapon, cosmetic, changed, "inventory")
        end
    end
    S.invWeapons = inv
end

local function observeHeld(changed)
    local ws = game:GetService("Workspace")
    local fp = findChild(findChild(ws and ws.Address or 0, "ViewModels"), "FirstPerson")
    local h = readVec(fp)
    if not h then return end
    if h.b == S.fpB and h.e == S.fpE then return end
    S.fpB, S.fpE = h.b, h.e
    local wset = {}
    for i = 1, #S.weapons do wset[S.weapons[i]] = true end
    local list = children(fp)
    for i = 1, #list do
        local name = list[i].name
        local a = string.find(name, " - ", 1, true)
        if a then
            local b = string.find(name, " - ", a + 3, true)
            local weapon = b and string.sub(name, a + 3, b - 1) or string.sub(name, a + 3)
            if wset[weapon] then
                local cosmetic = b and string.sub(name, b + 3) or ""
                if cosmetic == weapon then cosmetic = "" end
                if not S.invWeapons[weapon] then
                    setEquipped(weapon, cosmetic, changed, "held")
                elseif S.equipped[weapon] ~= cosmetic and S.desired[weapon] ~= cosmetic then
                    Inv.suspect = true
                end
            end
        end
    end
end

local function finalize()
    if S.dead then return end
    S.dead = true
    S.running = false
    if S.uiConn then
        pcall(function() S.uiConn:Disconnect() end)
        S.uiConn = nil
    end
    if S.tickConn then
        pcall(function() S.tickConn:Disconnect() end)
        S.tickConn = nil
    end
    -- Only stop the spoof backend this load created. If a newer load already replaced
    -- _G.RivalsSpoof, that newer one is not ours to stop.
    if _G.RivalsSpoof and _G.RivalsSpoof.owner == LOAD_TOKEN and _G.RivalsSpoof.stop then
        pcall(_G.RivalsSpoof.stop)
    end
    pcall(Core.restoreAll)
    pcall(writeJournal)
    for i = 1, #UI.items do
        pcall(function() UI.items[i].d:Remove() end)
    end
    UI.items = {}
    log("stopped: everything restored")
    S.gone = true
end

local T = { checkAt = 0, invAt = 0, swapsAt = 0, recAt = 0 }

local function timed(label, fn, ...)
    local t0 = os.clock()
    local a, b = fn(...)
    local dt = os.clock() - t0
    if dt > 0.3 then log("slow: %s took %.2fs", label, dt) end
    return a, b
end

local function settled()
    for w, skin in pairs(S.desired) do
        local ap, ov = S.applied[w], S.over[w]
        if not ap or ap.skin ~= skin or not ov or ov.skin ~= skin or ov.stale then return false end
    end
    for _, kind in ipairs({ "charm", "finisher" }) do
        for from, to in pairs(S.cos.desired[kind]) do
            local rec = S.cos.applied[kind][from]
            if not rec or rec.to ~= to then return false end
        end
    end
    return true
end

-- Forget everything whose addresses belong to the previous game world. Never touches
-- instance memory: the old addresses may already be unmapped, and reading or writing
-- them can take Matcha (or the client) down during a teleport.
local function forgetWorld()
    S.over = {}
    S.applied = {}
    S.retry = {}
    S.defRetry = {}
    S.defFails = {}
    S.cos.applied = { charm = {}, finisher = {} }
    S.cos.retry = {}
    S.cos.cache = {}
    S.root = nil
    S.offsetsOk = false
    S.loadedOk = false
    S.defIndex = nil
    S.defPreloaded = nil
    S.defRefs = nil
    S.donors = nil
    S.donorSearched = nil
    S.donorsAt = 0
    S.verifyAt = nil
    S.verifySet = nil
    S.unsafe = {}
    S.equipped = {}
    S.invWeapons = {}
    S.folders = {}
    S.fpB, S.fpE = 0, 0
    S.catalogGrew = false
    S.ownersTried = false
    S.ownerTries = 0
    S.ownersRetryAt = nil
    Inv.list = 0
    Inv.searchedAt = -1000
    Inv.wait = 30
    Inv.entries = {}
    Inv.ok = false
    strCache = {}
    nameCache = {}
    S.quietKey = nil
    S.quietAt = nil
    if isfile(journalPath()) then pcall(delfile, journalPath()) end
end

-- True once the current world (same datamodel + asset root + viewmodels root) has stayed
-- put for CFG.writeHold seconds. The character is checked separately after the hold: its
-- respawn (common while a 1v1 arena loads) must not restart the countdown, or every respawn
-- costs another full writeHold before picks can be applied.
local function worldQuiet(now)
    local r = S.root
    if gameLoading() or not r or not stillValid(r) then
        S.quietKey, S.quietAt = nil, nil
        return false, 0
    end
    -- Re-arm the hold whenever the weapons/viewmodels vector changes. Between matches the
    -- arena can rebuild models while the DataModel, JobId and asset root all stay identical,
    -- so the world-only key never restarted the hold and writes landed mid-rebuild.
    local hw, hv = readVec(r.weapons), readVec(r.viewmodels)
    local arena = hw and hv and string.format("%x:%x:%x:%x", hw.b, hw.e, hv.b, hv.e) or "?"
    local key = string.format("%x:%x:%x|%s", game.Address or 0, r.assets, r.viewmodels, arena)
    if key ~= S.quietKey then
        S.quietKey, S.quietAt = key, now
        return false, CFG.writeHold
    end
    local left = CFG.writeHold - (now - (S.quietAt or now))
    if left > 0 then return false, left end
    local lp = Players.LocalPlayer
    local ch = lp and lp.Character
    if not ch or not ch.Parent then
        S.quietKey, S.quietAt = nil, nil
        return false, 0
    end
    local hrp = ch:FindFirstChild("HumanoidRootPart")
    local hum = ch:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or (hum.Health or 0) <= 0 or hrp.Parent ~= ch or hum.Parent ~= ch then
        S.quietKey, S.quietAt = nil, nil
        return false, 0
    end
    return true, 0
end

local function tick()
    local work = S.queue
    S.queue = {}
    if S.desiredChanged then S.picksPending = true end
    S.desiredChanged = false
    local desiredChanged = S.picksPending

    local dm = game.Address or 0
    if not okp(dm) or gameLoading() then
        -- Between servers / leaving the game. Drop the dead world without reading it.
        if S.world ~= 0 or S.root or next(S.applied) or next(S.over) then
            forgetWorld()
            S.world, S.job, S.place = 0, nil, nil
            S.picksPending = true
            S.uiDirty = true
            setStatus(false, "Loading game...")
        elseif S.world == 0 then
            S.picksPending = true
        end
        return
    end
    if not S.journalChecked then
        local lp = Players.LocalPlayer
        local ch = lp and lp.Character
        local hrp = ch and ch:FindFirstChild("HumanoidRootPart")
        if hrp and hrp.Parent == ch then
            S.journalChecked = true
            undoJournal()
        end
    end
    local job = game.JobId or ""
    local place = game.PlaceId or 0
    if dm ~= S.world or (S.world ~= 0 and (job ~= S.job or place ~= S.place)) then
        if S.world ~= 0 then
            -- The addresses in these tables belong to the old world. They are dead now, so
            -- forget them: undoing or journaling them would write into the new world.
            forgetWorld()
            S.picksPending = true
            desiredChanged = true
            log("new game world: applying the picks again")
        end
        S.world, S.job, S.place = dm, job, place
    end

    local now = os.clock()
    if now - nameCacheAt > 3 then
        nameCache = {}
        nameCacheAt = now
    end
    if now - strCacheAt > 5 then
        strCache = {}
        strCacheAt = now
    end

    if #work > 0 or desiredChanged or now - T.checkAt >= 0.5 then
        T.checkAt = now
        if not stillValid(S.root) then
            if rootValid(S.root) then Core.reset("viewmodels rebuilt") end
            S.root = resolve()
            if rootValid(S.root) then
                local ok, what = validateOffsets(S.root)
                S.offsetsOk = ok
                if ok then
                    S.loadedOk = deriveLoaded(S.root)
                    if not S.loadedOk then log("module-loaded field not found: skins with their own code wait") end
                    Core.scan()
                    log("asset root %x", S.root.assets)
                else
                    log("offset check failed: %s", tostring(what))
                end
            else
                S.root = nil
                setStatus(false, "Join a match to apply picks.")
            end
        elseif UI.open and now - (S.scanAt or 0) >= 3 then
            Core.scan()
        end
    end

    if not rootValid(S.root) then
        if #work > 0 then setStatus(false, "Join a match first.") end
        return
    end
    if (not S.offsetsOk or not S.loadedOk) and now - (T.validAt or 0) >= 3 then
        T.validAt = now
        if not S.offsetsOk then
            local ok, what = validateOffsets(S.root)
            S.offsetsOk = ok
            S.offsetFails = ok and 0 or (S.offsetFails or 0) + 1
            if ok then
                Core.scan()
            else
                log("offset check failed: %s", tostring(what))
            end
        end
        if S.offsetsOk and not S.loadedOk then S.loadedOk = deriveLoaded(S.root) end
    end
    if not S.offsetsOk then
        if (S.offsetFails or 0) >= 2 then
            setStatus(false, "The offsets do not match this Roblox build - nothing is written. Update the offsets at the top of the script.")
        end
        return
    end

    if S.ownersRetryAt and now >= S.ownersRetryAt then
        S.ownersRetryAt = nil
        S.ownersTried = false
    end
    if not S.ownersTried and #S.skins > 0 then
        S.ownersTried = true
        local seed, any, unknown = nil, nil, 0
        for i = 1, #S.skins do
            local si = S.skins[i]
            any = any or si.name
            if si.weapon ~= "" then
                seed = seed or si.name
            elseif S.learned[si.name] == nil then
                unknown += 1
            end
        end
        seed = seed or any
        local first = S.status == "starting"
        if unknown > 0 and seed then
            if unknown > 0 then setStatus(true, "reading the game's skin list (%d skins, a few seconds)...", unknown) end
            pause(0.05)
            local n = Defs.harvestOwners(seed)
            log("skin list read from %s: %d entries", seed, n)
            S.harvestFailed = n == 0
            if n > 0 then
                if unknown > 0 then
                    for i = 1, #S.skins do
                        local si = S.skins[i]
                        if si.weapon == "" and S.learned[si.name] == nil then S.learned[si.name] = "?" end
                    end
                    S.skins = {}
                    Core.scan()
                end
            else
                S.ownerTries = (S.ownerTries or 0) + 1
                S.ownersRetryAt = os.clock() + (S.ownerTries < 10 and 15 or 60)
            end
            first = true
        end
        if first then
            if S.harvestFailed then
                setStatus(false, "skin list unreadable on this build - send the log")
            else
                setStatus(true, "%d weapons, %d skins - pick a weapon, then a skin", #S.weapons, #S.skins)
            end
        end
    end
    -- Fresh world after a teleport: S.learned already knows every skin, so the harvest block
    -- above is skipped and S.defIndex is nil again. Rebuild the definition index once, during
    -- the settling hold, instead of letting the first pick pay the getgc scan.
    if not S.defIndex and not S.ownersRetryAt and now - (S.defIndexAt or -100) >= 8 and #S.skins > 0 then
        local seed = nil
        for i = 1, #S.skins do
            local si = S.skins[i]
            if si.weapon ~= "" then seed = si.name break end
        end
        if seed then
            S.defIndexAt = now
            local n = Defs.harvestOwners(seed)
            if n > 0 and S.defIndex then
                log("definition index: %d names", n)
            else
                S.defIndex = nil
            end
        end
    end

    -- The settling hold only gates real work. Once every pick is already applied it must not
    -- re-arm on respawns or keep overwriting the status with a stale "settling" countdown.
    local pending = #work > 0 or not settled()
    if pending then
        local quiet, left = worldQuiet(now)
        if quiet and (gameLoading() or not stillValid(S.root)) then quiet = false end
        if not quiet then
            if left and left > 0 then
                setStatus(true, "game settling - picks apply in %ds", math.ceil(left))
                -- The hold only delays WRITES. While it counts down, warm the two slow
                -- read-only scans (inventory / charm-finisher folders) that the first
                -- real apply would otherwise pay for after the hold. Both are pure reads.
                if now - (T.pwInvAt or 0) >= 2 then
                    T.pwInvAt = now
                    local want = S.enabled and next(S.desired) ~= nil
                    timed("inventory read (prewarm)", readInventory, want)
                end
                if not S.donors then
                    timed("donor index (prewarm)", buildDonorIndex)
                end
                if now - (T.pwCosAt or 0) >= 3 then
                    T.pwCosAt = now
                    timed("cosmetics scan (prewarm)", Cos.scan)
                end
            else
                setStatus(true, "waiting for your character to spawn...")
            end
            return
        end
    end

    local force = false
    local changed = {}
    local calm = settled()
    if now - T.invAt >= (calm and 1.5 or 0.5) then
        T.invAt = now
        local want = S.enabled and next(S.desired) ~= nil
        if timed("inventory read", readInventory, want) then observeInventory(changed) else S.invWeapons = {} end
    end
    observeHeld(changed)
    for i = 1, #changed do
        local w = changed[i]
        S.defFails[w] = nil
        if S.over[w] then force = true end
        if S.unsafe[w] then
            S.unsafe[w] = nil
            S.retry[w] = nil
            force = true
        end
        local ap = S.applied[w]
        if ap and ap.base ~= S.equipped[w] then
            Core.restoreSwaps(w)
            S.retry[w] = nil
            force = true
            setStatus(true, "%s loadout changed - picks moved over, respawn to see them", w)
        end
    end
    if #changed > 0 and next(S.over) then
        S.verifyAt = now + 1.5
        S.verifySet = S.verifySet or {}
        for i = 1, #changed do S.verifySet[changed[i]] = true end
    end

    for i = 1, #work do
        local q = work[i]
        if q.cmd == "apply" then
            S.retry[q.weapon] = nil
            S.defRetry[q.weapon] = nil
            S.defFails[q.weapon] = nil
            if not S.skinIndex[q.skin] then Core.scan() end
            force = true
        elseif q.cmd == "restore" then
            Core.restore(q.weapon)
            writeJournal()
            setStatus(true, "%s restored", q.weapon)
        elseif q.cmd == "restoreall" then
            Core.restoreAll()
            writeJournal()
            setStatus(true, "all weapons restored")
        end
    end

    if not S.enabled then
        if S.wasEnabled or next(S.applied) or next(S.over) or next(S.cos.applied.charm) or next(S.cos.applied.finisher) then
            Core.restoreAll()
            writeJournal()
            setStatus(true, "off - weapons restored")
        end
        S.wasEnabled = false
        return
    end

    if S.root.fallback then
        local picks = 0
        for _ in pairs(S.desired) do picks += 1 end
        if picks > 0 then setStatus(true, "waiting for your scripts to load before applying %d pick(s)", picks) end
        return
    end

    if not S.wasEnabled then
        force = true
        S.retry = {}
    end
    S.wasEnabled = true

    if now - T.swapsAt >= 2 then
        T.swapsAt = now
        if Core.checkSwaps() then force = true end
    end

    if S.verifyAt and now >= S.verifyAt then
        S.verifyAt = nil
        local vset = S.verifySet or {}
        S.verifySet = {}
        local vt0 = os.clock()
        for w, ov in pairs(S.over) do
            if vset[w] and #ov.writes > 0 and os.clock() - (ov.verifiedAt or 0) > 8 then
                if Defs.rebuilt(ov) then
                    ov.stale = true
                    S.defFails[w] = 0
                    S.defRetry[w] = now
                    log("%s: definitions were rebuilt, redoing", w)
                end
                ov.verifiedAt = os.clock()
                pause(0.05)
                if S.stopReq then return end
            end
        end
        if os.clock() - vt0 > 0.3 then log("slow: definition verify took %.2fs", os.clock() - vt0) end
    end

    if S.catalogGrew then
        S.catalogGrew = false
        if not S.ownersRetryAt then S.ownersTried = false end
        S.retry = {}
        S.defRetry = {}
        S.defFails = {}
    end

    if force or desiredChanged or now - T.recAt >= (calm and 2 or 0.5) then
        T.recAt = now
        if now - (T.cosAt or 0) >= 3 then
            T.cosAt = now
            timed("cosmetics scan", Cos.scan)
        end
        if timed("cosmetics reconcile", Cos.reconcile, force or desiredChanged) then writeJournal() end
        timed("reconcile", Core.reconcile, force or desiredChanged)
        S.picksPending = false
    end
end

local function pick(weapon, name)
    if not weapon then return end
    if name == nil or name == "(default)" or S.desired[weapon] == name then
        if S.desired[weapon] == nil then return end
        S.desired[weapon] = nil
        S.queue[#S.queue + 1] = { cmd = "restore", weapon = weapon }
    else
        S.desired[weapon] = name
        S.queue[#S.queue + 1] = { cmd = "apply", weapon = weapon, skin = name }
    end
    S.desiredChanged = true
    S.uiDirty = true
    savePicks()
end

local function pickCos(kind, from, to)
    local set = S.cos.desired[kind]
    if not from or not set then return end
    if to == nil or to == "(default)" or to == from or set[from] == to then
        if set[from] == nil then return end
        set[from] = nil
    else
        set[from] = to
        S.cos.retry[kind .. "\t" .. from] = nil
    end
    S.desiredChanged = true
    S.uiDirty = true
    saveCos()
end

local function uiKind()
    if UI.cat == "Charms" then return "charm" end
    if UI.cat == "Finishers" then return "finisher" end
    return nil
end

local function choose(sel, s, keep)
    local kind = uiKind()
    if kind then
        if keep and S.cos.desired[kind][sel] == s then return end
        pickCos(kind, sel, s)
    else
        if keep and S.desired[sel] == s then return end
        pick(sel, s)
    end
end

local function clearAll()
    S.cos.desired = { charm = {}, finisher = {} }
    saveCos()
    S.desired = {}
    S.queue[#S.queue + 1] = { cmd = "restoreall" }
    S.desiredChanged = true
    S.uiDirty = true
    savePicks()
end

-- extras: favorites and search (drawn in the script's own panel)
local X = { favs = {}, query = "", favOnly = false, focus = false, favVer = 0 }
local SEARCH_MAX = 22

function X.saveFavs()
    local t = {}
    for s in pairs(X.favs) do t[#t + 1] = s end
    table.sort(t)
    pcall(writefile, CFG.dir .. "/favorites.txt", table.concat(t, "\n"))
end

function X.loadAll()
    if not isfile(CFG.dir .. "/favorites.txt") then return end
    local ok, text = pcall(readfile, CFG.dir .. "/favorites.txt")
    if not ok or type(text) ~= "string" then return end
    for line in string.gmatch(text, "[^\r\n]+") do X.favs[line] = true end
    X.favVer += 1
    S.uiDirty = true
end

function X.toggleFav(name)
    if not name or name == "(default)" then return end
    if X.favs[name] then X.favs[name] = nil else X.favs[name] = true end
    X.favVer += 1
    X.saveFavs()
    S.uiDirty = true
end

local function fuzzyMatch(s, q)
    if q == "" then return true end
    local j = 1
    for i = 1, #s do
        if string.sub(s, i, i) == string.sub(q, j, j) then
            j += 1
            if j > #q then return true end
        end
    end
    return false
end

function X.visibleSkins(sel, kind)
    local out = { "(default)" }
    local list
    if kind then list = S.cos.lists[kind] else list = S.skinsByWeapon[sel] end
    if not list then return out end
    local q = X.query
    local qf = string.gsub(q, " ", "")
    local dsel = kind and S.cos.desired[kind][sel] or S.desired[sel]
    local fav, applied, rest, fuzzy = {}, {}, {}, {}
    for i = 1, #list do
        local s = list[i]
        if s ~= sel then
            if X.favOnly and not X.favs[s] then
                -- filtered out
            elseif q ~= "" and string.find(string.lower(s), q, 1, true) then
                if X.favs[s] then fav[#fav + 1] = s elseif s == dsel then applied[#applied + 1] = s else rest[#rest + 1] = s end
            elseif qf ~= "" and fuzzyMatch(string.lower(s), qf) then
                fuzzy[#fuzzy + 1] = s
            elseif q == "" then
                if X.favs[s] then fav[#fav + 1] = s elseif s == dsel then applied[#applied + 1] = s else rest[#rest + 1] = s end
            end
        end
    end
    for i = 1, #fav do out[#out + 1] = fav[i] end
    for i = 1, #applied do out[#out + 1] = applied[i] end
    for i = 1, #rest do out[#out + 1] = rest[i] end
    for i = 1, #fuzzy do out[#out + 1] = fuzzy[i] end
    return out
end

-- Frost palette: midnight navy glass, glacier-blue borders, snow-white text,
-- sugar-plum selection and frosted ice-blue accent.
local COL = {
    black = Color3.fromRGB(2, 8, 18),
    edge = Color3.fromRGB(72, 128, 184),
    bg = Color3.fromRGB(12, 25, 46),
    side = Color3.fromRGB(19, 38, 68),
    box = Color3.fromRGB(8, 19, 38),
    rowHover = Color3.fromRGB(30, 58, 96),
    rowSel = Color3.fromRGB(38, 88, 146),
    btn = Color3.fromRGB(28, 58, 98),
    btnHover = Color3.fromRGB(46, 86, 136),
    bright = Color3.fromRGB(248, 250, 255),
    text = Color3.fromRGB(198, 220, 244),
    dim = Color3.fromRGB(118, 152, 190),
    accent = Color3.fromRGB(126, 210, 255),
    warn = Color3.fromRGB(250, 206, 86),
    bad = Color3.fromRGB(255, 107, 107),
}

-- Frost accent palette: ice blue, gold, berry red, frost violet, northern pine.
local ACCENTS = {
    Color3.fromRGB(126, 210, 255),
    Color3.fromRGB(250, 206, 86),
    Color3.fromRGB(232, 70, 78),
    Color3.fromRGB(182, 150, 255),
    Color3.fromRGB(84, 196, 140),
}
S.accentIdx = 1

-- ===== Frost holiday theme data + builders =====
-- Everything holiday-related lives in one table to keep the chunk's local
-- register count under Luau's 200 limit (a flat pile of locals overflows it).
-- Fixed palette is kept distinct from ACCENTS so accent swatches never repaint
-- the snow, tree, lights or mascot.
local XMAS = {
    white = Color3.fromRGB(244, 248, 252),
    whiteDk = Color3.fromRGB(174, 204, 236),
    ice = Color3.fromRGB(140, 212, 255),
    iceDk = Color3.fromRGB(86, 140, 192),
    iceSoft = Color3.fromRGB(190, 228, 255),
    red = Color3.fromRGB(228, 62, 68),
    redDk = Color3.fromRGB(148, 32, 38),
    gold = Color3.fromRGB(250, 206, 86),
    goldSoft = Color3.fromRGB(255, 236, 170),
    goldDim = Color3.fromRGB(196, 154, 62),
    green = Color3.fromRGB(52, 150, 92),
    pine = Color3.fromRGB(28, 92, 58),
    violet = Color3.fromRGB(178, 150, 255),
    twinkleOn = Color3.fromRGB(255, 248, 214),
    twinkleOff = Color3.fromRGB(150, 190, 226),
}

-- Snow drift across the top edge: { x, width, height }, rounded mounds over a flat bar.
XMAS.drift = {
    { 0, 46, 7 }, { 40, 52, 9 }, { 86, 38, 6 }, { 140, 58, 8 },
    { 192, 44, 6 }, { 242, 62, 10 }, { 298, 40, 7 }, { 360, 52, 8 },
    { 414, 38, 6 }, { 470, 60, 9 }, { 526, 42, 7 }, { 580, 50, 8 },
    { 636, 40, 6 }, { 680, 60, 9 },
}

-- Icicles hanging from the drift: { x, segments } (each segment is 3 px tall, narrowing).
XMAS.icicles = {
    { 128, 2 }, { 170, 3 }, { 216, 1 }, { 262, 4 }, { 310, 2 },
    { 352, 3 }, { 396, 1 }, { 440, 2 }, { 486, 4 }, { 530, 2 },
    { 572, 1 }, { 616, 3 }, { 660, 2 }, { 704, 4 }, { 722, 2 },
}

-- Falling snow: { x, y0, speed(px/s), size, wobble amplitude, wobble speed, phase }.
-- x stays inside the right panel (156..740) so snow never covers the sidebar.
XMAS.flakes = {
    { 514, 100, 26, 2, 4, 1.25, 5.71 },
    { 244, 338, 18, 3, 5, 0.67, 0.06 },
    { 320, 235, 35, 3, 10, 1.41, 2.54 },
    { 247, 286, 27, 2, 9, 1.45, 0.73 },
    { 280, 121, 34, 2, 8, 0.63, 0.39 },
    { 429, 396, 25, 2, 9, 0.96, 5.96 },
    { 638, 186, 24, 2, 5, 1.47, 5.41 },
    { 296, 298, 17, 2, 10, 1.24, 6.22 },
    { 328, 4, 26, 3, 6, 1.29, 0.45 },
    { 227, 223, 20, 3, 5, 1.03, 5.86 },
    { 467, 15, 34, 3, 4, 1.44, 4.54 },
    { 292, 112, 14, 3, 10, 0.86, 6.22 },
    { 544, 58, 30, 2, 7, 1.24, 3.36 },
    { 325, 1, 22, 2, 9, 0.96, 3.28 },
    { 423, 175, 23, 2, 10, 0.71, 3.61 },
    { 595, 331, 20, 2, 9, 1.46, 2.55 },
    { 366, 289, 21, 2, 5, 0.66, 1.57 },
    { 617, 147, 35, 2, 5, 0.91, 1.85 },
    { 536, 117, 14, 2, 9, 1.36, 3.36 },
    { 633, 253, 25, 2, 7, 0.71, 3.57 },
    { 174, 118, 26, 3, 9, 0.74, 1.77 },
    { 202, 65, 23, 3, 4, 1.48, 3.66 },
    { 332, 345, 21, 3, 7, 1.20, 0.83 },
    { 687, 388, 19, 2, 4, 0.85, 2.11 },
    { 677, 66, 21, 2, 8, 1.16, 4.27 },
    { 224, 162, 26, 2, 4, 1.20, 4.92 },
}

-- Twinkling cross-shaped sparkles: { cx, cy }.
XMAS.glints = {
    { 196, 12 }, { 330, 11 }, { 510, 12 }, { 610, 10 }, { 700, 12 },
    { 80, 340 }, { 264, 300 }, { 560, 310 },
}

-- Pixel-art snowman with top hat and scarf, standing on the top-left snow drift.
-- 26x28 grid, 4 px per cell (104x112 px). Base frame is run-length encoded into
-- ~133 Drawing squares. Twig arms are separate 1-cell overlays; wave hides
-- armDown and shows armUp, wink closes the right eye, puff snow puffs on jumps.
XMAS.mascot = {
    cell = 4,
    x = 20,
    y = -110,
    period = 0.8,
    colors = {
        k = Color3.fromRGB(30, 34, 48),    -- hat black / eyes / mouth / buttons
        h = Color3.fromRGB(76, 86, 112),   -- hat highlight
        R = Color3.fromRGB(214, 58, 64),   -- scarf
        r = Color3.fromRGB(144, 34, 42),   -- scarf shadow
        O = Color3.fromRGB(250, 200, 84),  -- buckle / gold
        G = Color3.fromRGB(56, 150, 92),   -- holly
        W = Color3.fromRGB(247, 249, 252), -- snow white
        w = Color3.fromRGB(208, 220, 240), -- scarf knit / trim shade
        c = Color3.fromRGB(184, 206, 232), -- snow shade
        P = Color3.fromRGB(240, 144, 156), -- blush
        N = Color3.fromRGB(244, 140, 52),  -- carrot
        n = Color3.fromRGB(196, 98, 36),   -- carrot shade
        T = Color3.fromRGB(110, 82, 58),   -- twig
    },
    base = {
        "........khhhhkkkkk........",
        "........khhhkkkkkk........",
        "........khhkkkkkkk........",
        "........kkkkkkkkkk........",
        "........GGROOORRRr........",
        "....khhhhkkkkkkkkkkkkk....",
        "....kkkkkkkkkkkkkkkkkh....",
        ".....WWWWWWWWWWWWWWWc.....",
        "....WWWWWWWWWWWWWWWWWc....",
        "....WWWWhkWWWWWhkWWWWc....",
        "....WWWWkkWWWWWkkWWWWc....",
        "....WWPPWWWNNNNnWPPWWc....",
        ".....WWkWkWnnkWkWWWWc.....",
        "......WWWWWWWWWWWWWc......",
        ".......WWWWWWWWWWWc.......",
        ".....rRRWRRRWRRRWRRRr.....",
        ".....rRRwRRRwRRRwRRRr.....",
        "......WWWWWWWWWWWRRr......",
        ".....WWWWWWhkWWWWRRrc.....",
        "....WWWWWWWkkWWWWRRrWc....",
        "....WWWWWWWWWWWWWRRrWc....",
        "...WWWWWWWWhkWWWWRWRWWc...",
        "...WWWWWWWWkkWWWWWWWWWc...",
        "..WWWWWWWWWWWWWWWWWWWWc...",
        "..WWWWWWWWWhkWWWWWWWWWWc..",
        "...cWWWWWWWkkWWWWWWWWWc...",
        "....cWWWWWWWWWWccccccc....",
        "......WWWWWWWWWccWWW......",
    },
    -- Left twig arm is always visible.
    armL = {
        { 3, 19 }, { 2, 19 }, { 1, 18 }, { 1, 17 }, { 0, 17 }, { 1, 19 },
    },
    -- Right twig arm hanging down (idle frames).
    armDown = {
        { 22, 19 }, { 23, 19 }, { 24, 19 }, { 24, 20 }, { 25, 21 },
    },
    -- Right twig arm raised on wave frames.
    armUp = {
        { 22, 19 }, { 23, 18 }, { 23, 17 }, { 24, 16 }, { 24, 15 },
        { 24, 14 }, { 24, 13 }, { 23, 13 }, { 25, 13 }, { 25, 15 },
    },
    -- Snow puffs kicked up at the feet on jump frames: { gridX, gridY }.
    puff = {
        { 1, 27 }, { 2, 26 }, { 23, 27 }, { 22, 26 },
    },
    -- Wink overlay: erase top row of the right eye (grid row 10, cols 16..17, 1-based).
    wink = {
        { 10, 16, 17, "W" },
    },
    frames = {
        { wave = false, wink = false, bob = 0 },
        { wave = true,  wink = false, bob = -4 },
        { wave = false, wink = true,  bob = 0 },
        { wave = true,  wink = false, bob = -4 },
    },
}

-- Pixel-art Christmas tree with snow-dusted tiers, ornaments and a gold star
-- that pulses in step with the frames.
-- 20x22 grid, 3 px per cell (60x66 px), centered in the sidebar (x=40),
-- bottom of the trunk lands at y=424.
XMAS.tree = {
    cell = 3,
    x = 40,
    y = 358,
    colors = {
        G = XMAS.green, g = XMAS.pine, W = XMAS.white, w = XMAS.whiteDk,
        R = XMAS.red, O = XMAS.gold, I = XMAS.ice, V = XMAS.violet,
        T = Color3.fromRGB(110, 72, 46), t = Color3.fromRGB(72, 46, 30),
    },
    grid = {
        ".........OO.........",
        ".......OOWWOO.......",
        "........OOOO........",
        ".........OO.........",
        ".........WW.........",
        "........WGGW........",
        ".......wgROgw.......",
        "........GGGG........",
        "......WGGOGIGW......",
        ".....wGGRGGGVGw.....",
        "......gggggggg......",
        "....WGGGGIGRGGGW....",
        "...wGGGOGGGGGVGGw...",
        "....ggggggRgOggg....",
        "..WGGIGGGVGGGRGGOW..",
        ".WGGGGGRGGGGIGGGGGW.",
        "..wggOgggRggggVggw..",
        ".WGRGGGIGGOGGGGRGOW.",
        "...gggggggggggggg...",
        ".........TT.........",
        "........TTTT........",
        "........tttt........",
    },
}

local KEY_NAMES = {
    [0x08] = "Backspace", [0x09] = "Tab", [0x0D] = "Enter", [0x10] = "Shift",
    [0x11] = "Ctrl", [0x12] = "Alt", [0x13] = "Pause", [0x14] = "Caps Lock",
    [0x1B] = "Escape", [0x20] = "Space", [0x21] = "Page Up", [0x22] = "Page Down",
    [0x23] = "End", [0x24] = "Home", [0x25] = "Left", [0x26] = "Up",
    [0x27] = "Right", [0x28] = "Down", [0x2C] = "PrtScrn", [0x2D] = "Insert",
    [0x2E] = "Delete", [0x90] = "NumLock", [0x91] = "ScrLock",
    [0xA0] = "LShift", [0xA1] = "RShift", [0xA2] = "LCtrl", [0xA3] = "RCtrl",
    [0xA4] = "LAlt", [0xA5] = "RAlt",
    [0xBA] = ";", [0xBB] = "=", [0xBC] = ",", [0xBD] = "-", [0xBE] = ".",
    [0xBF] = "/", [0xC0] = "`", [0xDB] = "[", [0xDC] = "\\", [0xDD] = "]",
    [0xDE] = "'",
}

local function keyName(vk)
    local n = KEY_NAMES[vk]
    if n then return n end
    if vk >= 0x70 and vk <= 0x87 then return "F" .. (vk - 0x6F) end
    if vk >= 0x60 and vk <= 0x69 then return "Num " .. (vk - 0x60) end
    if vk >= 0x41 and vk <= 0x5A then return string.char(vk) end
    if vk >= 0x30 and vk <= 0x39 then return string.char(vk) end
    return string.format("Key 0x%02X", vk)
end

-- Every key the capture pass polls while waiting for a new menu key.
local CAPTURE_KEYS = { 0x1B }
do
    for vk = 0x30, 0x39 do CAPTURE_KEYS[#CAPTURE_KEYS + 1] = vk end
    for vk = 0x41, 0x5A do CAPTURE_KEYS[#CAPTURE_KEYS + 1] = vk end
    for vk = 0x60, 0x6F do CAPTURE_KEYS[#CAPTURE_KEYS + 1] = vk end
    for vk = 0x70, 0x87 do CAPTURE_KEYS[#CAPTURE_KEYS + 1] = vk end
    local extra = {
        0x08, 0x09, 0x0D, 0x10, 0x11, 0x12, 0x13, 0x14, 0x20, 0x21, 0x22, 0x23,
        0x24, 0x25, 0x26, 0x27, 0x28, 0x2C, 0x2D, 0x2E, 0x90, 0x91,
        0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF,
        0xC0, 0xDB, 0xDC, 0xDD, 0xDE,
    }
    for i = 1, #extra do CAPTURE_KEYS[#CAPTURE_KEYS + 1] = extra[i] end
end

local function saveUI()
    pcall(writefile, CFG.dir .. "/ui.txt", string.format("%d %d %d %d 0 %d %d %d", UI.x, UI.y, S.accentIdx or 1, UI.open and 1 or 0, UI.sortApplied and 1 or 0, UI.rowsVis or CFG.rows, CFG.toggleKey))
end

local function loadUI()
    if not isfile(CFG.dir .. "/ui.txt") then return nil end
    local ok, text = pcall(readfile, CFG.dir .. "/ui.txt")
    if not ok or type(text) ~= "string" then return nil end
    local v = {}
    for n in string.gmatch(text, "%-?%d+") do v[#v + 1] = tonumber(n) end
    if #v < 2 then return nil end
    local idx = math.clamp(v[3] or 1, 1, #ACCENTS)
    S.accentIdx = idx
    COL.accent = ACCENTS[idx]
    if v[8] and v[8] > 0 and v[8] < 255 then CFG.toggleKey = math.floor(v[8]) end
    return { x = v[1], y = v[2], sortApplied = v[6] == 1, rowsVis = math.clamp(v[7] or 14, CFG.rows, 22) }
end

local function setAccent(idx)
    idx = math.clamp(idx, 1, #ACCENTS)
    S.accentIdx = idx
    COL.accent = ACCENTS[idx]
    for i = 1, #UI.accentItems do
        local it = UI.accentItems[i]
        it.color = COL.accent
        it.d.Color = COL.accent
    end
    S.uiDirty = true
    saveUI()
end

local SIDE = 140
local CX = SIDE + 10
local WIN_W, WIN_H = 740, 432
local STATUS_W = WIN_W - SIDE - 36
local ROWS = CFG.rows
local MAXROWS = 22
local ROW_H = 18
local BOX_Y = 56
local LIST_Y = BOX_Y + 22
local BOX_H = 22 + ROWS * ROW_H + 4
local LEFT_X, LEFT_W = SIDE + 10, 190
local RIGHT_X, RIGHT_W = SIDE + 10 + 190 + 8, 382
local CHAR_W = 7

local function mkSquare(rx, ry, w, h, color, z, corner)
    local d = Drawing.new("Square")
    d.Filled = true
    d.Color = color
    d.Size = Vector2.new(w, h)
    d.Transparency = 1
    d.ZIndex = z or 50
    d.Visible = false
    if corner then pcall(function() d.Corner = corner end) end
    local it = { d = d, rx = rx, ry = ry, w = w, h = h, show = true, vis = false, color = color, placed = false, z = z or 50 }
    UI.items[#UI.items + 1] = it
    if color == COL.accent then UI.accentItems[#UI.accentItems + 1] = it end
    return it
end

local function mkText(rx, ry, text, color)
    local d = Drawing.new("Text")
    d.Text = text
    d.Size = 13
    pcall(function() d.FontSize = 13 end)
    d.Font = Drawing.Fonts and Drawing.Fonts.UI or 0
    d.Color = color
    d.Outline = false
    d.Center = false
    d.Transparency = 1
    d.ZIndex = 56
    d.Visible = false
    local it = { d = d, rx = rx, ry = ry, show = true, vis = false, color = color, text = text, placed = false, z = 56 }
    UI.items[#UI.items + 1] = it
    if color == COL.accent then UI.accentItems[#UI.accentItems + 1] = it end
    return it
end

local function setText(it, s)
    if it.text ~= s then
        it.text = s
        it.d.Text = s
    end
end

local function setColor(it, c)
    if it.color ~= c then
        it.color = c
        it.d.Color = c
    end
end

local function setShow(it, b)
    it.show = b
end

local function updateKeyLabel()
    if not UI.keyBtn then return end
    if UI.capturing then
        setText(UI.keyBtn.tx, "press key")
        setColor(UI.keyBtn.tx, COL.accent)
    else
        setText(UI.keyBtn.tx, keyName(CFG.toggleKey))
        setColor(UI.keyBtn.tx, UI.hover == UI.keyBtn and COL.bright or COL.text)
    end
end

function XMAS.mkBoth(rx, ry, w, h, color, z, corner)
    local it = mkSquare(rx, ry, w, h, color, z, corner)
    it.both = true
    return it
end

-- Run-length encoder for pixel grids: one Drawing square per horizontal color run.
-- tag is used by animated sprites ("base" + overlays); out collects the items.
function XMAS.addRuns(grid, x, y, cell, colors, z, tag, out)
    for r = 1, #grid do
        local line = grid[r]
        local c = 1
        while c <= #line do
            local ch = string.sub(line, c, c)
            if ch == "." then
                c = c + 1
            else
                local c2 = c
                while c2 + 1 <= #line and string.sub(line, c2 + 1, c2 + 1) == ch do c2 = c2 + 1 end
                local it = XMAS.mkBoth(x + (c - 1) * cell, y + (r - 1) * cell, (c2 - c + 1) * cell, cell, colors[ch], z)
                if tag then
                    it.hTag = tag
                    it._hRx = it.rx
                    it._hRy = it.ry
                    if tag ~= "base" then it.d.ZIndex = z + 1 end
                end
                if out then out[#out + 1] = it end
                c = c2 + 1
            end
        end
    end
end

-- Pixel snowman mascot on the top-left drift, with separate twig arms for the wave.
-- Fairy-light colors: lit / dim pairs cycled along the left and right edges.
XMAS.lightOn = { XMAS.red, XMAS.gold, XMAS.ice, XMAS.green, XMAS.violet }
XMAS.lightOff = {
    Color3.fromRGB(122, 34, 40), Color3.fromRGB(122, 98, 44),
    Color3.fromRGB(64, 98, 122), Color3.fromRGB(30, 76, 48),
    Color3.fromRGB(82, 68, 116),
}

function XMAS.buildMascot()
    local M = XMAS.mascot
    UI.mascot = { items = {}, frame = 0 }
    local items = UI.mascot.items
    XMAS.addRuns(M.base, M.x, M.y, M.cell, M.colors, 60, "base", items)
    local function addCells(cells, tag, ch)
        for i = 1, #cells do
            local c = cells[i]
            local it = XMAS.mkBoth(M.x + c[1] * M.cell, M.y + c[2] * M.cell, M.cell, M.cell, M.colors[ch], 61)
            it.hTag = tag
            it._hRx = it.rx
            it._hRy = it.ry
            it.d.ZIndex = 61
            items[#items + 1] = it
        end
    end
    addCells(M.armL, "armL", "T")
    addCells(M.armDown, "armDown", "T")
    addCells(M.armUp, "armUp", "T")
    addCells(M.puff, "puff", "W")
    -- Wink overlay rows: { gridRow, colFrom, colTo, colorChar } (1-based grid coords).
    for i = 1, #M.wink do
        local w = M.wink[i]
        local it = XMAS.mkBoth(M.x + (w[2] - 1) * M.cell, M.y + (w[1] - 1) * M.cell, (w[3] - w[2] + 1) * M.cell, M.cell, M.colors[w[4]], 61)
        it.hTag = "wink"
        it._hRx = it.rx
        it._hRy = it.ry
        it.d.ZIndex = 61
        items[#items + 1] = it
    end
end

-- Falling snow (with short trails), twinkling cross sparkles, and the
-- twinkle-list registry shared with fairy lights and garland beads.
function XMAS.buildWeather()
    UI.twinklers = {}
    UI.flakes = {}
    for i = 1, #XMAS.flakes do
        local fl = XMAS.flakes[i]
        local it = XMAS.mkBoth(fl[1], fl[2], fl[4], fl[4], i % 2 == 0 and XMAS.white or XMAS.whiteDk, 56)
        it.flk = { x = fl[1], y0 = fl[2], speed = fl[3], amp = fl[5], wob = fl[6], ph = fl[7] }
        it.trail = XMAS.mkBoth(fl[1], fl[2] - 7, fl[4], 5, XMAS.whiteDk, 53)
        UI.flakes[#UI.flakes + 1] = it
    end
    UI.twinkles = {}
    for i = 1, #XMAS.glints do
        local g = XMAS.glints[i]
        local h = XMAS.mkBoth(g[1] - 5, g[2] - 1, 10, 2, XMAS.twinkleOn, 64)
        local v = XMAS.mkBoth(g[1] - 1, g[2] - 5, 2, 10, XMAS.twinkleOn, 64)
        UI.twinkles[#UI.twinkles + 1] = { h = h, v = v, gx = g[1], gy = g[2], g = i - 1, phase = -1 }
    end
end

-- Greeting, hanging fairy lights down both edges, and a gold bead garland.
function XMAS.populateFestive()
    local greeting = mkText(16, 332, "let it snow", COL.accent)
    greeting.both = true
    local tw = UI.twinklers
    for i = 0, 6 do
        local c = i % 5 + 1
        local y = 44 + i * 52
        local l = XMAS.mkBoth(5, y, 4, 4, XMAS.lightOn[c], 64)
        l.tw = { on = XMAS.lightOn[c], off = XMAS.lightOff[c], phase = i % 2 }
        tw[#tw + 1] = l
        local r = XMAS.mkBoth(WIN_W - 9, y + 26, 4, 4, XMAS.lightOn[(c % 5) + 1], 64)
        r.tw = { on = XMAS.lightOn[(c % 5) + 1], off = XMAS.lightOff[(c % 5) + 1], phase = (i + 1) % 2 }
        tw[#tw + 1] = r
    end
    for i = 0, 8 do
        local b = XMAS.mkBoth(170 + i * 66, 5, 6, 3, XMAS.gold, 64, 2)
        b.tw = { on = XMAS.gold, off = XMAS.goldDim, phase = i % 2 }
        tw[#tw + 1] = b
    end
end

function XMAS.buildTheme()
    -- Snow drift hugging the top edge: flat snow bar, rounded mounds.
    XMAS.mkBoth(0, 0, WIN_W, 4, XMAS.ice, 62)
    for i = 1, #XMAS.drift do
        local d = XMAS.drift[i]
        XMAS.mkBoth(d[1], 0, d[2], math.max(4, d[3] - 1), XMAS.white, 63, 4)
    end
    -- Icicles hanging below the drift, tapering from 3 px to 1 px.
    for i = 1, #XMAS.icicles do
        local ic = XMAS.icicles[i]
        local x, segs = ic[1], ic[2]
        XMAS.mkBoth(x, 4, 4, 3, XMAS.ice, 62)
        if segs >= 2 then XMAS.mkBoth(x + 1, 7, 2, 3, XMAS.ice, 62) end
        if segs >= 3 then XMAS.mkBoth(x + 1, 10, 2, 2, XMAS.white, 62) end
        if segs >= 4 then XMAS.mkBoth(x + 2, 12, 1, 2, XMAS.white, 62) end
    end
    -- Pixel Christmas tree + pulsing star flare layered over its gold star.
    local T = XMAS.tree
    XMAS.addRuns(T.grid, T.x, T.y, T.cell, T.colors, 54, nil, nil)
    UI.starV = XMAS.mkBoth(T.x + 9.5 * T.cell, T.y - 5, T.cell, 13, XMAS.goldSoft, 55)
    UI.starH = XMAS.mkBoth(T.x + 5.5 * T.cell, T.y + 1.5 * T.cell, 13, T.cell, XMAS.goldSoft, 55)
    XMAS.buildWeather()
end

function XMAS.applyFrame(idx)
    local s = UI.mascot
    if not s then return end
    local f = XMAS.mascot.frames[idx]
    if not f then return end
    s.frame = idx
    for i = 1, #s.items do
        local it = s.items[i]
        local tag = it.hTag
        it.show = tag == "base"
            or tag == "armL"
            or (tag == "wink" and f.wink)
            or (tag == "puff" and f.bob < 0)
            or (tag == "armDown" and not f.wave)
            or (tag == "armUp" and f.wave)
        local ry = it._hRy
        if tag ~= "puff" then ry = ry + (f.bob or 0) end
        if it.ry ~= ry then
            it.ry = ry
            it.placed = false
        end
    end
end

-- Called every frame while the UI is open: snow drifts down the right panel with
-- short trails, sparkles pulse in 4 phases, fairy lights/beads twinkle, star flares.
function XMAS.applyWeather(frameIdx, t)
    local tw = UI.twinklers
    if tw then
        local phaseOn = frameIdx % 2 == 0
        for i = 1, #tw do
            local it = tw[i]
            local d = it.tw
            if d then
                local on = phaseOn ~= (d.phase == 1)
                setColor(it, on and d.on or d.off)
            end
        end
    end
    if UI.starV then
        local full = frameIdx % 2 == 0
        setShow(UI.starV, full)
        setShow(UI.starH, full)
        if full then setColor(UI.starV, XMAS.goldSoft) setColor(UI.starH, XMAS.gold) end
    end
    local flakes = UI.flakes
    if flakes then
        local span = WIN_H - 22
        for i = 1, #flakes do
            local it = flakes[i]
            local f = it.flk
            local y = 8 + (f.y0 + f.speed * t) % span
            local x = f.x + math.sin(t * f.wob + f.ph) * f.amp
            if math.abs(x - it.rx) > 0.01 or math.abs(y - it.ry) > 0.01 then
                it.rx = x
                it.ry = y
                it.placed = false
            end
            local tr = it.trail
            if tr then
                local tx, ty = x, y - (it.h + 4)
                if math.abs(tx - tr.rx) > 0.01 or math.abs(ty - tr.ry) > 0.01 then
                    tr.rx = tx
                    tr.ry = ty
                    tr.placed = false
                end
                tr.show = y > 22
            end
        end
    end
    local twk = UI.twinkles
    if twk then
        for i = 1, #twk do
            local g = twk[i]
            local phase = (frameIdx + g.g) % 4
            if g.phase ~= phase then
                g.phase = phase
                local full = phase == 2
                local a, len = full and 3 or 2, full and 11 or 6
                g.h.show = phase ~= 0
                g.v.show = phase ~= 0
                if phase ~= 0 then
                    g.h.w, g.h.h = len, a
                    g.h.d.Size = Vector2.new(len, a)
                    g.h.rx, g.h.ry = g.gx - len / 2, g.gy - a / 2
                    g.v.w, g.v.h = a, len
                    g.v.d.Size = Vector2.new(a, len)
                    g.v.rx, g.v.ry = g.gx - a / 2, g.gy - len / 2
                    g.h.placed, g.v.placed = false, false
                end
            end
        end
    end
end

local function setRight(it, right, s)
    setText(it, s)
    local rx = right - #s * CHAR_W
    if it.rx ~= rx then
        it.rx = rx
        it.placed = false
    end
end

local function fit(s, px)
    local n = math.floor(px / CHAR_W)
    if #s <= n then return s end
    return string.sub(s, 1, math.max(1, n - 2)) .. ".."
end

local function textButton(rx, ry, label, fn)
    local b = { rx = rx - 5, ry = ry - 4, w = #label * CHAR_W + 10, h = 21, fn = fn, on = true, label = label }
    b.tx = mkText(rx, ry, label, COL.dim)
    UI.buttons[#UI.buttons + 1] = b
    return b
end

local function boxButton(rx, ry, label, fn)
    local w = #label * CHAR_W + 20
    local b = { rx = rx, ry = ry, w = w, h = 20, fn = fn, on = true, boxed = true }
    b.edge = mkSquare(rx, ry, w, 20, COL.edge, 52, 6)
    b.sq = mkSquare(rx + 1, ry + 1, w - 2, 18, COL.btn, 53, 5)
    b.tx = mkText(rx + 10, ry + 3, label, COL.text)
    UI.buttons[#UI.buttons + 1] = b
    return b
end

local function makeRow(x, w, i, fn, starFn, kind)
    local y = LIST_Y + (i - 1) * ROW_H
    local tx0 = starFn and 22 or 10
    local b = { rx = x + 1, ry = y, w = w - 2, h = ROW_H, fn = fn, on = false, right = x + w - 10, textW = w - 10 - tx0, rowKind = kind, fullName = nil }
    b.sq = mkSquare(x + 1, y, w - 2, ROW_H, COL.rowHover, 53, 4)
    b.bar = mkSquare(x + 1, y + 3, 2, ROW_H - 6, COL.accent, 54, 1)
    b.tx = mkText(x + tx0, y + 2, "", COL.text)
    b.mark = mkText(x + w - 40, y + 2, "", COL.dim)
    if starFn then
        b.star = mkText(x + 8, y + 2, "*", COL.dim)
        b.starBtn = { rx = x + 1, ry = y, w = 18, h = ROW_H, fn = starFn, on = false }
        UI.buttons[#UI.buttons + 1] = b.starBtn
    end
    UI.buttons[#UI.buttons + 1] = b
    return b
end

local function makeBox(x, w)
    local edge = mkSquare(x, BOX_Y, w, BOX_H, COL.edge, 51, 6)
    local bg = mkSquare(x + 1, BOX_Y + 1, w - 2, BOX_H - 2, COL.box, 52, 5)
    local line = mkSquare(x + 1, BOX_Y + 19, w - 2, 1, COL.edge, 53)
    return { edge = edge, bg = bg, line = line, w = w }
end

local function applyResize()
    -- The sidebar now carries a key button, greeting and the candy cane down to y~413,
    -- so the window cannot shrink below the default row count without clipping them.
    UI.rowsVis = math.clamp(UI.rowsVis or CFG.rows, CFG.rows, MAXROWS)
    local boxH = 22 + UI.rowsVis * ROW_H + 4
    local by = BOX_Y + boxH + 10
    local baseBy = UI.by0 or by
    local delta = by - baseBy
    for i = 1, #UI.bottomItems do
        local it = UI.bottomItems[i]
        local ny = (it._baseRy or it.ry) + delta
        if it.ry ~= ny then
            it.ry = ny
            it.placed = false
        end
    end
    for i = 1, #UI.bottomBtns do
        local b = UI.bottomBtns[i]
        b.ry = (b._baseRy or b.ry) + delta
    end
    for _, box in ipairs({ UI.lbox, UI.rbox }) do
        if box then
            box.edge.h = boxH
            box.edge.d.Size = Vector2.new(box.w, boxH)
            box.bg.h = boxH - 2
            box.bg.d.Size = Vector2.new(box.w - 2, boxH - 2)
        end
    end
    local winH = by + 92
    UI.winH = winH
    if UI.winBlack then
        UI.winBlack.h = winH
        UI.winBlack.d.Size = Vector2.new(WIN_W, winH)
        UI.winEdge.h = winH - 2
        UI.winEdge.d.Size = Vector2.new(WIN_W - 2, winH - 2)
        UI.winBg.h = winH - 4
        UI.winBg.d.Size = Vector2.new(WIN_W - 4, winH - 4)
        UI.winSide.h = winH - 4
        UI.winSide.d.Size = Vector2.new(SIDE - 2, winH - 4)
        UI.winDiv.h = winH - 20
        UI.winDiv.d.Size = Vector2.new(1, winH - 20)
    end
    local listH = UI.rowsVis * ROW_H
    for _, tr in ipairs({ UI.wTrack, UI.sTrack }) do
        if tr and tr.h ~= listH then
            tr.h = listH
            tr.d.Size = Vector2.new(tr.w, listH)
        end
    end
    if UI.rsz then
        UI.rsz.rx, UI.rsz.ry = WIN_W - 14, winH - 14
        UI.rsz.placed = false
        UI.rszIn.rx, UI.rszIn.ry = WIN_W - 11, winH - 11
        UI.rszIn.placed = false
        UI.rszBtn.rx, UI.rszBtn.ry = WIN_W - 14, winH - 14
        setColor(UI.rsz, UI.hover == UI.rszBtn and COL.accent or COL.edge)
    end
    S.uiDirty = true
end

-- ===== Spoof tab: rows inside the skin changer window =====
local SPOOF_W = WIN_W - SIDE - 20
local SP_ROW_H = 28
local SP_TOP = BOX_Y + 24
local SP_LABELS = { "Input (sent to server)", "Enabled", "Level (local only)", "Streak (local only)" }

local function both(it)
    it.both = true
    return it
end

local function buildSpoofUI()
    local first = #UI.items + 1
    UI.spBox = makeBox(LEFT_X, SPOOF_W)
    UI.spHead = mkText(LEFT_X + 4, BOX_Y + 4, "spoof  -  SetControls + local stats", COL.accent)
    UI.spRows = {}
    for i = 1, #SP_LABELS do
        local y = SP_TOP + (i - 1) * SP_ROW_H
        local b = { rx = LEFT_X + 1, ry = y, w = SPOOF_W - 2, h = SP_ROW_H - 2, fn = function() end, on = true, isSpoof = true, idx = i }
        b.sq = mkSquare(LEFT_X + 1, y, SPOOF_W - 2, SP_ROW_H - 2, COL.rowHover, 53, 4)
        b.tx = mkText(LEFT_X + 10, y + 6, SP_LABELS[i], COL.text)
        b.vt = mkText(LEFT_X + 225, y + 6, "", COL.bright)
        setShow(b.sq, false)
        UI.buttons[#UI.buttons + 1] = b
        UI.spRows[i] = b
    end
    UI.spNote = mkText(LEFT_X + 4, SP_TOP + #SP_LABELS * SP_ROW_H + 8, "", COL.dim)
    for i = first, #UI.items do UI.items[i].spoofOnly = true end
end

local function buildUI()
    UI.cat = "All"
    UI.wsel = nil
    UI.wpage = 1
    UI.spage = 1
    UI.wlist = {}
    UI.slist = {}
    UI.moved = true
    UI.hover = nil
    UI.boxed = {}

    local saved = loadUI()
    if saved then
        UI.sortApplied = saved.sortApplied == true
        UI.rowsVis = saved.rowsVis or CFG.rows
    end

    UI.winBlack = both(mkSquare(0, 0, WIN_W, WIN_H, COL.black, 48, 8))
    UI.winEdge = both(mkSquare(1, 1, WIN_W - 2, WIN_H - 2, COL.edge, 49, 7))
    UI.winBg = both(mkSquare(2, 2, WIN_W - 4, WIN_H - 4, COL.bg, 50, 6))
    UI.winSide = both(mkSquare(2, 2, SIDE - 2, WIN_H - 4, COL.side, 51, 6))
    UI.winDiv = both(mkSquare(SIDE, 10, 1, WIN_H - 20, COL.edge, 52))
    UI.winH = WIN_H

    both(mkText(16, 14, "rivals", COL.bright))
    both(mkText(16, 30, "skinchanger", COL.accent))
    both(mkText(16, 52, "menu", COL.dim))

    UI.modes = {}
    local modes = { { "skins", "All" }, { "charms", "Charms" }, { "finishers", "Finishers" }, { "spoof", "Spoof" } }
    for i = 1, #modes do
        local label, cat = modes[i][1], modes[i][2]
        local ry = 64 + (i - 1) * 24
        local b = { rx = 6, ry = ry, w = SIDE - 12, h = 24, on = true, label = label, cat = cat, shared = true }
        b.fn = function()
            local wasSpoof = UI.cat == "Spoof"
            if wasSpoof and cat ~= "Spoof" and SP then SP.commitEdit() end
            local before = uiKind()
            UI.cat = cat
            if cat == "Spoof" then
                X.focus = false
                UI.scrollDrag = nil
            end
            if not wasSpoof and cat ~= "Spoof" and uiKind() ~= before then
                UI.wsel = nil
                UI.pickFirst = true
            end
            S.uiDirty = true
        end
        b.sq = mkSquare(6, ry, SIDE - 12, 24, COL.rowSel, 53, 5)
        b.line = mkSquare(6, ry + 4, 3, 16, COL.accent, 54, 1)
        b.tx = mkText(20, ry + 5, label, COL.dim)
        b.sq.both, b.line.both, b.tx.both = true, true, true
        UI.buttons[#UI.buttons + 1] = b
        UI.modes[#UI.modes + 1] = b
    end

    mkText(16, 172, "accent", COL.dim)
    UI.swatches = {}
    for i = 1, #ACCENTS do
        local sx = 16 + ((i - 1) % 3) * 28
        local sy = 190 + math.floor((i - 1) / 3) * 22
        local idx = i
        local b = { rx = sx, ry = sy, w = 22, h = 16, on = true, fn = function() setAccent(idx) end }
        b.sq = mkSquare(sx, sy, 22, 16, ACCENTS[i], 53, 4)
        if ACCENTS[i] == COL.accent then UI.accentItems[#UI.accentItems] = nil end
        UI.buttons[#UI.buttons + 1] = b
        UI.swatches[i] = b
    end

    UI.sortBtn = textButton(16, 246, "applied 1st", function()
        UI.sortApplied = not UI.sortApplied
        UI.wpage = 1
        S.uiDirty = true
        saveUI()
    end)

    -- Menu key rebind: click, then press any key. Escape cancels.
    both(mkText(16, 280, "menu key", COL.dim))
    UI.keyBtn = { rx = 14, ry = 296, w = 86, h = 22, on = true, shared = true }
    UI.keyBtn.fn = function()
        if SP then SP.cancelEdit() end
        UI.capturing = true
        UI.captureAt = os.clock() + 0.2
        X.focus = false
        S.uiDirty = true
        updateKeyLabel()
    end
    UI.keyBtn.edge = both(mkSquare(14, 296, 86, 22, COL.edge, 52, 6))
    UI.keyBtn.sq = both(mkSquare(15, 297, 84, 20, COL.btn, 53, 5))
    UI.keyBtn.tx = both(mkText(24, 300, keyName(CFG.toggleKey), COL.text))
    UI.buttons[#UI.buttons + 1] = UI.keyBtn
    UI.filters = {}
    local fx = CX
    for i = 1, 8 do
        local name = CATEGORIES[i]
        local label = string.lower(name)
        local b = textButton(fx, 36, label, function()
            if UI.cat ~= name then
                UI.cat = name
                UI.pickFirst = true
            end
            S.uiDirty = true
        end)
        b.name = name
        UI.filters[i] = b
        fx += #label * CHAR_W + 14
    end
    UI.hint = mkText(CX, 36, "", COL.dim)

    UI.lbox = makeBox(LEFT_X, LEFT_W)
    UI.rbox = makeBox(RIGHT_X, RIGHT_W)
    UI.leftHead = mkText(LEFT_X + 10, BOX_Y + 4, "weapon", COL.dim)
    UI.rightHead = mkText(RIGHT_X + 10, BOX_Y + 4, "", COL.dim)

    local function pager(x, w, key)
        local right = x + w - 10
        local p = {}
        p.next = textButton(right - CHAR_W, BOX_Y + 4, ">", function()
            local list = key == "w" and UI.wlist or UI.slist
            local page = key == "w" and UI.wpage or UI.spage
            if page * UI.rowsVis >= #list then return end
            if key == "w" then
                UI.wpage += 1
            else
                UI.spage += 1
            end
            S.uiDirty = true
        end)
        p.text = mkText(right - 7 * CHAR_W, BOX_Y + 4, "1/1", COL.dim)
        p.textRight = right - 2 * CHAR_W - 4
        p.prev = textButton(right - 9 * CHAR_W - 4, BOX_Y + 4, "<", function()
            local page = key == "w" and UI.wpage or UI.spage
            if page <= 1 then return end
            if key == "w" then
                UI.wpage -= 1
            else
                UI.spage -= 1
            end
            S.uiDirty = true
        end)
        return p
    end
    UI.wpager = pager(LEFT_X, LEFT_W, "w")
    UI.spager = pager(RIGHT_X, RIGHT_W, "s")

    local listH = UI.rowsVis * ROW_H
    UI.wTrack = mkSquare(LEFT_X + LEFT_W - 7, LIST_Y, 5, listH, COL.edge, 54, 2)
    UI.wThumb = mkSquare(LEFT_X + LEFT_W - 7, LIST_Y, 5, 20, COL.dim, 55, 2)
    UI.sTrack = mkSquare(RIGHT_X + RIGHT_W - 7, LIST_Y, 5, listH, COL.edge, 54, 2)
    UI.sThumb = mkSquare(RIGHT_X + RIGHT_W - 7, LIST_Y, 5, 20, COL.dim, 55, 2)

    UI.closeBtn = textButton(WIN_W - 26, 8, "x", function()
        UI.open = false
        X.focus = false
        S.uiDirty = true
        saveUI()
    end)
    UI.closeBtn.shared = true
    UI.closeBtn.tx.both = true
    UI.wrows = {}
    UI.srows = {}
    for i = 1, MAXROWS do
        UI.wrows[i] = makeRow(LEFT_X, LEFT_W, i, function()
            local idx = (UI.wpage - 1) * UI.rowsVis + i
            local w = UI.wlist[idx]
            if w then
                UI.wsel = w
                UI.kbWpn = idx
                UI.kbShow = false
                UI.kbFocus = "skin"
                UI.kbSkin = 1
                UI.spage = 1
                S.uiDirty = true
            end
        end, nil, "w")
        UI.srows[i] = makeRow(RIGHT_X, RIGHT_W, i, function()
            local idx = (UI.spage - 1) * UI.rowsVis + i
            local s = UI.slist[idx]
            if s and UI.wsel then
                if s ~= "(default)" and (iskeypressed(0x10) == true or iskeypressed(0xA0) == true or iskeypressed(0xA1) == true) then
                    pcall(setclipboard, s)
                    setStatus(true, "copied: %s", s)
                    return
                end
                UI.kbSkin = idx
                UI.kbShow = false
                UI.kbFocus = "skin"
                choose(UI.wsel, s, false)
            end
        end, function()
            X.toggleFav(UI.slist[(UI.spage - 1) * UI.rowsVis + i])
        end, "s")
    end

    local by = BOX_Y + BOX_H + 10
    UI.by0 = by
    local function regBot(it)
        if it then
            it._baseRy = it.ry
            UI.bottomItems[#UI.bottomItems + 1] = it
        end
    end
    local function regBotBtn(b)
        if b then
            b._baseRy = b.ry
            UI.bottomBtns[#UI.bottomBtns + 1] = b
            regBot(b.edge)
            regBot(b.sq)
            regBot(b.tx)
        end
    end
    UI.enable = { rx = CX, ry = by, w = 11 + 8 + 7 * CHAR_W, h = 20, on = true, fn = function()
        S.enabled = not S.enabled
        S.uiDirty = true
    end }
    regBot(mkSquare(CX, by + 4, 11, 11, COL.edge, 52, 3))
    regBot(mkSquare(CX + 1, by + 5, 9, 9, COL.box, 53, 2))
    UI.enable.fill = mkSquare(CX + 2, by + 6, 7, 7, COL.accent, 54, 2)
    regBot(UI.enable.fill)
    UI.enable.tx = mkText(CX + 11 + 8, by + 3, "enabled", COL.text)
    regBot(UI.enable.tx)
    regBotBtn(UI.enable)
    UI.buttons[#UI.buttons + 1] = UI.enable

    local sx = CX + 14 + 8 + 7 * CHAR_W + 16
    UI.search = { rx = sx, ry = by, w = 190, h = 20, on = true, fn = function()
        X.focus = true
        S.uiDirty = true
    end }
    UI.searchEdge = mkSquare(sx, by, 190, 20, COL.edge, 52, 6)
    regBot(UI.searchEdge)
    regBot(mkSquare(sx + 1, by + 1, 188, 18, COL.btn, 53, 5))
    UI.searchTx = mkText(sx + 8, by + 3, "", COL.dim)
    regBot(UI.searchTx)
    regBotBtn(UI.search)
    UI.buttons[#UI.buttons + 1] = UI.search
    UI.favBtn = boxButton(sx + 190 + 6, by, "favs", function()
        X.favOnly = not X.favOnly
        UI.spage = 1
        S.uiDirty = true
    end)
    regBotBtn(UI.favBtn)
    UI.boxed[#UI.boxed + 1] = UI.favBtn

    local labels = {
        { "clear all", function() clearAll() end },
        { "restore", function() if UI.wsel then choose(UI.wsel, "(default)", false) end end },
    }
    local bx = WIN_W - 10
    for i = 1, #labels do
        local w = #labels[i][1] * CHAR_W + 20
        bx -= w
        local bb = boxButton(bx, by, labels[i][1], labels[i][2])
        regBotBtn(bb)
        UI.boxed[#UI.boxed + 1] = bb
        bx -= 6
    end

    regBot(both(mkSquare(CX, by + 30, WIN_W - CX - 10, 1, COL.edge, 51)))
    UI.dot = both(mkSquare(CX + 2, by + 43, 5, 5, COL.accent, 52, 2))
    regBot(UI.dot)
    UI.status1 = both(mkText(CX + 14, by + 38, "", COL.text))
    regBot(UI.status1)
    UI.status2 = both(mkText(CX + 14, by + 53, "", COL.text))
    regBot(UI.status2)
    UI.status3 = both(mkText(CX + 14, by + 68, "", COL.text))
    regBot(UI.status3)

    UI.rsz = both(mkSquare(WIN_W - 14, UI.winH - 14, 12, 12, COL.edge, 58, 2))
    UI.rszIn = both(mkSquare(WIN_W - 11, UI.winH - 11, 6, 6, COL.accent, 59, 1))
    UI.rszBtn = { rx = WIN_W - 14, ry = UI.winH - 14, w = 14, h = 14, on = true, shared = true, fn = function() end }
    UI.buttons[#UI.buttons + 1] = UI.rszBtn

    UI.tipSq = mkSquare(0, 0, 100, 18, COL.black, 90, 4)
    UI.tipSq2 = mkSquare(0, 0, 100, 18, COL.edge, 91, 4)
    UI.tipTx = mkText(0, 0, "", COL.bright)
    setShow(UI.tipSq, false)
    setShow(UI.tipSq2, false)
    setShow(UI.tipTx, false)
    if UI.tipTx.d then UI.tipTx.d.ZIndex = 92 end
    UI.tipSq2.d.Size = Vector2.new(98, 16)

    local cam = workspace.CurrentCamera
    local vs = cam and cam.ViewportSize
    if saved then
        UI.sortApplied = saved.sortApplied == true
    end
    XMAS.buildTheme()
    XMAS.buildMascot()
    XMAS.applyFrame(1)
    XMAS.populateFestive()
    if SP then buildSpoofUI() end
    applyResize()
    S.uiDirty = true
    if saved and vs and saved.x >= 0 and saved.y >= 0 and saved.x + 80 < vs.X and saved.y + 40 < vs.Y then
        UI.x, UI.y = saved.x, saved.y
        -- The saved open/closed flag is intentionally ignored: every execution starts visible.
        UI.open = CFG.startOpen
    elseif vs and vs.X and vs.X > WIN_W and vs.Y > WIN_H then
        UI.x = math.floor((vs.X - WIN_W) / 2)
        UI.y = math.floor((vs.Y - WIN_H) / 2)
    end
end

local function styleRow(row, shown, hover, chosen, textColor)
    row.on = shown
    setShow(row.tx, shown)
    setShow(row.mark, shown)
    setShow(row.bar, shown and chosen)
    setShow(row.sq, shown and (hover or chosen))
    if shown then
        setColor(row.sq, chosen and COL.rowSel or COL.rowHover)
        setColor(row.tx, textColor)
    end
end

local function stylePager(p, page, pages)
    local many = pages > 1
    p.prev.on = many
    p.next.on = many
    setShow(p.prev.tx, many)
    setShow(p.next.tx, many)
    setShow(p.text, many)
    if many then
        setRight(p.text, p.textRight, page .. "/" .. pages)
        setColor(p.prev.tx, UI.hover == p.prev and COL.bright or COL.dim)
        setColor(p.next.tx, UI.hover == p.next and COL.bright or COL.dim)
    end
end

local function styleScroll(track, thumb, pages, page)
    local many = pages > 1
    setShow(track, many)
    setShow(thumb, many)
    if many then
        local listH = UI.rowsVis * ROW_H
        local th = math.max(16, math.floor(listH / pages))
        if thumb.h ~= th then
            thumb.h = th
            thumb.d.Size = Vector2.new(thumb.w, th)
        end
        local ty = LIST_Y + math.floor((listH - th) * (page - 1) / math.max(1, pages - 1))
        if thumb.ry ~= ty then
            thumb.ry = ty
            thumb.placed = false
        end
        setColor(thumb, UI.scrollDrag and COL.bright or COL.dim)
    end
end

local function refreshSpoof()
    local SS = SP and SP.state or {}
    local hov = UI.hover
    for i = 1, #UI.modes do
        local b = UI.modes[i]
        local active = b.cat == "Spoof"
        setColor(b.tx, active and COL.bright or (hov == b and COL.text or COL.dim))
        setShow(b.line, active)
        setShow(b.sq, active or hov == b)
        setColor(b.sq, active and COL.rowSel or COL.rowHover)
    end
    if UI.keyBtn then
        local hot = hov == UI.keyBtn
        setColor(UI.keyBtn.sq, hot and COL.btnHover or COL.btn)
        if not UI.capturing then setColor(UI.keyBtn.tx, hot and COL.bright or COL.text) end
    end
    for i = 1, #SP_LABELS do
        local b = UI.spRows[i]
        local hovered = hov == b
        setShow(b.sq, hovered)
        setColor(b.sq, COL.rowHover)
        setColor(b.tx, hovered and COL.bright or COL.text)
        local val, col = "", COL.bright
        if i == 1 then
            val = tostring(SS.input or "")
            if SS.enabled and SS.input ~= "MouseKeyboard" then
                val = val .. (SS.sent == SS.input and "  (sent)" or "  (sending)")
                if SS.sent == SS.input then col = COL.accent end
            elseif SS.input == "MouseKeyboard" then
                col = COL.dim
            end
        elseif i == 2 then
            val = SS.enabled and "yes" or "no"
            if SS.enabled then col = COL.accent end
        elseif i == 3 or i == 4 then
            local key = i == 3 and "level" or "streak"
            local v = SS[key] or ""
            if SS.edit == key then
                val = (SS.buffer or "") .. "_"
                col = COL.accent
            elseif v == "" then
                val = "(original)"
                col = COL.dim
            elseif SP and SP.isFailed(key) then
                val = v .. "  (write failed)"
                col = COL.warn
            elseif SP and SP.isHeld(key) then
                val = v .. "  (on screen)"
            elseif not SS.enabled then
                val = v .. "  (off)"
                col = COL.dim
            else
                val = v .. "  (waiting)"
            end
        end
        setText(b.vt, val)
        setColor(b.vt, col)
    end
    setText(UI.spNote, "Hybrid Mode for input. Level/Streak local only. Enter saves, Esc cancels.")
    setText(UI.status1, fit("spoof: " .. tostring(SS.status or ""), STATUS_W))
    setText(UI.status2, "")
    setText(UI.status3, "")
    setColor(UI.dot, SS.enabled and COL.accent or COL.dim)
    if UI.rsz then setColor(UI.rsz, hov == UI.rszBtn and COL.accent or COL.edge) end
end

local function refreshUI()
    S.uiDirty = false
    UI.tipName = nil
    if UI.cat == "Spoof" then
        refreshSpoof()
        return
    end

    local kind = uiKind()
    local desired = kind and S.cos.desired[kind] or S.desired
    local wl
    local wsrc = kind and S.cos.lists[kind] or S.weapons
    local wkey = tostring(kind) .. "|" .. UI.cat
    if not UI.sortApplied and UI._wlCache and UI._wlCache.key == wkey and UI._wlCache.src == wsrc then
        wl = UI._wlCache.list
    else
        wl = {}
        if kind then
            wl = S.cos.lists[kind]
        else
            for i = 1, #S.weapons do
                local w = S.weapons[i]
                local cat = CATEGORY[w] or "Utility"
                if UI.cat == "All" or cat == UI.cat then wl[#wl + 1] = w end
            end
        end
        if not UI.sortApplied then UI._wlCache = { key = wkey, src = wsrc, list = wl } end
    end
    if not kind and UI.sortApplied then
        local ord = {}
        for i = 1, #wl do ord[wl[i]] = i end
        table.sort(wl, function(a, b)
            local da, db = S.desired[a] ~= nil, S.desired[b] ~= nil
            if da ~= db then return da end
            return ord[a] < ord[b]
        end)
    end
    UI.wlist = wl
    if UI.pickFirst then
        UI.pickFirst = false
        UI.wsel = wl[1]
        UI.kbWpn, UI.kbSkin = 1, 1
        UI.wpage, UI.spage = 1, 1
        UI.kbShow = false
    end
    UI.kbWpn = math.clamp(UI.kbWpn, 1, math.max(1, #wl))
    local wpages = math.max(1, math.ceil(#wl / UI.rowsVis))
    UI.wPages = wpages
    UI.wpage = math.clamp(UI.wpage, 1, wpages)

    for i = 1, #UI.modes do
        local b = UI.modes[i]
        local active = (b.cat == "All" and kind == nil) or b.cat == UI.cat
        setColor(b.tx, active and COL.bright or (UI.hover == b and COL.text or COL.dim))
        setShow(b.line, active)
        setShow(b.sq, active or UI.hover == b)
        setColor(b.sq, active and COL.rowSel or COL.rowHover)
    end
    for i = 1, #UI.filters do
        local b = UI.filters[i]
        b.on = kind == nil
        setShow(b.tx, kind == nil)
        setColor(b.tx, b.name == UI.cat and COL.accent or (UI.hover == b and COL.text or COL.dim))
    end
    setShow(UI.hint, kind ~= nil)
    if kind then
        setText(UI.hint, "left: the " .. kind .. " you have equipped in game    right: what it shows as")
    end
    setText(UI.leftHead, fit((kind and ("equipped " .. kind) or "weapon") .. " (" .. #wl .. ")", LEFT_W - 20 - (wpages > 1 and 11 * CHAR_W or 0)))

    for i = 1, UI.rowsVis do
        local idx = (UI.wpage - 1) * UI.rowsVis + i
        local w = wl[idx]
        local row = UI.wrows[i]
        local selected = w ~= nil and w == UI.wsel
        local kbHere = w ~= nil and UI.kbShow and UI.kbFocus == "weapon" and idx == UI.kbWpn
        local hover = UI.hover == row
        row.fullName = w
        if hover and w and #w * CHAR_W > row.textW then UI.tipName = w end
        styleRow(row, w ~= nil, hover, selected or kbHere, selected and COL.bright or COL.text)
        if w then
            local d = desired[w]
            local mark = ""
            if d then
                local on
                if kind then
                    local rec = S.cos.applied[kind][w]
                    on = rec ~= nil and rec.to == d
                else
                    local ap = S.applied[w]
                    on = ap and ap.skin == d
                end
                mark = on and "on" or "wait"
                setColor(row.mark, on and COL.accent or COL.warn)
            end
            setRight(row.mark, row.right, mark)
            setText(row.tx, fit(w, row.textW - (#mark > 0 and (#mark + 1) * CHAR_W or 0)))
        end
    end
    stylePager(UI.wpager, UI.wpage, wpages)

    local sel = UI.wsel
    local sl = {}
    if sel then
        local lref = kind and S.cos.lists[kind] or S.skinsByWeapon[sel]
        local dselNow = kind and S.cos.desired[kind][sel] or S.desired[sel]
        local skey = tostring(sel) .. "|" .. tostring(kind) .. "|" .. X.query .. "|" .. (X.favOnly and 1 or 0) .. "|" .. (X.favVer or 0) .. "|" .. tostring(dselNow)
        if UI._slCache and UI._slCache.key == skey and UI._slCache.src == lref then
            sl = UI._slCache.list
        else
            sl = X.visibleSkins(sel, kind)
            UI._slCache = { key = skey, src = lref, list = sl }
        end
    end
    local filt = (X.query ~= "" or X.favOnly) and "  [filtered]" or ""
    UI.slist = sl
    if UI.kbFollow then
        local at = table.find(sl, UI.kbFollow)
        if at then
            UI.kbSkin = at
            UI.spage = math.floor((at - 1) / UI.rowsVis) + 1
        end
        UI.kbFollow = nil
    end
    UI.kbSkin = math.clamp(UI.kbSkin, 1, math.max(1, #sl))
    local spages = math.max(1, math.ceil(#sl / UI.rowsVis))
    UI.sPages = spages
    UI.spage = math.clamp(UI.spage, 1, spages)

    local headW = RIGHT_W - 20 - (spages > 1 and 11 * CHAR_W or 0)
    if kind then
        if sel then
            setText(UI.rightHead, fit(string.lower(sel) .. " shows as", headW))
        else
            setText(UI.rightHead, "shows as")
        end
    elseif sel then
        local eq = S.equipped[sel]
        local eqText = eq == nil and "hold it once" or (eq == "" and "default" or eq)
        setText(UI.rightHead, fit("skin (" .. #sl .. ")  /  equipped: " .. string.lower(eqText) .. filt, headW))
    else
        setText(UI.rightHead, "skin" .. filt)
    end

    for i = 1, UI.rowsVis do
        local idx = (UI.spage - 1) * UI.rowsVis + i
        local s = sl[idx]
        local row = UI.srows[i]
        local d = sel and desired[sel] or nil
        local chosen = s ~= nil and ((s == "(default)" and d == nil) or s == d)
        local kbHere = s ~= nil and UI.kbShow and UI.kbFocus == "skin" and idx == UI.kbSkin
        local hover = UI.hover == row
        row.fullName = s
        if hover and s and s ~= "(default)" and #s * CHAR_W > row.textW then UI.tipName = s end
        styleRow(row, s ~= nil, hover, chosen or kbHere, chosen and COL.bright or COL.text)
        local showStar = s ~= nil and s ~= "(default)"
        row.starBtn.on = showStar
        setShow(row.star, showStar)
        if showStar then setColor(row.star, X.favs[s] and COL.accent or COL.dim) end
        if s then
            local mark, color = "", COL.accent
            if s ~= "(default)" and s == d then
                if kind then
                    local rec = S.cos.applied[kind][sel]
                    if not (rec and rec.to == s) then
                        mark = "wait"
                        color = COL.warn
                    else
                        mark = "on"
                    end
                else
                    local ap = S.applied[sel]
                    local ov = S.over[sel]
                    if ap and ap.skin == s then
                        if ov and ov.skin == s then
                            mark = "on"
                        else
                            mark = "model only"
                            color = COL.warn
                        end
                    else
                        mark = "wait"
                        color = COL.warn
                    end
                end
            elseif not kind and s ~= "(default)" and S.equipped[sel] == s then
                mark = "equipped"
                color = COL.dim
            end
            setColor(row.mark, color)
            setRight(row.mark, row.right, mark)
            setText(row.tx, fit(s, row.textW - (#mark > 0 and (#mark + 1) * CHAR_W or 0)))
        end
    end
    do
        local txt
        if X.query ~= "" or X.focus then
            txt = "/ " .. X.query .. (X.focus and "_" or "")
        else
            txt = "search"
        end
        setText(UI.searchTx, txt)
        setColor(UI.searchTx, X.focus and COL.bright or (X.query ~= "" and COL.text or COL.dim))
        setColor(UI.searchEdge, X.focus and COL.accent or COL.edge)
        setColor(UI.favBtn.tx, X.favOnly and COL.accent or COL.text)
    end
    for i = UI.rowsVis + 1, MAXROWS do
        local wr, sr = UI.wrows[i], UI.srows[i]
        if wr then
            wr.on = false
            setShow(wr.tx, false)
            setShow(wr.mark, false)
            setShow(wr.bar, false)
            setShow(wr.sq, false)
        end
        if sr then
            sr.on = false
            sr.starBtn.on = false
            setShow(sr.tx, false)
            setShow(sr.mark, false)
            setShow(sr.bar, false)
            setShow(sr.sq, false)
            setShow(sr.star, false)
        end
    end
    stylePager(UI.spager, UI.spage, spages)

    setShow(UI.enable.fill, S.enabled)
    setColor(UI.enable.tx, UI.hover == UI.enable and COL.bright or COL.text)
    for i = 1, #UI.boxed do
        local b = UI.boxed[i]
        setColor(b.sq, UI.hover == b and COL.btnHover or COL.btn)
        setColor(b.tx, UI.hover == b and COL.bright or COL.text)
    end
    if UI.keyBtn then
        local hot = UI.hover == UI.keyBtn
        setColor(UI.keyBtn.sq, hot and COL.btnHover or COL.btn)
        if not UI.capturing then setColor(UI.keyBtn.tx, hot and COL.bright or COL.text) end
    end

    styleScroll(UI.wTrack, UI.wThumb, wpages, UI.wpage)
    styleScroll(UI.sTrack, UI.sThumb, spages, UI.spage)
    if UI.rsz then setColor(UI.rsz, UI.hover == UI.rszBtn and COL.accent or COL.edge) end
    if UI.sortBtn then setColor(UI.sortBtn.tx, UI.sortApplied and COL.accent or COL.dim) end

    local st = S.status or ""
    local max = math.max(8, math.floor(STATUS_W / CHAR_W))
    local lines = {}
    local rest = st
    for li = 1, 3 do
        if #rest <= max or li == 3 then
            lines[li] = li == 3 and fit(rest, STATUS_W) or rest
            break
        end
        local cut = max
        for i = max, math.floor(max / 2), -1 do
            if string.sub(rest, i, i) == " " then
                cut = i
                break
            end
        end
        lines[li] = string.sub(rest, 1, cut)
        rest = string.sub(rest, cut + 1)
    end
    setText(UI.status1, lines[1] or "")
    setText(UI.status2, lines[2] or "")
    setText(UI.status3, lines[3] or "")
    setColor(UI.dot, S.statusOk and COL.accent or COL.bad)
end

local function placeUI()
    UI.moved = false
    local spoofMode = UI.cat == "Spoof"
    for i = 1, #UI.items do
        local it = UI.items[i]
        local vis = UI.open and it.show
            and (it.both or (spoofMode and it.spoofOnly) or (not spoofMode and not it.spoofOnly))
        if vis then
            local px, py = UI.x + it.rx, UI.y + it.ry
            if px ~= it._px or py ~= it._py then
                it._px, it._py = px, py
                it.d.Position = Vector2.new(px, py)
                it.placed = true
            end
        end
        if vis ~= it.vis then
            it.vis = vis
            it.d.Visible = vis
        end
    end
end

-- Fast path while dragging: every item rides the window rigidly by the drag
-- delta snapshotted on mouse-down, PLUS any animation offset (rx/ry changes from
-- snow, sparkles, mascot bob/wave) and visibility toggles, so nothing freezes
-- and nothing detaches while the window moves.
local function placeUIDrag()
    local list = UI.dragList
    if not list then return end
    local ddx = UI.x - UI.dragStartX
    local ddy = UI.y - UI.dragStartY
    local spoofMode = UI.cat == "Spoof"
    local open = UI.open
    for i = 1, #list do
        local it = list[i]
        local vis = open and it.show
            and (it.both or (spoofMode and it.spoofOnly) or (not spoofMode and not it.spoofOnly))
        if vis then
            local px = it._dpx + ddx + (it.rx - it._drx)
            local py = it._dpy + ddy + (it.ry - it._dry)
            if px ~= it._px or py ~= it._py then
                it._px, it._py = px, py
                it.d.Position = Vector2.new(px, py)
                it.placed = true
            end
        end
        if vis ~= it.vis then
            it.vis = vis
            it.d.Visible = vis
        end
    end
end

local function uiLoop()
    local mouse = nil
    local prevDown = false
    local prevDown2 = false
    local prevKeys = {}
    local dragging, dox, doy = false, 0, 0
    local vx, vy, vAt = 0, 0, -10
    local refreshAt = 0
    local lastSpKey = nil
    local uiWorld = game.Address or 0

    local function edge(vk)
        local d = iskeypressed(vk) == true
        local e = d and not prevKeys[vk]
        prevKeys[vk] = d
        return e
    end

    -- Each iteration used to run inside pcall(function() ... end) with task.wait at the end.
    -- Matcha occasionally leaves a task.wait thread suspended forever (the UI thread was found
    -- stuck at the old task.wait line while the tick and spoof loops kept running). Driving the
    -- UI from RunService.Heartbeat instead means every frame comes from the engine callback,
    -- not from a sleeping script thread, so the UI cannot silently stall like that again.
    local function uiFrame()
            local nowDm = game.Address or 0
            if nowDm <= 0x10000 then return end
            if nowDm ~= uiWorld then
                -- New server: the cached mouse (and any drag in progress) belongs to the old world.
                uiWorld = nowDm
                mouse = nil
                dragging = false
                UI.dragFast = false
                UI.dragList = nil
                UI.resizing = false
                prevDown, prevDown2 = false, false
                prevKeys = {}
            end
            if not mouse then
                local lp = Players.LocalPlayer
                mouse = lp and lp:GetMouse()
                if not mouse then return end
            end
            local active = isrbxactive() == true
            local capturingNow = UI.capturing == true
            if capturingNow then
                if os.clock() < (UI.captureAt or 0) then
                    -- Arming window: sync held keys so a key already down is not captured.
                    for i = 1, #CAPTURE_KEYS do edge(CAPTURE_KEYS[i]) end
                else
                    local hit = nil
                    for i = 1, #CAPTURE_KEYS do
                        local vk = CAPTURE_KEYS[i]
                        if edge(vk) then
                            hit = vk
                            break
                        end
                    end
                    if hit then
                        UI.capturing = false
                        if hit ~= 0x1B then
                            CFG.toggleKey = hit
                            -- Keep the freshly bound key from toggling on the same/next frame.
                            prevKeys[hit] = true
                            X.focus = false
                            saveUI()
                            if type(notify) == "function" then pcall(notify, "menu key set: " .. keyName(hit), "Rivals Skins", 2) end
                        end
                        S.uiDirty = true
                        updateKeyLabel()
                    end
                end
            end
            local toggled = (not capturingNow) and edge(CFG.toggleKey)
            if toggled and active then
                UI.open = not UI.open
                X.focus = false
                if not UI.open and SP then SP.cancelEdit() end
                S.uiDirty = true
                saveUI()
            end
            local mdown = ismouse1pressed() == true
            local mdown2 = ismouse2pressed() == true
            local hover = nil

            if UI.open and active then
                local now = os.clock()
                if now - vAt > 1 then
                    vAt = now
                    local cam = workspace.CurrentCamera
                    local vs = cam and cam.ViewportSize
                    if vs then vx, vy = vs.X, vs.Y end
                end
                local mx, my = mouse.X or 0, mouse.Y or 0
                local locked = math.abs(mx - vx / 2) < 1.5 and math.abs(my - vy / 2) < 1.5
                local lx, ly = mx - UI.x, my - UI.y

                if not locked and not dragging then
                    local spoofMode = UI.cat == "Spoof"
                    for i = 1, #UI.buttons do
                        local b = UI.buttons[i]
                        local usable = (b.isSpoof and spoofMode) or (not b.isSpoof and (not spoofMode or b.shared))
                        if usable and b.on and lx >= b.rx and lx < b.rx + b.w and ly >= b.ry and ly < b.ry + b.h then
                            hover = b
                            break
                        end
                    end
                end

                local shiftDown = iskeypressed(0x10) == true or iskeypressed(0xA0) == true or iskeypressed(0xA1) == true
                if UI.cat ~= "Spoof" and not X.focus and edge(0xBF) then
                    X.focus = true
                    S.uiDirty = true
                end
                if UI.cat ~= "Spoof" and X.focus then
                    local before = X.query
                    local function typeCh(ch)
                        if #X.query < SEARCH_MAX then X.query = X.query .. ch end
                    end
                    for vk = 0x41, 0x5A do
                        if edge(vk) then typeCh(string.char(vk + (shiftDown and 0 or 32))) end
                    end
                    local digits = "1234567890"
                    local symbols = "!@#$%^&*()"
                    for vk = 0x30, 0x39 do
                        if edge(vk) then
                            local d = vk - 0x30 + 1
                            typeCh(shiftDown and string.sub(symbols, d, d) or string.sub(digits, d, d))
                        end
                    end
                    local punct = {
                        { 0xBD, "-", "_" }, { 0xBB, "=", "+" }, { 0xBA, ";", ":" },
                        { 0xBC, ",", "<" }, { 0xBE, ".", ">" }, { 0xBF, "/", "?" },
                        { 0xDB, "[", "{" }, { 0xDD, "]", "}" }, { 0xDE, "'", '"' },
                    }
                    for i = 1, #punct do
                        if edge(punct[i][1]) then typeCh(shiftDown and punct[i][3] or punct[i][2]) end
                    end
                    if edge(0x20) and X.query ~= "" then typeCh(" ") end
                    if edge(0x08) and #X.query > 0 then X.query = string.sub(X.query, 1, -2) end
                    if edge(0x0D) or edge(0x1B) then
                        X.focus = false
                        S.uiDirty = true
                    end
                    if X.query ~= before then
                        UI.spage = 1
                        UI.kbSkin = 1
                        UI.kbShow = true
                        S.uiDirty = true
                    end
                end

                if not X.focus and not locked and not UI.capturing then
                    if UI.cat == "Spoof" then
                        if SP then SP.keyInput() end
                    else
                    if edge(0x09) then
                        UI.kbFocus = UI.kbFocus == "skin" and "weapon" or "skin"
                        UI.kbShow = true S.uiDirty = true
                    end
                    local function kbPage(which, dir)
                        if which == "w" then
                            local p = math.clamp(UI.wpage + dir, 1, UI.wPages)
                            if p ~= UI.wpage then
                                UI.wpage = p
                                UI.kbWpn = (p - 1) * UI.rowsVis + 1
                            end
                        else
                            local p = math.clamp(UI.spage + dir, 1, UI.sPages)
                            if p ~= UI.spage then
                                UI.spage = p
                                UI.kbSkin = (p - 1) * UI.rowsVis + 1
                            end
                        end
                        UI.kbShow = true S.uiDirty = true
                    end
                    if UI.kbFocus == "weapon" then
                        if edge(0x28) and UI.kbWpn < #UI.wlist then
                            UI.kbWpn += 1
                            UI.wpage = math.floor((UI.kbWpn - 1) / UI.rowsVis) + 1
                            UI.kbShow = true S.uiDirty = true
                        elseif edge(0x26) and UI.kbWpn > 1 then
                            UI.kbWpn -= 1
                            UI.wpage = math.floor((UI.kbWpn - 1) / UI.rowsVis) + 1
                            UI.kbShow = true S.uiDirty = true
                        elseif edge(0x21) then kbPage("w", -1)
                        elseif edge(0x22) then kbPage("w", 1)
                        elseif edge(0x24) then UI.kbWpn = 1 UI.wpage = 1 UI.kbShow = true S.uiDirty = true
                        elseif edge(0x23) then
                            UI.kbWpn = #UI.wlist
                            UI.wpage = math.floor((UI.kbWpn - 1) / UI.rowsVis) + 1
                            UI.kbShow = true S.uiDirty = true
                        elseif edge(0x0D) then
                            local w = UI.wlist[UI.kbWpn]
                            if w then
                                UI.wsel = w
                                UI.spage = 1
                                UI.kbFocus = "skin"
                                local want = uiKind() and S.cos.desired[uiKind()][w] or S.desired[w]
                                local sl2 = X.visibleSkins(w, uiKind())
                                UI.kbSkin = 1
                                for i = 1, #sl2 do if sl2[i] == want then UI.kbSkin = i break end end
                                UI.kbShow = true S.uiDirty = true
                            end
                        end
                    else
                        if edge(0x28) and UI.kbSkin < #UI.slist then
                            UI.kbSkin += 1
                            UI.spage = math.floor((UI.kbSkin - 1) / UI.rowsVis) + 1
                            UI.kbShow = true S.uiDirty = true
                        elseif edge(0x26) and UI.kbSkin > 1 then
                            UI.kbSkin -= 1
                            UI.spage = math.floor((UI.kbSkin - 1) / UI.rowsVis) + 1
                            UI.kbShow = true S.uiDirty = true
                        elseif edge(0x21) then kbPage("s", -1)
                        elseif edge(0x22) then kbPage("s", 1)
                        elseif edge(0x24) then UI.kbSkin = 1 UI.spage = 1 UI.kbShow = true S.uiDirty = true
                        elseif edge(0x23) then
                            UI.kbSkin = #UI.slist
                            UI.spage = math.floor((UI.kbSkin - 1) / UI.rowsVis) + 1
                            UI.kbShow = true S.uiDirty = true
                        elseif edge(0x0D) and UI.kbShow and UI.wsel then
                            local s = UI.slist[UI.kbSkin]
                            if s then UI.kbFollow = s choose(UI.wsel, s, false) S.uiDirty = true end
                        end
                    end
                    end
                end

                if mdown and not prevDown and not locked then
                    if X.focus and hover ~= UI.search then
                        X.focus = false
                        S.uiDirty = true
                    end
                    if UI.cat == "Spoof" and hover and hover.isSpoof and SP then
                        SP.clickRow(hover.idx)
                        S.uiDirty = true
                    end
                    local listH = UI.rowsVis * ROW_H
                    if UI.cat ~= "Spoof" and ly >= LIST_Y and ly < LIST_Y + listH and lx >= LEFT_X + LEFT_W - 8 and lx < LEFT_X + LEFT_W - 1 and UI.wPages > 1 then
                        UI.scrollDrag = "w"
                    elseif UI.cat ~= "Spoof" and ly >= LIST_Y and ly < LIST_Y + listH and lx >= RIGHT_X + RIGHT_W - 8 and lx < RIGHT_X + RIGHT_W - 1 and UI.sPages > 1 then
                        UI.scrollDrag = "s"
                    elseif lx >= WIN_W - 16 and lx <= WIN_W and ly >= (UI.winH or WIN_H) - 16 and ly <= (UI.winH or WIN_H) then
                        UI.resizing = true
                        UI.rszStartY = my
                        UI.rszStartRows = UI.rowsVis
                        if os.clock() - (UI._rszLast or -10) < 0.35 then
                            UI.rowsVis = CFG.rows
                            UI.rszStartRows = UI.rowsVis
                            applyResize()
                            saveUI()
                        end
                        UI._rszLast = os.clock()
                    elseif hover then
                        hover.fn()
                    elseif lx >= 0 and lx <= WIN_W and ly >= 0 and ly <= 30 then
                        dragging = true
                        dox, doy = lx, ly
                        UI.dragFast = true
                        UI.dragStartX, UI.dragStartY = UI.x, UI.y
                        UI.dragList = {}
                        local dl = UI.dragList
                        for i = 1, #UI.items do
                            local it = UI.items[i]
                            it._drx, it._dry = it.rx, it.ry
                            if it.vis and it._px and it._py then
                                it._dpx, it._dpy = it._px, it._py
                            else
                                it._dpx, it._dpy = UI.x + it.rx, UI.y + it.ry
                            end
                            dl[#dl + 1] = it
                        end
                    end
                end
                if dragging then
                    if mdown and not locked then
                        local nx, ny = mx - dox, my - doy
                        -- Keep a grabbable strip of the window on screen so it can never
                        -- be dragged out of reach.
                        local vs = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize
                        if vs and vs.X and vs.Y then
                            nx = math.clamp(nx, 80 - WIN_W, math.max(80 - WIN_W, vs.X - 80))
                            ny = math.clamp(ny, 0, math.max(0, vs.Y - 50))
                        end
                        if nx ~= UI.x or ny ~= UI.y then
                            UI.x, UI.y = nx, ny
                            UI.moved = true
                        end
                    else
                        dragging = false
                        UI.dragFast = false
                        UI.dragList = nil
                        UI.flushAt = os.clock() + 0.12
                        UI.moved = true
                        saveUI()
                    end
                end

                if UI.scrollDrag then
                    if mdown and not locked then
                        local listH = UI.rowsVis * ROW_H
                        local rel = math.clamp((ly - LIST_Y) / listH, 0, 1)
                        if UI.scrollDrag == "w" and UI.wPages > 1 then
                            UI.wpage = math.clamp(1 + math.floor(rel * UI.wPages + 0.5), 1, UI.wPages)
                            UI.kbWpn = (UI.wpage - 1) * UI.rowsVis + 1
                        elseif UI.scrollDrag == "s" and UI.sPages > 1 then
                            UI.spage = math.clamp(1 + math.floor(rel * UI.sPages + 0.5), 1, UI.sPages)
                            UI.kbSkin = (UI.spage - 1) * UI.rowsVis + 1
                        end
                        S.uiDirty = true
                    else
                        UI.scrollDrag = nil
                    end
                end

                if UI.resizing then
                    if mdown and not locked then
                        local nr = math.clamp(UI.rszStartRows + math.floor((my - UI.rszStartY) / ROW_H), 8, MAXROWS)
                        if nr ~= UI.rowsVis then
                            UI.rowsVis = nr
                            applyResize()
                        end
                    else
                        UI.resizing = false
                        saveUI()
                    end
                end

                if mdown2 and not prevDown2 and not locked and not UI.scrollDrag and hover and hover.rowKind and hover.fullName then
                    if hover.rowKind == "s" then
                        if hover.fullName ~= "(default)" then X.toggleFav(hover.fullName) end
                    else
                        choose(hover.fullName, "(default)", false)
                    end
                    S.uiDirty = true
                end

                if UI.tipName then
                    local tw = #UI.tipName * CHAR_W + 14
                    local txp, typ = lx + 16, ly + 18
                    if txp + tw > WIN_W then txp = lx - tw - 8 end
                    if UI.tipSq.rx ~= txp or UI.tipSq.ry ~= typ then
                        UI.tipSq.rx, UI.tipSq.ry = txp, typ
                        UI.tipSq2.rx, UI.tipSq2.ry = txp + 1, typ + 1
                        UI.tipTx.rx, UI.tipTx.ry = txp + 7, typ + 2
                        UI.tipSq.placed, UI.tipSq2.placed, UI.tipTx.placed = false, false, false
                    end
                    if UI.tipSq.w ~= tw then
                        UI.tipSq.w, UI.tipSq2.w = tw, tw - 2
                        UI.tipSq.d.Size = Vector2.new(tw, 18)
                        UI.tipSq2.d.Size = Vector2.new(tw - 2, 16)
                    end
                    setText(UI.tipTx, UI.tipName)
                    setShow(UI.tipSq, true)
                    setShow(UI.tipSq2, true)
                    setShow(UI.tipTx, true)
                else
                    setShow(UI.tipSq, false)
                    setShow(UI.tipSq2, false)
                    setShow(UI.tipTx, false)
                end

            else
                if dragging or UI.dragFast then
                    dragging = false
                    UI.dragFast = false
                    UI.dragList = nil
                    UI.resizing = false
                    UI.scrollDrag = nil
                    UI.moved = true
                end
            end
            prevDown = mdown
            prevDown2 = mdown2
            if hover ~= UI.hover then
                UI.hover = hover
                S.uiDirty = true
            end
            if UI.cat == "Spoof" and SP then
                local ss = SP.state
                local key = table.concat({
                    tostring(ss.status), tostring(ss.enabled), tostring(ss.input), tostring(ss.sent),
                    tostring(ss.edit), tostring(ss.buffer), tostring(ss.level), tostring(ss.streak),
                    tostring(SP.isFailed("level")), tostring(SP.isFailed("streak")),
                    tostring(SP.isHeld("level")), tostring(SP.isHeld("streak")),
                }, "|")
                if key ~= lastSpKey then
                    lastSpKey = key
                    S.uiDirty = true
                end
            end

            if S.uiDirty or os.clock() - refreshAt > (UI.open and 0.5 or 1) then
                refreshAt = os.clock()
                refreshUI()
            end
            if UI.mascot then
                local t = os.clock()
                local sprIdx = math.floor(t / XMAS.mascot.period) % #XMAS.mascot.frames + 1
                if UI.mascot.frame ~= sprIdx then XMAS.applyFrame(sprIdx, t) end
                XMAS.applyWeather(sprIdx, t)
            end
            if UI.dragFast then placeUIDrag() else placeUI() end
    end

    local uiConn = nil
    local lastUiAt = 0
    local okc, conn = pcall(function()
        return game:GetService("RunService").Heartbeat:Connect(function()
            if not S.running or S.dead then
                local c = uiConn
                uiConn = nil
                if S.uiConn == c then S.uiConn = nil end
                if c then pcall(function() c:Disconnect() end) end
                return
            end
            -- Heartbeat fires every rendered frame; idle UI is throttled to ~30 Hz.
            -- Dragging, resizing, scroll-dragging and a short flush after release run
            -- at full frame rate through the cheap drag path (delta positions only).
            local now = os.clock()
            local fast = UI.dragFast or UI.resizing or UI.scrollDrag ~= nil or (UI.flushAt and now < UI.flushAt)
            if not fast and now - lastUiAt < 0.033 then return end
            lastUiAt = now
            local ok, err = pcall(uiFrame)
            if not ok then log("ui error: %s", tostring(err)) end
        end)
    end)
    if okc and conn then
        uiConn = conn
        S.uiConn = conn
        log("ui loop: heartbeat connected")
        return
    end
    log("ui loop: heartbeat failed (%s) - using wait loop", tostring(conn))
    task.spawn(function()
        while S.running and not S.dead do
            local ok, err = pcall(uiFrame)
            if not ok then log("ui error: %s", tostring(err)) end
            task.wait(0.016)
        end
    end)
end

_G.RivalsSkins = {
    state = S,
    ui = UI,
    pick = pick,
    pickCos = pickCos,
    clearAll = clearAll,
    refreshUI = refreshUI,
    placeUI = placeUI,
    saveUI = saveUI,
    setOpen = function(v)
        UI.open = v == nil and (not UI.open) or v == true
        X.focus = false
        S.uiDirty = true
        saveUI()
        return UI.open
    end,
    stop = function()
        S.stopReq = true
        -- The tick thread waits by parking in coroutine.yield and is only woken by its
        -- Heartbeat callback. Disconnect both callbacks first so nothing from this load can
        -- touch memory or Drawing again, then finalize immediately even if it was mid-tick.
        if S.uiConn then
            pcall(function() S.uiConn:Disconnect() end)
            S.uiConn = nil
        end
        if S.tickConn then
            pcall(function() S.tickConn:Disconnect() end)
            S.tickConn = nil
        end
        tickThread = nil
        tickResume.active = false
        finalize()
    end,
}

UI.open = CFG.startOpen

task.spawn(function()
    local waited = 0
    while PREV and PREV.state and not PREV.state.gone and waited < 60 do
        task.wait(0.1)
        waited += 0.1
    end
    PREV = nil
    pcall(makefolder, CFG.dir)
    loadPicks()
    loadCos()
    pcall(X.loadAll)
    -- This thread sleeps via task.wait only through tickYield, which parks it with
    -- coroutine.yield; Heartbeat resumes it. Finalize disconnects the callback.
    tickThread = coroutine.running()
    local tickConn = nil
    local okTc, tc = pcall(function()
        return game:GetService("RunService").Heartbeat:Connect(function()
            if tickResume.active and os.clock() >= tickResume.at then
                tickResume.active = false
                local co = tickThread
                local okr, err = coroutine.resume(co)
                if not okr then
                    log("tick resume failed: %s", tostring(err))
                    tickResume.active = false
                    tickThread = nil
                end
            end
        end)
    end)
    if okTc and tc then
        tickConn = tc
        S.tickConn = tc
        log("tick loop: heartbeat connected")
    else
        log("tick loop: heartbeat failed (%s) - using wait loop", tostring(tc))
        tickThread = nil
    end
    while S.running and not S.stopReq do
        S.inTick = true
        S.inTickAbort = false
        S.inTickSoft = false
        S.tickSig = sigNow()
        local okc, ch = pcall(function()
            local lp = Players.LocalPlayer
            return lp and lp.Character
        end)
        S.tickChar = (okc and ch) or nil
        S.tickHrp, S.tickHum = nil, nil
        if S.tickChar then
            pcall(function()
                S.tickHrp = S.tickChar:FindFirstChild("HumanoidRootPart")
                S.tickHum = S.tickChar:FindFirstChildOfClass("Humanoid")
            end)
        end
        sliceAt = os.clock()
        local ok, err = pcall(tick)
        S.inTick = false
        S.tickSig = nil
        S.tickChar, S.tickHrp, S.tickHum = nil, nil, nil
        if not ok then
            if S.inTickAbort then
                -- The server/DataModel changed mid-tick: the old addresses are dead. Drop them
                -- without a single memory read or write and wait for the new world to load.
                forgetWorld()
                S.world, S.job, S.place = 0, nil, nil
                S.picksPending = true
                S.uiDirty = true
                setStatus(false, "Loading game...")
            elseif S.inTickSoft then
                S.quietKey, S.quietAt = nil, nil
                setStatus(true, "waiting for your character to settle...")
            else
                log("error: %s", tostring(err))
                setStatus(false, "error - rescanning")
                S.root = nil
                S.offsetsOk = false
            end
        end
        S.inTickAbort = false
        S.inTickSoft = false
        if S.stopReq then break end
        tickYield(0.1)
    end
    tickThread = nil
    tickResume.active = false
    if tickConn then pcall(function() tickConn:Disconnect() end) end
    if S.tickConn == tickConn then S.tickConn = nil end
    finalize()
end)

task.spawn(function()
    local ok, err = pcall(buildUI)
    if not ok then
        log("ui build failed: %s", tostring(err))
        return
    end
    pcall(function() _G.UI.RemoveTab("Rivals Skins") end)
    uiLoop()
end)
-- ===== Survive server changes =====
-- Matcha restarts the LuaVM when the game sends the player to another server, so running
-- scripts die there unless they queued a loader for the next server. The queued chunk
-- downloads the same file again; picks/settings come from disk and an old instance (if it
-- somehow survived) stops itself at the top of the script.
pcall(function()
    if type(queue_on_teleport) ~= "function" then return end
    queue_on_teleport([[
-- Reload only inside RIVALS. Joining any other experience must not run the script.
-- Runs once per LuaVM: if several copies of this loader were queued, only the first
-- one proceeds, so a teleport never starts two copies of the script.
local function rivalsMain()
    if _G.__RIVALS_AUTORELOADED then return end
    local gid = game.GameId or 0
    local pid = game.PlaceId or 0
    local rivals = gid == 6035872082 or pid == 17625359962
    local unknown = gid == 0 and pid == 0
    if not (rivals or unknown) then return end
    _G.__RIVALS_AUTORELOADED = true
    -- Stay off the teleport handler thread and let the new server's DataModel settle.
    task.spawn(function()
        -- Wait for the new server, then keep polling while the 1v1 arena is loading so a slow
        -- load still runs the script (max 90 s). Joining a non-Rivals game aborts at once.
        local waited = 0
        while waited < 90 do
            task.wait(1)
            waited += 1
            local g2 = game.GameId or 0
            local p2 = game.PlaceId or 0
            local rivals2 = g2 == 6035872082 or p2 == 17625359962
            local unknown2 = g2 == 0 and p2 == 0
            if not (rivals2 or unknown2) then return end
            -- Start as soon as the new server reports loaded (one 1 s tick minimum); the
            -- script itself has its own writeHold before touching memory, so waiting longer
            -- here only delayed the first apply.
            if waited >= 1 then
                local okLoad, loaded2 = pcall(function() return game:IsLoaded() end)
                if (not okLoad) or loaded2 ~= false then break end
            end
        end
        local g2 = game.GameId or 0
        local p2 = game.PlaceId or 0
        local rivals2 = g2 == 6035872082 or p2 == 17625359962
        local unknown2 = g2 == 0 and p2 == 0
        if not (rivals2 or unknown2) then return end
        local ok, src = pcall(httpget, "https://raw.githubusercontent.com/qrrlindao/rivals-skin-changer/refs/heads/main/rivals_skin_changer_opensrc.lua")
        if ok and type(src) == "string" and #src > 1000 then
            local f = loadstring(src)
            if f then pcall(f) end
        end
    end)
end
rivalsMain()
]])
end)