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
    -- the teleport. The queued teleport loader already holds the chunk 2.5 s after the world
    -- changes and the boot gate below adds its own hold + live-character check before this
    -- countdown even starts, so 3.5 s of a stable asset/viewmodels root plus the per-write
    -- world guards keeps the same protection without the long stall.
    writeHold = 3.5,
    -- Seconds the freshly loaded instance stays parked before its first client/memory read.
    -- The queued teleport reload fires ~2.5 s after the join while Roblox is still loading
    -- the server, and the first tick walked the asset tree that early (18:43:10 freeze: last
    -- log was "module-loaded field not found", tick wedged inside Core.scan). The boot gate
    -- also waits for a live character AND an unchanged world fingerprint before the scan, so
    -- a short hold is enough: a world that moves during it re-arms the hold on the new one.
    bootHold = 1.5,
    -- Off by default after the 2026-12-27 freeze: swapping hash-node values inside the game's
    -- live Lua definition tables (Defs.pair) leaves the client Lua thread spinning inside
    -- CorePackages (LuauForgeChunks, "run for over 20 seconds" then hang-timeout kill), and
    -- when it survives a round it gives mismatched sets (skin texture with the old sound).
    -- With this off the script never writes to Lua GC tables; the picked model, effect
    -- folders and code modules still redirect. Same for code module name swaps.
    defSwap = false,
    -- 2026-12-27 (final): ON. The teleport freezes hit with this on (17:47) and off (18:03,
    -- 18:18), so they are not caused by module swaps — the LuaVM/hybrid bridge is what dies
    -- during the server change. Sibling subclass code modules still trade names under
    -- redirectCode's guards; family modules stay visuals-only. Models, effects and defFields
    -- carry animations/sounds/icons regardless.
    codeSwap = true,
    -- 2026-12-27: pick-screen / loadout icons. The in-match weapon picker and loadout slots
    -- draw each weapon from ItemLibrary.ViewModels[equipped].Image (GetViewModelImage).
    -- Point those two string slots of the base weapon definition at the picked skin's
    -- images so the selection screen shows the skin again. Only Image/ImageHighResolution
    -- string values are swapped; Animations/RootPartOffset and the skin's own table stay
    -- untouched (the whole-definition defSwap is what froze the client).
    imgSwap = true,
    -- 2026-12-27: definition field redirect — the technique the working Matcha changer uses.
    -- Copies Animations, RootPartOffset, Image and ImageHighResolution from the picked
    -- skin's ItemLibrary.ViewModels entry into the base weapon's entry, one way, field by
    -- field; the definition table itself is never swapped. ClientViewModel.new reads
    -- Info.RootPartOffset, ViewModelAnimator.new reads Info.Animations and resolves names
    -- through AnimationLibrary (AnimationID + SoundCallback + EffectCallback), so every
    -- viewmodel the game builds after this loads the skin's tracks, sounds, offsets and
    -- icon natively — instant on weapon switch, no live-viewmodel race.
    defFields = true,
    -- 2026-12-27: per-instance animation/sound redirect (legacy fallback when defFields is
    -- false). Repoints the live local-player ClientViewModel + ViewModelAnimator at the skin's
    -- own ItemLibrary definition. Kept for rollback only.
    animSwap = true,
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
    lastSwap = {},
    partialRestore = {},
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
    animInfo = {},
    log = {},
}

local Core = {}
local Cos = {}
S.cos = {
    desired = { charm = {}, finisher = {} },
    applied = { charm = {}, finisher = {} },
    lists = { charm = {}, finisher = {} },
    equipped = { charm = {}, finisher = {} },
    cache = {},
    retry = {},
}
local Defs = {}
local VmAnim = {}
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
            badge = false, -- verified badge spoof, local only (saved)
            sent = nil, -- option the server currently has from us; nil = not spoofed
            lastSend = nil, -- os.clock() of the last attempt
            lastErr = nil, -- last send error, so a retry loop does not notify every time
            edit = nil, -- stat key being edited on the overlay
            buffer = "", -- digits typed so far while editing
        }

        local Failed, Held = {}, {}
        local StatRecs = {} -- id -> { key, orig, new, set, world }
        local BadgeRec = { world = 0, addr = 0, orig = nil } -- verified badge slot: last write + original byte
        local BADGE_OFFSET = 0x405 -- Player::HasVerifiedBadge (bool byte)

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
                "badge=" .. tostring(S.badge),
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
                elseif k == "badge" then
                    S.badge = (v == "true")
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

        -- Verified badge (local only): Player::HasVerifiedBadge bool at player struct + 0x405.
        -- Writes a byte (Matcha memory_write has no bool type); the original byte is kept
        -- and restored when the toggle goes off or the script stops.
        local function badgePlayerAddr()
            local lp = Players.LocalPlayer
            if not lp then return 0 end
            local a = lp.Address
            if type(a) ~= "number" or a <= 0x10000 then return 0 end
            return a
        end

        local function applyBadge()
            if not S.badge then return end
            local dm = worldNow()
            if dm == 0 then return end
            local a = badgePlayerAddr()
            if a == 0 then return end
            if BadgeRec.addr ~= a or BadgeRec.world ~= dm then
                local okr, orig = pcall(memory_read, "byte", a + BADGE_OFFSET)
                BadgeRec = { world = dm, addr = a, orig = (okr and tonumber(orig)) or 0 }
            end
            local okw, e = pcall(memory_write, "byte", a + BADGE_OFFSET, 1)
            if okw then
                Held.badge = true
                Failed.badge = nil
            else
                Failed.badge = true
                S.status = "badge: " .. tostring(e)
            end
        end

        local function restoreBadge()
            if BadgeRec.addr ~= 0 and BadgeRec.world == worldNow() then
                pcall(memory_write, "byte", BadgeRec.addr + BADGE_OFFSET, BadgeRec.orig or 0)
            end
            BadgeRec = { world = 0, addr = 0, orig = nil }
            Held.badge, Failed.badge = nil, nil
        end

        local function setBadge(on)
            S.badge = on == true
            if S.badge then
                applyBadge()
                say("verified badge on (local only)")
            else
                restoreBadge()
                say("verified badge off")
            end
            save()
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
            restoreBadge()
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
                        BadgeRec = { world = 0, addr = 0, orig = nil }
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
                        if S.badge then applyBadge() end
                    end
                end)
                if not ok then S.status = tostring(err) end
                task.wait(0.1)
            end
        end)

        return {
            state = S, config = CFG, stop = stop, setEnabled = setEnabled, setInput = setInput, setStat = setStat,
            setBadge = setBadge,
            commitEdit = commitEdit, cancelEdit = cancelEdit, keyInput = keyInput, clickRow = clickRow,
            isFailed = function(key) return Failed[key] == true end,
            isHeld = function(key) return Held[key] == true end,
        }
        end

        local SP = buildSP()
        _G.RivalsSpoof = {
            owner = LOAD_TOKEN,
            state = SP.state, config = SP.config, stop = SP.stop, setEnabled = SP.setEnabled,
            setInput = SP.setInput, setStat = SP.setStat, setBadge = SP.setBadge,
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

-- While Roblox switches servers the old DataModel address goes away; the tick sees
-- game.Address change (or read nil) and drops the dead world. Never call game:IsLoaded():
-- that method crosses Matcha's bridge into the client and was being hit dozens of times per
-- tick (every memory write went through checkWorld). A bridge call landing while the client
-- is mid-transition is what wedged the client.
local function gameLoading()
    local dm = game.Address or 0
    return dm == 0
end

-- Fingerprint of the live session (DataModel, job, place, workspace, replicated storage,
-- local player). A tick captures it once; if it changes during a yield the tick aborts
-- instead of touching addresses that belonged to the old server. The service wrappers are
-- cached per DataModel so the hot path does not call GetService over and over.
local sigSvcDm, sigSvcWs, sigSvcRs = 0, 0, 0
local function sigServices(dm)
    if dm ~= sigSvcDm then
        sigSvcDm = dm
        local ok, w, r = pcall(function()
            return game:GetService("Workspace"), game:GetService("ReplicatedStorage")
        end)
        sigSvcWs = ok and w and w.Address or 0
        sigSvcRs = ok and r and r.Address or 0
    end
    return sigSvcWs, sigSvcRs
end

local function worldSig()
    local ok, s = pcall(function()
        local dm = game.Address or 0
        local ws, rs = sigServices(dm)
        local lp = Players.LocalPlayer
        return string.format("%x|%s|%s|%x|%x|%x",
            dm,
            tostring(game.JobId or "?"),
            tostring(game.PlaceId or "?"),
            ws, rs,
            lp and lp.Address or 0)
    end)
    if ok and type(s) == "string" then return s end
    return nil
end

local function sigNow()
    local ok, s = pcall(worldSig)
    if ok and type(s) == "string" and s ~= "" then return s end
    return nil
end

-- Matcha hands out a fresh wrapper every time an instance is read, so comparing two
-- wrappers with == is unreliable (it reported the character as "changed" on every tick and
-- aborted the whole skin loop). Compare the underlying Address when both sides have one.
local function sameInst(a, b)
    if a == nil or b == nil then return a == b end
    if a == b then return true end
    local oka, aa = pcall(function() return a.Address end)
    local okb, ba = pcall(function() return b.Address end)
    if oka and okb and type(aa) == "number" and type(ba) == "number" then return aa == ba end
    return false
end

local function characterChanged()
    local ch = S.tickChar
    if not ch then return false end
    local lp = Players.LocalPlayer
    local now = lp and lp.Character
    if not sameInst(now, ch) then return true end
    if not ch.Parent then return true end
    local hrp, hum = S.tickHrp, S.tickHum
    if not hrp or not hum then return false end
    if not sameInst(hrp.Parent, ch) or not sameInst(hum.Parent, ch) then return true end
    if (hum.Health or 0) <= 0 then return true end
    return false
end

checkWorld = function(deep)
    if not (S.inTick and S.tickSig ~= nil) then return end
    -- Shallow check (every memory write): one DataModel read. The full fingerprint only
    -- runs after a yield (breathe/pause), where the world could actually have moved on.
    local dm = game.Address or 0
    if dm == 0 or (S.world ~= nil and S.world ~= 0 and dm ~= S.world) then
        S.inTickAbort = true
        error("world changed during tick", 0)
    end
    if deep then
        local sig = sigNow()
        if sig == nil or sig ~= S.tickSig then
            S.inTickAbort = true
            error("world changed during tick", 0)
        end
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

-- Yield inside tick. This used to park the tick thread with coroutine.yield and resume it
-- from a RunService.Heartbeat callback, because a stuck task.wait had been seen once. That
-- hand-rolled suspend/resume kept a coroutine parked across a server change and wedged the
-- Lua VM on teleport (manual restart then took Matcha down with it). The tick loop is now an
-- ordinary task.spawn thread sleeping on task.wait like the rest of the script; on teleport
-- Matcha tears the VM down normally. tickThread/tickResume stay as dead locals because the
-- UI stop() closure still clears them.
local tickThread = nil
local tickResume = { active = false, at = 0 }
local function tickYield(seconds)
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
-- The probe is deferred until tick()'s boot gate opens so a freshly loaded chunk performs
-- zero memory traffic while the client may still be switching servers.
local FAST32 = false
local function probeFast32()
    if S.fast32Probed then return FAST32 end
    S.fast32Probed = true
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
    return FAST32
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

-- Content-aware swap verification. The child-vector holder (va / vb) only says where the
-- child list lives, not what it holds: the engine rebuilds child containers while a session
-- runs, so pointer-only checks used to "heal" a live swap by swapping it back to default
-- geometry and recording that as applied. The kid addresses recorded at apply time are the
-- proof of content: a template holds the skin's kids (ak) and the skin model holds the
-- template's original kids (bk) only while the swap is really in place.
local function listHasAll(list, want)
    if not list or not want then return false end
    if #want > #list then return false end
    for i = 1, #want do
        local v = want[i]
        local hit = false
        for j = 1, #list do
            if list[j] == v then hit = true break end
        end
        if not hit then return false end
    end
    return true
end

local function listHasAny(list, want)
    if not list or not want then return false end
    for i = 1, #want do
        local v = want[i]
        for j = 1, #list do
            if list[j] == v then return true end
        end
    end
    return false
end

-- "swapped": template holds the skin's kids and the skin model holds the template's kids.
-- "partial": one side still holds the other side's recorded kids, the other changed.
-- "home":    content is back where it started (never applied, or reverted outside the script).
-- "unknown": none of the recorded kids sit on either model any more.
local function contentState(a, b, ak, bk)
    if not okp(a) or not okp(b) or a == b or not ak or not bk or #ak == 0 or #bk == 0 then return "unknown" end
    local ka, kb = kids(a), kids(b)
    if not ka or not kb then return "unknown" end
    local aSkin = listHasAll(ka, ak)
    local bTemp = listHasAll(kb, bk)
    if aSkin and bTemp then return "swapped" end
    if aSkin or bTemp then return "partial" end
    if listHasAll(ka, bk) or listHasAll(kb, ak) then return "home" end
    return "unknown"
end

-- Undo one content swap. Returns true when the two models exchanged back, plus the state
-- found. "home" needs no write; only a side still carrying the other side's kids is swapped.
local function undoSwapContent(a, b, ak, bk)
    local st = contentState(a, b, ak, bk)
    if st == "swapped" or st == "partial" then
        if swapContents(a, b) then return true, st end
        return false, "refused"
    end
    return false, st
end

-- Shallow shape fingerprint (names, nesting, child order) kept with each applied pair so a
-- rebuilt model holding default-looking geometry can be told apart from the real skin.
local function contentSig(list, depth)
    if not list then return "" end
    depth = depth or 0
    local parts = {}
    for i = 1, #list do
        local p = list[i]
        local n = nameOf(p)
        local sub = depth < 2 and kids(p) or nil
        if sub and #sub > 0 then
            parts[#parts + 1] = n .. "[" .. contentSig(sub, depth + 1) .. "]"
        else
            parts[#parts + 1] = n
        end
    end
    local s = table.concat(parts, ",")
    if #s > 512 then s = string.sub(s, 1, 512) end
    return s
end

local function sameSet(x, y)
    return x ~= nil and y ~= nil and #x == #y and listHasAll(x, y)
end

local function swapNames(a, b)
    if not okp(a) or not okp(b) or a == b then return false end
    local na, nb = rp(a + O.name), rp(b + O.name)
    if not okp(na) or not okp(nb) then return false end
    wp(a + O.name, nb)
    wp(b + O.name, na)
    return true
end

-- Finisher templates are fixed game data. A name swap is only valid when the module sitting
-- under the "from" name actually carries the "to" finisher's template children. These
-- markers let apply/adopt verify orientation by content instead of trusting names or stale
-- pointers, so a reload can never land the same swap twice (which puts the originals back).
local FINISHER_MARKERS = {
    ["Rising Star"] = { "Model", { "SurfaceGui" } },
    ["Goofy Brawl"] = { "Props", { "Desk Lamp" } },
    ["Broom Ride"] = { "Model", { "Broomm" } },
    ["Bad Mood"] = { "Model", { "Cloud", "Thunder" } },
    ["Batsplosion"] = { "Particles", { "bats1" } },
    ["Bubble Ball"] = { "Model", { "Hitbox", "Extra" } },
    ["Roadrunner"] = { "Hole", {} },
    ["Low Gravity"] = { "Guide", {} },
    ["Frozen"] = { "Particles", { "shard1" } },
    ["Poof"] = { "Particles", { "MainHeart1" } },
    ["Lost Soul"] = { "Particles", { "ghost1" } },
    ["Freeze"] = { "Particles", { "shard1" } },
}

local function finisherIs(mod, name)
    local m = FINISHER_MARKERS[name]
    if not m or not mod then return false end
    local ok, hit = pcall(function()
        local ch = mod:FindFirstChild(m[1])
        if not ch then return false end
        if #m[2] == 0 then return true end
        local want = {}
        for i = 1, #m[2] do want[m[2][i]] = true end
        local left = #m[2]
        local desc = ch:GetDescendants()
        for i = 1, #desc do
            local n = desc[i].Name
            if want[n] then
                want[n] = nil
                left = left - 1
                if left == 0 then return true end
            end
        end
        return false
    end)
    return ok and hit == true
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
        -- Definition field redirects persist their originals in _G.RivalsDefFields with
        -- liveness checks; raw journal W lines would write them back unvalidated.
        if ov.kind ~= "def" then
            for i = 1, #ov.writes do
                local w = ov.writes[i]
                lines[#lines + 1] = string.format("W %x %x %x", w.slot, w.orig, w.value)
            end
        end
    end
    for _, ap in pairs(S.applied) do
        if ap.a ~= 0 and ap.ak and ap.bk and #ap.ak > 0 and #ap.bk > 0 then
            local parts = { "S", string.format("%x", ap.a), string.format("%x", ap.b), string.format("%x", #ap.ak) }
            for i = 1, #ap.ak do parts[#parts + 1] = string.format("%x", ap.ak[i]) end
            parts[#parts + 1] = string.format("%x", #ap.bk)
            for i = 1, #ap.bk do parts[#parts + 1] = string.format("%x", ap.bk[i]) end
            lines[#lines + 1] = table.concat(parts, " ")
        elseif ap.a ~= 0 then
            lines[#lines + 1] = string.format("C %x %x %x %x", ap.a, ap.b, ap.va, ap.vb)
        end
        for i = 1, #ap.names do
            local n = ap.names[i]
            lines[#lines + 1] = string.format("N %x %x %x %x", n.a, n.b, n.pa, n.pb)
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
        elseif kind == "S" and #p >= 6 then
            local a, b, na = p[1], p[2], p[3]
            local nb = p[4 + na]
            if okp(a) and okp(b) and na > 0 and nb and nb > 0 and #p == 4 + na + nb then
                local ak, bk = {}, {}
                for j = 1, na do ak[j] = p[3 + j] end
                for j = 1, nb do bk[j] = p[4 + na + j] end
                local did, how = undoSwapContent(a, b, ak, bk)
                if did then
                    undone += 1
                elseif how == "refused" then
                    log("earlier session swap could not be put back (%x / %x)", a, b)
                end
            end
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

-- Skin -> weapon map learned from the game's shop registry. Kept on disk so the UI shows
-- every skin sorted under its weapon on the first frame after a join instead of waiting
-- for the getgc harvest to run again.
local function saveLearned()
    local names = {}
    for n, w in pairs(S.learned) do
        if type(n) == "string" and type(w) == "string" and w ~= "" and w ~= "?"
            and not string.find(n, "[\t\r\n]") and not string.find(w, "[\t\r\n]") then
            names[#names + 1] = n
        end
    end
    table.sort(names)
    local lines = {}
    for i = 1, #names do lines[#lines + 1] = names[i] .. "\t" .. S.learned[names[i]] end
    pcall(writefile, CFG.dir .. "/learned.txt", table.concat(lines, "\n"))
end

local function loadLearned()
    if not isfile(CFG.dir .. "/learned.txt") then return 0 end
    local ok, text = pcall(readfile, CFG.dir .. "/learned.txt")
    if not ok or type(text) ~= "string" then return 0 end
    local n = 0
    for line in string.gmatch(text, "[^\r\n]+") do
        local c = string.find(line, "\t", 1, true)
        if c and c > 1 and c < #line then
            local name, w = string.sub(line, 1, c - 1), string.sub(line, c + 1)
            if S.learned[name] == nil then
                S.learned[name] = w
                n += 1
            end
        end
    end
    return n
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

-- Cosmetic swaps live in files the game never rebuilds, so unlike skin swaps they are not
-- undone at startup: the record is adopted as-is when the world is the same one it was written
-- in. That way a VM reload never lands the same name swap twice (which would cancel it out).
local function cosStatePath()
    return CFG.dir .. "/cosstate.txt"
end

local function writeCosState()
    local lines = {}
    for _, rec in pairs(S.cos.applied.finisher) do
        if rec.from and rec.to and rec.ma and rec.mb and rec.na and rec.nb then
            lines[#lines + 1] = string.format("F\t%s\t%s\t%x\t%x\t%x\t%x\t%x\t%x",
                rec.from, rec.to, rec.ma, rec.mb, rec.na, rec.nb, rec.qa or 0, rec.qb or 0)
        end
    end
    for _, rec in pairs(S.cos.applied.charm) do
        if rec.from and rec.to and rec.a and rec.b and rec.ka and rec.kb then
            lines[#lines + 1] = string.format("C\t%s\t%s\t%x\t%x\t%x\t%x\t%x\t%x\t%x\t%x\t%x\t%x\t%x\t%x",
                rec.from, rec.to, rec.a, rec.b, rec.ka, rec.kb, rec.ea or 0, rec.eb or 0,
                rec.ma or 0, rec.mb or 0, rec.na or 0, rec.nb or 0, rec.qma or 0, rec.qmb or 0)
        end
    end
    local p = cosStatePath()
    if #lines == 0 then
        if isfile(p) then pcall(delfile, p) end
        return
    end
    local dm = game.Address or 0
    if not okp(dm) or dm == 0 or (S.world ~= 0 and dm ~= S.world) then return end
    local head = string.format("%s\nA %x\n", tostring(game.JobId), dm)
    pcall(writefile, p, head .. table.concat(lines, "\n") .. "\n")
end

local function loadCosState()
    S.cos.applied = { charm = {}, finisher = {} }
    local p = cosStatePath()
    if not isfile(p) then return end
    local ok, text = pcall(readfile, p)
    if not ok or type(text) ~= "string" then pcall(delfile, p) return end
    local lines = {}
    for line in string.gmatch(text, "[^\r\n]+") do lines[#lines + 1] = line end
    local dm = game.Address or 0
    if #lines < 2 or lines[1] ~= tostring(game.JobId)
        or tonumber(string.match(lines[2], "^A%s+(%x+)") or "", 16) ~= dm or dm == 0 then
        pcall(delfile, p)
        return
    end
    local adopted = 0
    for i = 3, #lines do
        local kind = string.sub(lines[i], 1, 1)
        local f = {}
        for part in string.gmatch(string.sub(lines[i], 3), "[^\t]+") do f[#f + 1] = part end
        if kind == "F" and #f == 8 then
            local from, to = f[1], f[2]
            local ma, mb = tonumber(f[3], 16) or 0, tonumber(f[4], 16) or 0
            local na, nb = tonumber(f[5], 16) or 0, tonumber(f[6], 16) or 0
            local qa, qb = tonumber(f[7], 16) or 0, tonumber(f[8], 16) or 0
            local live = false
            if FINISHER_MARKERS[from] and FINISHER_MARKERS[to] and from ~= to then
                -- Re-derive both slots from the live folder and repair by identity. Leaves the
                -- target module bearing the from-name and the original module bearing the
                -- to-name, exactly once, no matter what a stale record or prior reload did.
                local okF, folder = pcall(function()
                    return game:GetService("ReplicatedStorage").Modules.Finishers
                end)
                local a = okF and folder and folder:FindFirstChild(from) or nil
                local b = okF and folder and folder:FindFirstChild(to) or nil
                local aa = a and a.Address or 0
                local bb = b and b.Address or 0
                if aa ~= 0 and bb ~= 0 and aa ~= bb then
                    if finisherIs(a, to) and finisherIs(b, from) then
                        ma, mb = bb, aa
                        na, nb = rp(aa + O.name), rp(bb + O.name)
                        qa, qb = parentOf(ma), parentOf(mb)
                        live = true
                    elseif finisherIs(a, from) and finisherIs(b, to) then
                        if swapNames(aa, bb) then
                            ma, mb = aa, bb
                            na, nb = rp(bb + O.name), rp(aa + O.name)
                            qa, qb = parentOf(ma), parentOf(mb)
                            live = true
                        end
                    end
                end
            elseif okp(ma) and okp(mb) and okp(na) and okp(nb) and parentOf(ma) == qa and parentOf(mb) == qb then
                local pa, pb = rp(ma + O.name), rp(mb + O.name)
                if pa == nb and pb == na then
                    live = true
                elseif pa == na and pb == nb then
                    live = swapNames(ma, mb)
                end
            end
            if live and from ~= to then
                S.cos.applied.finisher[from] = { from = from, to = to, ma = ma, mb = mb, na = na, nb = nb, qa = qa, qb = qb }
                adopted += 1
            end
        elseif kind == "C" and #f == 14 then
            local from, to = f[1], f[2]
            local a, b = tonumber(f[3], 16) or 0, tonumber(f[4], 16) or 0
            local ka, kb = tonumber(f[5], 16) or 0, tonumber(f[6], 16) or 0
            local ea, eb = tonumber(f[7], 16) or 0, tonumber(f[8], 16) or 0
            local ma, mb = tonumber(f[9], 16) or 0, tonumber(f[10], 16) or 0
            local na, nb = tonumber(f[11], 16) or 0, tonumber(f[12], 16) or 0
            local live = false
            if okp(a) and okp(b) and okp(ka) and okp(kb) and okp(ea) and okp(eb)
                and parentOf(a) ~= b and parentOf(a) ~= 0 and parentOf(b) ~= 0 then
                local ca, cb = rp(a + O.children), rp(b + O.children)
                if ca == kb and cb == ka then
                    live = true
                elseif ca == ka and cb == kb then
                    live = swapKids(a, b) ~= nil
                end
            end
            if live then
                local rec = { from = from, to = to, a = a, b = b, ka = ka, kb = kb, ea = ea, eb = eb, qa = parentOf(a), qb = parentOf(b) }
                if ma ~= 0 and mb ~= 0 and na ~= 0 and nb ~= 0 and okp(ma) and okp(mb) and okp(na) and okp(nb) then
                    local pa, pb = rp(ma + O.name), rp(mb + O.name)
                    if pa == nb and pb == na then
                        rec.ma, rec.mb, rec.na, rec.nb = ma, mb, na, nb
                        rec.qma, rec.qmb = parentOf(ma), parentOf(mb)
                    elseif pa == na and pb == nb and swapNames(ma, mb) then
                        rec.ma, rec.mb, rec.na, rec.nb = ma, mb, na, nb
                        rec.qma, rec.qmb = parentOf(ma), parentOf(mb)
                    end
                end
                if from ~= to then
                    S.cos.applied.charm[from] = rec
                    adopted += 1
                end
            end
        end
    end
    if adopted > 0 then log("kept %d cosmetic swap(s) from before the reload", adopted) end
    -- Drop records whose objects are gone and persist the repaired orientation.
    writeCosState()
end

-- Catalog cache: written after every live scan so a freshly loaded chunk can show the full
-- weapon/skin list on the very first frame, before the boot gate lets the first Core.scan
-- touch memory. The live scan replaces it as soon as it runs (same data -> no-op).
local function catalogPath()
    return CFG.dir .. "/catalog.txt"
end

local function saveCatalog(weapons, skins)
    local lines = {}
    for i = 1, #weapons do lines[#lines + 1] = "W\t" .. weapons[i] end
    for i = 1, #skins do
        local s = skins[i]
        lines[#lines + 1] = "S\t" .. s.name .. "\t" .. s.folder .. "\t" .. s.weapon
    end
    pcall(writefile, catalogPath(), table.concat(lines, "\n"))
end

function Core.loadCatalogCache()
    if #S.skins > 0 then return false end
    local p = catalogPath()
    if not isfile(p) then return false end
    local ok, text = pcall(readfile, p)
    if not ok or type(text) ~= "string" then return false end
    local weapons, skins = {}, {}
    for line in string.gmatch(text, "[^\r\n]+") do
        local kind = string.sub(line, 1, 1)
        if kind == "W" and string.sub(line, 2, 2) == "\t" then
            local w = string.sub(line, 3)
            if w ~= "" then weapons[#weapons + 1] = w end
        elseif kind == "S" and string.sub(line, 2, 2) == "\t" then
            local name, folder, weapon = string.match(string.sub(line, 3), "^([^\t]*)\t([^\t]*)\t([^\t]*)$")
            if name and name ~= "" then
                skins[#skins + 1] = { name = name, folder = folder or "", weapon = weapon or "" }
            end
        end
    end
    if #weapons == 0 or #skins == 0 then return false end
    local index, byWeapon = {}, {}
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
    S.uiDirty = true
    log("catalog cache: %d weapons, %d skins", #weapons, #skins)
    return true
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
            if skins[i].name ~= S.skins[i].name or skins[i].folder ~= S.skins[i].folder or skins[i].weapon ~= S.skins[i].weapon then changed = true break end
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
    saveCatalog(weapons, skins)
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
            -- Slice the walk so a long index never holds the Lua thread (and the UI) for 0.7 s.
            if visits % 256 == 0 then breathe() end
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
    if not CFG.codeSwap then return false, false, true end
    -- Weapons without a "Base<weapon>" module keep their base class in the folder named
    -- exactly like the weapon, with skin subclasses as children (Sniper, Wildcat, Knife...).
    -- Renaming that folder breaks the game's own class lookup and every subclass's
    -- WaitForChild(weapon); renaming the folder away for the default slot leaves its
    -- EffectCallbacks calling methods the base class lacks (Event Horizon reload, Shadow
    -- Wildcat poof). Only two sibling subclass modules may trade names; any pair that
    -- involves the folder itself stays visuals-only.
    if nameOf(folder) == weapon and findChild(folder, weapon) == 0 then
        return false, false, true
    end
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
    if ap and ap.skin == skin and ap.a ~= 0 and ap.b ~= 0 and ap.ak and ap.bk
        and contentState(ap.a, ap.b, ap.ak, ap.bk) == "swapped" then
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
    if ov.kind == "def" then
        if not worldGone() and ov.from then
            local n = Defs.fieldUndo(ov.from)
            if n > 0 then log("definition fields %s -> default (%d restored)", tostring(ov.from), n) end
        end
    elseif ov.kind == "anim" then
        if not worldGone() then VmAnim.undo(ov) end
    elseif not worldGone() and stillValid(S.root) then
        Defs.restore(ov.writes)
    end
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
    if ap.a ~= 0 and ap.b ~= 0 and ap.ak and ap.bk then
        local st = contentState(ap.a, ap.b, ap.ak, ap.bk)
        if st == "partial" or st == "unknown" then
            log("%s: %s swap content changed outside the script (%s)", weapon, tostring(ap.skin), st)
            S.partialRestore[weapon] = true
        end
        local did, how = undoSwapContent(ap.a, ap.b, ap.ak, ap.bk)
        if how == "refused" then
            log("%s: swap content could not be put back, dropping the record", weapon)
        end
    elseif ap.a ~= 0 and rp(ap.a + O.children) == ap.vb and rp(ap.b + O.children) == ap.va then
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
        S.lastSwap = {}
        S.partialRestore = {}
        S.retry = {}
        S.defRetry = {}
        S.defFails = {}
        S.animInfo = {}
        S.animScan = nil
        S.animProbeAt = nil
        S.animRefreshAt = nil
        S.animLogAt = nil
        S.fpSig = nil
        S.fpHeld = nil
        S.heldWeapon = nil
        S.heldNotice = nil
        S.animNeedScan = nil
        S.cos.applied = { charm = {}, finisher = {} }
        S.cos.retry = {}
        S.cos.cache = {}
        if isfile(journalPath()) then pcall(delfile, journalPath()) end
        if isfile(cosStatePath()) then pcall(delfile, cosStatePath()) end
        log("world changed: old swaps dropped (cannot be undone here)")
        return
    end
    local names = {}
    for w in pairs(S.applied) do names[#names + 1] = w end
    for w in pairs(S.over) do names[#names + 1] = w end
    for i = 1, #names do
        -- Leave the weapon in hand alone until it is holstered (unless we are shutting down).
        if S.stopReq or S.heldWeapon ~= names[i] then Core.restore(names[i]) end
    end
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
    if cur and cur.skin == skinName and cur.base == base then
        if cur.a == 0 or (cur.ak and cur.bk and contentState(cur.a, cur.b, cur.ak, cur.bk) == "swapped") then return true end
    end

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
    local okCode, wait, skipCode = redirectCode(folder, weapon, key, skinName, rec.names, rec.missed)
    rec.codeWait = wait
    if okCode then
        rec.code = true
        log("%s code runs as %s", skinName, key)
    elseif skipCode then
        log("%s: %s base class stays loaded, swap is visuals-only", weapon, skinName)
    end
    if not skipCode and (codeModule ~= 0 or keyModule) and not rec.code and not (defaultFolder and rec.codeWait) then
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
    local ka0, kb0 = kids(wep), kids(skin)
    rec.qa = parentOf(wep)
    rec.qb = parentOf(skin)
    if not ka0 or not kb0 or #ka0 == 0 or #kb0 == 0 then
        undoNames(rec.names)
        setStatus(false, "%s: the models have no parts to swap yet", skinName)
        return false
    end
    if not swapContents(wep, skin) then
        undoNames(rec.names)
        setStatus(false, "%s: the client refused the swap", skinName)
        return false
    end
    local ak, bk = kids(wep), kids(skin)
    if not ak or not bk or not listHasAll(ak, kb0) or not listHasAll(bk, ka0) then
        -- The vectors did not end up holding each other's kids: put them back, record nothing.
        swapContents(wep, skin)
        undoNames(rec.names)
        log("%s -> %s: swap verification failed", weapon, skinName)
        setStatus(false, "%s: the swap did not stick, try again", skinName)
        return false
    end
    -- Old self-heal trap: if the skin model is holding the template's previous kids,
    -- swapping would put default geometry back on the template and record it as applied.
    local last = S.lastSwap[weapon]
    local bad = nil
    if last and last.a == wep and last.b == skin then
        if last.bk and sameSet(ak, last.bk) then
            bad = "the template got its old content back"
        elseif S.partialRestore[weapon] and last.tsig and last.ssig and last.tsig ~= last.ssig then
            local sigAk = contentSig(ak)
            if sigAk == last.tsig and sigAk ~= last.ssig then
                bad = "the rebuilt model holds template geometry, not skin geometry"
            end
        end
    end
    if bad then
        swapContents(wep, skin)
        undoNames(rec.names)
        S.unsafe[weapon] = true
        log("%s -> %s: swap refused, %s", weapon, skinName, bad)
        setStatus(false, "%s was not applied on %s (%s) - rejoin or pick again", skinName, weapon, bad)
        return false
    end
    rec.a = wep
    rec.b = skin
    rec.va = va
    rec.vb = vb
    rec.ak = ak
    rec.bk = bk
    rec.tsig = contentSig(bk)
    rec.ssig = contentSig(ak)
    S.applied[weapon] = rec
    S.lastSwap[weapon] = { a = wep, b = skin, ak = ak, bk = bk, tsig = rec.tsig, ssig = rec.ssig }
    S.partialRestore[weapon] = nil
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
        if ap.a ~= 0 then
            if ap.a ~= 0 and ap.b ~= 0 and ap.ak and ap.bk then
                if contentState(ap.a, ap.b, ap.ak, ap.bk) ~= "swapped" then what = "model" end
            elseif rp(ap.a + O.children) ~= ap.vb or rp(ap.b + O.children) ~= ap.va then
                what = "model"
            end
        end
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
    if not CFG.codeSwap then return false end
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
    local prev = S.over[weapon]
    local gen = (S.applied[weapon] and S.applied[weapon].a) or 0
    if prev and prev.from ~= from then
        -- Loadout moved to another base (owned skin equipped/de-equipped): undo the old
        -- base's definition fields before writing the new one.
        Core.restoreOverride(weapon)
        prev = nil
    end
    if from == skin then
        if prev then
            Core.restoreOverride(weapon)
        elseif CFG.defFields then
            -- This base may still carry field overrides from an earlier run of the script.
            Defs.fieldUndo(from)
        end
        S.over[weapon] = { kind = "def", skin = skin, from = from, writes = {}, gen = gen, noop = true, verifiedAt = os.clock() }
        return true, false
    end
    if CFG.defFields then
        if worldGone() then return false, true end
        if not S.defIndex then return false, true end
        local writes, why, soon = Defs.fieldApply(from, skin)
        if not writes then
            local t = os.clock()
            S.defLogAt = S.defLogAt or {}
            if t - (S.defLogAt[weapon] or -1000) >= 60 then
                S.defLogAt[weapon] = t
                log("definition fields %s -> %s: %s", from, skin, tostring(why))
            end
            return false, soon == true
        end
        S.over[weapon] = {
            kind = "def", skin = skin, from = from,
            writes = writes, gen = gen, verifiedAt = os.clock(),
        }
        log("definition fields %s -> %s (%d fields)", from, skin, #writes)
        writeJournal()
        setStatus(true, "%s is on %s with its animations, sounds and icon", skin, weapon)
        return true, false
    end
    if not CFG.animSwap then return false, false end
    if worldGone() then return false, true end
    -- Weapons the player is not carrying have no live ClientViewModel: skip quietly instead
    -- of flashing "loading ..." on the status line every retry.
    if not VmAnim.hasVm(weapon, from) then
        -- Not carried right now: retry quietly (log at most once a minute per weapon so a
        -- lobby with 15+ unequipped picks cannot bury the log or stall the other weapons).
        local t = os.clock()
        S.animLogAt = S.animLogAt or {}
        if t - (S.animLogAt[weapon] or -1000) >= 60 then
            S.animLogAt[weapon] = t
            log("animation redirect %s -> %s: no live viewmodel for %s yet", from, skin, weapon)
        end
        return false, true
    end
    setStatus(true, "loading %s animations and sounds...", skin)
    S.uiDirty = true
    pause(0.05)
    if S.stopReq then return false, false end
    if worldGone() then return false, true end
    local res, why, soon = VmAnim.apply(weapon, from, skin, prev)
    if not res then
        why = tostring(why)
        -- Picked weapons the player is not carrying have no live viewmodel yet: keep it to the
        -- log instead of leaving an error on the status line every retry.
        if string.find(why, "no live viewmodel", 1, true) then
            log("animation redirect %s -> %s: %s", from, skin, why)
        else
            setStatus(false, "%s: %s", skin, why)
            log("animation redirect %s -> %s failed: %s", from, skin, why)
        end
        return false, soon == true
    end
    S.over[weapon] = {
        kind = "anim", skin = skin, from = from,
        writes = res.writes, reloads = res.reloads, noop = res.noop == true,
        gen = gen,
        verifiedAt = os.clock(),
    }
    log("animation redirect %s -> %s (%d entries)", from, skin, #res.writes)
    writeJournal()
    setStatus(true, "%s is on %s with its animations and sounds", skin, weapon)
    return true, false
end

function Core.reconcile(force)
    -- Track only real mutations: a force pass caused by a weapon switch must not rewrite
    -- the journal or rebuild the model when every pick already sits where it belongs.
    local changed = false
    -- Legacy per-instance animation redirect only. With defFields on, animations/sounds ride
    -- the definition itself, so the periodic findgc viewmodel scan (~1.6 s stall every 15 s
    -- and on every weapon switch) is dead weight and stays off.
    if CFG.animSwap and not CFG.defFields and not S.stopReq and not worldGone() then
        local now0 = os.clock()
        -- Event-driven heap scan: observeHeld flags S.animNeedScan the moment the game
        -- parents a (different) viewmodel into workspace.ViewModels.FirstPerson (weapon
        -- switch, spawn, rebuild). The 15 s fallback only runs while something is held or
        -- already redirected, so an empty lobby never pays a 1.4 s findgc.
        local due = now0 - (S.animRefreshAt or -100) >= 15
        local held = S.fpHeld or next(S.over) ~= nil
        local switched = S.animNeedScan
        if switched or (due and held and S.animScan ~= nil) then
            S.animNeedScan = nil
            S.animRefreshAt = now0
            -- A viewmodel change means the player just switched/spawned a weapon: the new
            -- animator is in the fresh scan, so retry every pick now instead of waiting
            -- out a backoff that was armed while the old viewmodel was still cached.
            if switched then
                for w in pairs(S.desired) do S.defRetry[w] = nil end
            end
            VmAnim.liveVms(true)
        end
    end
    local desired = {}
    for w, s in pairs(S.desired) do desired[w] = s end

    -- A weapon currently in the player's hands must not have its templates or definition
    -- fields rewritten underneath the live viewmodel (that was the "applied without a
    -- re-equip" glitch). Defer it: observeHeld flags heldChanged the moment the game swaps
    -- or holsters the viewmodel, and the next reconcile applies it cleanly.
    local heldW = S.stopReq and nil or S.heldWeapon
    local function noticeHeld(w, skin)
        if heldW ~= w then return false end
        S.heldNotice = S.heldNotice or {}
        local tag = tostring(skin)
        if S.heldNotice[w] ~= tag then
            S.heldNotice[w] = tag
            setStatus(true, "%s is in your hands - switch weapons to load %s", w, skin)
            log("%s: %s waits for a weapon switch (in hand)", w, skin)
        end
        return true
    end

    local drop = {}
    for w, ap in pairs(S.applied) do
        if desired[w] ~= ap.skin then drop[w] = true end
    end
    for w, ov in pairs(S.over) do
        if desired[w] ~= ov.skin then drop[w] = true end
    end
    for w in pairs(drop) do
        if heldW ~= w then
            if S.heldNotice then S.heldNotice[w] = nil end
            Core.restore(w)
            changed = true
        end
    end

    -- Donor names are searched lazily inside donor(); no full tree walk before applying.

    local now = os.clock()
    for w, skin in pairs(desired) do
        if blocked(w, skin, force) then
            if heldW ~= w and (S.applied[w] or S.over[w]) then
                Core.restore(w)
                changed = true
            end
        elseif not S.applied[w] then
            if not noticeHeld(w, skin) then
            local r = S.retry[w]
            if not r then
                r = { attempts = 0, next = now }
                S.retry[w] = r
            end
            -- A failing pick keeps its backoff even on force passes; otherwise every
            -- weapon switch in a match re-attempted it (donor walks, journal churn).
            if (force and r.attempts == 0) or (r.attempts < 10 and now >= r.next) then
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
    end

    for w, skin in pairs(desired) do
        if S.stopReq or not (CFG.defSwap or CFG.animSwap or CFG.defFields) then break end
        if not blocked(w, skin, false) then
            local ap = S.applied[w]
            if not ap or ap.skin ~= skin then
                if not noticeHeld(w, skin) and S.over[w] then
                    Core.restoreOverride(w)
                    changed = true
                end
            else
                if S.heldNotice then S.heldNotice[w] = nil end
                local ov = S.over[w]
                local on
                if ov and ov.kind == "def" then
                    local apw = S.applied[w]
                    on = ov.skin == skin and ov.from == defKey(w)
                        and ov.gen == (apw and apw.a or 0)
                        and (ov.noop or Defs.fieldIs(ov.from, ov.skin))
                    if ov then ov.stale = not on end
                elseif ov and ov.kind == "anim" then
                    local apw = S.applied[w]
                    on = ov.skin == skin and ov.from == defKey(w)
                        and ov.gen == (apw and apw.a or 0)
                        and VmAnim.stillApplied(ov)
                        and (ov.noop or VmAnim.vmAlive(ov))
                    if ov then ov.stale = not on end
                else
                    on = ov ~= nil and ov.skin == skin and ov.from == defKey(w) and Defs.stillApplied(ov.writes)
                    if on and ov.stale then on = false end
                end
                if not on then
                    local fails = S.defFails[w] or 0
                    local due = S.defRetry[w] or now
                    -- Per-weapon backoff only. The old shared probe window armed on every
                    -- missing viewmodel blocked every weapon after it in pairs() order, so two
                    -- unequipped picks (Crossbow/Shotgun) starved all the carried weapons.
                    if (force and fails == 0) or now >= due then
                        local ok, soon = Core.applyDefs(w, skin)
                        if ok then
                            S.defFails[w] = 0
                            S.defRetry[w] = now
                        else
                            S.defFails[w] = fails + 1
                            if soon then
                                -- The viewmodel/definition is not built yet: check back shortly.
                                S.defRetry[w] = os.clock() + (fails <= 1 and 0.6 or 2.5)
                            else
                                S.defRetry[w] = os.clock() + (fails >= 2 and 120 or 30)
                            end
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
    -- by address can corrupt the heap. Forget the old skin swaps and never write to them.
    -- Charm/finisher swaps live in ReplicatedStorage / PlayerScripts, not in the ViewModels
    -- root, so they survive this reset: Cos.inPlace still guards their undo writes.
    S.applied = {}
    S.lastSwap = {}
    S.partialRestore = {}
    S.over = {}
    S.retry = {}
    S.defRetry = {}
    S.defFails = {}
    S.animInfo = {}
    S.animScan = nil
    S.animProbeAt = nil
    S.animRefreshAt = nil
    S.animLogAt = nil
    S.folders = {}
    S.fpSig = nil
    S.fpHeld = nil
    S.heldWeapon = nil
    S.heldNotice = nil
    S.animNeedScan = nil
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
    -- Keep the journal entries for the cosmetic swaps that are still live; the skin
    -- swaps were just forgotten, so rewrite the file instead of deleting it.
    writeJournal()
    S.uiDirty = true
    log("asset root reset (%s) - old skin swaps dropped, cosmetic swaps kept", why)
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
    -- Finisher swaps touch only the module Name (a/b stay nil): guard the
    -- parent checks on the ids actually recorded, otherwise restore silently
    -- drops the record without swapping the names back.
    if rec.a and rec.qa and parentOf(rec.a) ~= rec.qa then return false end
    if rec.b and rec.qb and parentOf(rec.b) ~= rec.qb then return false end
    if rec.qma and rec.ma ~= 0 and parentOf(rec.ma) ~= rec.qma then return false end
    if rec.qmb and rec.mb ~= 0 and parentOf(rec.mb) ~= rec.qmb then return false end
    if rec.ka and (rp(rec.a + O.children) ~= rec.kb or rp(rec.b + O.children) ~= rec.ka) then return false end
    if rec.na and (rp(rec.ma + O.name) ~= rec.nb or rp(rec.mb + O.name) ~= rec.na) then return false end
    -- A name swap performed twice lands on the original names again: the pointer check above
    -- is symmetric and cannot tell the two states apart, so compare the live text too.
    if rec.na and rec.from and rec.to and (nameFresh(rec.ma) ~= rec.to or nameFresh(rec.mb) ~= rec.from) then return false end
    return true
end

function Cos.undo(kind, from)
    local rec = S.cos.applied[kind][from]
    if not rec then return end
    if worldGone() or not stillValid(S.root) then
        S.cos.applied[kind][from] = nil
        writeCosState()
        return
    end
    if not Cos.inPlace(rec) then
        -- Salvage an inverted name swap (applied twice) when the modules are still under
        -- their recorded parents: swap them once more so the original names come back.
        if rec.na and rec.from and rec.to and rec.qma and rec.qmb
            and parentOf(rec.ma) == rec.qma and parentOf(rec.mb) == rec.qmb
            and nameFresh(rec.ma) == rec.from and nameFresh(rec.mb) == rec.to then
            swapNames(rec.ma, rec.mb)
        end
        S.cos.applied[kind][from] = nil
        writeCosState()
        return
    end
    if rec.ka then undoKids(rec.a, rec.b, rec.ka, rec.kb, rec.ea, rec.eb) end
    if rec.na and rp(rec.ma + O.name) == rec.nb and rp(rec.mb + O.name) == rec.na then
        swapNames(rec.ma, rec.mb)
    end
    S.cos.applied[kind][from] = nil
    writeCosState()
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
    local rec = { from = from, to = to }
    if kind == "finisher" then
        if FINISHER_MARKERS[from] and FINISHER_MARKERS[to] and from ~= to then
            -- Content decides orientation: the module under the from-name must be the target.
            local okG, folderInst = pcall(function()
                return game:GetService("ReplicatedStorage").Modules.Finishers
            end)
            local instA = okG and folderInst and folderInst:FindFirstChild(from) or nil
            local instB = okG and folderInst and folderInst:FindFirstChild(to) or nil
            if not instA or not instB or instA.Address ~= a or instB.Address ~= b then
                return false, "finisher modules are not addressable yet"
            end
            if finisherIs(instA, to) and finisherIs(instB, from) then
                rec.ma, rec.mb = b, a
                rec.na, rec.nb = rp(a + O.name), rp(b + O.name)
            elseif finisherIs(instA, from) and finisherIs(instB, to) then
                local na, nb = rp(a + O.name), rp(b + O.name)
                if not swapNames(a, b) then return false, "the client refused the swap" end
                rec.ma, rec.mb, rec.na, rec.nb = a, b, na, nb
            else
                return false, "unexpected finisher modules (" .. from .. " / " .. to .. ")"
            end
        else
            local la, lb = nameFresh(a), nameFresh(b)
            if la == from and lb == to then
                local na, nb = rp(a + O.name), rp(b + O.name)
                if not swapNames(a, b) then return false, "the client refused the swap" end
                rec.ma, rec.mb, rec.na, rec.nb = a, b, na, nb
            elseif la == to and lb == from then
                rec.ma, rec.mb = a, b
                rec.na, rec.nb = rp(b + O.name), rp(a + O.name)
            else
                return false, "unexpected module names (" .. tostring(la) .. " / " .. tostring(lb) .. ")"
            end
        end
        rec.qa, rec.qb = parentOf(rec.ma), parentOf(rec.mb)
    else
        local preSwapped = false
        if mods ~= 0 then
            local ma, mb = findChild(mods, from), findChild(mods, to)
            if ma ~= 0 and mb ~= 0 then
                local la, lb = nameFresh(ma), nameFresh(mb)
                if la == from and lb == to then
                    local na, nb = rp(ma + O.name), rp(mb + O.name)
                    if swapNames(ma, mb) then
                        rec.ma, rec.mb, rec.na, rec.nb = ma, mb, na, nb
                        rec.qma, rec.qmb = parentOf(ma), parentOf(mb)
                    end
                elseif la == to and lb == from then
                    preSwapped = true
                    rec.ma, rec.mb = ma, mb
                    rec.na, rec.nb = rp(mb + O.name), rp(ma + O.name)
                    rec.qma, rec.qmb = parentOf(ma), parentOf(mb)
                end
            end
        end
        local k
        if preSwapped then
            local cs = O.children
            local a0, a1 = rp(a + cs), rp(a + cs + 8)
            local b0, b1 = rp(b + cs), rp(b + cs + 8)
            -- a already carries b's original kids and b carries a's; record it that way.
            if okp(a0) and okp(b0) and ptrOrZero(a1) and ptrOrZero(b1) then
                k = { a = a, b = b, ka = b0, kb = a0, ea = b1, eb = a1 }
            end
        else
            k = swapKids(a, b)
        end
        if not k then
            if rec.na and not preSwapped then swapNames(rec.ma, rec.mb) end
            return false, "the client refused the swap"
        end
        rec.a, rec.b, rec.ka, rec.kb, rec.ea, rec.eb = k.a, k.b, k.ka, k.kb, k.ea, k.eb
        rec.qa, rec.qb = parentOf(a), parentOf(b)
    end
    S.cos.applied[kind][from] = rec
    writeCosState()
    return true
end

-- A name swap only redirects the client's PlayClient. The equipped finisher's PlayServer
-- still runs on the server and its props, physics and sounds reach this client. What has to
-- be reconciled is small and fixed by the game data:
--   * Broom Ride (server) spawns its broom rig in workspace and sends two CreateSound
--     remotes; Bad Mood (client) is the chosen finisher, so the rig goes to ReplicatedStorage
--     and the two server sounds are clipped by arrival window.
--   * Bubble Ball (server) is the only Bubble Ball visual - its PlayClient is a single
--     sound. Its bubble template is moved into workspace and flown around the victim.
--   * Low Gravity (server) spawns its Guide part; the Guide template is flown with the
--     server's own knockback arc.
-- Everything else on the list is PlayClient-only on both sides and already plays clean.
-- Nothing here touches the Camera, never writes nil parents, and holds no instance between
-- ticks except the templates it currently owns; after a world change every reference is
-- dropped without a single write.
local WATCH_SYNTH = {
    ["Batsplosion"] = { to = "Bubble Ball", tmpl = "Model", mode = "bubble", dur = 3.4 },
    ["Roadrunner"] = { to = "Low Gravity", tmpl = "Guide", mode = "guide", dur = 3.6 },
}
local WATCH_HIDE = {
    -- The broom rig is a Model with these direct children. Direct-child lookups only:
    -- walking descendants of every workspace Model each tick is what hung the client when
    -- the arena map streamed in.
    ["Broom Ride"] = { to = "Bad Mood", tmpl = "Model", marker = "Broomm", also = "HumanoidRootPart" },
}
local WATCH_SOUND = {
    -- Bad Mood's own opening sound is created locally the instant the finisher fires; the
    -- broom's server sound needs the animation setup first, so inside the opening window the
    -- first new sound is kept and any further one is the server remnant. The second broom
    -- sound lands around 2.2s, after the first thunder (1.875s, already seen and spared).
    ["Broom Ride"] = { to = "Bad Mood", early = 0.8, lateFrom = 2.05, lateTo = 2.75 },
}
local WATCH_TICK = 0.1
local WATCH_GRAVITY = 196.2

local CosWatch = {
    world = 0, key = "", active = false, lastErr = nil,
    synths = {}, hides = {}, sounds = {},
    hp = {}, windows = {}, spawns = {},
    hid = 0, killed = 0,
}

local function watchKey()
    local parts = {}
    for from, rec in pairs(S.cos.applied.finisher) do
        parts[#parts + 1] = from .. "\t" .. tostring(rec.to)
    end
    table.sort(parts)
    return table.concat(parts, "\n")
end

local function watchFolder()
    local ok, rs = pcall(function() return game:GetService("ReplicatedStorage") end)
    if not ok or not rs then return nil end
    local mods = rs:FindFirstChild("Modules")
    return mods and mods:FindFirstChild("Finishers")
end

local function directMatch(h, inst)
    if inst.Name ~= h.tmpl then return false end
    if inst.ClassName ~= "Model" then return false end
    if not inst:FindFirstChild(h.marker) then return false end
    if h.also and not inst:FindFirstChild(h.also) then return false end
    return true
end

local function buildWatch()
    local synths, hides, sounds = {}, {}, {}
    local folder = watchFolder()
    if not folder then return synths, hides, sounds end
    for from, rec in pairs(S.cos.applied.finisher or {}) do
        local to = rec.to
        if to and from ~= to then
            local modFrom = folder:FindFirstChild(from)
            local modTo = folder:FindFirstChild(to)
            -- Only act on a swap that is verifiably live: the module bearing the from-name
            -- carries the target template, the module bearing the to-name the original one.
            if modFrom and modTo and finisherIs(modFrom, to) and finisherIs(modTo, from) then
                local sc = WATCH_SYNTH[from]
                if sc and sc.to == to then
                    local tmpl = modFrom:FindFirstChild(sc.tmpl)
                    if tmpl then
                        synths[#synths + 1] = {
                            from = from, to = to, mod = modFrom, tmpl = tmpl,
                            mode = sc.mode, dur = sc.dur,
                        }
                    end
                end
                local hc = WATCH_HIDE[from]
                if hc and hc.to == to then
                    local tmpl = modTo:FindFirstChild(hc.tmpl)
                    if tmpl then
                        hides[#hides + 1] = {
                            from = from, to = to, tmpl = hc.tmpl,
                            marker = hc.marker, also = hc.also, logged = false,
                        }
                    end
                end
                local oc = WATCH_SOUND[from]
                if oc and oc.to == to then
                    sounds[from] = oc
                end
            end
        end
    end
    return synths, hides, sounds
end

local function isBasePart(d)
    local ok, sz = pcall(function() return d.Size end)
    return ok and sz ~= nil
end

local function restoreSpawn(sp)
    if not sp or sp.done then return end
    sp.done = true
    if (game.Address or 0) ~= CosWatch.world or gameLoading() then return end
    pcall(function()
        for i = 1, #sp.parts do
            local p = sp.parts[i]
            p[1].CFrame = p[2]
        end
        sp.tmpl.Parent = sp.mod
    end)
end

local function randUnit()
    for _ = 1, 8 do
        local rx, ry, rz = math.random() * 2 - 1, math.random() * 2 - 1, math.random() * 2 - 1
        local m = math.sqrt(rx * rx + ry * ry + rz * rz)
        if m >= 0.2 then return rx / m, ry / m, rz / m end
    end
    return 0.6, 0.6, 0.5
end

local function startSpawn(target, pos, now, uid)
    for i = 1, #CosWatch.spawns do
        local sp = CosWatch.spawns[i]
        if not sp.done and sp.tmpl.Address == target.tmpl.Address then return nil end
    end
    local tmpl = target.tmpl
    local okS, szS = pcall(function() return tmpl.Size end)
    local isPart = okS and szS ~= nil
    local pivotPos = pos
    if not isPart then
        local okP, cfP = pcall(function() return tmpl:GetPivot() end)
        if okP and cfP and cfP.Position then pivotPos = cfP.Position end
    else
        pivotPos = tmpl.Position
    end
    local sp = {
        tmpl = tmpl, mod = target.mod, from = target.from, to = target.to,
        mode = target.mode, t0 = now, untilT = now + target.dur, uid = uid,
        parts = {}, lastPos = pos, start = pos, launched = false, launchAt = 0,
        floorY = pos.Y - 2.5, vel = nil, spin = nil, done = false,
    }
    local ok, err = pcall(function()
        local list = {}
        if isPart then list[#list + 1] = tmpl end
        local desc = tmpl:GetDescendants()
        for i = 1, #desc do
            local d = desc[i]
            if isBasePart(d) then list[#list + 1] = d end
        end
        for i = 1, #list do
            local d = list[i]
            local off = d.Position - pivotPos
            sp.parts[#sp.parts + 1] = { d, d.CFrame, off }
        end
        tmpl.Parent = workspace
        local cf0 = CFrame.new(pos.X, pos.Y, pos.Z)
        local hold = Vector3.new(0, 0.5 * WATCH_GRAVITY * WATCH_TICK, 0)
        for i = 1, #sp.parts do
            local d = sp.parts[i][1]
            pcall(function()
                d.CanCollide = false
                d.CFrame = cf0
                d.Velocity = hold
            end)
        end
    end)
    if not ok or #sp.parts == 0 then
        sp.done = false
        restoreSpawn(sp)
        log("watch: could not place the %s visual: %s", tostring(sp.to), tostring(err))
        return nil
    end
    if sp.mode == "bubble" then
        local rx, ry, rz = randUnit()
        if ry < 0.15 then ry = 0.15 + math.random() * 0.45 end
        local m = math.sqrt(rx * rx + ry * ry + rz * rz)
        rx, ry, rz = rx / m, ry / m, rz / m
        local speed = 24 + 8 * math.random()
        sp.vel = Vector3.new(rx * speed, ry * speed, rz * speed)
        sp.spin = Vector3.new(0.6 + math.random() * 0.6, 1.2 + math.random() * 1.0, 0.3 + math.random() * 0.5)
    else
        local rx, ry, rz = randUnit()
        local m = math.sqrt(rx * rx + rz * rz)
        if m < 0.05 then rx, rz, m = 1, 0, 1 end
        sp.vel = Vector3.new(rx / m * 10, 15, rz / m * 10)
        sp.spin = Vector3.new(0, 2.0, 0)
    end
    log("watch: %s visual out for %s", tostring(sp.to), tostring(sp.from))
    return sp
end

local function updateSpawn(sp, now, victimPos)
    local t = now - sp.t0
    local cx, cy, cz, ax, ay, az, vx, vy, vz
    local gravComp = 0.5 * WATCH_GRAVITY * WATCH_TICK
    if sp.mode == "bubble" then
        local launchT = 1.05
        if t < launchT then
            local pos = victimPos or sp.lastPos
            sp.lastPos = pos
            sp.start = pos
            sp.floorY = pos.Y - 2.5
            cx, cy, cz = pos.X, pos.Y, pos.Z
            ax, ay, az = 0, t * 2.2, 0
            vx, vy, vz = 0, 0, 0
        else
            if not sp.launched then
                sp.launched = true
                sp.launchAt = now
                sp.start = sp.lastPos
            end
            local dt = now - sp.launchAt
            local v = sp.vel
            cx = sp.start.X + v.X * dt
            cz = sp.start.Z + v.Z * dt
            cy = sp.start.Y + v.Y * dt - 0.5 * WATCH_GRAVITY * dt * dt
            vx, vy, vz = v.X, v.Y - WATCH_GRAVITY * dt, v.Z
            if cy < sp.floorY then
                cy = sp.floorY
                vx, vy, vz = 0, 0, 0
            end
            ax, ay, az = dt * sp.spin.X, dt * sp.spin.Y, dt * sp.spin.Z
        end
    else
        local v = sp.vel
        local aY = -0.125 * WATCH_GRAVITY
        cx = sp.start.X + v.X * t
        cz = sp.start.Z + v.Z * t
        cy = sp.start.Y + v.Y * t + 0.5 * aY * t * t
        vx, vy, vz = v.X, v.Y + aY * t, v.Z
        if cy < sp.floorY then
            cy = sp.floorY
            vx, vy, vz = 0, 0, 0
        end
        ax, ay, az = 0, t * sp.spin.Y, 0
    end
    local cf = CFrame.new(cx, cy, cz) * CFrame.Angles(ax, ay, az)
    -- Between CFrame writes the engine would pull the part down at full gravity; a velocity
    -- of half g*dt upward cancels that exactly for one tick so the path stays on the arc.
    local vel = Vector3.new(vx, vy + gravComp, vz)
    for i = 1, #sp.parts do
        local p = sp.parts[i]
        local off = p[3]
        local part = p[1]
        pcall(function()
            if off.X ~= 0 or off.Y ~= 0 or off.Z ~= 0 then
                part.CFrame = cf * CFrame.new(off.X, off.Y, off.Z)
            else
                part.CFrame = cf
            end
            part.Velocity = vel
        end)
    end
end

function Cos.watchCleanup()
    local list = CosWatch.spawns
    local dm = game.Address or 0
    if list and dm == CosWatch.world and dm ~= 0 and not gameLoading() then
        for i = #list, 1, -1 do restoreSpawn(list[i]) end
    end
    CosWatch.spawns = {}
    CosWatch.windows = {}
    CosWatch.hp = {}
end

function Cos.watchLoop()
    local players = game:GetService("Players")
    while not S.gone and not S.dead do
        local ok, err = pcall(function()
            if S.stopReq then
                CosWatch.active = false
                return true
            end
            if S.parkUntil and os.clock() < S.parkUntil then
                -- Server switch in progress: the old addresses are going away. Touch nothing.
                CosWatch.active = false
                S.watchPhase = "watch:parked"
                return true
            end
            local dm = game.Address or 0
            if dm == 0 or gameLoading() then
                -- Between servers: old addresses may already be dead. Touch nothing.
                CosWatch.active = false
                return true
            end
            if dm ~= CosWatch.world then
                CosWatch.world = dm
                CosWatch.key = ""
                CosWatch.synths, CosWatch.hides, CosWatch.sounds = {}, {}, {}
                CosWatch.hp, CosWatch.windows, CosWatch.spawns = {}, {}, {}
                CosWatch.hid, CosWatch.killed = 0, 0
                CosWatch.active = false
                S.watch = "idle"
                local okr, rsvc = pcall(function() return game:GetService("ReplicatedStorage") end)
                CosWatch.keep = (okr and rsvc) or nil
            end
            S.watchPhase = "watch:keys"
            local key = watchKey()
            if key ~= CosWatch.key then
                if CosWatch.world == dm then
                    for i = #CosWatch.spawns, 1, -1 do restoreSpawn(CosWatch.spawns[i]) end
                end
                CosWatch.spawns, CosWatch.windows, CosWatch.hp = {}, {}, {}
                CosWatch.hid, CosWatch.killed = 0, 0
                CosWatch.key = key
                if key ~= "" then
                    CosWatch.synths, CosWatch.hides, CosWatch.sounds = buildWatch()
                    log("watch: %d visual(s), %d prop signature(s), %d sound map(s) live",
                        #CosWatch.synths, #CosWatch.hides, (function()
                            local c = 0
                            for _ in pairs(CosWatch.sounds) do c = c + 1 end
                            return c
                        end)())
                else
                    CosWatch.synths, CosWatch.hides, CosWatch.sounds = {}, {}, {}
                end
            end
            local anySynth = #CosWatch.synths > 0
            local anyHide = #CosWatch.hides > 0
            local sndCfg = nil
            for _, cfg in pairs(CosWatch.sounds) do
                sndCfg = cfg
                break
            end
            if not (anySynth or anyHide or sndCfg) then
                CosWatch.active = false
                S.watch = "idle"
                return true
            end
            CosWatch.active = true
            local now = os.clock()
            local ws = workspace
            local rs = CosWatch.keep
            if not rs then
                local okr, rsvc = pcall(function() return game:GetService("ReplicatedStorage") end)
                rs = okr and rsvc or nil
                CosWatch.keep = rs
            end
            S.watchPhase = "watch:players"

            -- Players: health transitions open a window, positions feed the carrying visuals.
            -- Only the enemy's death is ours to dress: that is the kill where our swapped
            -- finisher fires. When we die, the enemy's real finisher is not ours to touch.
            local lpLocal = players.LocalPlayer
            local myUid = lpLocal and lpLocal.UserId
            local plist = players:GetPlayers()
            local aliveUid, posOf, rootOf = {}, {}, {}
            for i = 1, #plist do
                local plr = plist[i]
                local uid = plr.UserId
                aliveUid[uid] = true
                local ch = plr.Character
                local hum = ch and ch:FindFirstChildOfClass("Humanoid")
                local root = ch and ch:FindFirstChild("HumanoidRootPart")
                if root then
                    posOf[uid] = root.Position
                    rootOf[uid] = root
                end
                local hp = hum and hum.Health or nil
                local prev = CosWatch.hp[uid]
                if hp then
                    if hp > 0 then
                        CosWatch.hp[uid] = hp
                    elseif prev and prev > 0 and root and uid ~= myUid then
                        CosWatch.hp[uid] = hp
                        if anySynth or sndCfg then
                            for wi = #CosWatch.windows, 1, -1 do
                                if CosWatch.windows[wi].uid == uid then table.remove(CosWatch.windows, wi) end
                            end
                            local w = {
                                uid = uid, t0 = now, untilT = now + 7.0, snd = {},
                                early = sndCfg and sndCfg.early or 0,
                                lateFrom = sndCfg and sndCfg.lateFrom or 1e9,
                                lateTo = sndCfg and sndCfg.lateTo or -1,
                                from = nil,
                            }
                            for from, cfg in pairs(CosWatch.sounds) do w.from = from break end
                            local rkids = root:GetChildren()
                            for k = 1, #rkids do
                                local kc = rkids[k]
                                if kc.ClassName == "Sound" then w.snd[kc.Address] = true end
                            end
                            CosWatch.windows[#CosWatch.windows + 1] = w
                            for ti = 1, #CosWatch.synths do
                                local sp = startSpawn(CosWatch.synths[ti], root.Position, now, uid)
                                if sp then CosWatch.spawns[#CosWatch.spawns + 1] = sp end
                            end
                        end
                    else
                        CosWatch.hp[uid] = hp
                    end
                else
                    CosWatch.hp[uid] = nil
                end
            end
            for uid in pairs(CosWatch.hp) do
                if not aliveUid[uid] then CosWatch.hp[uid] = nil end
            end

            -- Original server props (broom rig): park the rig into ReplicatedStorage, where it
            -- cannot render. Direct-child checks only - no descendant walks on workspace.
            S.watchPhase = "watch:hide"
            if anyHide and #CosWatch.windows > 0 and rs then
                local kids = ws:GetChildren()
                for i = 1, #kids do
                    local c = kids[i]
                    for hi = 1, #CosWatch.hides do
                        local h = CosWatch.hides[hi]
                        if directMatch(h, c) then
                            local okh, errh = pcall(function() c.Parent = rs end)
                            if okh then
                                CosWatch.hid = CosWatch.hid + 1
                                if not h.logged then
                                    h.logged = true
                                    log("watch: parked %s server prop - %s plays alone", tostring(h.from), tostring(h.to))
                                end
                            elseif not h.logged then
                                h.logged = true
                                log("watch: could not park %s prop: %s", tostring(h.from), tostring(errh))
                            end
                            break
                        end
                    end
                end
            end

            -- Per-window: clip server sounds by arrival band, expire.
            S.watchPhase = "watch:sounds"
            for wi = #CosWatch.windows, 1, -1 do
                local w = CosWatch.windows[wi]
                if now > w.untilT then
                    table.remove(CosWatch.windows, wi)
                else
                    local root = rootOf[w.uid]
                    if root then
                        local elapsed = now - w.t0
                        local rkids = root:GetChildren()
                        for k = 1, #rkids do
                            local s = rkids[k]
                            if s.ClassName == "Sound" then
                                local a = s.Address
                                if not w.snd[a] then
                                    w.snd[a] = true
                                    local kill = false
                                    if elapsed <= w.early then
                                        w.earlySeen = (w.earlySeen or 0) + 1
                                        if w.earlySeen > 1 then kill = true end
                                    elseif elapsed >= w.lateFrom and elapsed <= w.lateTo then
                                        kill = true
                                    end
                                    if kill and rs then
                                        local okh = pcall(function() s.Parent = rs end)
                                        if okh then
                                            CosWatch.killed = CosWatch.killed + 1
                                            log("watch: clipped a server sound from %s at %.2fs", tostring(w.from), elapsed)
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end

            -- Chosen finisher's server-only visuals, carried for their duration.
            S.watchPhase = "watch:spawns"
            for si = #CosWatch.spawns, 1, -1 do
                local sp = CosWatch.spawns[si]
                if sp.done or now >= sp.untilT then
                    restoreSpawn(sp)
                    table.remove(CosWatch.spawns, si)
                else
                    updateSpawn(sp, now, posOf[sp.uid])
                end
            end
            S.watch = string.format("vis=%d hid=%d snd=%d", #CosWatch.synths, CosWatch.hid, CosWatch.killed)
            return true
        end)
        if not ok and err ~= CosWatch.lastErr then
            CosWatch.lastErr = err
            log("watch: %s", tostring(err))
        end
        local prevWatchAt = S.watchAt
        S.watchAt = os.clock()
        -- Post-mortem trail: if the client ever hangs mid-round, trace.txt (written by this
        -- loop, which does not do the heavy scans) shows the phase the tick last reached and
        -- how long ago the tick / watcher ran. watchAge = gap since the previous iteration.
        if S.watchAt - (S.traceAt or 0) >= 2 then
            S.traceAt = S.watchAt
            pcall(writefile, CFG.dir .. "/trace.txt", string.format(
                "clock=%.1f tick=%s tickAge=%.1f wphase=%s watchAge=%.1f watch=%s inTick=%s log=%d\nlast=%s\n",
                S.watchAt, tostring(S.phase),
                S.watchAt - (tonumber(S.tickAt) or 0),
                tostring(S.watchPhase),
                prevWatchAt and (S.watchAt - prevWatchAt) or 0,
                tostring(S.watch), tostring(S.inTick), #S.log, tostring(S.log[#S.log] or "")))
        end
        S.watchPhase = "watch:wait"
        task.wait(ok and CosWatch.active and WATCH_TICK or 0.4)
    end
    pcall(Cos.watchCleanup)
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

-- Menu / pick-screen images. ItemLibrary.GetViewModelImage(name, skin) resolves the weapon's
-- definition through ViewModels[name] (or ViewModels[skin.Name] when an owned skin is equipped)
-- and returns its Image / ImageHighResolution string. Redirect only those string slots of the
-- source definition to the picked skin's image pointers. Both strings stay referenced by the
-- registry tables, so the write is a plain old->old pointer swap in an existing hash node.
local IMG_FIELDS = { "Image", "ImageHighResolution" }

function Defs.imageSwap(fromName, toName)
    local qf = Defs.fastSlots(fromName)
    local qt = qf and Defs.fastSlots(toName)
    if not qf or not qt then return nil end
    local fi, ti = qf[1], qt[1]
    if fi.kind < 1 or ti.kind < 1 then return nil end
    local writes = nil
    for i = 1, #IMG_FIELDS do
        local key = IMG_FIELDS[i]
        local nf, vf, _, ktf = tfind(fi.value, key)
        local nt, vt, _, ktt = tfind(ti.value, key)
        if nf and nt and vf ~= vt and ktf == 5 and ktt == 5
            and rp(nf) == vf and rp(nt) == vt and gctt(vf) == 5 and gctt(vt) == 5
            and Defs.slotIs(nf, key) and Defs.slotIs(nt, key) then
            wp(nf, vt)
            writes = writes or {}
            writes[#writes + 1] = { slot = nf, orig = vf, value = vt, name = key }
        end
    end
    return writes
end

function Defs.imageRestore(writes)
    if type(writes) ~= "table" then return end
    for i = #writes, 1, -1 do
        local w = writes[i]
        if okp(w.slot) and rp(w.slot) == w.value and Defs.slotIs(w.slot, w.name) then
            wp(w.slot, w.orig)
        end
    end
end

-- Definition field redirect: the game builds every ClientViewModel by reading
-- ItemLibrary.ViewModels[name] and taking Animations / RootPartOffset / Image /
-- ImageHighResolution straight out of that table (ViewModelAnimator.new reads
-- Info.Animations, ClientViewModel.new reads Info.RootPartOffset, GetViewModelImage
-- reads Info.Image). Copying just those four field values from the picked skin's
-- definition into the base weapon's definition — one way, field by field, the
-- definition table itself never swapped — makes every viewmodel the game builds
-- afterwards load the skin's tracks, sound/effect callbacks, offsets and icon
-- natively. This is the technique the working Matcha changer uses; no registry-table
-- swap (that froze the client) and no live-viewmodel race.
local DEF_FIELDS = {
    { key = "Animations", tt = 6 },
    { key = "RootPartOffset", tt = 8 }, -- CFrame userdata
    { key = "Image", tt = 5 },
    { key = "ImageHighResolution", tt = 5 },
}

local function defStore()
    local st = _G.RivalsDefFields
    if type(st) ~= "table" or st.job ~= game.JobId or type(st.recs) ~= "table" then
        st = { job = game.JobId, recs = {} }
        _G.RivalsDefFields = st
    end
    return st.recs
end

-- An original pointer can only be written back while the object it points at still
-- looks alive: the base's own Animations table may have been collected after we
-- replaced it, and pointing the definition back at freed memory would crash the game.
local function fieldOrigOk(key, ptr, tt)
    if not okp(ptr) or gctt(ptr) ~= tt then return false end
    if key == "Animations" then
        return tlsz(ptr) ~= nil and (tfind(ptr, "Idle") or tfind(ptr, "Equip") or tfind(ptr, "Shoot1")) ~= nil
    end
    return true
end

-- Copies the four fields from the skin definition (`toName`) into the base definition
-- (`fromName`). Returns the list of fields written (empty when they already match),
-- or nil, why, retrySoon when nothing could be applied.
function Defs.fieldApply(fromName, toName)
    if not S.defIndex or not L.tNode then return nil, "definition index not ready", true end
    local qf = Defs.fastSlots(fromName)
    local qt = qf and Defs.fastSlots(toName)
    if not qf or not qt then return nil, "definition index stale", true end
    local fi, ti = qf[1], qt[1]
    if fi.kind < 1 or ti.kind < 1 then return nil, "not a skin definition", false end
    local recs = defStore()
    local old = recs[fromName]
    local oldFields = (old and type(old.fields) == "table") and old.fields or {}
    local plans, newFields, writes, matched = {}, {}, {}, 0
    for i = 1, #DEF_FIELDS do
        local fd = DEF_FIELDS[i]
        local key, tt = fd.key, fd.tt
        local nf, vf, vttF, kf = tfind(fi.value, key)
        local nt, vt, vttT, kt = tfind(ti.value, key)
        if nf and nt and kf == 5 and kt == 5
            and rp(nf) == vf and rp(nt) == vt
            and okp(vf) and okp(vt)
            and vttF == tt and vttT == tt
            and gctt(vf) == tt and gctt(vt) == tt
            and Defs.slotIs(nf, key) and Defs.slotIs(nt, key) then
            local prev = oldFields[key]
            local orig = (prev and prev.slot == nf and prev.cur == vf) and prev.orig or vf
            matched += 1
            newFields[key] = { slot = nf, orig = orig, cur = vt, tt = tt }
            if vf ~= vt then
                plans[#plans + 1] = { slot = nf, value = vt }
                writes[#writes + 1] = { slot = nf, orig = orig, value = vt, name = key }
            end
        end
    end
    if matched == 0 then return nil, "no matching fields", false end
    for i = 1, #plans do
        local p = plans[i]
        wp(p.slot, p.value)
    end
    recs[fromName] = { dst = fromName, skin = toName, fields = newFields }
    return writes
end

function Defs.fieldIs(fromName, skin)
    if type(fromName) ~= "string" then return false end
    local recs = defStore()
    local rec = recs[fromName]
    if not rec or rec.skin ~= skin or type(rec.fields) ~= "table" then return false end
    for key, f in pairs(rec.fields) do
        if not okp(f.slot) or rp(f.slot) ~= f.cur or not Defs.slotIs(f.slot, key) then return false end
    end
    return true
end

function Defs.fieldUndo(fromName)
    local recs = defStore()
    local rec = recs[fromName]
    if not rec then return 0 end
    local n, skipped = 0, nil
    if type(rec.fields) == "table" then
        for key, f in pairs(rec.fields) do
            if okp(f.slot) and rp(f.slot) == f.cur and Defs.slotIs(f.slot, key) then
                if f.orig == f.cur or fieldOrigOk(key, f.orig, f.tt) then
                    if f.orig ~= f.cur then wp(f.slot, f.orig) end
                    n += 1
                else
                    skipped = key
                end
            end
        end
    end
    recs[fromName] = nil
    if skipped then
        log("definition fields %s: %s keeps the skin's pointer (original no longer readable)", tostring(fromName), skipped)
    end
    return n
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
    if not start and not defStart then
        log("harvest: no skin definition slot for %s (%d candidates)", seed, #slots)
        return 0
    end
    local count, indexed = 0, 0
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
    if start then
        walk(start, function(n, name, val)
            local item = tfindString(val, "ItemName")
            if item then
                S.learned[name] = item
                count += 1
            end
        end)
        if count > 0 then saveLearned() end
    end
    -- Pass 2: weapon definition registry -> flat index of every key (weapon defaults and
    -- skins alike), so picks and pick-screen images never pay a getgc heap scan (~1.5 s).
    -- Stale entries are rejected by Defs.fastSlots and fall back to a fresh scan.
    if defStart then
        S.defIndex = S.defIndex or {}
        S.defRefs = { defStart.slot, defStart.slot }
        walk(defStart, function(n, name, val, vt)
            if not S.defIndex[name] then
                local kind = Defs.defKind(val)
                if kind ~= nil and L.tNode then
                    S.defIndex[name] = { slot = n, value = val, vtt = vt, kind = kind }
                    indexed += 1
                end
            end
        end)
        S.defPreloaded = true
    end
    if count == 0 and start then log("harvest: %s definition keys: %s", seed, keysOf(start.value)) end
    -- Second value: shop-registry hits (learned owners). Callers that need the owner map can
    -- tell a pass-1 hit from a pass-2-only hit (definition index) and move to the next seed.
    return count > 0 and count or indexed, count
end

-- Per-instance animation/sound redirect for live ClientViewModels.
-- 2026-12-27: swapping registry-table values (Defs.pair) froze the client. Instead, for the
-- local player's live VM of a weapon we repoint only instance fields:
--   ClientViewModel.Info                    -> ItemLibrary.ViewModels[skin]
--   ViewModelAnimator._viewmodel_animations -> that definition's Animations table
--   ViewModelAnimator._animations_loaded    -> false
-- ClientViewModel.Update calls SetParent -> Animator:LoadAnimations() on the next frame, which
-- rebuilds the tracks from AnimationLibrary.Info[animationName] (animation ids, SoundCallback
-- and EffectCallback all keyed by the new names). Old->old pointer swaps only; no table is
-- resized, rehashed or collected (the registry keeps both definition tables alive).
local VMA_ANCHOR = "_viewmodel_animations"

local function vmaNodeOk(n)
    local kp = rp(n + 16)
    return okp(kp) and gctt(kp) == rb(n + 28) % 16
end

function VmAnim.scan()
    local out = {}
    local ok, hits = pcall(findgc, VMA_ANCHOR, { _animations_loaded = "boolean" })
    if not ok or type(hits) ~= "table" then return out end
    local seen = {}
    for i = 1, #hits do
        local h = hits[i]
        local anchor = type(h) == "table" and h.addr or nil
        if type(anchor) == "number" and anchor % 8 == 0 and okp(anchor) then
            local animNode, loadedNode, vmPtr
            for d = -40, 40 do
                local n = anchor + d * 32
                if vmaNodeOk(n) then
                    local nm = tstr(rp(n + 16))
                    if nm == "_viewmodel_animations" then
                        animNode = animNode or n
                    elseif nm == "_animations_loaded" then
                        loadedNode = loadedNode or n
                    elseif nm == "ClientViewModel" and rb(n + 12) % 16 == 6 then
                        local v = rp(n)
                        if okp(v) then vmPtr = v end
                    end
                end
            end
            if animNode and loadedNode and vmPtr and okp(vmPtr) and not seen[vmPtr] then
                seen[vmPtr] = true
                if not L.tNode then Defs.calibrate(vmPtr, "Name") end
                local name = tfindString(vmPtr, "Name")
                local infoNode, infoVal, infoTT = tfind(vmPtr, "Info")
                if name and name ~= "" and infoNode and infoTT == 6 and okp(infoVal) then
                    out[#out + 1] = {
                        vm = vmPtr, name = name,
                        infoSlot = infoNode, info = infoVal,
                        animSlot = animNode, anims = rp(animNode),
                        loadedSlot = loadedNode,
                    }
                end
            end
        end
    end
    return out
end

-- ItemLibrary.ViewModels[skin] definition table + its Animations table. Cached per world;
-- Defs.slots validates the registry slot still holds the table before the cache is reused.
function VmAnim.skinDef(skin)
    local world = S.world or 0
    local c = S.animInfo[skin]
    if c and c.world == world and rp(c.slot) == c.info and Defs.slotIs(c.slot, skin) then
        return c.info, c.anims
    end
    local slots = Defs.slots(skin)
    for i = 1, #slots do
        local e = slots[i]
        if e.kind % 4 >= 2 then
            local anims = tfindTable(e.value, "Animations")
            if okp(anims) then
                S.animInfo[skin] = { world = world, slot = e.slot, info = e.value, anims = anims }
                return e.value, anims
            end
        end
    end
    S.animInfo[skin] = nil
    return nil
end

-- Short-lived scan cache: one reconcile pass checks every picked weapon, and each findgc
-- heap scan costs ~1.4s. Validity of every slot is re-checked with Defs.slotIs before a write.
-- Cached as long as the world lives: reconcile decides when a fresh heap scan is worth its
-- ~1.4 s cost (FirstPerson viewmodel change or the 15 s fallback). Reads never rescan by age.
function VmAnim.liveVms(force)
    local c = S.animScan
    if not force and c and c.world == (S.world or 0) then return c.list end
    local list = VmAnim.scan()
    S.animScan = { world = S.world or 0, at = os.clock(), list = list }
    return list
end

function VmAnim.hasVm(weapon, fromName)
    local wantName = { [weapon] = true }
    if fromName and fromName ~= "" then wantName[fromName] = true end
    local vms = VmAnim.liveVms()
    for i = 1, #vms do
        if wantName[vms[i].name] then return true end
    end
    return false
end

-- True while every viewmodel patched by this record is still in the live VM scan.
function VmAnim.vmAlive(ov)
    local writes = ov and ov.writes
    if type(writes) ~= "table" or #writes == 0 then return true end
    local vms = VmAnim.liveVms()
    local live = {}
    for i = 1, #vms do live[vms[i].vm] = true end
    for i = 1, #writes do
        local w = writes[i]
        if w.vm and not live[w.vm] then return false end
    end
    return true
end

function VmAnim.apply(weapon, fromName, skin, prevOv)
    local dm = game.Address or 0
    if dm == 0 or ((S.world or 0) ~= 0 and dm ~= S.world) then
        return nil, "world changed", true
    end
    local wantName = { [weapon] = true }
    if fromName and fromName ~= "" then wantName[fromName] = true end
    -- Reconcile refreshes the scan once per window before any weapon is processed; reuse that
    -- snapshot instead of forcing a 1.4s heap scan per weapon.
    local vms = VmAnim.liveVms()
    -- Undo the record being replaced against this same fresh snapshot: never write to a
    -- viewmodel that is no longer alive.
    if prevOv and prevOv.kind == "anim" and type(prevOv.writes) == "table" and #prevOv.writes > 0 then
        VmAnim.undoWith(prevOv, vms)
        -- Re-read the fields we just restored so the "orig" saved below is the real default.
        for i = 1, #vms do
            local vm = vms[i]
            if okp(vm.infoSlot) and Defs.slotIs(vm.infoSlot, "Info") and rb(vm.infoSlot + 12) % 16 == 6 then
                vm.info = rp(vm.infoSlot)
            end
            if okp(vm.animSlot) and Defs.slotIs(vm.animSlot, "_viewmodel_animations") and rb(vm.animSlot + 12) % 16 == 6 then
                vm.anims = rp(vm.animSlot)
            end
        end
    end
    local found = 0
    for i = 1, #vms do
        if wantName[vms[i].name] then found += 1 end
    end
    if found == 0 then return nil, "no live viewmodel for " .. weapon .. " yet", true end
    local info, anims = VmAnim.skinDef(skin)
    if not info then return nil, "skin definition not loaded yet", true end
    local writes, reloads = {}, {}
    local matched = 0
    for i = 1, #vms do
        local vm = vms[i]
        if wantName[vm.name] then
            if vm.info == info and vm.anims == anims then
                matched += 1
            elseif Defs.slotIs(vm.infoSlot, "Info")
                and Defs.slotIs(vm.animSlot, "_viewmodel_animations")
                and Defs.slotIs(vm.loadedSlot, "_animations_loaded")
                and rb(vm.infoSlot + 12) % 16 == 6
                and rb(vm.animSlot + 12) % 16 == 6
                and rb(vm.loadedSlot + 12) % 16 == 1 then
                local origInfo, origAnims = vm.info, vm.anims
                local origLoaded = rp(vm.loadedSlot)
                if origInfo ~= info then
                    wp(vm.infoSlot, info)
                    writes[#writes + 1] = { vm = vm.vm, slot = vm.infoSlot, orig = origInfo, value = info, name = "Info" }
                end
                if origAnims ~= anims then
                    wp(vm.animSlot, anims)
                    writes[#writes + 1] = { vm = vm.vm, slot = vm.animSlot, orig = origAnims, value = anims, name = "_viewmodel_animations" }
                end
                wp(vm.loadedSlot, 0)
                reloads[#reloads + 1] = { vm = vm.vm, slot = vm.loadedSlot, orig = origLoaded, name = "_animations_loaded" }
                matched += 1
            end
        end
    end
    if matched == 0 then return nil, "viewmodel fields not writable", false end
    return { writes = writes, reloads = reloads, noop = #writes == 0 }
end

-- Cheap check (no heap scan): the slots still hold what we wrote and still carry our keys.
function VmAnim.stillApplied(ov)
    if not ov or type(ov) ~= "table" then return false end
    if ov.noop then return true end
    local writes = ov.writes
    if type(writes) ~= "table" or #writes == 0 then return false end
    for i = 1, #writes do
        local w = writes[i]
        if not okp(w.slot) or rp(w.slot) ~= w.value then return false end
        if w.name and not Defs.slotIs(w.slot, w.name) then return false end
    end
    local reloads = ov.reloads
    if type(reloads) == "table" then
        for i = 1, #reloads do
            local r = reloads[i]
            if not okp(r.slot) or not Defs.slotIs(r.slot, r.name or "_animations_loaded") then return false end
        end
    end
    return true
end

function VmAnim.undoWith(ov, vms)
    if type(ov) ~= "table" then return 0 end
    local live = {}
    if type(vms) == "table" then
        for i = 1, #vms do live[vms[i].vm] = true end
    end
    local n = 0
    local writes = ov.writes
    if type(writes) == "table" then
        for i = #writes, 1, -1 do
            local w = writes[i]
            if okp(w.slot) and rp(w.slot) == w.value and (not w.name or Defs.slotIs(w.slot, w.name))
                and (not w.vm or live[w.vm]) then
                wp(w.slot, w.orig)
                n += 1
            end
        end
    end
    -- Force the game to reload the tracks for the restored definition on its next Update.
    local reloads = ov.reloads
    if type(reloads) == "table" then
        for i = #reloads, 1, -1 do
            local r = reloads[i]
            if okp(r.slot) and Defs.slotIs(r.slot, r.name or "_animations_loaded")
                and (not r.vm or live[r.vm]) then
                wp(r.slot, 0)
            end
        end
    end
    return n
end

function VmAnim.undo(ov)
    if type(ov) ~= "table" then return 0 end
    local writes = ov.writes
    if type(writes) ~= "table" or #writes == 0 then return 0 end
    return VmAnim.undoWith(ov, VmAnim.scan())
end

local Inv = { list = 0, searchedAt = -1000, wait = 30, suspect = false, ok = false, entries = {} }

local function cosField(entry, key)
    local sub = tfindTable(entry, key)
    if not sub then return "" end
    return tfindString(sub, "Name") or ""
end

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
            local e = {
                weapon = weapon, skin = "",
                charm = cosField(entry, "Charm"),
                finisher = cosField(entry, "Finisher"),
            }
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
    local eq = { charm = {}, finisher = {} }
    local seen = { charm = {}, finisher = {} }
    for i = 1, #Inv.entries do
        local e = Inv.entries[i]
        if wset[e.weapon] then
            inv[e.weapon] = true
            local cosmetic = e.skin
            if cosmetic == e.weapon then cosmetic = "" end
            setEquipped(e.weapon, cosmetic, changed, "inventory")
            for _, kind in ipairs({ "charm", "finisher" }) do
                local name = e[kind]
                if name and name ~= "" and name ~= "(default)" and not seen[kind][name] then
                    seen[kind][name] = true
                    eq[kind][#eq[kind] + 1] = name
                end
            end
        end
    end
    S.invWeapons = inv
    table.sort(eq.charm)
    table.sort(eq.finisher)
    -- The swap is resolved by the equipped item's name, so a desired swap whose source is
    -- not carried by any weapon can never show up in game. Drop it once the inventory read
    -- is known-good, so the tab never keeps a dead pick pretending to be applied.
    local removed = false
    for _, kind in ipairs({ "charm", "finisher" }) do
        for from in pairs(S.cos.desired[kind]) do
            if not seen[kind][from] then
                S.cos.desired[kind][from] = nil
                removed = true
                log("%s %s is not equipped on any weapon - swap dropped", kind, from)
            end
        end
    end
    if removed then
        saveCos()
        S.desiredChanged = true
        S.uiDirty = true
    end
    local cur = S.cos.equipped or { charm = {}, finisher = {} }
    local same = #cur.charm == #eq.charm and #cur.finisher == #eq.finisher
    if same then
        for _, kind in ipairs({ "charm", "finisher" }) do
            for j = 1, #eq[kind] do
                if cur[kind][j] ~= eq[kind][j] then same = false break end
            end
        end
    end
    if not same then
        S.cos.equipped = eq
        S.uiDirty = true
        log("equipped cosmetics: %d charm(s), %d finisher(s)", #eq.charm, #eq.finisher)
    end
end

local function observeHeld(changed)
    local ws = game:GetService("Workspace")
    local fp = findChild(findChild(ws and ws.Address or 0, "ViewModels"), "FirstPerson")
    local raw = kids(fp)
    if not raw then
        S.heldWeapon = nil
        return false
    end
    -- FirstPerson holds the live first-person viewmodel's Model children (arms, ItemVisual,
    -- attachments). Their addresses change the moment the game parents a different
    -- ClientViewModel there: weapon switch, spawn, arena rebuild. That is the cheap signal
    -- to rescan for the new ViewModelAnimator instead of waiting on a slow timer.
    local sig = tostring(#raw)
    for i = 1, #raw do sig = sig .. ":" .. tostring(raw[i]) end
    if sig == S.fpSig then return false end
    S.fpSig = sig
    S.fpHeld = #raw > 0
    local wset = {}
    for i = 1, #S.weapons do wset[S.weapons[i]] = true end
    local list = children(fp)
    local heldNow = nil
    for i = 1, #list do
        local name = list[i].name
        local a = string.find(name, " - ", 1, true)
        if a then
            local b = string.find(name, " - ", a + 3, true)
            local weapon = b and string.sub(name, a + 3, b - 1) or string.sub(name, a + 3)
            if not heldNow and weapon ~= "" then heldNow = weapon end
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
    -- Model.Name = "<player> - <weapon> - <skin>": the middle segment is the weapon in hand.
    -- nil means nothing is held (lobby, holstered, or between weapons).
    S.heldWeapon = heldNow
    S.heldChanged = true
    if #raw == 0 then return false end
    if CFG.animSwap and not CFG.defFields then S.animNeedScan = true end
    return true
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
    pcall(Cos.watchCleanup)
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
        local ap = S.applied[w]
        if not ap or ap.skin ~= skin then return false end
        -- An "on" pick is only settled once its redirect record (per-instance animation swap or
        -- the legacy definition swap) is live. Otherwise the UI would flash the model-only badge
        -- while the redirect is still loading.
        if CFG.defFields then
            local ov = S.over[w]
            if not ov or ov.kind ~= "def" or ov.skin ~= skin or ov.stale then return false end
        elseif CFG.defSwap then
            local ov = S.over[w]
            if not ov or ov.skin ~= skin or ov.stale then return false end
        elseif CFG.animSwap then
            local ov = S.over[w]
            if ov then
                if ov.skin ~= skin or ov.stale then return false end
            elseif S.animScan and S.animScan.world == (S.world or 0) then
                -- No viewmodel for this weapon was found yet: there is nothing to redirect
                -- until the player actually holds it, so it must not hold the tool in "settling".
                for i = 1, #S.animScan.list do
                    if S.animScan.list[i].name == w then return false end
                end
            end
        end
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
    S.lastSwap = {}
    S.partialRestore = {}
    S.retry = {}
    S.defRetry = {}
    S.defFails = {}
    S.cos.applied = { charm = {}, finisher = {} }
    S.cos.equipped = { charm = {}, finisher = {} }
    S.cos.retry = {}
    S.cos.cache = {}
    S.root = nil
    S.offsetsOk = false
    S.loadedOk = false
    S.defIndex = nil
    S.defPreloaded = nil
    S.defRefs = nil
    S.animInfo = {}
    S.animScan = nil
    S.animProbeAt = nil
    S.animRefreshAt = nil
    S.animLogAt = nil
    S.donors = nil
    S.donorSearched = nil
    S.donorsAt = 0
    S.verifyAt = nil
    S.verifySet = nil
    S.unsafe = {}
    S.equipped = {}
    S.invWeapons = {}
    S.folders = {}
    S.fpSig = nil
    S.fpHeld = nil
    S.animNeedScan = nil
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
    S.quietSince = nil
    if isfile(journalPath()) then pcall(delfile, journalPath()) end
    if isfile(cosStatePath()) then pcall(delfile, cosStatePath()) end
end

-- True once the current world (same datamodel + asset root + viewmodels root) has stayed
-- put for CFG.writeHold seconds. The character is checked separately after the hold: its
-- respawn (common while a 1v1 arena loads) must not restart the countdown, or every respawn
-- costs another full writeHold before picks can be applied.
local function worldQuiet(now)
    local r = S.root
    if gameLoading() or not r or not stillValid(r) then
        S.quietKey, S.quietAt, S.quietSince = nil, nil, nil
        return false, 0
    end
    -- Re-arm the hold whenever the weapons/viewmodels vector changes. Between matches the
    -- arena can rebuild models while the DataModel, JobId and asset root all stay identical,
    -- so the world-only key never restarted the hold and writes landed mid-rebuild.
    -- Re-arming is limited to the first writeHold seconds of the world: arena rebuilds are a
    -- burst right after a load, while lobby churn on the same vectors can go on forever and
    -- must never postpone the first write indefinitely.
    local hw, hv = readVec(r.weapons), readVec(r.viewmodels)
    local arena = hw and hv and string.format("%x:%x:%x:%x", hw.b, hw.e, hv.b, hv.e) or "?"
    local key = string.format("%x:%x:%x|%s", game.Address or 0, r.assets, r.viewmodels, arena)
    if S.quietSince == nil then S.quietSince = now end
    if not S.quietAt then S.quietAt = now end
    if key ~= S.quietKey then
        S.quietKey = key
        if now - S.quietSince < CFG.writeHold then S.quietAt = now end
    end
    local left = CFG.writeHold - (now - S.quietAt)
    if left > 0 then return false, left end
    -- A missing or dead character is checked AFTER the hold and never restarts the
    -- countdown: respawning while a 1v1 arena loads is normal and must not cost another
    -- full writeHold.
    local lp = Players.LocalPlayer
    local ch = lp and lp.Character
    if not ch or not ch.Parent then return false, 0 end
    local hrp = ch:FindFirstChild("HumanoidRootPart")
    local hum = ch:FindFirstChildOfClass("Humanoid")
    if not hrp or not hum or (hum.Health or 0) <= 0 or hrp.Parent ~= ch or hum.Parent ~= ch then
        return false, 0
    end
    return true, 0
end

-- Boot gate: a fresh instance (manual load or queued teleport reload) touches nothing in
-- the client or memory until CFG.bootHold has passed AND the local player has a live
-- character in the server. Core.scan was where the 18:43:10 freeze stopped: the reloaded
-- chunk loaded ~2.5 s after the join and its first tick reached Core.scan() before the
-- client had finished loading the new server.
local function bootReady()
    local ok, ready = pcall(function()
        local lp = Players.LocalPlayer
        if not lp then return false end
        local ch = lp.Character
        if not ch or not ch.Parent then return false end
        local hrp = ch:FindFirstChild("HumanoidRootPart")
        local hum = ch:FindFirstChildOfClass("Humanoid")
        if not hrp or not hum or (hum.Health or 0) <= 0 then return false end
        return true
    end)
    return ok and ready == true
end

-- Seed candidates for Defs.harvestOwners. getgc(name) is a full heap scan and occasionally
-- returns no usable hits for a single skin name (seen live: "10B Visits" found 0 candidates on
-- one reload and 468 names on the next, costing a 15 s retry). Weapon names are referenced by
-- far more tables (Assault Rifle ~100 hits vs ~10 for a skin), so try a few candidates in
-- order: weapons first (definition index), then weapon-folder skins and other skins (shop
-- registry / owner map).
local function harvestSeedList(needLearn)
    local out, seen = {}, {}
    local function add(s)
        if type(s) == "string" and s ~= "" and not seen[s] then
            seen[s] = true
            out[#out + 1] = s
        end
    end
    local function addWeapons()
        for i = 1, #S.weapons do add(S.weapons[i]) end
    end
    local function addFolderSkins()
        for i = 1, #S.skins do
            local si = S.skins[i]
            if si.weapon ~= "" and si.folder == si.weapon then add(si.name) end
        end
    end
    local function addSkins()
        for i = 1, #S.skins do
            local si = S.skins[i]
            if si.weapon ~= "" then add(si.name) end
        end
    end
    if needLearn then
        addFolderSkins()
        addSkins()
        addWeapons()
    else
        addWeapons()
        addFolderSkins()
        addSkins()
    end
    return out
end

local function harvestWithSeeds(maxTries, needLearn)
    local seeds = harvestSeedList(needLearn)
    local n, learned, used = 0, 0, seeds[1]
    for i = 1, math.min(#seeds, maxTries or 3) do
        local a, b = Defs.harvestOwners(seeds[i])
        n, learned, used = a or 0, b or 0, seeds[i]
        if n > 0 and (not needLearn or learned > 0) then break end
    end
    return n, used, learned
end

-- True while the pointer is touching the open window (drag, click, hover movement), plus
-- a short tail so a quick release doesn't wake a blocking scan mid-gesture. Capped at 8s
-- of continuous deferral so picks still reconcile during long menu sessions.
local function uiInteracting(now)
    local t = S.uiTouchAt
    if not t then return false end
    if now - t > 0.6 then
        S.uiDeferFrom = nil
        return false
    end
    if not S.uiDeferFrom then S.uiDeferFrom = now end
    if now - S.uiDeferFrom > 8 then
        S.uiDeferFrom = now
        return false
    end
    return true
end

local function tick()
    S.phase = "tick:start"
    if S.parkUntil then
        if os.clock() < S.parkUntil then return end
        S.parkUntil = nil
    end
    if not S.bootGateDone then
        local bootNow = os.clock()
        if S.bootUntil == nil then
            S.bootAt = bootNow
            S.bootUntil = bootNow + CFG.bootHold
        end
        if S.bootSig == nil then S.bootSig = S.tickSig or sigNow() end
        if bootNow < S.bootUntil then
            S.phase = "tick:boot"
            S.parkUntil = S.bootUntil
            return
        end
        -- The world moved while the hold was counting (server swap / client still landing):
        -- restart the short hold against the new fingerprint instead of scanning a half-built
        -- world. S.tickSig is the fingerprint captured for this tick.
        local curSig = S.tickSig or sigNow()
        if S.bootSig ~= nil and curSig ~= nil and curSig ~= S.bootSig then
            S.bootAt, S.bootSig = bootNow, curSig
            S.bootUntil = bootNow + CFG.bootHold
            S.parkUntil = S.bootUntil
            S.phase = "tick:boot"
            return
        end
        if not bootReady() then
            S.phase = "tick:boot-wait"
            setStatus(true, "waiting for your character to spawn...")
            return
        end
        S.bootGateDone = true
        probeFast32()
        log("boot gate open %.1fs after boot", bootNow - (S.bootAt or bootNow))
    end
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
            -- Park the whole loop: no game reads at all while the client swaps servers.
            S.parkUntil = os.clock() + CFG.writeHold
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
            S.world, S.job, S.place = dm, job, place
            -- Freeze fix: the tick that detects the new world used to resolve the asset
            -- root and run Core.scan right there, while Roblox was still loading the
            -- server. Bridge reads during that window wedged the VM (18:03:33, 18:18:04
            -- traces both stop the instant the new world was touched). Re-arm the boot
            -- gate and park everything until the hold passes and a character exists.
            S.bootAt = os.clock()
            S.bootUntil = S.bootAt + CFG.bootHold
            S.bootGateDone = false
            S.bootSig = sigNow()
            S.parkUntil = S.bootUntil
            log("new game world: parked %.1fs while the client settles", CFG.bootHold)
            return
        end
        S.world, S.job, S.place = dm, job, place
    end

    local now = os.clock()
    -- The LuaVM is single-threaded: every getgc() below freezes RenderStepped (and with it
    -- the Drawing window) for 1-1.5s. While the pointer is on the window, stay out of the
    -- blocking scans; the next tick 0.1s later retries once the gesture is over.
    if uiInteracting(now) then
        S.phase = "tick:ui-defer"
        return
    end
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

    S.phase = "tick:harvest"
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
            local n, usedSeed = harvestWithSeeds(4, true)
            log("skin list read from %s: %d entries", tostring(usedSeed), n)
            S.harvestFailed = n == 0
            if n > 0 then
                if unknown > 0 then
                    -- Names the harvest still could not place stay out of S.learned so the
                    -- next pass retries them; writing a "?" marker made them permanent fails.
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
    if (CFG.defSwap or CFG.imgSwap or CFG.defFields) and not S.defIndex and not S.ownersRetryAt and now - (S.defIndexAt or -100) >= 8 and #S.skins > 0 then
        local seed = nil
        for i = 1, #S.skins do
            local si = S.skins[i]
            if si.weapon ~= "" then seed = si.name break end
        end
        if seed then
            S.defIndexAt = now
            local n = harvestWithSeeds(4, false)
            if n > 0 and S.defIndex then
                log("definition index: %d names", n)
            else
                S.defIndex = nil
            end
            -- Let the UI render a frame between this getgc scan and the prewarm scans.
            return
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
                    -- Always allowed: the inventory also tells us which charm and finisher
                    -- each weapon carries, which is the source list of those tabs.
                    timed("inventory read (prewarm)", readInventory, true)
                    -- One blocking scan per tick: leave a render slot before the donor build.
                    if not S.donors then return end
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
    S.phase = "tick:inventory"
    if now - T.invAt >= (calm and 1.5 or 0.5) then
        T.invAt = now
        if timed("inventory read", readInventory, true) then observeInventory(changed) else S.invWeapons = {} end
    end
    observeHeld(changed)
    if S.heldChanged then
        -- Weapon switched / holstered / spawned: retry picks that were deferred.
        S.heldChanged = nil
        force = true
    end
    if S.animNeedScan then force = true end
    for i = 1, #changed do
        local w = changed[i]
        S.defFails[w] = nil
        if S.desired[w] then
            -- Equipped/held inventory moved: the viewmodel for this weapon may be brand new.
            S.defRetry[w] = nil
            S.animScan = nil
            S.animProbeAt = nil
            force = true
        end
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
            if S.stopReq or S.heldWeapon ~= q.weapon then
                Core.restore(q.weapon)
                writeJournal()
                setStatus(true, "%s restored", q.weapon)
            else
                -- In hand: let reconcile drop it the moment the weapon is holstered.
                S.desiredChanged = true
            end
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
            if vset[w] and ov.kind ~= "anim" and ov.kind ~= "def" and #ov.writes > 0 and os.clock() - (ov.verifiedAt or 0) > 8 then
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

    S.phase = "tick:reconcile"
    if force or desiredChanged or now - T.recAt >= (calm and 3 or 0.5) then
        T.recAt = now
        if now - (T.cosAt or 0) >= 8 then
            T.cosAt = now
            timed("cosmetics scan", Cos.scan)
        end
        if timed("cosmetics reconcile", Cos.reconcile, force or desiredChanged) then writeJournal() end
        timed("reconcile", Core.reconcile, force or desiredChanged)
        S.picksPending = false
    end
    S.phase = "tick:done"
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


-- ===== rivals skinchanger UI — Purrly Saviour full look on the green format (660x438) =====
-- Green original geometry (660x438): title top-left, nav tabs across the top, flat
-- category row, two list panes, one full-width pane for the other tabs, footer
-- enabled/search/favs/restore/clear all, divider + 2-line status strip.
-- Dressed exactly like Purrly's Saviour window: square corners everywhere, flat
-- charcoal surface, 1px grey outlines, soft violet outer glow, title + full-width
-- outlined tab strip + flat sub-tab row (active item in violet), fieldset group
-- boxes with the group name sitting in the top border, 10x10 square checkboxes,
-- dark flat fields, violet-tinted selection rows and solid-violet primary buttons.
-- Crisp pixel font throughout (Drawing.Fonts.UI, 7px advance, Size 13, no outline).
-- The Ranks tab drives the Rank Visualizer (getvexor.fyi offsets + local GUI visible byte).
-- The installer runs as its own function so its locals do not count against the main chunk's
-- 200-simultaneous-locals budget.
local function __installUI()
    local R
    local TABS = { "skins", "charms", "finishers", "spoof", "ranks", "settings" }
    local SKIN_CATS = { "All", "Rifles", "Marksman", "Shotguns", "Pistols", "Heavy", "Melee", "Utility" }
    local TAB_SKINS, TAB_CHARMS, TAB_FINISHERS, TAB_SPOOF, TAB_RANKS, TAB_SETTINGS = 1, 2, 3, 4, 5, 6
    local CONTROLS = { "Gamepad", "Touch", "VR", "MouseKeyboard" }

    local WIN_W, WIN_H = 660, 438
    local CHAR_W, FONT_SZ = 7, 13
    local TITLE_Y = 9               -- title text y (glyphs +9..+22)
    local TB_X, TB_Y, TB_W, TB_H = 14, 27, 632, 25  -- Purrly outlined tab strip
    local CAT_Y = 58                -- Purrly flat sub-tab row (text y)
    local PANE_Y, PANE_H = 82, 248  -- fieldset panes: group name sits in the top border
    local LEFT_X, LEFT_W = 14, 206
    local RIGHT_X, RIGHT_W = 232, 414
    local FULL_X, FULL_W = 14, 632
    local ROWS_TOP, ROW_STEP, ROW_H, N_ROWS = 106, 18, 18, 12
    local FOOT_Y, BTN_H = 346, 24
    local RIGHT_EDGE = 646
    local DIVIDER_Y = 392
    local STATUS_Y = 400
    local SEARCH_X, SEARCH_W, SEARCH_H = 104, 200, 24
    local FAVS_X, FAVS_W = 312, 48
    local BOX_W = 140
    local RANK_URL = "https://getvexor.fyi/offsets.json"
    local RANK_DEFAULT_OFFSET = 837

    -- Purrly Saviour palette: neutral charcoal + one violet accent family (no second colour).
    local PAL = {
        black = { 0, 0, 0 },
        surface = { 22, 22, 26 },    -- window + pane fill
        inset = { 15, 15, 18 },      -- tab strip / empty checkbox hole
        panel = { 30, 30, 35 },      -- popup face
        field = { 36, 36, 36 },      -- Saviour t36 input fill
        btn = { 46, 46, 52 },
        gray60 = { 60, 60, 60 },
        gray75 = { 75, 75, 75 },
        gray80 = { 80, 80, 80 },
        hair = { 48, 48, 48 },
        rowHover = { 40, 40, 48 },
        t120 = { 118, 118, 126 },    -- idle nav tabs / sub-tabs
        t150 = { 150, 150, 150 },
        t160 = { 160, 160, 160 },
        t220 = { 220, 220, 220 },
        white = { 255, 255, 255 },
        accent = { 168, 158, 240 },  -- Purrly soft lavender (secondary colour)
        accentHi = { 222, 214, 255 }, -- pale whitish-lavender for active labels
        accentBg = { 56, 52, 80 },   -- muted violet-grey selection tint
        onAccent = { 16, 14, 28 },
        glowW = { 246, 243, 255 },   -- halo near the edge: whitish lavender
        glow = { 180, 168, 246 },    -- halo outer falloff: soft violet
        warn = { 232, 178, 86 },
        bad = { 240, 96, 112 },
    }

    R = {
        spool = {}, tpool = {}, smade = 0, tmade = 0,       -- Drawing pools (Square / Text)
        sn = 0, tn = 0, sframe = 0, tframe = 0,             -- cursors + frame stamps
        alpha = 0, tab = TAB_SKINS, scat = 1,
        keys = {}, inputsById = {},
        curCombo = nil, popup = nil, popupPick = nil,
        focusInput = nil, focusCursor = 0,
        capAt = 0, capturing = false, now = 0,
        mx = 0, my = 0, down = false, down2 = false, clicked = false, clicked2 = false,
        viewW = 1920, viewH = 1080,
        wpage = 1, spage = 1, wpages = 1, spages = 1,
        lrows = {}, rrows = {}, str = { status = {} },
        menuYOff = 8, pendingToggle = false,
        rel = false, ox = 0, oy = 0, gA = 1,
    }
    R.rank = {
        enabled = false, offset = RANK_DEFAULT_OFFSET, offsetSrc = "default", fetching = false,
        fetchedAt = 0, fetchErr = nil, tried = false, inDuel = false, seen = 0, written = 0,
        steps = 0, lastAt = 0, lastErr = nil,
    }
    UI.rowsVis = N_ROWS
    UI.winH = WIN_H
    UI.capturing = false
    UI.hover = nil

    -- Purrly halo gradient: whitish lavender near the frame, softening out to pale violet.
    function R.glow(f)
        local w, g = PAL.glowW, PAL.glow
        local m = f * f
        return {
            math.floor(w[1] + (g[1] - w[1]) * m + 0.5),
            math.floor(w[2] + (g[2] - w[2]) * m + 0.5),
            math.floor(w[3] + (g[3] - w[3]) * m + 0.5),
        }
    end
    -- Precomputed halo rings. Drawing.Color is cached by table identity in R.rect/R.out:
    -- Color3 equality is false even for identical values on Matcha, so fresh colour
    -- tables every frame would rewrite Color on every pooled shape each tick.
    R.haloWin, R.haloWing = {}, {}
    for i = 1, 22 do R.haloWin[i] = R.glow(i / 22) end
    for i = 1, 16 do R.haloWing[i] = R.glow(i / 16) end

    -- ════════════════════════════════════════════════════════════════════════
    -- DRAWING PRIMITIVES (pooled; items not redrawn this frame are hidden once)
    -- All coordinates are window-local while R.rel is true, screen coordinates otherwise.
    -- ════════════════════════════════════════════════════════════════════════
    local function nextSquare()
        R.sn += 1
        local it = R.spool[R.sn]
        if not it then
            local d = Drawing.new("Square")
            d.Filled = true
            d.ZIndex = 60
            d.Visible = false
            UI.items[#UI.items + 1] = { d = d } -- finalize() removes every pooled object on stop
            it = { d = d, page = 0, vis = false, x = false, y = false, w = false, h = false,
                   col = nil, a = -1, z = -1, mode = 0, th = -1, corner = 0 }
            R.spool[R.sn] = it
            if R.sn > R.smade then R.smade = R.sn end
        end
        it.page = R.sframe
        return it
    end

    local function nextText()
        R.tn += 1
        local it = R.tpool[R.tn]
        if not it then
            local d = Drawing.new("Text")
            d.Text = ""
            d.Font = Drawing.Fonts and Drawing.Fonts.UI or 0
            d.Center = false
            d.Outline = false
            d.Transparency = 1
            d.ZIndex = 63
            d.Size = FONT_SZ
            d.Visible = false
            UI.items[#UI.items + 1] = { d = d } -- finalize() removes every pooled object on stop
            it = { d = d, page = 0, vis = false, x = false, y = false, col = nil, a = -1, z = -1, txt = nil }
            R.tpool[R.tn] = it
            if R.tn > R.tmade then R.tmade = R.tn end
        end
        it.page = R.tframe
        return it
    end

    local function flushPools()
        for i = 1, R.smade do
            local it = R.spool[i]
            if it.page ~= R.sframe and it.vis then
                it.vis = false
                it.d.Visible = false
            end
        end
        for i = 1, R.tmade do
            local it = R.tpool[i]
            if it.page ~= R.tframe and it.vis then
                it.vis = false
                it.d.Visible = false
            end
        end
    end

    -- Filled rect; a = 1 opaque (Matcha Drawing.Transparency scales like alpha here)
    function R.rect(x, y, w, h, c, a, z, corner)
        if R.rel then x += R.ox y += R.oy end
        a = (a or 1) * R.gA
        local it = nextSquare()
        if it.mode ~= 1 then it.mode = 1 it.d.Filled = true end
        if it.x ~= x or it.y ~= y then it.x, it.y = x, y it.d.Position = Vector2.new(x, y) end
        if it.w ~= w or it.h ~= h then it.w, it.h = w, h it.d.Size = Vector2.new(w, h) end
        if it.col ~= c then it.col = c it.d.Color = Color3.fromRGB(c[1], c[2], c[3]) end
        if it.a ~= a then it.a = a it.d.Transparency = a end
        z = z or 60
        if it.z ~= z then it.z = z it.d.ZIndex = z end
        corner = corner or 0
        if it.corner ~= corner then
            it.corner = corner
            pcall(function() it.d.Corner = corner end)
        end
        if not it.vis then it.vis = true it.d.Visible = true end
        return it
    end

    -- Unfilled rect outline (1px hairline borders)
    function R.out(x, y, w, h, c, a, z, thick, corner)
        if R.rel then x += R.ox y += R.oy end
        a = (a or 1) * R.gA
        local it = nextSquare()
        if it.mode ~= 2 then it.mode = 2 it.d.Filled = false end
        if it.x ~= x or it.y ~= y then it.x, it.y = x, y it.d.Position = Vector2.new(x, y) end
        if it.w ~= w or it.h ~= h then it.w, it.h = w, h it.d.Size = Vector2.new(w, h) end
        if it.col ~= c then it.col = c it.d.Color = Color3.fromRGB(c[1], c[2], c[3]) end
        if it.a ~= a then it.a = a it.d.Transparency = a end
        thick = thick or 1
        if it.th ~= thick then it.th = thick it.d.Thickness = thick end
        z = z or 59
        if it.z ~= z then it.z = z it.d.ZIndex = z end
        corner = corner or 0
        if it.corner ~= corner then
            it.corner = corner
            pcall(function() it.d.Corner = corner end)
        end
        if not it.vis then it.vis = true it.d.Visible = true end
        return it
    end

    -- Crisp pixel text: ProggyClean bitmap (Fonts.UI), no black Outline, integer positions.
    -- Glyphs land at Position.Y + 2..+9 (caps), +1..+9 (ascenders), +10..+12 (descenders).
    function R.text(x, y, s, c, a, z)
        if R.rel then x += R.ox y += R.oy end
        x = math.floor(x + 0.5)
        y = math.floor(y + 0.5)
        a = (a or 1) * R.gA
        local it = nextText()
        if it.x ~= x or it.y ~= y then it.x, it.y = x, y it.d.Position = Vector2.new(x, y) end
        if it.txt ~= s then it.txt = s it.d.Text = s end
        if it.col ~= c then it.col = c it.d.Color = Color3.fromRGB(c[1], c[2], c[3]) end
        if it.a ~= a then it.a = a it.d.Transparency = a end
        z = z or 63
        if it.z ~= z then it.z = z it.d.ZIndex = z end
        if not it.vis then it.vis = true it.d.Visible = true end
        return it
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- TEXT METRICS: ProggyClean is strictly monospaced, 7px per character at Size 13.
    -- ════════════════════════════════════════════════════════════════════════
    local function tw(s)
        return #tostring(s or "") * CHAR_W
    end
    R.tw = tw

    local function fit(s, maxW)
        s = tostring(s or "")
        local maxChars = math.floor(maxW / CHAR_W)
        if #s <= maxChars then return s end
        if maxChars <= 2 then return string.sub(s, 1, math.max(0, maxChars)) end
        return string.sub(s, 1, maxChars - 2) .. ".."
    end

    local function wrap(s, maxChars, maxLines)
        local out = {}
        s = string.gsub(tostring(s or ""), "\r", "")
        s = string.gsub(s, "\n", " | ")
        while #s > 0 and #out < maxLines do
            if #s <= maxChars then out[#out + 1] = s break end
            local cut = maxChars
            for i = maxChars, math.max(2, maxChars - 20), -1 do
                if string.sub(s, i, i) == " " then cut = i break end
            end
            out[#out + 1] = string.sub(s, 1, cut)
            s = string.gsub(string.sub(s, cut + 1), "^%s+", "")
            if #out == maxLines and #s > 0 then
                local last = out[maxLines]
                out[maxLines] = string.sub(last, 1, math.max(1, maxChars - 2)) .. ".."
            end
        end
        return out
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- HIT TEST + KEY EDGES
    -- ════════════════════════════════════════════════════════════════════════
    function R.hit(x, y, w, h)
        if R.modal then return false end -- dropdown open: pointer belongs to the popup only
        if R.rel then x += R.ox y += R.oy end
        local mx, my = R.mx, R.my
        return mx >= x and mx < x + w and my >= y and my < y + h
    end

    function R.edge(vk)
        local down = iskeypressed(vk) == true
        local hit = down and not R.keys[vk]
        R.keys[vk] = down
        return hit
    end

    local VK_NAMES = {
        [0x08] = "Backspace", [0x09] = "Tab", [0x0D] = "Enter", [0x10] = "Shift", [0x11] = "Ctrl",
        [0x12] = "Alt", [0x13] = "Pause", [0x14] = "CapsLock", [0x1B] = "Escape", [0x20] = "Space",
        [0x21] = "PageUp", [0x22] = "PageDown", [0x23] = "End", [0x24] = "Home", [0x25] = "Left",
        [0x26] = "Up", [0x27] = "Right", [0x28] = "Down", [0x2C] = "PrintScreen", [0x2D] = "Insert",
        [0x2E] = "Delete", [0x5B] = "LWin", [0x5C] = "RWin", [0x90] = "NumLock", [0x91] = "ScrollLock",
        [0xA0] = "LShift", [0xA1] = "RShift", [0xA2] = "LCtrl", [0xA3] = "RCtrl", [0xA4] = "LAlt",
        [0xA5] = "RAlt", [0xBA] = ";", [0xBB] = "=", [0xBC] = ",", [0xBD] = "-", [0xBE] = ".",
        [0xBF] = "/", [0xC0] = "`", [0xDB] = "[", [0xDC] = "\\", [0xDD] = "]", [0xDE] = "'",
        [0x01] = "LMB", [0x02] = "RMB", [0x04] = "MMB", [0x05] = "XButton1", [0x06] = "XButton2",
    }
    for i = 1, 24 do VK_NAMES[0x6F + i] = "F" .. i end
    local function keyLabel(vk)
        if vk >= 0x41 and vk <= 0x5A then return string.char(vk) end
        if vk >= 0x30 and vk <= 0x39 then return string.char(vk) end
        return VK_NAMES[vk] or string.format("Key 0x%02X", vk or 0)
    end
    R.keyLabel = keyLabel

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

    local function startCapture()
        R.capturing = true
        R.capAt = R.now + 0.25
        R.focusInput = nil
        UI.capturing = true
        S.uiDirty = true
    end

    local function captureStep()
        if not R.capturing then return end
        if R.now < R.capAt then
            for i = 1, #CAPTURE_KEYS do R.edge(CAPTURE_KEYS[i]) end
            return
        end
        local hit = nil
        for i = 1, #CAPTURE_KEYS do
            local vk = CAPTURE_KEYS[i]
            if R.edge(vk) then hit = vk break end
        end
        if hit then
            R.capturing = false
            UI.capturing = false
            if hit ~= 0x1B then
                CFG.toggleKey = hit
                R.keys[hit] = true -- the freshly bound key must not toggle the menu
                if type(notify) == "function" then
                    pcall(notify, "Rivals Skins", "menu key set: " .. keyLabel(hit), 2)
                end
                log("menu key: %s (0x%02X)", keyLabel(hit), hit)
            else
                log("menu key capture cancelled")
            end
            saveUI()
            S.uiDirty = true
        end
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- PERSISTENCE
    -- ui.txt (9 numbers): x y 1 open sort rows key tab scat
    -- legacy 8 numbers (holiday UI): x y accent open 0 sort rows key
    -- ranks.txt: "1" / "0" rank visualizer enabled
    -- ════════════════════════════════════════════════════════════════════════
    function saveUI()
        pcall(writefile, CFG.dir .. "/ui.txt", string.format("%d %d 1 %d %d %d %d %d %d",
            math.floor(UI.x), math.floor(UI.y), UI.open and 1 or 0, UI.sortApplied and 1 or 0,
            N_ROWS, CFG.toggleKey, R.tab, R.scat))
    end

    function saveRanks()
        pcall(writefile, CFG.dir .. "/ranks.txt", R.rank.enabled and "1" or "0")
    end

    local function loadSaved()
        if not isfile(CFG.dir .. "/ui.txt") then return end
        local ok, text = pcall(readfile, CFG.dir .. "/ui.txt")
        if not ok or type(text) ~= "string" then return end
        local v = {}
        for n in string.gmatch(text, "%-?%d+") do v[#v + 1] = tonumber(n) end
        if #v < 2 then return end
        UI.x = math.clamp(v[1], -WIN_W + 80, 4000)
        UI.y = math.clamp(v[2], 0, 3000)
        local key
        if #v >= 9 then -- new layout: x y 1 open sort rows key tab scat
            UI.sortApplied = v[5] == 1
            key = v[7]
            if v[8] and v[8] >= 1 and v[8] <= #TABS then R.tab = math.floor(v[8]) end
            if v[9] and v[9] >= 1 and v[9] <= #SKIN_CATS then R.scat = math.floor(v[9]) end
        else -- legacy holiday layout: x y accent open 0 sort rows key
            UI.sortApplied = v[6] == 1
            key = v[8]
            R.tab, R.scat = TAB_SKINS, 1
        end
        if key and key > 0 and key < 255 then CFG.toggleKey = math.floor(key) end
    end

    local function loadRanks()
        if not isfile(CFG.dir .. "/ranks.txt") then return end
        local ok, text = pcall(readfile, CFG.dir .. "/ranks.txt")
        if ok and type(text) == "string" then
            R.rank.enabled = string.sub(text, 1, 1) == "1"
        end
    end
    -- Embedded preview metadata (generated by _build_hybrid.ps1 from the public rivals-skins data).
    -- Lets a first-time install resolve every skin/charm/finisher preview without a metadata download.
    local PV_META_SKINS = [==[
Assault Rifle	Standard	17160682738	assets/images/assault-rifle.png
Assault Rifle	10B Visits	122165086598560	assets/images/10b-visits.png
Assault Rifle	AK-47	17691132793	assets/images/ak-47.png
Assault Rifle	AKEY-47	80017496220683	assets/images/akey-47.png
Assault Rifle	Augmented Rifle	18770192853	assets/images/augmented-rifle.png
Assault Rifle	Boneclaw Rifle	100015754284323	assets/images/boneclaw-rifle.png
Assault Rifle	Drum Gun	111251887761435	assets/images/drum-gun.png
Assault Rifle	Gingerbread Augmented Rifle	85584922619813	assets/images/gingerbread-augmented-rifle.png
Assault Rifle	Glorious Assault Rifle	130669996688265	assets/images/glorious-assault-rifle.png
Assault Rifle	Pearl Rifle	135277426561503	assets/images/pearl-rifle.png
Assault Rifle	Phoenix Rifle	140228738718621	assets/images/phoenix-rifle.png
Assault Rifle	Gothic Rifle	124295777941178	assets/images/gothic-rifle.png
Assault Rifle	Reflex Rifle	105434430923230	assets/images/reflex-rifle.png
Battle Axe	Standard	93390542043222	assets/images/battle-axe.png
Battle Axe	Balloon Axe	102429983628211	assets/images/balloon-axe.png
Battle Axe	Ban Axe	111046431576859	assets/images/ban-axe.png
Battle Axe	Cerulean Axe	76353832683350	assets/images/cerulean-axe.png
Battle Axe	Glorious Battle Axe	87227212476138	assets/images/glorious-battle-axe.png
Battle Axe	Keyttle Axe	122117068984402	assets/images/keyttle-axe.png
Battle Axe	Mimic Axe	111717370450373	assets/images/mimic-axe.png
Battle Axe	Nordic Axe	80052264197135	assets/images/nordic-axe.png
Battle Axe	Street Sign	121743888148209	assets/images/street-sign.png
Battle Axe	The Shred	71234381808727	assets/images/the-shred.png
Battle Axe	Tiki Axe	87247443182820	assets/images/tiki-axe.png
Bow	Standard	17160802080	assets/images/bow.png
Bow	Balloon Bow	128957010941029	assets/images/balloon-bow.png
Bow	Bat Bow	108984987378619	assets/images/bat-bow.png
Bow	Beloved Bow	110219131386799	assets/images/beloved-bow.png
Bow	Compound Bow	17672234242	assets/images/compound-bow.png
Bow	Dream Bow	101089313144218	assets/images/dream-bow.png
Bow	Frostbite Bow	121895626623160	assets/images/frostbite-bow.png
Bow	Glorious Bow	84201415206621	assets/images/glorious-bow.png
Bow	Key Bow	122525140091212	assets/images/key-bow.png
Bow	Palm Bow	82899577710787	assets/images/palm-bow.png
Bow	Raven Bow	18766861627	assets/images/raven-bow.png
Burst Rifle	Standard	17160801983	assets/images/burst-rifle.png
Burst Rifle	Aqua Burst	18837670807	assets/images/aqua-burst.png
Burst Rifle	Bullpup Burst	74974560606812	assets/images/bullpup-burst.png
Burst Rifle	Electro Rifle	132227459821018	assets/images/electro-rifle.png
Burst Rifle	Glorious Burst Rifle	78517330608597	assets/images/glorious-burst-rifle.png
Burst Rifle	Keyst Rifle	78377522426003	assets/images/keyst-rifle.png
Burst Rifle	Pine Burst	132753732294083	assets/images/pine-burst.png
Burst Rifle	Pixel Burst	102648809593259	assets/images/pixel-burst.png
Burst Rifle	Sand Bullpup Burst	130731663986683	assets/images/sand-bullpup-burst.png
Burst Rifle	Spectral Burst	135012309412679	assets/images/spectral-burst.png
Burst Rifle	Shady Chicken Burst	134703354669459	assets/images/shady-chicken-burst.png
Chainsaw	Standard	17160801873	assets/images/chainsaw.png
Chainsaw	Blobsaw	17825963589	assets/images/blobsaw.png
Chainsaw	Buzzsaw	74057448201836	assets/images/buzzsaw.png
Chainsaw	Festive Buzzsaw	80811854818775	assets/images/festive-buzzsaw.png
Chainsaw	Glorious Chainsaw	122622447397834	assets/images/glorious-chainsaw.png
Chainsaw	Handsaws	18766864583	assets/images/handsaws.png
Chainsaw	Mega Drill	76663867023998	assets/images/mega-drill.png
Chainsaw	Sharksaw	136881251000627	assets/images/sharksaw.png
Crossbow	Standard	140211832612284	assets/images/crossbow.png
Crossbow	Arch Crossbow	94981733362451	assets/images/arch-crossbow.png
Crossbow	Campfire Crossbow	76911697867059	assets/images/campfire-crossbow.png
Crossbow	Crossbone	103469183638638	assets/images/crossbone.png
Crossbow	Frostbite Crossbow	101536997945363	assets/images/frostbite-crossbow.png
Crossbow	Glorious Crossbow	70875146419725	assets/images/glorious-crossbow.png
Crossbow	Harpoon Crossbow	107460405492001	assets/images/harpoon-crossbow.png
Crossbow	Pixel Crossbow	115931961841903	assets/images/pixel-crossbow.png
Crossbow	Violin Crossbow	74401302514014	assets/images/violin-crossbow.png
Crossbow	Spider Crossbow	127435004964157	assets/images/spider-crossbow.png
Daggers	Standard	91885384580845	assets/images/daggers.png
Daggers	Aces	139089881483398	assets/images/aces.png
Daggers	Bat Daggers	92001964015225	assets/images/bat-daggers.png
Daggers	Broken Hearts	74156924296351	assets/images/broken-hearts.png
Daggers	Cookies	114482325531769	assets/images/cookies.png
Daggers	Crystal Daggers	126221748659600	assets/images/crystal-daggers.png
Daggers	Glorious Daggers	76023189104485	assets/images/glorious-daggers.png
Daggers	Keynais	84562761142610	assets/images/keynais.png
Daggers	Paper Planes	84003122595879	assets/images/paper-planes.png
Daggers	Shurikens	135574097643275	assets/images/shurikens.png
Daggers	Starfish	114567820096083	assets/images/starfish.png
Daggers	Toaster	103344379002564	assets/images/toaster.png
Daggers	Cursed Daggers	118411124813458	assets/images/cursed-daggers.png
Daggers	Snowballs	73882605576092	assets/images/snowballs.png
Distortion	Standard	115712150398379	assets/images/distortion.png
Distortion	Bubble Distortion	73319804282513	assets/images/bubble-distortion.png
Distortion	Cyber Distortion	88995062151276	assets/images/cyber-distortion.png
Distortion	Electropunk Distortion	109544539643046	assets/images/electropunk-distortion.png
Distortion	Experiment D15	103446773933340	assets/images/experiment-d15.png
Distortion	Glorious Distortion	134722661973710	assets/images/glorious-distortion.png
Distortion	Magma Distortion	81103807698156	assets/images/magma-distortion.png
Distortion	Plasma Distortion	126813935337091	assets/images/plasma-distortion.png
Distortion	Sleighstortion	111242141481650	assets/images/sleighstortion.png
Energy Pistols	Standard	79471670126710	assets/images/energy-pistols.png
Energy Pistols	Apex Pistols	136156057859453	assets/images/apex-pistols.png
Energy Pistols	Enerkey Pistols	132955794587057	assets/images/enerkey-pistols.png
Energy Pistols	Glorious Energy Pistols	114418789647547	assets/images/glorious-energy-pistols.png
Energy Pistols	Hacker Pistols	140621407555872	assets/images/hacker-pistols.png
Energy Pistols	Hydro Pistols	115281889984097	assets/images/hydro-pistols.png
Energy Pistols	Hyperlaser Guns	106947526362970	assets/images/hyperlaser-guns.png
Energy Pistols	New Year Energy Pistols	126589959779039	assets/images/new-year-energy-pistols.png
Energy Pistols	Sol Pistols	115012735954576	assets/images/sol-pistols.png
Energy Pistols	Soul Pistols	72213738067158	assets/images/soul-pistols.png
Energy Pistols	Void Pistols	111278471262300	assets/images/void-pistols.png
Energy Rifle	Standard	110259279810005	assets/images/energy-rifle.png
Energy Rifle	Apex Rifle	88144772234151	assets/images/apex-rifle.png
Energy Rifle	Enerkey Rifle	80940171527853	assets/images/enerkey-rifle.png
Energy Rifle	Glorious Energy Rifle	72632815443247	assets/images/glorious-energy-rifle.png
Energy Rifle	Hacker Rifle	122816271917525	assets/images/hacker-rifle.png
Energy Rifle	Hydro Rifle	73690448730060	assets/images/hydro-rifle.png
Energy Rifle	New Year Energy Rifle	111446782522703	assets/images/new-year-energy-rifle.png
Energy Rifle	Sol Rifle	96272849525291	assets/images/sol-rifle.png
Energy Rifle	Soul Rifle	129351366788323	assets/images/soul-rifle.png
Energy Rifle	Void Rifle	95985016411441	assets/images/void-rifle.png
Energy Rifle	Arch Energy Rifle	102610226847610	assets/images/arch-energy-rifle.png
Energy Rifle	Enertree Rifle	120564832585302	assets/images/enertree-rifle.png
Exogun	Standard	17344796376	assets/images/exogun.png
Exogun	Exogourd	137140750597688	assets/images/exogourd.png
Exogun	Glorious Exogun	129125201034206	assets/images/glorious-exogun.png
Exogun	Midnight Festive Exogun	127612442529810	assets/images/midnight-festive-exogun.png
Exogun	Pearl Exogun	77698515863000	assets/images/pearl-exogun.png
Exogun	Ray Gun	18766861454	assets/images/ray-gun.png
Exogun	Repulsor	109263387714628	assets/images/repulsor.png
Exogun	Singularity	17676876756	assets/images/singularity.png
Exogun	Wondergun	17672060360	assets/images/wondergun.png
Exogun	Redman Exogun	74474414719419	assets/images/redman-exogun.png
Exogun	Gothic Exogun	88332782075679	assets/images/gothic-exogun.png
Fists	Standard	17160801745	assets/images/fists.png
Fists	Boxing Gloves	17672060486	assets/images/boxing-gloves.png
Fists	Brass Knuckles	106879679389340	assets/images/brass-knuckles.png
Fists	Crab Claws	127492118111080	assets/images/crab-claws.png
Fists	Festive Fists	102757458529795	assets/images/festive-fists.png
Fists	Fist	109585706680035	assets/images/fist.png
Fists	Fists of Hurt	140103672289959	assets/images/fists-of-hurt.png
Fists	Glorious Fists	112839297231399	assets/images/glorious-fists.png
Fists	Pirate Hook	116717593932616	assets/images/pirate-hook.png
Fists	Pumpkin Claws	90996407819750	assets/images/pumpkin-claws.png
Fists	Spy Gloves	117198095640784	assets/images/spy-gloves.png
Fists	Towerstone Fists	72219935395375	assets/images/towerstone-fists.png
Fists	Keylaws	83844459782832	assets/images/keylaws.png
Fists	Reflex Fists	124098536332508	assets/images/reflex-fists.png
Flamethrower	Standard	89455038280473	assets/images/flamethrower.png
Flamethrower	Bubblethrower	76812523297712	assets/images/bubblethrower.png
Flamethrower	Extinguisher	95815875434568	assets/images/extinguisher.png
Flamethrower	Glitterthrower	88920581735649	assets/images/glitterthrower.png
Flamethrower	Glorious Flamethrower	71676635953177	assets/images/glorious-flamethrower.png
Flamethrower	Jack O'Thrower	140280020818514	assets/images/jack-o-thrower.png
Flamethrower	Keythrower	130308634220965	assets/images/keythrower.png
Flamethrower	Lamethrower	18766862822	assets/images/lamethrower.png
Flamethrower	Pixel Flamethrower	17771752104	assets/images/pixel-flamethrower.png
Flamethrower	Rainbowthrower	102070206928252	assets/images/rainbowthrower.png
Flamethrower	Snowblower	128743586418880	assets/images/snowblower.png
Flare Gun	Standard	17160801627	assets/images/flare-gun.png
Flare Gun	Banana Flare	123589213761955	assets/images/banana-flare.png
Flare Gun	Dynamite Gun	18766865384	assets/images/dynamite-gun.png
Flare Gun	Firework Gun	17691132917	assets/images/firework-gun.png
Flare Gun	Glorious Flare Gun	115324763672074	assets/images/glorious-flare-gun.png
Flare Gun	Pocket Volcano	133260045254190	assets/images/pocket-volcano.png
Flare Gun	Vexed Flare Gun	116287930550049	assets/images/vexed-flare-gun.png
Flare Gun	Wrapped Flare Gun	135638020129378	assets/images/wrapped-flare-gun.png
Flashbang	Standard	17160801529	assets/images/flashbang.png
Flashbang	Camera	18766865640	assets/images/camera.png
Flashbang	Disco Ball	17672061796	assets/images/disco-ball.png
Flashbang	Glorious Flashbang	96760506528185	assets/images/glorious-flashbang.png
Flashbang	Lightbulb	125489177573287	assets/images/lightbulb.png
Flashbang	Pixel Flashbang	132815625474597	assets/images/pixel-flashbang.png
Flashbang	Shining Star	108392227354212	assets/images/shining-star.png
Flashbang	Skullbang	73796957224972	assets/images/skullbang.png
Flashbang	Sol	124026864365877	assets/images/sol.png
Freeze Ray	Standard	18429552328	assets/images/freeze-ray.png
Freeze Ray	Bubble Ray	18766865819	assets/images/bubble-ray.png
Freeze Ray	Cooler	117258208589940	assets/images/cooler.png
Freeze Ray	Glorious Freeze Ray	120211873831101	assets/images/glorious-freeze-ray.png
Freeze Ray	Gum Ray	121504417727123	assets/images/gum-ray.png
Freeze Ray	Spider Ray	136838810668332	assets/images/spider-ray.png
Freeze Ray	Temporal Ray	18429552503	assets/images/temporal-ray.png
Freeze Ray	Wrapped Freeze Ray	76183738050112	assets/images/wrapped-freeze-ray.png
Grappler	Standard	103255844976245	assets/images/grappler.png
Grappler	Arcade Claw	81529455948004	assets/images/arcade-claw.png
Grappler	Fishing Rod	86648406311812	assets/images/fishing-rod.png
Grappler	Genie Lamp	118514051859760	assets/images/genie-lamp.png
Grappler	Glorious Grappler	113576961532090	assets/images/glorious-grappler.png
Grappler	Lasso	77061966583531	assets/images/lasso.png
Grappler	Lifeguard Grappler	91214316625102	assets/images/lifeguard-grappler.png
Grappler	Web Shooters	96604638344437	assets/images/web-shooters.png
Grappler	Reindeer Ride	72167388538999	assets/images/reindeer-ride.png
Grenade	Standard	17160801411	assets/images/grenade.png
Grenade	Cuddle Bomb	116801887274189	assets/images/cuddle-bomb.png
Grenade	Dynamite	119066463640901	assets/images/dynamite.png
Grenade	Fizz Bomb	123256093694497	assets/images/fizz-bomb.png
Grenade	Frozen Grenade	96120996159611	assets/images/frozen-grenade.png
Grenade	Glorious Grenade	103034870490455	assets/images/glorious-grenade.png
Grenade	Jingle Grenade	97646859596860	assets/images/jingle-grenade.png
Grenade	Keynade	102785971311114	assets/images/keynade.png
Grenade	Soul Grenade	85903097459179	assets/images/soul-grenade.png
Grenade	Water Balloon	18766859819	assets/images/water-balloon.png
Grenade	Whoopee Cushion	17672062933	assets/images/whoopee-cushion.png
Grenade	Batnade	80166736095109	assets/images/batnade.png
Grenade	Reflex Grenade	140063190934116	assets/images/reflex-grenade.png
Grenade Launcher	Standard	17250453814	assets/images/grenade-launcher.png
Grenade Launcher	Balloon Launcher	137862701599991	assets/images/balloon-launcher.png
Grenade Launcher	Coconut Launcher	77621998397460	assets/images/coconut-launcher.png
Grenade Launcher	Gearnade Launcher	133756750612042	assets/images/gearnade-launcher.png
Grenade Launcher	Glorious Grenade Launcher	134130354519919	assets/images/glorious-grenade-launcher.png
Grenade Launcher	Skull Launcher	103257281022910	assets/images/skull-launcher.png
Grenade Launcher	Snowball Launcher	112349955391111	assets/images/snowball-launcher.png
Grenade Launcher	Swashbuckler	17821233828	assets/images/swashbuckler.png
Grenade Launcher	Uranium Launcher	18766860114	assets/images/uranium-launcher.png
Grenade Launcher	Mineralite Launcher	96751866939398	assets/images/mineralite-launcher.png
Gunblade	Standard	131231034374465	assets/images/gunblade.png
Gunblade	Boneblade	126327381608481	assets/images/boneblade.png
Gunblade	Crude Gunblade	126996645502136	assets/images/crude-gunblade.png
Gunblade	Elf's Gunblade	114103306647123	assets/images/elf-s-gunblade.png
Gunblade	Glorious Gunblade	88003799126136	assets/images/glorious-gunblade.png
Gunblade	Gunsaw	102700915422689	assets/images/gunsaw.png
Gunblade	Hyper Gunblade	134415898983004	assets/images/hyper-gunblade.png
Gunblade	Keyblade	117153249348040	assets/images/keyblade.png
Gunblade	Sharkbite	85479471132931	assets/images/sharkbite.png
Gunblade	Batblade	77137375179306	assets/images/batblade.png
Handgun	Standard	17160801282	assets/images/handgun.png
Handgun	Blaster	17821234554	assets/images/blaster.png
Handgun	Gingerbread Handgun	95881238590412	assets/images/gingerbread-handgun.png
Handgun	Glorious Handgun	85129427786041	assets/images/glorious-handgun.png
Handgun	Gumball Handgun	106890990556815	assets/images/gumball-handgun.png
Handgun	Hand Gun	18837670624	assets/images/hand-gun.png
Handgun	Pixel Handgun	82199841278177	assets/images/pixel-handgun.png
Handgun	Pumpkin Handgun	88495685924653	assets/images/pumpkin-handgun.png
Handgun	Sandgun	111746039012812	assets/images/sandgun.png
Handgun	Stealth Handgun	124919185835138	assets/images/stealth-handgun.png
Handgun	Towerstone Handgun	88654252790032	assets/images/towerstone-handgun.png
Handgun	Warp Handgun	102974911528828	assets/images/warp-handgun.png
Handgun	Reflex Handgun	102265971927882	assets/images/reflex-handgun.png
Jump Pad	Standard	79459600453621	assets/images/jump-pad.png
Jump Pad	Bounce House	71226436012588	assets/images/bounce-house.png
Jump Pad	Flamingo Floatie	127511599700842	assets/images/flamingo-floatie.png
Jump Pad	Glorious Jump Pad	71803398862947	assets/images/glorious-jump-pad.png
Jump Pad	Jolly Man	97375473537804	assets/images/jolly-man.png
Jump Pad	Shady Chicken Sandwich	86361684164972	assets/images/shady-chicken-sandwich.png
Jump Pad	Spider Web	84204578032332	assets/images/spider-web.png
Jump Pad	Trampoline	103567857194140	assets/images/trampoline.png
Katana	Standard	17160801158	assets/images/katana.png
Katana	Arch Katana	94679283541658	assets/images/arch-katana.png
Katana	Crystal Katana	88872493010693	assets/images/crystal-katana.png
Katana	Cutlass	77773371747122	assets/images/cutlass.png
Katana	Evil Trident	101234805269080	assets/images/evil-trident.png
Katana	Glorious Katana	75588958786035	assets/images/glorious-katana.png
Katana	Keytana	118899310989170	assets/images/keytana.png
Katana	Lightning Bolt	18768968241	assets/images/lightning-bolt.png
Katana	Linked Sword	83575725004177	assets/images/linked-sword.png
Katana	New Year Katana	102866488046710	assets/images/new-year-katana.png
Katana	Pixel Katana	127922483074145	assets/images/pixel-katana.png
Katana	Riptide Katana	136245206320139	assets/images/riptide-katana.png
Katana	Saber	17672062341	assets/images/saber.png
Katana	Stellar Katana	72617738655198	assets/images/stellar-katana.png
Katana	Swordfish	105748422389590	assets/images/swordfish.png
Knife	Standard	17160800983	assets/images/knife.png
Knife	Armature.001	104026327618871	assets/images/armature-001.png
Knife	Balisong	93303458333011	assets/images/balisong.png
Knife	Birthday Candle	74148583096733	assets/images/birthday-candle.png
Knife	Caladbolg	101180142582964	assets/images/caladbolg.png
Knife	Candy Cane	124021545052910	assets/images/candy-cane.png
Knife	Chancla	17672060795	assets/images/chancla.png
Knife	Glorious Knife	77448895595314	assets/images/glorious-knife.png
Knife	Karambit	18766863586	assets/images/karambit.png
Knife	Keylisong	100084654831857	assets/images/keylisong.png
Knife	Keyrambit	108512337101248	assets/images/keyrambit.png
Knife	Machete	84364955819899	assets/images/machete.png
Knife	Pencil	131450909376802	assets/images/pencil.png
Knife	Shark Tooth	124265657652842	assets/images/shark-tooth.png
Knife	Trophy Knife	78822531823097	assets/images/trophy-knife.png
Knife	Karambat	77250751309827	assets/images/karambat.png
Knife	Gothic Knife	100190669083085	assets/images/gothic-knife.png
Maul	Standard	81478141693597	assets/images/maul.png
Maul	Ban Hammer	126491383967029	assets/images/ban-hammer.png
Maul	Clown Hammer	95487416883384	assets/images/clown-hammer.png
Maul	Excalibur	81905348145140	assets/images/excalibur.png
Maul	Giant Popsicle	91916939347642	assets/images/giant-popsicle.png
Maul	Glorious Maul	125917253783002	assets/images/glorious-maul.png
Maul	Ice Maul	100001888078290	assets/images/ice-maul.png
Maul	Sleigh Maul	114892026951995	assets/images/sleigh-maul.png
Maul	Starforge Maul	113691709735527	assets/images/starforge-maul.png
Maul	Jeremiah	109379867345162	assets/images/jeremiah.png
Medkit	Standard	17160800734	assets/images/medkit.png
Medkit	Box of Chocolates	132421415091712	assets/images/box-of-chocolates.png
Medkit	Briefcase	18142172067	assets/images/briefcase.png
Medkit	Bucket of Candy	93791981490691	assets/images/bucket-of-candy.png
Medkit	Glorious Medkit	73358160718523	assets/images/glorious-medkit.png
Medkit	Ice Cream	131246559128209	assets/images/ice-cream.png
Medkit	Laptop	18770164868	assets/images/laptop.png
Medkit	Medkitty	125732280509514	assets/images/medkitty.png
Medkit	Milk & Cookies	99156135330432	assets/images/milk---cookies.png
Medkit	Sandwich	17838232333	assets/images/sandwich.png
Minigun	Standard	17250458611	assets/images/minigun.png
Minigun	Fighter Jet	70780739230558	assets/images/fighter-jet.png
Minigun	Glorious Minigun	84246894288637	assets/images/glorious-minigun.png
Minigun	Lasergun 3000	103437974285778	assets/images/lasergun-3000.png
Minigun	Pixel Minigun	18766861798	assets/images/pixel-minigun.png
Minigun	Pumpkin Minigun	77388785880854	assets/images/pumpkin-minigun.png
Minigun	Shark Minigun	89295703576175	assets/images/shark-minigun.png
Minigun	Wrapped Minigun	127077702465909	assets/images/wrapped-minigun.png
Molotov	Standard	109264750627289	assets/images/molotov.png
Molotov	Arch Molotov	96589300342777	assets/images/arch-molotov.png
Molotov	Campfire Stick	83823494489693	assets/images/campfire-stick.png
Molotov	Coffee	17672061538	assets/images/coffee.png
Molotov	Glorious Molotov	108930340066987	assets/images/glorious-molotov.png
Molotov	Hot Coals	110423024723304	assets/images/hot-coals.png
Molotov	Lava Lamp	79616583726432	assets/images/lava-lamp.png
Molotov	Ship In A Bottle	125699268308415	assets/images/ship-in-a-bottle.png
Molotov	Torch	115586189235552	assets/images/torch.png
Molotov	Vexed Candle	78128648928195	assets/images/vexed-candle.png
Molotov	Candelabra	96150153269171	assets/images/candelabra.png
Paintball Gun	Standard	17160853798	assets/images/paintball-gun.png
Paintball Gun	Boba Gun	18768830660	assets/images/boba-gun.png
Paintball Gun	Brain Gun	85970592668118	assets/images/brain-gun.png
Paintball Gun	Glorious Paintball Gun	86297318955856	assets/images/glorious-paintball-gun.png
Paintball Gun	Ketchup Gun	76083615050939	assets/images/ketchup-gun.png
Paintball Gun	Lemonade Gun	119390099120478	assets/images/lemonade-gun.png
Paintball Gun	Paintballoon Gun	100129918948246	assets/images/paintballoon-gun.png
Paintball Gun	Slime Gun	17672062472	assets/images/slime-gun.png
Paintball Gun	Snowball Gun	113685354916533	assets/images/snowball-gun.png
Permafrost	Standard	74353733133888	assets/images/permafrost.png
Permafrost	Glorious Permafrost	119977291442329	assets/images/glorious-permafrost.png
Permafrost	Ice Permafrost	83722160119335	assets/images/ice-permafrost.png
Permafrost	Permafrost.rbxm	77732280270853	assets/images/permafrost-rbxm.png
Permafrost	Permasand	108398272946629	assets/images/permasand.png
Permafrost	Snowman Permafrost	100890626643184	assets/images/snowman-permafrost.png
Permafrost	Starforge Permafrost	105290041968367	assets/images/starforge-permafrost.png
Permafrost	Temporal Permafrost	124975247676715	assets/images/temporal-permafrost.png
Permafrost	Xenofrost	97111256967007	assets/images/xenofrost.png
RPG	Standard	17160802243	assets/images/rpg.png
RPG	Cupcake Launcher	100541838356180	assets/images/cupcake-launcher.png
RPG	Firework Launcher	75233372670156	assets/images/firework-launcher.png
RPG	Glorious RPG	130506879885802	assets/images/glorious-rpg.png
RPG	Nuke Launcher	17672061995	assets/images/nuke-launcher.png
RPG	Pencil Launcher	106934516693548	assets/images/pencil-launcher.png
RPG	Pumpkin Launcher	94648176067808	assets/images/pumpkin-launcher.png
RPG	Rocket Launcher	116931956715309	assets/images/rocket-launcher.png
RPG	RPKEY	108438721125410	assets/images/rpkey.png
RPG	Spaceship Launcher	18766860860	assets/images/spaceship-launcher.png
RPG	Squid Launcher	130764310743404	assets/images/squid-launcher.png
RPG	Sundae Launcher	70578055340962	assets/images/sundae-launcher.png
RPG	DIY RPKEY	140603792070249	assets/images/diy-rpkey.png
Revolver	Standard	17160800299	assets/images/revolver.png
Revolver	Boneclaw Revolver	119174697609264	assets/images/boneclaw-revolver.png
Revolver	Cruise Revolver	72223124823807	assets/images/cruise-revolver.png
Revolver	Desert Eagle	17821234372	assets/images/desert-eagle.png
Revolver	Glorious Revolver	118135542031794	assets/images/glorious-revolver.png
Revolver	Keyvolver	87974031410344	assets/images/keyvolver.png
Revolver	Peppergun	124178691056979	assets/images/peppergun.png
Revolver	Peppermint Sheriff	95859403750768	assets/images/peppermint-sheriff.png
Revolver	Sheriff	18770192507	assets/images/sheriff.png
Riot Shield	Standard	121172272442833	assets/images/riot-shield.png
Riot Shield	Broken Surfboard	114987869792187	assets/images/broken-surfboard.png
Riot Shield	Door	79242603995428	assets/images/door.png
Riot Shield	Energy Shield	90215439337413	assets/images/energy-shield.png
Riot Shield	Glorious Riot Shield	132866851386509	assets/images/glorious-riot-shield.png
Riot Shield	Masterpiece	79914271483818	assets/images/masterpiece.png
Riot Shield	Sled	73881731607231	assets/images/sled.png
Riot Shield	Tombstone Shield	125895528641243	assets/images/tombstone-shield.png
Riot Shield	Arena Wall	93644415084045	assets/images/arena-wall.png
Satchel	Standard	82237471151891	assets/images/satchel.png
Satchel	Advanced Satchel	113860326910548	assets/images/advanced-satchel.png
Satchel	Bag o' Money	129192426700659	assets/images/bag-o--money.png
Satchel	Glorious Satchel	100521994805910	assets/images/glorious-satchel.png
Satchel	Lifeguard Satchel	105277357472003	assets/images/lifeguard-satchel.png
Satchel	Notebook Satchel	124817464748150	assets/images/notebook-satchel.png
Satchel	Pizza Box	99166555665247	assets/images/pizza-box.png
Satchel	Potion Satchel	76787046046890	assets/images/potion-satchel.png
Satchel	Suspicious Gift	76209303162814	assets/images/suspicious-gift.png
Scythe	Standard	17160800186	assets/images/scythe.png
Scythe	Anchor	18766866743	assets/images/anchor.png
Scythe	Bat Scythe	131711174838548	assets/images/bat-scythe.png
Scythe	Bug Net	115620701626004	assets/images/bug-net.png
Scythe	Cryo Scythe	119930754357379	assets/images/cryo-scythe.png
Scythe	Crystal Scythe	73971549402646	assets/images/crystal-scythe.png
Scythe	Glorious Scythe	115811939422419	assets/images/glorious-scythe.png
Scythe	Keythe	114560926055433	assets/images/keythe.png
Scythe	Palm Scythe	97379805071194	assets/images/palm-scythe.png
Scythe	Plastic Flamingo	112023194890462	assets/images/plastic-flamingo.png
Scythe	Sakura Scythe	133811689655966	assets/images/sakura-scythe.png
Scythe	Scythe of Death	17825996537	assets/images/scythe-of-death.png
Scythe	Gothic Pickaxe	85291165034948	assets/images/gothic-pickaxe.png
Scythe	Snowman Scythe	137985133454291	assets/images/snowman-scythe.png
Shorty	Standard	17160800091	assets/images/shorty.png
Shorty	Balloon Shorty	75590262133322	assets/images/balloon-shorty.png
Shorty	Bubble Shorty	111294137896866	assets/images/bubble-shorty.png
Shorty	Cannon Shorty	137616738436928	assets/images/cannon-shorty.png
Shorty	Demon Shorty	116443498278384	assets/images/demon-shorty.png
Shorty	Glorious Shorty	105834197552222	assets/images/glorious-shorty.png
Shorty	Lovely Shorty	18766862000	assets/images/lovely-shorty.png
Shorty	Not So Shorty	17672062572	assets/images/not-so-shorty.png
Shorty	Too Shorty	18129531276	assets/images/too-shorty.png
Shorty	Wrapped Shorty	136522183669611	assets/images/wrapped-shorty.png
Shotgun	Standard	17160800007	assets/images/shotgun.png
Shotgun	Balloon Shotgun	17821234823	assets/images/balloon-shotgun.png
Shotgun	Broomstick	118061559757082	assets/images/broomstick.png
Shotgun	Cactus Shotgun	131606483507460	assets/images/cactus-shotgun.png
Shotgun	Glorious Shotgun	71704618059601	assets/images/glorious-shotgun.png
Shotgun	Hyper Shotgun	18768968419	assets/images/hyper-shotgun.png
Shotgun	Shark Shotgun	116415689080224	assets/images/shark-shotgun.png
Shotgun	Shotkey	93004214983981	assets/images/shotkey.png
Shotgun	Wrapped Shotgun	74894345245237	assets/images/wrapped-shotgun.png
Slingshot	Standard	17160799888	assets/images/slingshot.png
Slingshot	Boneshot	86606957688341	assets/images/boneshot.png
Slingshot	Glorious Slingshot	101195664167288	assets/images/glorious-slingshot.png
Slingshot	Goalpost	17672063165	assets/images/goalpost.png
Slingshot	Harp	80850043664453	assets/images/harp.png
Slingshot	Keyshot	74006265601388	assets/images/keyshot.png
Slingshot	Lucky Horseshoe	131242126669282	assets/images/lucky-horseshoe.png
Slingshot	Palmshot	109640024736812	assets/images/palmshot.png
Slingshot	Reindeer Slingshot	121612921203624	assets/images/reindeer-slingshot.png
Slingshot	Stick	17672063048	assets/images/stick.png
Slingshot	Slingshotula	80781358359670	assets/images/slingshotula.png
Smoke Grenade	Standard	17160799767	assets/images/smoke-grenade.png
Smoke Grenade	Balance	18766866168	assets/images/balance.png
Smoke Grenade	Beach Ball	98068366944697	assets/images/beach-ball.png
Smoke Grenade	Emoji Cloud	17821234077	assets/images/emoji-cloud.png
Smoke Grenade	Eyeball	135911399763146	assets/images/eyeball.png
Smoke Grenade	Glorious Smoke Grenade	139714146508398	assets/images/glorious-smoke-grenade.png
Smoke Grenade	Hourglass	108311418974073	assets/images/hourglass.png
Smoke Grenade	Snowglobe	119390465944051	assets/images/snowglobe.png
Sniper	Standard	17160799574	assets/images/sniper.png
Sniper	Campfire Sniper	127790438907599	assets/images/campfire-sniper.png
Sniper	Event Horizon	80749667426815	assets/images/event-horizon.png
Sniper	Eyething Sniper	103915302076013	assets/images/eyething-sniper.png
Sniper	Gingerbread Sniper	99943841952995	assets/images/gingerbread-sniper.png
Sniper	Glorious Sniper	118012090175286	assets/images/glorious-sniper.png
Sniper	Hyper Sniper	18766864081	assets/images/hyper-sniper.png
Sniper	Keyper	85472935605264	assets/images/keyper.png
Sniper	Kraken Sniper	95011666797584	assets/images/kraken-sniper.png
Sniper	Light Fifty	138029440298487	assets/images/light-fifty.png
Sniper	Pixel Sniper	17676081196	assets/images/pixel-sniper.png
Sniper	Crystal Sniper	116281629463212	assets/images/crystal-sniper.png
Spear	Standard	122801133017271	assets/images/spear.png
Spear	Chark Kebab	74005839754537	assets/images/chark-kebab.png
Spear	Fork	105821360943308	assets/images/fork.png
Spear	Giant Pencil	107812045486260	assets/images/giant-pencil.png
Spear	Glorious Spear	98259628954838	assets/images/glorious-spear.png
Spear	Plunger	82393330699241	assets/images/plunger.png
Spear	Studio Light	70443632958263	assets/images/studio-light.png
Spear	Thunderpike	137630900832105	assets/images/thunderpike.png
Spear	Gravelight	132190257399523	assets/images/gravelight.png
Spear	Antler Spear	138669494178473	assets/images/antler-spear.png
Spear	Village Express	130406875715636	assets/images/village-express.png
Spray	Standard	92882887485248	assets/images/spray.png
Spray	Boneclaw Spray	114078818081911	assets/images/boneclaw-spray.png
Spray	Campfire Spray	129294699009828	assets/images/campfire-spray.png
Spray	Glorious Spray	138246745001490	assets/images/glorious-spray.png
Spray	Key Spray	94061940442700	assets/images/key-spray.png
Spray	Lovely Spray	131203015026683	assets/images/lovely-spray.png
Spray	Nail Gun	110577809934251	assets/images/nail-gun.png
Spray	Pine Spray	128285758736343	assets/images/pine-spray.png
Spray	Spray Bottle	137955019285700	assets/images/spray-bottle.png
Subspace Tripmine	Standard	17160799418	assets/images/subspace-tripmine.png
Subspace Tripmine	Dev-in-the-Box	125056115146240	assets/images/dev-in-the-box.png
Subspace Tripmine	DIY Tripmine	85747991601740	assets/images/diy-tripmine.png
Subspace Tripmine	Don't Press	17821233203	assets/images/don-t-press.png
Subspace Tripmine	Glorious Subspace Tripmine	112555928142930	assets/images/glorious-subspace-tripmine.png
Subspace Tripmine	Hazard Sign	73264353773454	assets/images/hazard-sign.png
Subspace Tripmine	Pot o' Keys	125355191847719	assets/images/pot-o--keys.png
Subspace Tripmine	Spring	18766860615	assets/images/spring.png
Subspace Tripmine	Trick or Treat	101693036028491	assets/images/trick-or-treat.png
Trowel	Standard	17160799172	assets/images/trowel.png
Trowel	Garden Shovel	18766864873	assets/images/garden-shovel.png
Trowel	Glorious Trowel	100888500368219	assets/images/glorious-trowel.png
Trowel	Paintbrush	84687920829755	assets/images/paintbrush.png
Trowel	Plastic Shovel	17672062201	assets/images/plastic-shovel.png
Trowel	Pumpkin Carver	78827307308671	assets/images/pumpkin-carver.png
Trowel	Scooper	100816728062854	assets/images/scooper.png
Trowel	Snow Shovel	78271338778848	assets/images/snow-shovel.png
Uzi	Standard	17160798908	assets/images/uzi.png
Uzi	Arch Uzi	139852585731073	assets/images/arch-uzi.png
Uzi	Demon Uzi	132973040482576	assets/images/demon-uzi.png
Uzi	Ducky Uzi	133780419950894	assets/images/ducky-uzi.png
Uzi	Electro Uzi	96806694653207	assets/images/electro-uzi.png
Uzi	Glorious Uzi	120045334159124	assets/images/glorious-uzi.png
Uzi	Keyzi	100392703246534	assets/images/keyzi.png
Uzi	Money Gun	100705725115757	assets/images/money-gun.png
Uzi	Pine Uzi	82545206964916	assets/images/pine-uzi.png
Uzi	Water Uzi	17821233590	assets/images/water-uzi.png
War Horn	Standard	104600246515190	assets/images/war-horn.png
War Horn	Air Horn	111168146142976	assets/images/air-horn.png
War Horn	Boneclaw Horn	138360812591331	assets/images/boneclaw-horn.png
War Horn	Glorious War Horn	96293355496772	assets/images/glorious-war-horn.png
War Horn	Lifeguard Whistle	93791958663348	assets/images/lifeguard-whistle.png
War Horn	Mammoth Horn	93076834584542	assets/images/mammoth-horn.png
War Horn	Megaphone	107074211847347	assets/images/megaphone.png
War Horn	Trumpet	88975601634708	assets/images/trumpet.png
War Horn	Gothic Horn	133426916370940	assets/images/gothic-horn.png
War Horn	Jolly Quackers	127873651909547	assets/images/jolly-quackers.png
Warper	Standard	88033795039891	assets/images/warper.png
Warper	Arcane Warper	83632373572638	assets/images/arcane-warper.png
Warper	Bubbler	106002684466857	assets/images/bubbler.png
Warper	Electropunk Warper	75386728379756	assets/images/electropunk-warper.png
Warper	Experiment W4	126884960764998	assets/images/experiment-w4.png
Warper	Frost Warper	70539216094396	assets/images/frost-warper.png
Warper	Glitter Warper	94607497565715	assets/images/glitter-warper.png
Warper	Glorious Warper	95823647035211	assets/images/glorious-warper.png
Warper	Hotel Bell	117742703173821	assets/images/hotel-bell.png
Warpstone	Standard	94035693279005	assets/images/warpstone.png
Warpstone	Cyber Warpstone	133002984228937	assets/images/cyber-warpstone.png
Warpstone	Electropunk Warpstone	75299042976369	assets/images/electropunk-warpstone.png
Warpstone	Glorious Warpstone	137583560042806	assets/images/glorious-warpstone.png
Warpstone	Teleport Disc	104608154111107	assets/images/teleport-disc.png
Warpstone	Unstable Warpstone	110083777654388	assets/images/unstable-warpstone.png
Warpstone	Warp Juice	74381576761026	assets/images/warp-juice.png
Warpstone	Warpbone	96452209607150	assets/images/warpbone.png
Warpstone	Warpeye	127023603234857	assets/images/warpeye.png
Warpstone	Warpstar	102652397897598	assets/images/warpstar.png
Wildcat	Standard	77401164737509	assets/images/wildcat.png
Wildcat	Glorious Wildcat	115657943825380	assets/images/glorious-wildcat.png
Wildcat	Plasma Wildcat	86238922896100	assets/images/plasma-wildcat.png
Wildcat	Towerstone Wildcat	129631144327641	assets/images/towerstone-wildcat.png
Wildcat	Mimic Wildcat	122326241760674	assets/images/mimic-wildcat.png
Wildcat	Shadow Wildcat	72652070473236	assets/images/shadow-wildcat.png
Wildcat	Fireside Wildcat	130276241411075	assets/images/fireside-wildcat.png
Wildcat	Overdrive Wildcat	125805975871831	assets/images/overdrive-wildcat.png
Wildcat	P628	128534213958228	assets/images/p628.png
Wildcat	Wildkeyt	96919363996228	assets/images/wildkeyt.png
Holodome	Standard	75979564717669	assets/images/holodome.png
Holodome	Glorious Holodome	75767595923606	assets/images/glorious-holodome.png
Holodome	Red Nose Holodome	77296303129633	assets/images/red-nose-holodome.png
]==]
    local PV_META_CHARMS = [==[
10 Gallon Hat	10gallonhat.png
100M Visits	100mvisits.png
1st Birthday Cake	1stbirthdaycake.png
3D Glasses	3dglasses.png
8sty	8sty.png
Alien Head	alienhead.png
Alpha Coin	alphacoin.png
Ancient Stool	ancientstool.png
Anvil	anvil.png
Applino	applino.png
Armchair	armchair.png
atorix	atorix.png
Balloon Dog	balloondog.png
Bandites	bandites.png
Basketball	basketball.png
Bell	bell.png
Black Cat	blackcat.png
Blizmid	blizmid.png
Blobfish	blobfish.png
BobbVX	bobbvx.png
Bone	bone.png
Bowling Pin	bowlingpin.png
Box TV	boxtv.png
Brian1KB	brian1kb.png
Bungeoppang	bungeoppang.png
Cactus Buddy	cactusbuddy.png
Cage	cage.png
Candy	candy.png
Candy Bucket	candybucket.png
Candy Corn	candycorn.png
Caramel Apple	caramelapple.png
CarbonMeister	carbonmeister.png
Cauldron	cauldron.png
Chex	chex.png
Chibi Assault Rifle	chibiassaultrifle.png
Chibi Battle Axe	chibibattleaxe.png
Chibi Bow	chibibow.png
Chibi Burst Rifle	chibiburstrifle.png
Chibi Chainsaw	chibichainsaw.png
Chibi Crossbow	chibicrossbow.png
Chibi Daggers	chibidaggers.png
Chibi Distortion	chibidistortion.png
Chibi Energy Pistols	chibienergypistols.png
Chibi Energy Rifle	chibienergyrifle.png
Chibi Exogun	chibiexogun.png
Chibi Fists	chibifists.png
Chibi Flamethrower	chibiflamethrower.png
Chibi Flare Gun	chibiflaregun.png
Chibi Flashbang	chibiflashbang.png
Chibi Freeze Ray	chibifreezeray.png
Chibi Grappler	chibigrappler.png
Chibi Grenade	chibigrenade.png
Chibi Grenade Launcher	chibigrenadelauncher.png
Chibi Gunblade	chibigunblade.png
Chibi Handgun	chibihandgun.png
Chibi Jump Pad	chibijumppad.png
Chibi Katana	chibikatana.png
Chibi Knife	chibiknife.png
Chibi Maul	chibimaul.png
Chibi Medkit	chibimedkit.png
Chibi Minigun	chibiminigun.png
Chibi Molotov	chibimolotov.png
Chibi Paintball Gun	chibipaintballgun.png
Chibi Permafrost	chibipermafrost.png
Chibi Revolver	chibirevolver.png
Chibi Riot Shield	chibiriotshield.png
Chibi RPG	chibirpg.png
Chibi Satchel	chibisatchel.png
Chibi Scythe	chibiscythe.png
Chibi Shorty	chibishorty.png
Chibi Shotgun	chibishotgun.png
Chibi Slingshot	chibislingshot.png
Chibi Smoke Grenade	chibismokegrenade.png
Chibi Sniper	chibisniper.png
Chibi Spear	chibispear.png
Chibi Spray	chibispray.png
Chibi Subspace Tripmine	chibisubspacetripmine.png
Chibi Trowel	chibitrowel.png
Chibi Uzi	chibiuzi.png
Chibi War Horn	chibiwarhorn.png
Chibi Warper	chibiwarper.png
Chibi Warpstone	chibiwarpstone.png
Chillman	chillman.png
Chocolate Scoop	chocolatescoop.png
Chombie Head	chombiehead.png
Cobweb	cobweb.png
Cog	cog.png
Coinbama	coinbama.png
Cookie	cookie.png
Cruz	cruz.png
Cryo Capsule	cryocapsule.png
Crystal	crystal.png
Crystal Heart	crystalheart.png
Cupcake	cupcake.png
D_reamz	dreamz.png
Darktru	darktru.png
Day 1	day1.png
Decorated Tree	decoratedtree.png
Devious Pumpkin	deviouspumpkin.png
Dice	dice.png
Diorama Arena	dioramaarena.png
Diorama Backrooms	dioramabackrooms.png
Diorama Battleground	dioramabattleground.png
Diorama Big Arena	dioramabigarena.png
Diorama Big Backrooms	dioramabigbackrooms.png
Diorama Big Crossroads	dioramabigcrossroads.png
Diorama Big Graveyard	dioramabiggraveyard.png
Diorama Big Onyx	dioramabigonyx.png
Diorama Big Splash	dioramabigsplash.png
Diorama Big Station	dioramabigstation.png
Diorama Bridge	dioramabridge.png
Diorama Chess	dioramachess.png
Diorama Construction	dioramaconstruction.png
Diorama Crossroads	dioramacrossroads.png
Diorama Dimension	dioramadimension.png
Diorama Docks	dioramadocks.png
Diorama Graveyard	dioramagraveyard.png
Diorama Iceberg	dioramaiceberg.png
Diorama Museum	dioramamuseum.png
Diorama Onyx	dioramaonyx.png
Diorama Playground	dioramaplayground.png
Diorama Shooting Range	dioramashootingrange.png
Diorama Splash	dioramasplash.png
Diorama Station	dioramastation.png
Diorama Studio	dioramastudio.png
Diorama Westown	dioramawestown.png
Duely Award	duelyaward.png
Dumbkin	dumbkin.png
DV	dv.png
Elf Hat	elfhat.png
elixir	elixir.png
Emoji: Imp	emojiimp.png
Emoji: Nauseated	emojinauseated.png
Emoji: Nerd	emojinerd.png
Emoji: Weary	emojiweary.png
Energy Cell	energycell.png
enriquebruv	enriquebruv.png
Explosion	explosion.png
Eyeclipse	eyeclipse.png
EZ	ez.png
Fame Star	famestar.png
Fedora Stack	fedorastack.png
Festive Light	festivelight.png
Fireplace	fireplace.png
Firework	firework.png
First Aid	firstaid.png
Football	football.png
Four-Leaf Clover	fourleafclover.png
Frankenblob	frankenblob.png
Frozen Gaming Chair	frozengamingchair.png
Gaming Headset	gamingheadset.png
Ghost	ghost.png
Gingerbread Cat	gingerbreadcat.png
Gingerbread Man	gingerbreadman.png
Glory Coin	glorycoin.png
Golf Ball	golfball.png
Gravestone	gravestone.png
GreatGuyBoom	greatguyboom.png
Hammer	hammer.png
Happy Gingerbread	happygingerbread.png
Happy Home	happyhome.png
Heart	heart.png
Hook	hook.png
Hoopie	hoopie.png
hoppy819	hoppy819.png
Horseshoe	horseshoe.png
Hot Chocolate	hotchocolate.png
Hotdog	hotdog.png
Hunt Token	hunttoken.png
I Survived Season 0	isurvivedseason0.png
Ice Cube	icecube.png
Jingle Bell	jinglebell.png
Jolly Chair	jollychair.png
Jolly Hat	jollyhat.png
KaiM	kaim.png
Karful	karful.png
Kashy	kashy.png
Kaye	kaye.png
Keycard 3	keycard3.png
Khayri	khayri.png
Lemon Slice	lemonslice.png
Life Buoy	lifebuoy.png
Magnet	magnet.png
Mega Token	megatoken.png
Melonkin	melonkin.png
Milo	milo.png
Mini Ban Hammer	minibanhammer.png
Mini Candy Cane	minicandycane.png
Mini Disco Ball	minidiscoball.png
Mini Key	minikey.png
Mini Portal	miniportal.png
Mini Present	minipresent.png
Mini Shining Star	minishiningstar.png
Mini Snowglobe	minisnowglobe.png
Mini Unstable Portal	miniunstableportal.png
MiniBloxia	minibloxia.png
Moai	moai.png
Money Bag	moneybag.png
Money Duffle	moneyduffle.png
Mud	mud.png
Mystery Block	mysteryblock.png
nekoanims	nekoanims.png
Ninja Star	ninjastar.png
Nosniy	nosniy.png
Nosniy Games	nosniygames.png
oPixel	opixel.png
Ornament	ornament.png
Paparazzi Camera	paparazzicamera.png
Pawn	pawn.png
Penguin	penguin.png
Peppermint Candy	peppermintcandy.png
philhood	philhood.png
Pierced Heart	piercedheart.png
Police Siren	policesiren.png
Potion	potion.png
Potted Cactus	pottedcactus.png
Potted Flower	pottedflower.png
Pufferfish	pufferfish.png
Pumpkin Cat	pumpkincat.png
Rainbow	rainbow.png
RIVALS	rivals.png
Rocket Ship	rocketship.png
Rubber Duck	rubberduck.png
Rune Ring	runering.png
Runes	runes.png
SenseiWarrior	senseiwarrior.png
ShadowTrojan	shadowtrojan.png
SharkTactics	sharktactics.png
Ship Wheel	shipwheel.png
Shooting Star	shootingstar.png
Shredding Artwork	shreddingartwork.png
Skull	skull.png
Skullgourd	skullgourd.png
Sneaker	sneaker.png
Snowblob	snowblob.png
Snowflake	snowflake.png
Snowflake Ring	snowflakering.png
Snowflakes	snowflakes.png
Snowman	snowman.png
Spider	spider.png
Star	star.png
Stefan	stefan.png
Stocking	stocking.png
Streamer Microphone	streamermicrophone.png
Table Lamp	tablelamp.png
TanqR	tanqr.png
Team Crown	teamcrown.png
Tennis Ball	tennisball.png
The Head of Nosniy Bot	theheadofnosniybot.png
The Head of Sensei Bot	theheadofsenseibot.png
Thorn Circle	thorncircle.png
Traffic Cone	trafficcone.png
UFO	ufo.png
viecti	viecti.png
Warp Disc	warpdisc.png
WE1RD	we1rd.png
Witch Hat	witchhat.png
Wreath	wreath.png
Yeti	yeti.png
]==]
    local PV_META_FINS = [==[
5B Visits	114699226490363
Acid Splash	131997354939473
Arenafy	120961180237707
Ascend	108671357927051
Bad Mood	99622848264737
Balloons	136702616652550
BANG!	118036788686497
Batsplosion	122057521256858
Beach Day	135822676403654
Beacon	98809320060817
Become Bat	131997354939473
Bite	82133383488216
Blip	94841086478106
Bogey	78461567525312
Bonesplosion	130788066745511
BONK!	99051381910214
Boogie	73791204303375
Broom Ride	94004294239279
Bubble Ball	136356314854589
Bubblegum	95870163076585
Caked	131313620853228
Chalked	97485080586138
Chark Attack	129157579936707
Chill Out	128662396670227
Clammed	125453394404112
Clapped	123917282718123
Coalify	137288972288796
Collapse	73392477829194
Confetti	104741243211980
Crushed	106966455049956
Curtain Call	98383652505998
Darkheart	108380782682249
David	118078924229498
Decorated Player	105447700906346
Delete	115854076287500
Dematerialize	74226415965130
Diamond Hands	82379000922589
Digitize	108813637747773
Director's Cut	103223520666152
Disintegrate	122124911858258
DRIP	72617401862034
Electrocute	73752311595809
Elfify	78997438310487
Enlightened	127327248433603
Erased	88556189232995
Every Finisher Ever	131997354939473
Faceplant	88948574020907
Fall Apart	131997354939473
Falling Icicles	110649955330233
Festive Confetti	70544145329602
Finial	125658198574245
Firework Show	109941967577830
Flick	91644072854680
Flop	96328091359909
Folded	77198370089806
For Glory	118264756096342
Freeze	98529191510110
Frozen	134114034173010
Giant Ice Spike	83215636937328
Giant Snowball	133610440023169
Gingerbreadify	139642060967648
GOOAAALLLL	84624379263977
Goofy Brawl	102633358539415
Grapple Hooked	130558454147591
Hacked	82426114825564
Heartbeat	87519063117594
Heavy Head	78860800597917
High Gravity	96732292347041
Hooked	135161057713623
Ignite	134442726960420
Impact Frame	140448744575617
Impaled	138149693939922
Inflate	97761422504755
Instability	106971261547575
Jolly Judgement	90321419599834
Kiddie Pool	118146142186862
Leprechaunify	96845292635339
Loose Coconut	102463478300973
Lost Soul	118248684115036
Low Gravity	82935062788662
Midas Touch	114357416172786
Mow Them Down	99423466020720
Northern Light Show	131193643081878
OOF	126776522933695
Opulent	101696122903986
Orbital Strike	109881673283194
Paparazzi Flash	115459985337202
Petrify	112332768984387
Pixel Coins	92644850029616
Plushify	135472987617182
Poof	113497644121357
Ragdoll	131997354939473
Rainbow Barf	132045014783492
Reaper	127213865323328
Redify	100958958765021
RIP	125413876114976
Rising Star	106582358983229
Roadrunner	123109101762106
Rush	126499829143959
Sizzled	107854089679944
Sleigh Away	77610232388349
Snowballed	134500016062172
Snowmanify	86007852568653
Spaghettified	77679769061256
Spectralized	120984959862618
Splatter	102973927915607
Spooky Confetti	86811497624542
Spotlight	115915796108003
Squawk	74088341062653
Standing Ovation	72165736224034
Stiff	115882469899440
Sun Rays	83566863919981
Swept Away	127179356644083
Those Who Know	87255165853264
Toot	140560743648551
Tough Crowd	114669648248372
Tremble	95468028863260
Tumbleweed	107589458207197
Very Tragic Banana Peel Accident	83991814770184
Warp Sickness	95052578441962
Warped Away	77918264482510
Water Balloons	125829428252147
Whack A Mole	102591155581733
Whirlpool	115769602518941
Wrapped	72445331312364
Yoink	102829647142590
Zombified	118642793984362
]==]


    -- ════════════════════════════════════════════════════════════════════════
    -- PREVIEW WING — separate square card beside the window (Purrly flat look)
    -- Skins: the selected skin's official 150x150 Rivals icon (public icon
    -- map -> cdn / Roblox thumbnail). Charms: the charm's render icon.
    -- Finishers: the game's own finisher icon (Roblox thumbnail by asset id).
    -- A plan with no icon falls back to the live ViewModel, rasterized here as a
    -- shaded oriented-box render; drag that square to spin it.
    -- Metadata is embedded at build time. Icons live in CFG.dir/preview/; a cache
    -- miss is fetched lazily (one small PNG, only after the selection dwells), then
    -- cached to disk. The frame reads memory and drives one Drawing.Image.
    -- ════════════════════════════════════════════════════════════════════════
    local PW, PH, STAGE, STAGE_IN = 200, 224, 178, 176
    local WING_GAP = 24
    local PV_DIR = CFG.dir .. "/preview/"
    local SITE_BASE = "https://martinikaws.github.io/rivals-skins/"
    local CHARM_IMG_BASE = SITE_BASE .. "assets/images/charms/"
    local FIN_IMG_BASE = SITE_BASE .. "assets/images/finishers/"
    local THUMB_API = "https://thumbnails.roblox.com/v1/assets?assetIds="
    local PV_DWELL = 0.55 -- seconds a selection must stay on screen before its icon is fetched
    local PV = {
        img = nil, canWorker = false, worker = false, metaLoaded = false,
        skinMap = nil, finMap = nil, charmMap = nil,
        info = {},                                 -- plan key -> icon spec, or false
        icons = {}, iconOrder = {},                -- plan key -> PNG bytes (bounded)
        diskTried = {}, iconFail = {},             -- per plan key
        key = nil, planAt = 0,                     -- plan key on screen + when it was selected
        netFails = 0, netRetryAt = 0, lastFetchAt = 0, -- lazy first-run icon download state
        setKey = nil, setData = nil, loaded = false, setAt = 0, -- Drawing.Image state
        yaw = 0, pitch = 0.30, dragging = false, dragX = 0, dragY = 0,
        boxKey = nil, boxPng = nil, boxDirty = true, boxHi = false, lastRender = 0,
        boxes = {}, boxOrder = {}, best = {}, bestOrder = {},
        models = {}, modelOrder = {}, modelMiss = {}, -- live ViewModel fallback lookups
    }

    -- ── PNG encoder (stored-block zlib, CRC32 table) ─────────────────────────
    local pvCrcTab = {}
    do
        for i = 0, 255 do
            local c = i
            for _ = 1, 8 do
                if bit32.band(c, 1) == 1 then
                    c = bit32.bxor(bit32.rshift(c, 1), 0xEDB88320)
                else
                    c = bit32.rshift(c, 1)
                end
            end
            pvCrcTab[i] = c
        end
    end

    local function pvCrc(s)
        local c = 0xFFFFFFFF
        for i = 1, #s do
            c = bit32.bxor(bit32.rshift(c, 8), pvCrcTab[bit32.band(bit32.bxor(c, string.byte(s, i)), 0xFF)])
        end
        return bit32.bxor(c, 0xFFFFFFFF)
    end

    local function pvAdler(s)
        local a, b = 1, 0
        local i, n = 1, #s
        while i <= n do
            local e = i + 4095
            if e > n then e = n end
            for j = i, e do
                a = a + string.byte(s, j)
                b = b + a
            end
            a = a % 65521
            b = b % 65521
            i = e + 1
        end
        return b * 65536 + a
    end

    local function pvChunk(kind, data)
        return string.pack(">I4", #data) .. kind .. data .. string.pack(">I4", pvCrc(kind .. data))
    end

    local function pvIsPng(s)
        return type(s) == "string" and #s > 80 and string.sub(s, 1, 4) == "\137PNG"
    end

    local function pvPng(w, h, raw)
        local parts = { "\137PNG\r\n\26\n", pvChunk("IHDR", string.pack(">I4>I4BBBBB", w, h, 8, 6, 0, 0, 0)) }
        local z = { "\120\1" }
        local pos, n = 1, #raw
        while pos <= n do
            local len = n - pos + 1
            if len > 65535 then len = 65535 end
            local final = (pos + len - 1 == n) and 1 or 0
            z[#z + 1] = string.char(final) .. string.pack("<I2<I2", len, bit32.bxor(len, 0xFFFF))
                .. string.sub(raw, pos, pos + len - 1)
            pos = pos + len
        end
        z[#z + 1] = string.pack(">I4", pvAdler(raw))
        parts[#parts + 1] = pvChunk("IDAT", table.concat(z))
        parts[#parts + 1] = pvChunk("IEND", "")
        return table.concat(parts)
    end

    -- ── software 3D fallback: model MeshParts → shaded boxes → PNG ───────────
    -- MeshPart.Color reads 0..255 ints in Matcha, 0..1 floats on Roblox.
    local function pvChan(v)
        v = tonumber(v) or 0
        if v > 0 and v <= 1.001 then v = v * 255 end
        if v < 0 then v = 0 elseif v > 255 then v = 255 end
        return math.floor(v + 0.5)
    end

    local function pvBuildBoxes(model)
        local out = {}
        local list = model:GetDescendants()
        for i = 1, #list do
            local ch = list[i]
            local cn = ch.ClassName
            if cn == "MeshPart" or cn == "Part" then
                local okc, cf = pcall(function() return ch.CFrame end)
                local oks, sz = pcall(function() return ch.Size end)
                if okc and oks and cf and sz then
                    local sx, sy, szz = tonumber(sz.X) or 0, tonumber(sz.Y) or 0, tonumber(sz.Z) or 0
                    if sx > 0.001 and sy > 0.001 and szz > 0.001 then
                        local nums = {}
                        for m in string.gmatch(tostring(cf), "[-%d%.]+") do
                            nums[#nums + 1] = tonumber(m)
                        end
                        if #nums >= 12 then
                            local cr, cg, cb = 150, 150, 155
                            local okcol, col = pcall(function() return ch.Color end)
                            if okcol and col then
                                cr, cg, cb = pvChan(col.R), pvChan(col.G), pvChan(col.B)
                            end
                            local x, y, z = nums[1], nums[2], nums[3]
                            local r00, r01, r02 = nums[4], nums[5], nums[6]
                            local r10, r11, r12 = nums[7], nums[8], nums[9]
                            local r20, r21, r22 = nums[10], nums[11], nums[12]
                            local hx, hy, hz = sx * 0.5, sy * 0.5, szz * 0.5
                            out[#out + 1] = {
                                cx = x, cy = y, cz = z,
                                ax = r00 * hx, ay = r10 * hx, az = r20 * hx,
                                bx = r01 * hy, by = r11 * hy, bz = r21 * hy,
                                gx = r02 * hz, gy = r12 * hz, gz = r22 * hz,
                                r = cr, g = cg, b = cb,
                            }
                        end
                    end
                end
            end
        end
        return out
    end

    -- Orthographic view, z-buffer, key light upper-left-front, violet rim,
    -- supersample ss x ss then box-filter down to RGBA.
    local function pvRender(boxes, w, h, yaw, pitch, ss)
        local n = #boxes
        if n == 0 then return nil end
        ss = ss or 2

        local mnx, mny, mnz, mxx, mxy, mxz = 1e30, 1e30, 1e30, -1e30, -1e30, -1e30
        for i = 1, n do
            local b = boxes[i]
            for s = 0, 7 do
                local sa = (s % 2 == 1) and 1 or -1
                local sb = (bit32.band(s, 2) ~= 0) and 1 or -1
                local sc = (bit32.band(s, 4) ~= 0) and 1 or -1
                local px = b.cx + sa * b.ax + sb * b.bx + sc * b.gx
                local py = b.cy + sa * b.ay + sb * b.by + sc * b.gy
                local pz = b.cz + sa * b.az + sb * b.bz + sc * b.gz
                if px < mnx then mnx = px end
                if py < mny then mny = py end
                if pz < mnz then mnz = pz end
                if px > mxx then mxx = px end
                if py > mxy then mxy = py end
                if pz > mxz then mxz = pz end
            end
        end
        local ex, ey, ez = mxx - mnx, mxy - mny, mxz - mnz
        local ccx, ccy, ccz = (mnx + mxx) * 0.5, (mny + mxy) * 0.5, (mnz + mxz) * 0.5

        local baseAz = (ez >= ex * 0.85) and (math.pi * 0.5) or 0
        local az = baseAz + yaw
        local cp = math.cos(pitch)
        local Ex, Ey, Ez = math.sin(az) * cp, math.sin(pitch), math.cos(az) * cp
        local rl = math.sqrt(Ex * Ex + Ez * Ez)
        if rl < 1e-6 then rl = 1e-6 end
        local Rx, Ry, Rz = Ez / rl, 0, -Ex / rl
        local Ux, Uy, Uz = Ey * Rz - Ez * Ry, Ez * Rx - Ex * Rz, Ex * Ry - Ey * Rx

        local kL = 1 / math.sqrt(0.45 * 0.45 + 0.60 * 0.60 + 0.70 * 0.70)
        local Lx = (-0.45 * Rx + 0.60 * Ux + 0.70 * Ex) * kL
        local Ly = (-0.45 * Ry + 0.60 * Uy + 0.70 * Ey) * kL
        local Lz = (-0.45 * Rz + 0.60 * Uz + 0.70 * Ez) * kL

        local sw, sh = w * ss, h * ss
        local pad = 8 * ss
        local umin, umax, vmin, vmax = 1e30, -1e30, 1e30, -1e30
        for s = 0, 7 do
            local px = ((s % 2 == 1) and mxx or mnx) - ccx
            local py = ((bit32.band(s, 2) ~= 0) and mxy or mny) - ccy
            local pz = ((bit32.band(s, 4) ~= 0) and mxz or mnz) - ccz
            local u = px * Rx + py * Ry + pz * Rz
            local v = px * Ux + py * Uy + pz * Uz
            if u < umin then umin = u end
            if u > umax then umax = u end
            if v < vmin then vmin = v end
            if v > vmax then vmax = v end
        end
        local ku = (sw - 2 * pad) / math.max(umax - umin, 1e-6)
        local kv = (sh - 2 * pad) / math.max(vmax - vmin, 1e-6)
        local k = math.min(ku, kv)
        if k <= 0 then return nil end
        local invK = 1 / k
        local uc, vc = (umin + umax) * 0.5, (vmin + vmax) * 0.5
        local halfW, halfH = sw * 0.5, sh * 0.5

        local S = {}
        for i = 1, n do
            local b = boxes[i]
            local qx, qy, qz = b.cx - ccx, b.cy - ccy, b.cz - ccz
            local a2 = b.ax * b.ax + b.ay * b.ay + b.az * b.az
            local b2 = b.bx * b.bx + b.by * b.by + b.bz * b.bz
            local g2 = b.gx * b.gx + b.gy * b.gy + b.gz * b.gz
            local ia, ib, ig = 1 / a2, 1 / b2, 1 / g2
            local la, lb, lg = math.sqrt(a2), math.sqrt(b2), math.sqrt(g2)
            S[i] = {
                ra = (b.ax * Rx + b.ay * Ry + b.az * Rz) * ia,
                ua = (b.ax * Ux + b.ay * Uy + b.az * Uz) * ia,
                ca = (b.ax * qx + b.ay * qy + b.az * qz) * ia,
                da = (b.ax * Ex + b.ay * Ey + b.az * Ez) * ia,
                rb = (b.bx * Rx + b.by * Ry + b.bz * Rz) * ib,
                ub = (b.bx * Ux + b.by * Uy + b.bz * Uz) * ib,
                cb = (b.bx * qx + b.by * qy + b.bz * qz) * ib,
                db = (b.bx * Ex + b.by * Ey + b.bz * Ez) * ib,
                rg = (b.gx * Rx + b.gy * Ry + b.gz * Rz) * ig,
                ug = (b.gx * Ux + b.gy * Uy + b.gz * Uz) * ig,
                cg = (b.gx * qx + b.gy * qy + b.gz * qz) * ig,
                dg = (b.gx * Ex + b.gy * Ey + b.gz * Ez) * ig,
                nax = b.ax / la, nay = b.ay / la, naz = b.az / la,
                nbx = b.bx / lb, nby = b.by / lb, nbz = b.bz / lb,
                ngx = b.gx / lg, ngy = b.gy / lg, ngz = b.gz / lg,
                cu = qx * Rx + qy * Ry + qz * Rz,
                cv = qx * Ux + qy * Uy + qz * Uz,
                hu = math.abs(b.ax * Rx + b.ay * Ry + b.az * Rz)
                    + math.abs(b.bx * Rx + b.by * Ry + b.bz * Rz)
                    + math.abs(b.gx * Rx + b.gy * Ry + b.gz * Rz),
                hv = math.abs(b.ax * Ux + b.ay * Uy + b.az * Uz)
                    + math.abs(b.bx * Ux + b.by * Uy + b.bz * Uz)
                    + math.abs(b.gx * Ux + b.gy * Uy + b.gz * Uz),
                r = b.r, g = b.g, b = b.b,
            }
        end

        local zbuf, cbuf = {}, {}
        for i = 1, n do
            local s = S[i]
            local x0 = math.floor(halfW - 1 + (s.cu - s.hu - uc) * k)
            local x1 = math.ceil(halfW + 1 + (s.cu + s.hu - uc) * k)
            local y0 = math.floor(halfH - 1 - (s.cv + s.hv - vc) * k)
            local y1 = math.ceil(halfH + 1 - (s.cv - s.hv - vc) * k)
            if x0 < 0 then x0 = 0 end
            if y0 < 0 then y0 = 0 end
            if x1 > sw - 1 then x1 = sw - 1 end
            if y1 > sh - 1 then y1 = sh - 1 end
            local ra, ua, ca, da = s.ra, s.ua, s.ca, s.da
            local rb, ub, cb0, db = s.rb, s.ub, s.cb, s.db
            local rg, ug, cg0, dg = s.rg, s.ug, s.cg, s.dg
            local r0c, g0c, b0c = s.r, s.g, s.b
            for py = y0, y1 do
                local v = vc - (py + 0.5 - halfH) * invK
                local row = py * sw
                for px = x0, x1 do
                    local u = uc + (px + 0.5 - halfW) * invK
                    local a0 = u * ra + v * ua - ca
                    local b0 = u * rb + v * ub - cb0
                    local g0 = u * rg + v * ug - cg0
                    local ok = true
                    local tlo, thi, axis = -1e30, 1e30, 0
                    if da > -1e-9 and da < 1e-9 then
                        if a0 < -1 or a0 > 1 then ok = false end
                    else
                        local t1, t2 = (-1 - a0) / da, (1 - a0) / da
                        if t1 > t2 then t1, t2 = t2, t1 end
                        if t1 > tlo then tlo = t1 end
                        if t2 < thi then thi = t2 axis = 1 end
                        if tlo > thi then ok = false end
                    end
                    if ok then
                        if db > -1e-9 and db < 1e-9 then
                            if b0 < -1 or b0 > 1 then ok = false end
                        else
                            local t1, t2 = (-1 - b0) / db, (1 - b0) / db
                            if t1 > t2 then t1, t2 = t2, t1 end
                            if t1 > tlo then tlo = t1 end
                            if t2 < thi then thi = t2 axis = 2 end
                            if tlo > thi then ok = false end
                        end
                    end
                    if ok then
                        if dg > -1e-9 and dg < 1e-9 then
                            if g0 < -1 or g0 > 1 then ok = false end
                        else
                            local t1, t2 = (-1 - g0) / dg, (1 - g0) / dg
                            if t1 > t2 then t1, t2 = t2, t1 end
                            if t1 > tlo then tlo = t1 end
                            if t2 < thi then thi = t2 axis = 3 end
                            if tlo > thi then ok = false end
                        end
                    end
                    if ok and axis > 0 then
                        local idx = row + px + 1
                        local old = zbuf[idx]
                        if old == nil or thi > old then
                            local nx, ny, nz
                            if axis == 1 then
                                local sg = (da > 0) and 1 or -1
                                nx, ny, nz = sg * s.nax, sg * s.nay, sg * s.naz
                            elseif axis == 2 then
                                local sg = (db > 0) and 1 or -1
                                nx, ny, nz = sg * s.nbx, sg * s.nby, sg * s.nbz
                            else
                                local sg = (dg > 0) and 1 or -1
                                nx, ny, nz = sg * s.ngx, sg * s.ngy, sg * s.ngz
                            end
                            local lam = nx * Lx + ny * Ly + nz * Lz
                            if lam < 0 then lam = 0 end
                            local ndv = nx * Ex + ny * Ey + nz * Ez
                            if ndv < 0 then ndv = -ndv end
                            local rim = 1 - ndv
                            rim = rim * rim
                            local shade = 0.42 + 0.62 * lam
                            local rr = r0c * shade + 10 + rim * 52
                            local gg = g0c * shade + 10 + rim * 34
                            local bb = b0c * shade + 14 + rim * 128
                            if rr > 255 then rr = 255 end
                            if gg > 255 then gg = 255 end
                            if bb > 255 then bb = 255 end
                            zbuf[idx] = thi
                            cbuf[idx] = math.floor(rr) * 65536 + math.floor(gg) * 256 + math.floor(bb)
                        end
                    end
                end
            end
        end

        local rows = {}
        local ss2 = ss * ss
        for y = 0, h - 1 do
            local row = { "\0" }
            for x = 0, w - 1 do
                local sr, sg, sb, cnt = 0, 0, 0, 0
                for dy = 0, ss - 1 do
                    local base = (y * ss + dy) * sw
                    for dx = 0, ss - 1 do
                        local c = cbuf[base + x * ss + dx + 1]
                        if c then
                            sr = sr + math.floor(c / 65536)
                            sg = sg + (math.floor(c / 256) % 256)
                            sb = sb + (c % 256)
                            cnt = cnt + 1
                        end
                    end
                end
                if cnt == 0 then
                    row[#row + 1] = "\0\0\0\0"
                else
                    local inv = 1 / cnt
                    local aa = math.floor(cnt / ss2 * 255 + 0.5)
                    row[#row + 1] = string.char(math.floor(sr * inv + 0.5), math.floor(sg * inv + 0.5),
                        math.floor(sb * inv + 0.5), aa)
                end
            end
            rows[#rows + 1] = table.concat(row)
        end
        return pvPng(w, h, table.concat(rows))
    end

    -- ── icon lookup: plan -> { key, url, assetId, cdn } ───────────────────────
    local function pvIconInfo(plan)
        if plan.kind == "charm" then
            local e = PV.charmMap and PV.charmMap[plan.name]
            if type(e) == "table" and type(e.file) == "string" and e.file ~= "" then
                local file = e.file
                return {
                    key = "charm_" .. string.gsub(string.lower(file), "[^%w]", "_"),
                    url = CHARM_IMG_BASE .. file,
                }
            end
            return nil
        elseif plan.kind == "finisher" then
            local e = PV.finMap and PV.finMap[plan.name]
            if type(e) == "table" and type(e.file) == "string" then
                local id = string.match(e.file, "(%d+)")
                if id then
                    return { key = "fin_" .. id, url = FIN_IMG_BASE .. id .. ".png", assetId = id }
                end
            end
            return nil
        end
        local wm = PV.skinMap and PV.skinMap[plan.weapon]
        local e = wm and wm[plan.skin]
        if type(e) == "table" and e.assetId ~= nil then
            local id = tostring(e.assetId)
            local src = type(e.src) == "string" and e.src ~= "" and e.src or nil
            return {
                key = "skin_" .. id,
                url = src and (SITE_BASE .. src) or nil,
                assetId = id,
                cdn = e.cdnUrl,
            }
        end
        return nil
    end

    -- ── metadata: embedded tables first (first-run installs), local cache overlays ──
    -- Embedded metadata is generated at build time from the public rivals-skins data,
    -- so no metadata download is ever needed. Icons come from the disk cache; a cache
    -- miss is fetched once, on demand, after PV_DWELL seconds on the same selection.
    local function pvParseEmbeddedMeta()
        PV.skinMap = {}
        for w, s, id, src in string.gmatch(PV_META_SKINS or "", "([^\t\r\n]+)\t([^\t\r\n]+)\t([^\t\r\n]+)\t([^\r\n]+)") do
            local wm = PV.skinMap[w]
            if not wm then wm = {} PV.skinMap[w] = wm end
            wm[s] = { assetId = id, src = src }
        end
        PV.charmMap, PV.finMap = {}, {}
        for nm, file in string.gmatch(PV_META_CHARMS or "", "([^\t\r\n]+)\t([^\t\r\n]+)") do
            PV.charmMap[nm] = { file = file }
        end
        for nm, id in string.gmatch(PV_META_FINS or "", "([^\t\r\n]+)\t([^\t\r\n]+)") do
            PV.finMap[nm] = { file = id .. ".png" }
        end
    end

    local function pvLoadMeta()
        pvParseEmbeddedMeta()
        local hs = game:GetService("HttpService")
        local function fetchText(name, minLen)
            local okc, cached = pcall(readfile, PV_DIR .. name)
            if okc and type(cached) == "string" and #cached >= minLen then return cached end
            return nil
        end

        -- 1) skin icon map from an older external cache: weapon -> skin -> { assetId, src, cdnUrl }
        local raw = fetchText("skin_map.txt", 1000)
        if raw then
            local okd, mp = pcall(function() return hs:JSONDecode(raw) end)
            if okd and type(mp) == "table" then
                for w, wm in pairs(mp) do
                    if type(wm) == "table" then
                        local dst = PV.skinMap[w]
                        if not dst then dst = {} PV.skinMap[w] = dst end
                        for s, e in pairs(wm) do
                            if type(e) == "table" and e.assetId ~= nil then dst[s] = e end
                        end
                    end
                end
            end
        end

        -- 2) cosmetics index from an external cache: FINISHERS and CHARMS as [name, rarity, icon file]
        local cs = fetchText("cosmetics.txt", 1000)
        if cs then
            local fi = string.find(cs, "window.FINISHERS", 1, true)
            local ci = string.find(cs, "window.CHARMS", 1, true)
            if fi and ci and ci > fi then
                local function parsePart(part, dst)
                    for nm, rar, file in string.gmatch(part, '%[%s*"([^"]*)"%s*,%s*"([^"]*)"%s*,%s*"([^"]*)"%s*%]') do
                        dst[nm] = { rarity = rar, file = file }
                    end
                end
                parsePart(string.sub(cs, fi, ci - 1), PV.finMap)
                parsePart(string.sub(cs, ci), PV.charmMap)
            end
        end
    end

    -- ── lazy first-run icon download (one small PNG at a time) ─────────────────
    -- httpget is synchronous in Matcha, so it is only called for a single icon after
    -- the user has held the same selection for PV_DWELL seconds, never during boot /
    -- park windows, with a cooldown and a failure backoff. Every fetched PNG is written
    -- to the disk cache so later visits and later runs stay instant.
    local function pvFetchReady(now)
        if S.stopReq or S.dead then return false end
        if now < (PV.netRetryAt or 0) then return false end
        if S.bootUntil and now < S.bootUntil then return false end
        if S.parkUntil and now < S.parkUntil then return false end
        return type(httpget) == "function"
    end

    local function pvDownload(info)
        if type(httpget) ~= "function" then return nil end
        local data = nil
        if type(info.url) == "string" and info.url ~= "" then
            local ok, body = pcall(httpget, info.url)
            if ok and pvIsPng(body) then data = body end
        end
        if not data and info.assetId then
            -- Roblox thumbnail API fallback: JSON lookup, then the CDN PNG
            local okj, js = pcall(httpget, THUMB_API .. tostring(info.assetId)
                .. "&size=150x150&format=Png&isCircular=false")
            if okj and type(js) == "string" then
                local u = string.match(js, '"imageUrl":"([^"]+)"')
                if u then
                    u = string.gsub(u, "\\/", "/")
                    local okb, body = pcall(httpget, u)
                    if okb and pvIsPng(body) then data = body end
                end
            end
        end
        return data
    end

    local function pvEnsureWorker()
        if PV.worker then return end
        PV.canWorker = true
        PV.worker = true
        if not PV.dirReady then
            pcall(makefolder, CFG.dir)
            pcall(makefolder, PV_DIR)
            PV.dirReady = true
        end
        if not PV.metaLoaded then
            pcall(pvLoadMeta)
            PV.metaLoaded = true
        end
    end

    local function pvGetImage()
        if PV.img then return PV.img end
        local ok, d = pcall(Drawing.new, "Image")
        if not ok or not d then return nil end
        pcall(function()
            d.Visible = false
            d.ZIndex = 58
        end)
        PV.img = d
        if UI and UI.items then UI.items[#UI.items + 1] = { d = d } end
        return d
    end

    local function pvHide()
        if PV.img and PV.imgVis then
            PV.imgVis = false
            pcall(function() PV.img.Visible = false end)
        end
    end

    -- ── plan: what the current selection shows (target, not source) ──────────
    local function pvPlan()
        local tab = R.tab
        local sel = R.wsel
        if type(sel) ~= "string" or sel == "" then return nil end
        if tab == TAB_SKINS then
            local desired = S.desired and S.desired[sel]
            local target = nil
            if type(desired) == "string" and desired ~= "" and desired ~= "(default)" then target = desired end
            return {
                kind = target and "skin" or "stock",
                key = "skin|" .. sel .. "|" .. (target or "Standard"),
                name = target or sel,
                weapon = sel,
                skin = target or "Standard",
            }
        elseif tab == TAB_CHARMS then
            local d = S.cos and S.cos.desired and S.cos.desired.charm
            local to = (d and d[sel]) or sel
            return { kind = "charm", key = "charm|" .. sel .. "|" .. tostring(to), name = to, from = sel }
        elseif tab == TAB_FINISHERS then
            local d = S.cos and S.cos.desired and S.cos.desired.finisher
            local to = (d and d[sel]) or sel
            return { kind = "finisher", key = "fin|" .. sel .. "|" .. tostring(to), name = to, from = sel }
        end
        return nil
    end

    local function pvResolveModel(plan)
        local model = nil
        pcall(function()
            local lp = Players.LocalPlayer
            local ps = lp:FindFirstChild("PlayerScripts")
            local assets = ps and ps:FindFirstChild("Assets")
            if not assets then return end
            if plan.kind == "charm" then
                local ch = assets:FindFirstChild("Charms")
                model = ch and ch:FindFirstChild(plan.name) or nil
                return
            end
            local vm = assets:FindFirstChild("ViewModels")
            if not vm then return end
            if plan.kind == "stock" then
                local wf = vm:FindFirstChild("Weapons")
                model = wf and wf:FindFirstChild(plan.weapon) or nil
                return
            end
            local e = S.skinIndex and S.skinIndex[plan.name]
            local folder = e and e.folder
            if folder then
                local f = vm:FindFirstChild(folder)
                model = f and f:FindFirstChild(plan.name) or nil
            end
            if not model then
                local fs = vm:GetChildren()
                for i = 1, #fs do
                    local m = fs[i]:FindFirstChild(plan.name)
                    if m then model = m break end
                end
            end
        end)
        return model
    end

    local function pvRenderBoxes(plan, model, yaw, pitch, ss)
        local bkey = plan.key .. "|box"
        local boxes = PV.boxes[bkey]
        if boxes == nil then
            local ok, b = pcall(pvBuildBoxes, model)
            if not ok or type(b) ~= "table" or #b == 0 then
                PV.boxes[bkey] = false
                return nil
            end
            boxes = b
            PV.boxes[bkey] = boxes
            PV.boxOrder[#PV.boxOrder + 1] = bkey
            while #PV.boxOrder > 16 do
                local old = table.remove(PV.boxOrder, 1)
                PV.boxes[old] = nil
            end
        elseif boxes == false then
            return nil
        end
        local ok2, png = pcall(pvRender, boxes, STAGE_IN, STAGE_IN, yaw, pitch, ss or 2)
        if ok2 and type(png) == "string" then return png end
        return nil
    end

    local function pvDraw()
        local plan = R.pv
        if not plan or not UI.open then
            pvHide()
            PV.key = nil
            PV.dragging = false
            return
        end
        pvEnsureWorker()
        local img = pvGetImage()
        local now = os.clock()
        local metaReady = PV.metaLoaded or not PV.canWorker
        local pkey = plan.key
        local gA = R.gA or 1

        -- keep the in-memory icon cache bounded (drop oldest not on screen); clear the
        -- per-plan disk/retry flags too so scrolling back re-reads the file from disk
        while #PV.iconOrder > 64 do
            local old = table.remove(PV.iconOrder, 1)
            if old ~= PV.key and old ~= pkey then
                PV.icons[old] = nil
                PV.diskTried[old] = nil
                PV.iconFail[old] = nil
            end
        end

        -- Wing placement: right of the window, top aligned with the list rows; flips left / clamps near edges.
        local wx, wy = WIN_W + WING_GAP, PANE_Y + 24
        local vw, vh = R.viewW or 1920, R.viewH or 1080
        local ox, oy = R.ox or 0, R.oy or 0
        if ox + wx + PW > vw - 2 then wx = -WING_GAP - PW end
        if ox + wx < 2 then wx = math.max(2 - ox, vw - 2 - PW - ox) end
        local maxWy = vh - 4 - PH - oy
        if wy > maxWy then wy = maxWy end
        if oy + wy < 2 then wy = 2 - oy end
        local sx, sy = wx + 11, wy + 35
        local hover = R.hit(sx, sy, STAGE, STAGE)

        if PV.key ~= pkey then
            PV.key = pkey
            PV.planAt = now
            PV.yaw, PV.pitch = 0, 0.30
            PV.dragging = false
            PV.boxKey = nil
            PV.boxPng = nil
            PV.boxDirty = true
            PV.boxHi = false
            PV.lastRender = 0
            PV.loaded = false
            PV.setKey = nil
            PV.setData = nil
            -- a fresh selection always retries the disk read instead of trusting a
            -- stale miss from an earlier visit
            PV.diskTried[pkey] = nil
            PV.iconFail[pkey] = nil
        end

        -- 1) icon: memory, then disk cache, then one lazy first-run download
        local png = PV.icons[pkey]
        local info = nil
        if not png and metaReady then
            info = PV.info[pkey]
            if info == nil then
                local ok, inf = pcall(pvIconInfo, plan)
                info = (ok and inf) or false
                PV.info[pkey] = info
            end
            if info then
                if not PV.diskTried[pkey] then
                    PV.diskTried[pkey] = true
                    local okr, data = pcall(readfile, PV_DIR .. info.key .. ".txt")
                    if okr and pvIsPng(data) then
                        PV.icons[pkey] = data
                        PV.iconOrder[#PV.iconOrder + 1] = pkey
                        png = data
                    end
                end
                if not png and PV.iconFail[pkey] == nil and PV.key == pkey
                    and now - (PV.planAt or now) >= PV_DWELL
                    and now - (PV.lastFetchAt or -1) >= 0.25
                    and pvFetchReady(now) then
                    PV.lastFetchAt = now
                    local data = pvDownload(info)
                    if data then
                        PV.icons[pkey] = data
                        PV.iconOrder[#PV.iconOrder + 1] = pkey
                        png = data
                        PV.netFails = 0
                        pcall(writefile, PV_DIR .. info.key .. ".txt", data)
                    else
                        PV.iconFail[pkey] = now
                        PV.netFails = (PV.netFails or 0) + 1
                        PV.netRetryAt = now + math.min(30, 2 * PV.netFails)
                    end
                end
            end
        end

        local iconPending = false
        if not png then
            if not metaReady then
                iconPending = true
            elseif info and PV.iconFail[pkey] == nil and now >= (PV.netRetryAt or 0) then
                iconPending = true -- waiting out the dwell or fetching this icon
            end
        end

        -- 2) no icon -> live model fallback (drag-to-spin)
        local usingBoxes = false
        if not png and not iconPending then
            local model = PV.models[pkey]
            if model == nil then
                local missAt = PV.modelMiss[pkey]
                if not missAt or now - missAt > 2 then
                    local okm, m = pcall(pvResolveModel, plan)
                    if okm and m then
                        model = m
                        PV.models[pkey] = m
                        PV.modelOrder[#PV.modelOrder + 1] = pkey
                        while #PV.modelOrder > 24 do
                            local old = table.remove(PV.modelOrder, 1)
                            if old ~= pkey and old ~= PV.key then PV.models[old] = nil end
                        end
                    else
                        PV.modelMiss[pkey] = now
                    end
                end
            end
            if model then
                usingBoxes = true
                if hover and R.clicked and not PV.dragging then
                    PV.dragging = true
                    PV.dragX, PV.dragY = R.mx, R.my
                end
                if PV.dragging then
                    if R.down then
                        local dx, dy = R.mx - PV.dragX, R.my - PV.dragY
                        if dx ~= 0 or dy ~= 0 then
                            PV.dragX, PV.dragY = R.mx, R.my
                            PV.yaw = PV.yaw - dx * 0.012
                            PV.pitch = math.clamp(PV.pitch + dy * 0.008, -0.9, 1.15)
                            PV.boxDirty = true
                            PV.boxHi = false
                        end
                    else
                        PV.dragging = false
                        PV.boxDirty = true -- re-render settled view at full quality
                    end
                end
                local atRest = PV.yaw == 0 and PV.pitch == 0.30
                if not PV.dragging then
                    if PV.boxKey ~= pkey or PV.boxDirty or not PV.boxPng then
                        local cached = atRest and PV.best[pkey] or nil
                        if cached then
                            PV.boxPng, PV.boxKey = cached, pkey
                            PV.boxDirty, PV.boxHi = false, true
                        else
                            local r = pvRenderBoxes(plan, model, PV.yaw, PV.pitch, atRest and 2 or 1)
                            if r then
                                PV.boxPng, PV.boxKey = r, pkey
                                PV.boxDirty, PV.boxHi = false, atRest
                                if atRest then
                                    if not PV.best[pkey] then PV.bestOrder[#PV.bestOrder + 1] = pkey end
                                    PV.best[pkey] = r
                                    while #PV.bestOrder > 8 do
                                        local old = table.remove(PV.bestOrder, 1)
                                        PV.best[old] = nil
                                    end
                                end
                            end
                        end
                    end
                elseif PV.boxDirty and now - PV.lastRender >= 0.045 then
                    PV.lastRender = now
                    local r = pvRenderBoxes(plan, model, PV.yaw, PV.pitch, 1)
                    if r then
                        PV.boxPng, PV.boxKey = r, pkey
                        PV.boxDirty, PV.boxHi = false, false
                    end
                end
                if PV.boxKey == pkey and PV.boxPng then png = PV.boxPng end
            end
        elseif PV.dragging then
            PV.dragging = false
        end

        -- 3) hand bytes to the single pooled Image, poll decode once per change
        if img and png then
            if PV.setKey ~= pkey or PV.setData ~= png then
                pcall(function() img.Data = png end)
                PV.setKey, PV.setData = pkey, png
                PV.loaded = false
                PV.setAt = now
            elseif not PV.loaded and now - PV.setAt >= 0.015 then
                local okl, isl = pcall(function() return img.IsLoaded end)
                if okl and isl == true then PV.loaded = true end
            end
        end
        local ready = img ~= nil and png ~= nil and PV.setKey == pkey and PV.setData == png and PV.loaded

        -- 4) the wing: whitish-lavender halo (same recipe as the window), black contour, 1px grey border, flat fill
        for i = 1, 16 do
            local f = i / 16
            R.out(wx - i, wy - i, PW + i * 2, PH + i * 2, R.haloWing[i], 0.80 * (1 - f) * (1 - f) * (1 - f) + 0.018, 41, 1)
        end
        R.rect(wx - 1, wy - 1, PW + 2, PH + 2, PAL.black, 1, 46)
        R.rect(wx, wy, PW, PH, PAL.gray60, 1, 47)
        R.rect(wx + 1, wy + 1, PW - 2, PH - 2, PAL.surface, 1, 48)

        -- Header band mirrors the list panes: title inside the wing, hairline below it.
        R.text(wx + 11, wy + 5, "preview", PAL.accentHi, 1, 55)
        R.rect(wx + 1, wy + 22, PW - 2, 1, PAL.hair, 1, 51)

        R.rect(sx, sy, STAGE, STAGE, PAL.inset, 1, 50)
        if not ready then
            local msg, col = "no preview", PAL.t120
            if png then
                msg, col = "loading image..", PAL.t160
            elseif iconPending then
                msg, col = "loading preview..", PAL.t160
            end
            local mw = tw(msg)
            R.text(sx + math.floor((STAGE - mw) / 2 + 0.5), sy + math.floor((STAGE - 14) / 2 + 0.5), msg, col, 1, 63)
        end
        R.out(sx, sy, STAGE, STAGE, (hover and usingBoxes) and PAL.accent or PAL.gray60, 1, 51, 1)

        if img then
            if ready and gA > 0.06 and UI.open then
                local ix, iy = math.floor(ox + sx + 1 + 0.5), math.floor(oy + sy + 1 + 0.5)
                if PV.imgX ~= ix or PV.imgY ~= iy then
                    PV.imgX, PV.imgY = ix, iy
                    pcall(function() img.Position = Vector2.new(ix, iy) end)
                end
                if not PV.imgSized then
                    PV.imgSized = true
                    pcall(function() img.Size = Vector2.new(STAGE_IN, STAGE_IN) img.ZIndex = 58 end)
                end
                if not PV.imgT or math.abs(PV.imgT - gA) > 0.004 then
                    PV.imgT = gA
                    pcall(function() img.Transparency = gA end)
                end
                if not PV.imgVis then
                    PV.imgVis = true
                    pcall(function() img.Visible = true end)
                end
            else
                pvHide()
            end
        end
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- WIDGETS (Purrly Saviour: square corners, flat fills, 1px outlines, violet accent)
    -- ════════════════════════════════════════════════════════════════════════
    -- Checkbox: 10x10 square, violet fill + dark tick when on, dark hole + gray
    -- outline when off; lowercase label at +16.
    local function checkbox(x, y, label, value)
        local w = 16 + tw(label)
        local hit = R.hit(x - 4, y - 5, w + 10, 20)
        if value then
            R.rect(x, y, 10, 10, hit and PAL.accentHi or PAL.accent, 1, 61)
            R.text(x + 2, y - 1, "x", PAL.onAccent, 1, 62)
        else
            R.rect(x, y, 10, 10, PAL.inset, 1, 61)
            R.out(x, y, 10, 10, hit and PAL.gray80 or PAL.gray60, 1, 62, 1)
        end
        R.text(x + 16, y - 1, label, hit and PAL.white or (value and PAL.t220 or PAL.t160), 1, 63)
        if R.clicked and hit then return not value end
        return value
    end

    -- Square button. active=true → solid violet accent (primary / toggled on);
    -- neutral = flat grey face with a 1px grey outline.
    local function button(x, y, w, h, label, active, enabled)
        local hit = enabled ~= false and R.hit(x, y, w, h) or false
        local fill, rim, tc
        if active then
            fill = hit and PAL.accentHi or PAL.accent
            rim = hit and PAL.white or PAL.accentHi
            tc = PAL.onAccent
        else
            fill = hit and PAL.btn or PAL.field
            rim = hit and PAL.gray80 or PAL.gray60
            tc = hit and PAL.white or PAL.t220
        end
        if enabled == false then fill, rim, tc = PAL.field, PAL.gray60, PAL.gray75 end
        R.rect(x, y, w, h, fill, 1, 60)
        R.out(x, y, w, h, rim, 1, 61, 1)
        R.text(x + math.floor((w - tw(label)) / 2), y + math.floor((h - 13) / 2) + 1, label, tc, 1, 64)
        return hit
    end

    -- Keybind box (Settings / Spoof "None" in Purrly): flat field, 1px grey outline.
    local function keybindButton(x, y, label)
        local w = tw(label) + 16
        local hit = R.hit(x, y, w, 20)
        R.rect(x, y, w, 20, hit and PAL.btn or PAL.field, 1, 60)
        R.out(x, y, w, 20, hit and PAL.gray80 or PAL.gray60, 1, 61, 1)
        R.text(x + 8, y + 4, label, PAL.white, 1, 64)
        return hit
    end

    -- Dropdown box (Spoof input): 140x20 flat field, 1px outline; opens R.popup below.
    local function comboBox(x, y, opts, selIdx, open)
        local hit = R.hit(x, y, BOX_W, 20)
        R.rect(x, y, BOX_W, 20, PAL.field, 1, 60)
        R.out(x, y, BOX_W, 20, open and PAL.accent or (hit and PAL.gray80 or PAL.gray60), 1, 61, 1)
        R.text(x + 8, y + 4, opts[selIdx] or "?", open and PAL.accentHi or PAL.white, 1, 64)
        R.text(x + BOX_W - 14, y + 4, open and "-" or "+", PAL.t160, 1, 64)
        return hit
    end

    local function drawPopup(p)
        local n = #p.opts
        local x, y, w = p.bx, p.by + 21, BOX_W
        R.rect(x, y, w, n * 18 + 4, PAL.panel, 1, 70)
        R.out(x, y, w, n * 18 + 4, PAL.gray60, 1, 71, 1)
        for i = 1, n do
            local oy = y + 2 + (i - 1) * 18
            local hit = R.hit(x + 2, oy, w - 4, 18)
            local sel = i == p.sel
            if hit then R.rect(x + 2, oy, w - 4, 18, PAL.gray60, 1, 72)
            elseif sel then R.rect(x + 2, oy, w - 4, 18, PAL.accentBg, 1, 72) end
            R.text(x + 8, oy + 3, p.opts[i], sel and PAL.accentHi or (hit and PAL.white or PAL.t220), 1, 73)
            if hit and R.clicked then
                R.popupPick = i
                return
            end
        end
        -- Any click that missed an option row dismisses the popup (box, gap, outside)
        if R.clicked then
            R.popup = nil
            R.curCombo = nil
        end
    end

    -- Text input: square dark field, 1px grey outline (violet while focused), violet caret.
    local function textInput(x, y, w, h, value, focused, cursor, placeholder)
        local hit = R.hit(x, y, w, h)
        R.rect(x, y, w, h, PAL.field, 1, 60)
        R.out(x, y, w, h, focused and PAL.accent or (hit and PAL.gray80 or PAL.gray60), 1, 61, 1)
        local showVal = value ~= ""
        local shown = showVal and value or placeholder
        local maxChars = math.floor((w - 14) / CHAR_W)
        R.text(x + 7, y + math.floor((h - 13) / 2) + 1, string.sub(shown, 1, maxChars), showVal and PAL.white or PAL.t150, 1, 64)
        if focused then
            local cpos = math.clamp(cursor or #value, 0, math.max(0, maxChars - 1))
            local cx = x + 7 + cpos * CHAR_W
            if (R.now * 2) % 2 < 1.2 then
                R.rect(math.min(cx, x + w - 8), y + 4, 1, h - 8, PAL.accentHi, 1, 65)
            end
        end
        return hit
    end

    -- List row: square violet-tinted selection + 2px accent bar, square hover fill.
    -- Optional `star` draws the favorite toggle in an 18px cell on the left (skin rows);
    -- returns rowHit, starHit. Left rows pass no star and keep the old 12px text inset.
    local function listRow(x, y, w, text, mark, markCol, selected, empty, star, starOn)
        if empty then return false, false end
        local hit = R.hit(x, y, w, ROW_H)
        local starHit = star ~= nil and R.hit(x, y, 18, ROW_H) or false
        if selected then
            R.rect(x, y, w, ROW_H, PAL.accentBg, 1, 57)
            R.rect(x, y, 2, ROW_H, PAL.accent, 1, 58)
        elseif hit then
            R.rect(x, y, w, ROW_H, PAL.rowHover, 1, 57)
        end
        local tc = (selected or hit) and PAL.white or PAL.t220
        local tx = x + 12
        if star ~= nil then
            -- Favorite star: accent-lit when starred, white on hover, dim otherwise.
            if starHit and not selected then R.rect(x, y, 18, ROW_H, PAL.rowHover, 1, 58) end
            R.text(x + 7, y + 3, star, starOn and PAL.accentHi or (starHit and PAL.white or PAL.t150), 1, 62)
            tx = x + 24
        end
        local mw = (mark and mark ~= "") and (tw(mark) + 14) or 0
        R.text(tx, y + 3, fit(text, x + w - 12 - tx - mw), tc, 1, 62)
        if mark and mark ~= "" then
            R.text(x + w - 14 - tw(mark), y + 3, mark, markCol or PAL.accentHi, 1, 62)
        end
        return hit, starHit
    end

    local function inputState(id, init, maxLen)
        local q = R.inputsById[id]
        if not q then
            q = { s = init or "", maxLen = maxLen }
            R.inputsById[id] = q
        else
            q.maxLen = maxLen
        end
        return q
    end

    local function paneFrame(x, y, w, h)
        R.rect(x, y, w, h, PAL.surface, 1, 52)
        R.out(x, y, w, h, PAL.gray60, 1, 53, 1)
    end

    -- Fieldset group box (Purrly): flat dark pane, 1px grey outline, square corners;
    -- the group name sits in a gap in the top border, centered inside a 16px mask so
    -- the glyphs never touch the border line.
    local function paneBox(x, y, w, h, title)
        paneFrame(x, y, w, h)
        if title and title ~= "" then
            local t = fit(title, w - 36)
            R.rect(x + 12, y - 8, tw(t) + 10, 16, PAL.surface, 1, 54)
            R.text(x + 17, y - 7, t, PAL.accentHi, 1, 55)
        end
    end

    -- List pane: title sits inside a header band above a hairline instead of cutting the
    -- top border; rows start at ROWS_TOP, so the legend and the pager never crowd them.
    local function paneHeader(x, y, w, h, title)
        paneFrame(x, y, w, h)
        R.text(x + 11, y + 5, fit(title or "", w - 22), PAL.accentHi, 1, 55)
        R.rect(x + 1, y + 22, w - 2, 1, PAL.hair, 1, 51)
    end

    -- Pager "< page/pages >" right-aligned at xRight. Returns prevHit, nextHit.
    local function pager(xRight, y, page, pages)
        local s = "< " .. page .. "/" .. pages .. " >"
        local w = tw(s)
        local x = xRight - w
        local prevHit = R.hit(x - 4, y - 4, 19, 21)
        local nextHit = R.hit(x + w - 14, y - 4, 19, 21)
        local canPrev, canNext = page > 1, page < pages
        R.text(x, y, "<", canPrev and (prevHit and PAL.white or PAL.t220) or PAL.gray75, 1, 62)
        R.text(x + 2 * CHAR_W, y, page .. "/" .. pages, PAL.t160, 1, 62)
        R.text(x + w - CHAR_W, y, ">", canNext and (nextHit and PAL.white or PAL.t220) or PAL.gray75, 1, 62)
        return canPrev and prevHit, canNext and nextHit
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- MODEL (same data as the source script's refreshUI)
    -- ════════════════════════════════════════════════════════════════════════
    function R.kind()
        if R.tab == TAB_CHARMS then return "charm" end
        if R.tab == TAB_FINISHERS then return "finisher" end
        return nil
    end

    function R.catName()
        return SKIN_CATS[R.scat] or "All"
    end

    -- Source list for the charm/finisher tabs: what the player actually carries, so the
    -- swap renames the equipped item instead of an arbitrary catalog entry. Desired and
    -- applied keys stay listed even if the loadout changed so they can always be undone.
    local function cosSourceList(kind)
        local out, seen = {}, {}
        local eq = S.cos.equipped and S.cos.equipped[kind]
        if eq then
            for i = 1, #eq do
                local n = eq[i]
                if n and n ~= "" and not seen[n] then seen[n] = true out[#out + 1] = n end
            end
        end
        for from in pairs(S.cos.desired[kind]) do
            if not seen[from] then seen[from] = true out[#out + 1] = from end
        end
        for from in pairs(S.cos.applied[kind]) do
            if not seen[from] then seen[from] = true out[#out + 1] = from end
        end
        if #out == 0 then
            local list = S.cos.lists[kind] or {}
            for i = 1, #list do out[i] = list[i] end
        end
        table.sort(out)
        return out
    end

    local function computeModel()
        S.uiDirty = false
        UI.tipName = nil
        R.pv = nil
        R.str.status = wrap(S.status or "", 80, 2)
        R.str.ok = S.statusOk

        if R.tab == TAB_SPOOF then
            UI.wlist, UI.slist = {}, {}
            if SP then
                local SS = SP.state
                R.spoof = {
                    enabled = SS.enabled == true,
                    input = table.find(CONTROLS, SS.input) or 1,
                    badge = SS.badge == true,
                    level = SS.edit == "level" and (SS.buffer .. "|") or (SS.level ~= "" and SS.level or "(original)"),
                    streak = SS.edit == "streak" and (SS.buffer .. "|") or (SS.streak ~= "" and SS.streak or "(original)"),
                    editLevel = SS.edit == "level",
                    editStreak = SS.edit == "streak",
                }
            end
            return
        end
        if R.tab == TAB_RANKS then
            UI.wlist, UI.slist = {}, {}
            return
        end
        local kind = R.kind()
        local desired = kind and S.cos.desired[kind] or S.desired
        local cat = R.catName()
        UI.cat = cat
        local wsrc = S.weapons
        local wl
        local wkey = tostring(kind) .. "|" .. cat
        if kind then
            wl = cosSourceList(kind)
        elseif not UI.sortApplied and UI._wlCache and UI._wlCache.key == wkey and UI._wlCache.src == wsrc then
            wl = UI._wlCache.list
        else
            wl = {}
            for i = 1, #S.weapons do
                local w = S.weapons[i]
                local c = CATEGORY[w] or "Utility"
                if cat == "All" or c == cat then wl[#wl + 1] = w end
            end
            if not UI.sortApplied then UI._wlCache = { key = wkey, src = wsrc, list = wl } end
        end
        if not kind and UI.sortApplied then
            local ord = {}
            for i = 1, #wl do ord[wl[i]] = i end
            table.sort(wl, function(a, b)
                local da, db = S.desired[a] ~= nil, S.desired[b] ~= nil
                if da ~= db then return da end
                return (ord[a] or 0) < (ord[b] or 0)
            end)
        end
        local prev = UI._wsel
        local sel = prev and table.find(wl, prev) and prev or wl[1]
        UI._wsel = sel
        UI.wsel = sel
        R.wsel = sel
        UI.wlist = wl
        local wpages = math.max(1, math.ceil(#wl / N_ROWS))
        UI.wPages = wpages
        R.wpages = wpages
        R.wpage = math.clamp(R.wpage, 1, wpages)
        UI.wpage = R.wpage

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
        local spages = math.max(1, math.ceil(#sl / N_ROWS))
        UI.sPages = spages
        R.spages = spages
        R.spage = math.clamp(R.spage, 1, spages)
        UI.spage = R.spage
        UI.slist = sl

        -- Pane header labels: source on the left, replacement on the right
        R.str.leftHead = kind and "equipped" or "weapon"
        R.str.rightHead = kind and "replace with" or "skin"

        -- Left rows: role names + on/wait marks
        for i = 1, N_ROWS do
            local r = R.lrows[i]
            if not r then r = {} R.lrows[i] = r end
            local w = wl[(R.wpage - 1) * N_ROWS + i]
            r.name = w
            r.selected = w ~= nil and w == sel
            r.mark, r.markCol = "", nil
            if w then
                local d = desired[w]
                if d then
                    local on
                    if kind then
                        local rec = S.cos.applied[kind][w]
                        on = rec ~= nil and rec.to == d
                    else
                        local ap = S.applied[w]
                        on = ap and ap.skin == d
                    end
                    r.mark = on and "on" or "wait"
                    r.markCol = on and PAL.accent or PAL.warn
                end
            end
        end

        -- Right rows: shows-as names + status marks
        local dsel = sel and (kind and S.cos.desired[kind][sel] or S.desired[sel]) or nil
        for i = 1, N_ROWS do
            local r = R.rrows[i]
            if not r then r = {} R.rrows[i] = r end
            local s = sl[(R.spage - 1) * N_ROWS + i]
            r.name = s
            local chosen = s ~= nil and ((s == "(default)" and dsel == nil) or s == dsel)
            r.selected = chosen
            r.mark, r.markCol = "", nil
            if s then
                if s ~= "(default)" and s == dsel then
                    if kind then
                        local rec = sel and S.cos.applied[kind][sel]
                        if rec and rec.to == s then
                            r.mark = "on"
                            r.markCol = PAL.accent
                        else
                            r.mark = "wait"
                            r.markCol = PAL.warn
                        end
                    else
                        local ap = sel and S.applied[sel]
                        local ov = sel and S.over[sel]
                        if ap and ap.skin == s then
                            if ov and ov.skin == s then
                                r.mark = "on"
                                r.markCol = PAL.accent
                            else
                                r.mark = "model only"
                                r.markCol = PAL.warn
                            end
                        else
                            r.mark = "wait"
                            r.markCol = PAL.warn
                        end
                    end
                elseif not kind and s ~= "(default)" and sel and S.equipped[sel] == s then
                    r.mark = "equipped"
                    r.markCol = PAL.t150
                end
            end
        end
        R.pv = pvPlan()
    end

    local function snapshotSpoof()
        if not SP then return "" end
        local ss = SP.state
        return table.concat({
            tostring(ss.status), tostring(ss.enabled), tostring(ss.input), tostring(ss.sent),
            tostring(ss.edit), tostring(ss.buffer), tostring(ss.level), tostring(ss.streak), tostring(ss.badge),
            tostring(SP.isFailed("level")), tostring(SP.isFailed("streak")),
            tostring(SP.isHeld("level")), tostring(SP.isHeld("streak")),
        }, "|")
    end
    R._spKey = ""

    -- ════════════════════════════════════════════════════════════════════════
    -- ACTIONS
    -- ════════════════════════════════════════════════════════════════════════
    local function clickLeftRow(i)
        local r = R.lrows[i]
        if not r or not r.name then return end
        UI._wsel = r.name
        R.wsel = r.name
        R.spage = 1
        S.uiDirty = true
    end

    local function clickRightRow(i)
        local r = R.rrows[i]
        local s = r and r.name
        local sel = R.wsel
        if not s or not sel then return end
        if s ~= "(default)" and (iskeypressed(0x10) == true or iskeypressed(0xA0) == true or iskeypressed(0xA1) == true) then
            pcall(setclipboard, s)
            setStatus(true, "copied: %s", s)
            return
        end
        local kind = R.kind()
        if kind then pickCos(kind, sel, s) else pick(sel, s) end
        S.uiDirty = true
    end

    local function restoreSelected()
        local sel = R.wsel
        if not sel then
            setStatus(true, "nothing selected")
            S.uiDirty = true
            return
        end
        local kind = R.kind()
        if kind then pickCos(kind, sel, "(default)") else pick(sel, "(default)") end
        S.uiDirty = true
    end

    -- Status strip: square violet accent bullet + up to 2 lines of wrapped status text.
    local function drawStatus()
        local st = R.str
        local lines = st.status or {}
        local c = st.ok == false and PAL.bad or PAL.accent
        R.rect(14, STATUS_Y + 5, 5, 5, c, 1, 61)
        for i = 1, 2 do
            if lines[i] and lines[i] ~= "" then
                R.text(26, STATUS_Y + (i - 1) * 15, lines[i], PAL.t220, 1, 63)
            end
        end
    end

    local function drawSearchBox()
        local q = inputState("search", X.query, SEARCH_MAX)
        if not X.focus then q.s = X.query end
        local focused = R.focusInput == "search"
        local hit = textInput(SEARCH_X, FOOT_Y, SEARCH_W, SEARCH_H, q.s, focused, R.focusCursor, "search ( / )")
        if R.clicked and hit and not focused then
            R.focusInput = "search"
            R.focusCursor = #q.s
            X.focus = true
            S.uiDirty = true
        end
    end

    -- Pane pagers (inside the pane, top-right): left pages weapons, right pages skins.
    local function drawValueHeader()
        local pgY = PANE_Y + 5
        local lp, ln = pager(LEFT_X + LEFT_W - 12, pgY, R.wpage, R.wpages)
        if R.clicked and lp then
            R.wpage -= 1
            R.spage = 1
            S.uiDirty = true
        end
        if R.clicked and ln then
            R.wpage += 1
            R.spage = 1
            S.uiDirty = true
        end
        local rp, rn = pager(RIGHT_X + RIGHT_W - 12, pgY, R.spage, R.spages)
        if R.clicked and rp then
            R.spage -= 1
            S.uiDirty = true
        end
        if R.clicked and rn then
            R.spage += 1
            S.uiDirty = true
        end
    end

    local function drawValueList()
        local lx, lw = LEFT_X + 7, LEFT_W - 14
        local rx, rw = RIGHT_X + 7, RIGHT_W - 14
        for i = 1, N_ROWS do
            local y = math.floor(ROWS_TOP + (i - 1) * ROW_STEP)
            local lr = R.lrows[i]
            local lhit = listRow(lx, y, lw, lr and lr.name or "", lr and lr.mark or "", lr and lr.markCol, lr and lr.selected, not (lr and lr.name))
            if lhit and R.clicked then clickLeftRow(i) end
            local rr = R.rrows[i]
            local s = rr and rr.name
            local canFav = s ~= nil and s ~= "(default)"
            local rhit, starHit = listRow(rx, y, rw, s or "", rr and rr.mark or "", rr and rr.markCol,
                rr and rr.selected, not s, canFav and "*" or nil, canFav and X.favs[s] == true or false)
            if canFav and ((starHit and R.clicked) or (rhit and R.clicked2)) then
                -- Star cell (left click) or right-click anywhere on the row toggles favorite
                -- without picking the skin. X.toggleFav bumps favVer so the list re-sorts.
                X.toggleFav(s)
                S.uiDirty = true
            elseif rhit and R.clicked then
                clickRightRow(i)
            end
        end
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- BODIES (green geometry/labels, Purrly Saviour square flat skin)
    -- ════════════════════════════════════════════════════════════════════════
    local function drawListBody()
        paneHeader(LEFT_X, PANE_Y, LEFT_W, PANE_H, R.str.leftHead or "weapon")
        paneHeader(RIGHT_X, PANE_Y, RIGHT_W, PANE_H, R.str.rightHead or "skin")
        drawValueHeader()
        drawValueList()
        pvDraw()
    end

    -- ── Spoof body ────────────────────────────────────────────────────────────
    local function drawSpoofBody()
        paneBox(FULL_X, PANE_Y, FULL_W, PANE_H, "spoof")
        local sp = R.spoof
        if not sp then
            R.text(28, 94, "spoof backend not ready", PAL.t160, 1, 63)
            return
        end
        local lx = 28
        local cx = FULL_X + FULL_W - 16 - BOX_W
        local cw = BOX_W

        -- Row 1: Input (combo box), vertically centred with its label
        local cid = "sp_input"
        local open = R.curCombo == cid
        R.text(lx, 94, "input (sent to server)", PAL.t220, 1, 63)
        if comboBox(cx, 90, CONTROLS, sp.input, open) and R.clicked then
            if open then
                R.popup = nil
                R.curCombo = nil
            else
                R.curCombo = cid
                R.popup = { id = cid, bx = cx, by = 90, x = cx, y = 90, opts = CONTROLS, sel = sp.input }
            end
        end

        -- Row 2: Enabled checkbox
        local en = checkbox(cx, 118, "spoof on", sp.enabled)
        if R.clicked and en ~= sp.enabled and SP then
            pcall(SP.setEnabled, en)
            S.uiDirty = true
        end

        -- Row 3: verified badge checkbox (Player::HasVerifiedBadge byte, local only)
        local bd0 = sp.badge == true
        local bd = checkbox(cx, 144, "verified badge", bd0)
        if R.clicked and bd ~= bd0 then
            if SP and type(SP.setBadge) == "function" then pcall(SP.setBadge, bd) end
            S.uiDirty = true
        end

        -- Rows 4/5: Level / Streak (local-only) edit boxes
        local function statRow(label, key, value, editing, y)
            R.text(lx, y + 4, label, PAL.t220, 1, 63)
            local hit = R.hit(cx, y, cw, 20)
            R.rect(cx, y, cw, 20, PAL.field, 1, 60)
            R.out(cx, y, cw, 20, editing and PAL.accent or (hit and PAL.gray80 or PAL.gray60), 1, 61, 1)
            local fail = SP and SP.isFailed(key)
            local col = fail and PAL.bad or (editing and PAL.accentHi or PAL.white)
            R.text(cx + 8, y + 4, fit(value, cw - 16), col, 1, 64)
            if hit and R.clicked then
                if SP then
                    if editing then
                        pcall(SP.commitEdit)
                    else
                        pcall(SP.clickRow, key == "level" and 3 or 4)
                    end
                end
                S.uiDirty = true
            end
        end
        statRow("level (local only)", "level", sp.level, sp.editLevel, 168)
        statRow("streak (local only)", "streak", sp.streak, sp.editStreak, 194)

        R.rect(lx, 226, FULL_W - 32, 1, PAL.hair, 1, 56)
        R.text(lx, 236, "hybrid mode for server input. badge/level/streak are local only.", PAL.t160, 1, 63)
        R.text(lx, 252, "enter saves    esc cancels    violet = applied, amber = waiting", PAL.t150, 1, 63)
        local ss = SP and SP.state or {}
        local stxt = "spoof: " .. tostring(ss.status or "")
        R.text(lx, 276, fit(stxt, FULL_W - 32), ((ss.enabled or ss.badge) and PAL.accentHi or PAL.t220), 1, 63)
    end

    -- ── Settings body ─────────────────────────────────────────────────────────
    local function drawSettingsBody()
        paneBox(FULL_X, PANE_Y, FULL_W, PANE_H, "settings")
        local lx = 28
        local y = 96
        local before, v

        before = CFG.allowMisfit ~= false
        v = checkbox(lx, y, "allow misfit (apply when model lookup fails)", before)
        if R.clicked and v ~= before then CFG.allowMisfit = v S.uiDirty = true end
        y += 26
        before = CFG.startOpen ~= false
        v = checkbox(lx, y, "start open (menu visible on load)", before)
        if R.clicked and v ~= before then CFG.startOpen = v S.uiDirty = true end
        y += 26
        before = UI.sortApplied == true
        v = checkbox(lx, y, "sort picked first", before)
        if R.clicked and v ~= before then UI.sortApplied = v S.uiDirty = true saveUI() end
        y += 26
        before = X.favOnly == true
        v = checkbox(lx, y, "favorites only", before)
        if R.clicked and v ~= before then X.favOnly = v S.uiDirty = true end
        y += 30

        R.text(lx, y + 4, "menu key", PAL.t220, 1, 63)
        local kl = R.capturing and "..." or keyLabel(CFG.toggleKey)
        if keybindButton(lx + 10 * CHAR_W, y, kl) and R.clicked and not R.capturing then
            startCapture()
        end
        y += 30

        local nfav = 0
        for _ in pairs(X.favs) do nfav += 1 end
        R.text(lx, y + 4, "favorites saved: " .. nfav, PAL.t220, 1, 63)
        if button(lx + 20 * CHAR_W, y, 112, 21, "clear favorites", true) and R.clicked then
            for k in pairs(X.favs) do X.favs[k] = nil end
            X.favVer += 1
            X.saveFavs()
            S.uiDirty = true
            setStatus(true, "favorites cleared")
        end
        y += 28

        R.rect(lx, y - 6, FULL_W - 32, 1, PAL.hair, 1, 56)
        y += 4
        R.text(lx, y + 4, fit("click the * beside a skin (or right-click the row) to favorite it.  / focuses search.", FULL_W - 32), PAL.t160, 1, 63)
        y += 18
        R.text(lx, y + 4, fit("files: " .. CFG.dir .. "/  (ui.txt, ranks.txt, favorites.txt)", FULL_W - 32), PAL.t150, 1, 63)
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- RANK VISUALIZER (getvexor.fyi offsets → GuiObject.Visible byte on rank icons)
    -- ════════════════════════════════════════════════════════════════════════
    local function rankFetch()
        local rk = R.rank
        if rk.fetching then return end
        -- Matcha's httpget is synchronous: it blocks the whole Lua VM thread until the
        -- response arrives. A fetch in flight when Roblox starts a teleport is the thing
        -- that wedges Matcha's LuaVM reset (window hangs, boot never runs). No network
        -- calls from the running script: use the built-in offset.
        rk.fetching = false
        rk.offset = RANK_DEFAULT_OFFSET
        rk.offsetSrc = "default"
        rk.fetchErr = nil
        rk.fetchedAt = os.clock()
        rk.tried = true
        S.uiDirty = true
    end

    local function rankFc(o, n)
        if not o then return nil end
        local ok, c = pcall(function() return o:FindFirstChild(n) end)
        if ok then return c end
        return nil
    end

    local function rankChain(o, ...)
        local n = select("#", ...)
        for i = 1, n do
            o = rankFc(o, (select(i, ...)))
            if not o then return nil end
        end
        return o
    end

    local function rankReveal(obj, rk)
        if not obj then return end
        local okA, base = pcall(function() return obj.Address end)
        if not okA or type(base) ~= "number" or base <= 0 then return end
        local target = base + rk.offset
        rk.seen += 1
        local okR, b = pcall(memory_read, "byte", target)
        if okR and b == 0 then
            local okW = pcall(memory_write, "byte", target, 1)
            if okW then rk.written += 1 end
        end
    end

    local function rankVisibleStep(now)
        local rk = R.rank
        rk.lastAt = now
        if type(memory_read) ~= "function" or type(memory_write) ~= "function" then
            rk.lastErr = "memory api unavailable"
            return
        end
        rk.seen, rk.written, rk.inDuel, rk.lastErr = 0, 0, false, nil
        rk.steps += 1
        local okrun = pcall(function()
            local lp = Players and Players.LocalPlayer
            if not lp then rk.lastErr = "no local player" return end
            local mf = rankChain(lp, "PlayerGui", "MainGui", "MainFrame")
            if not mf then return end
            local di = rankChain(mf, "DuelInterfaces", "DuelInterface")
            if not di then return end
            rk.inDuel = true

            -- Top bar: teammates rank icon (hidden until the duel starts)
            pcall(function()
                local teams = rankChain(di, "Top", "Scores", "Teams")
                if not teams then return end
                local sides = { rankFc(teams, "Right"), rankFc(teams, "Left") }
                for i = 1, 2 do
                    local slot = sides[i] and rankFc(sides[i], "DuelScoresTeamSlot")
                    local rankIcon = slot and rankChain(slot, "Container", "Teammates", "TeammateSlot", "Container", "Rank")
                    rankReveal(rankIcon, rk)
                end
            end)

            -- Scoreboard: every player slot's rank icon
            pcall(function()
                local list = rankChain(di, "Scoreboard", "Container", "Players", "List", "Container")
                if not list then return end
                local kids = list:GetChildren()
                for i = 1, #kids do
                    local slot = kids[i]
                    if slot.Name == "ScoreboardPlayerSlot" then
                        pcall(function()
                            local rc = rankFc(slot, "RankContainer")
                            rankReveal(rc and rankFc(rc, "RankIcon"), rk)
                        end)
                    end
                end
            end)
        end)
        if not okrun then rk.lastErr = "walk error" end
    end

    function R.rankStep(now)
        local rk = R.rank
        if not rk.enabled then return end
        if rk.fetching then return end
        if not rk.tried or (now - (rk.fetchedAt or 0)) > 600 then
            rankFetch()
        end
        if now - (rk.lastAt or 0) >= 0.22 then
            rankVisibleStep(now)
        end
    end

    local function drawRanksBody()
        local rk = R.rank
        paneBox(FULL_X, PANE_Y, FULL_W, PANE_H, "rank visualizer")
        local lx = 28

        local on = checkbox(lx, 94, "reveal hidden rank icons", rk.enabled)
        if R.clicked and on ~= rk.enabled then
            rk.enabled = on
            if on then
                rk.tried = false
                rk.fetchedAt = 0
                rk.lastAt = 0
                rk.fetchErr = nil
                setStatus(true, "rank visualizer on - fetching offsets...")
            else
                setStatus(true, "rank visualizer off")
            end
            saveRanks()
            S.uiDirty = true
        end

        local src = rk.offsetSrc == "getvexor.fyi" and "getvexor.fyi" or "built-in default"
        R.text(lx, 124, "visible offset: guiobject.visible = " .. rk.offset .. " (" .. src .. ")", PAL.t220, 1, 63)

        local fetchTxt
        if rk.fetching then
            fetchTxt = "fetching getvexor.fyi/offsets.json..."
        elseif rk.fetchErr then
            fetchTxt = "offsets fetch failed (" .. rk.fetchErr .. ") - using default " .. RANK_DEFAULT_OFFSET
        elseif rk.offsetSrc == "getvexor.fyi" then
            fetchTxt = "offsets loaded from getvexor.fyi - refreshed every 10 min"
        else
            fetchTxt = "offsets not loaded yet - toggle on to fetch"
        end
        R.text(lx, 142, fit(fetchTxt, FULL_W - 32), rk.fetchErr and PAL.warn or PAL.t160, 1, 63)

        local duel = rk.inDuel and "in duel ui" or "waiting for duel ui"
        local stats = "seen " .. rk.seen .. " icon(s), wrote " .. rk.written .. ", ticks " .. rk.steps
        R.text(lx, 160, fit(duel .. "    " .. stats, FULL_W - 32), rk.inDuel and PAL.t220 or PAL.t150, 1, 63)

        R.rect(lx, 184, FULL_W - 32, 1, PAL.hair, 1, 56)
        R.text(lx, 194, "what it does", PAL.accentHi, 1, 63)
        R.text(lx, 212, "1. fetches getvexor.fyi/offsets.json for the visible field offset", PAL.t220, 1, 63)
        R.text(lx, 228, "2. every 0.25s walks the duel interface and scoreboard slots", PAL.t220, 1, 63)
        R.text(lx, 244, "3. any rank icon whose visible byte is 0 is written to 1", PAL.t220, 1, 63)
        R.text(lx, 262, "covers the top-team rank badge and every scoreboard player slot.", PAL.t160, 1, 63)

        if button(lx, 280, tw("refetch offsets") + 24, 22, "refetch offsets", true) and R.clicked then
            rk.tried = false
            rk.fetchedAt = 0
            rk.fetchErr = nil
            setStatus(true, "refetching offsets...")
            S.uiDirty = true
        end
        if rk.lastErr then
            R.text(lx + 140, 285, fit("last error: " .. rk.lastErr, FULL_W - 32 - 140), PAL.bad, 1, 63)
        end
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- MAIN MENU (window-local coordinates; 660x438; Purrly Saviour square look)
    -- ════════════════════════════════════════════════════════════════════════
    local dragging = false
    local dragDX, dragDY = 0, 0

    local function drawMenu(dt)
        R.ox = math.floor(UI.x + 0.5)
        R.oy = math.floor(UI.y + R.menuYOff + 0.5)
        R.rel = true
        R.gA = R.alpha

        -- Dropdown modal routing: an open popup owns this frame's click and hover, so
        -- nothing underneath it fires while choosing an option.
        local popupWasOpen = R.popup ~= nil
        local popupClick = R.clicked == true
        if popupWasOpen then R.clicked = false end
        R.modal = popupWasOpen

        -- Preview wing is only for the list tabs; hide the pooled image elsewhere.
        if not R.pv then pvHide() end

        -- Purrly halo: whitish-lavender bloom of stacked 1px square outlines around the window
        for i = 1, 22 do
            local f = i / 22
            R.out(-i, -i, WIN_W + i * 2, WIN_H + i * 2, R.haloWin[i], 0.86 * (1 - f) * (1 - f) * (1 - f) + 0.018, 40, 1)
        end
        R.out(-1, -1, WIN_W + 2, WIN_H + 2, PAL.accentHi, 0.82, 41, 1)

        -- Window: dark outer contour, 1px grey border, flat charcoal surface — square corners
        R.rect(-1, -1, WIN_W + 2, WIN_H + 2, PAL.black, 1, 46)
        R.rect(0, 0, WIN_W, WIN_H, PAL.gray60, 1, 47)
        R.rect(1, 1, WIN_W - 2, WIN_H - 2, PAL.surface, 1, 48)

        -- Title in the top strip: "rivals" white + "skinchanger" violet (crisp pixel font)
        R.text(14, TITLE_Y, "rivals", PAL.white, 1, 54)
        R.text(14 + 7 * CHAR_W, TITLE_Y, "skinchanger", PAL.accentHi, 1, 54)

        -- Purrly tab strip: full-width inset bar; square chips sized to their label and
        -- spread evenly across the bar so nothing sits jammed against the left border.
        R.rect(TB_X, TB_Y, TB_W, TB_H, PAL.inset, 1, 53)
        R.out(TB_X, TB_Y, TB_W, TB_H, PAL.gray60, 1, 54, 1)
        local chipPad = 18
        local sumW = 0
        for i = 1, #TABS do sumW += tw(TABS[i]) + chipPad end
        local gap = 6
        if #TABS > 1 then
            gap = math.clamp(math.floor((TB_W - 16 - sumW) / (#TABS - 1)), 6, 20)
        end
        local cur = TB_X + math.floor((TB_W - (sumW + gap * (#TABS - 1))) / 2)
        local labelY = TB_Y + 6
        for i = 1, #TABS do
            local label = TABS[i]
            local act = R.tab == i
            local w = tw(label)
            local chipW = w + chipPad
            local hit = R.hit(cur, TB_Y + 3, chipW, TB_H - 6)
            if act then
                R.rect(cur, TB_Y + 3, chipW, TB_H - 6, PAL.accentBg, 1, 55)
                R.out(cur, TB_Y + 3, chipW, TB_H - 6, PAL.accent, 1, 56, 1)
            elseif hit then
                R.rect(cur, TB_Y + 3, chipW, TB_H - 6, PAL.rowHover, 1, 55)
            end
            local col = act and PAL.accentHi or (hit and PAL.white or PAL.t120)
            R.text(cur + math.floor((chipW - w) / 2), labelY, label, col, 1, 57)
            if R.clicked and hit and not act then
                local wasSpoof = R.tab == TAB_SPOOF
                local beforeKind = R.kind()
                R.tab = i
                if wasSpoof and i ~= TAB_SPOOF and SP then SP.commitEdit() end
                if i == TAB_SPOOF or i == TAB_SETTINGS then
                    if R.focusInput then
                        R.focusInput = nil
                        X.focus = false
                    end
                    R.popup = nil
                    R.curCombo = nil
                end
                if R.kind() ~= beforeKind then
                    UI._wsel = nil
                    R.wpage, R.spage = 1, 1
                end
                computeModel()
                saveUI()
            end
            cur += chipW + gap
        end

        -- Purrly sub-tab row: flat lowercase categories; active = violet text + 2px underline.
        -- Skin categories only belong to the skins tab; cosmetics show a one-line hint instead.
        if R.tab == TAB_SKINS then
            local sx = 20
            for i = 1, #SKIN_CATS do
                local label = string.lower(SKIN_CATS[i])
                local w = tw(label)
                local act = R.scat == i
                local hit = R.hit(sx - 4, CAT_Y - 5, w + 8, 20)
                local col = act and PAL.accentHi or (hit and PAL.white or PAL.t120)
                R.text(sx, CAT_Y, label, col, 1, 55)
                if act then
                    R.rect(sx, CAT_Y + 13, w, 2, PAL.accent, 1, 56)
                end
                if R.clicked and hit and not act then
                    R.scat = i
                    R.wpage, R.spage = 1, 1
                    S.uiDirty = true
                end
                sx += w + 16
            end
        elseif R.tab == TAB_CHARMS then
            R.text(20, CAT_Y, "pick the charm you carry on the left, then what it should show as on the right", PAL.t160, 1, 55)
        elseif R.tab == TAB_FINISHERS then
            R.text(20, CAT_Y, "pick the finisher you carry on the left, then what it should play as on the right", PAL.t160, 1, 55)
        end

        -- Body
        if R.tab == TAB_SKINS or R.tab == TAB_CHARMS or R.tab == TAB_FINISHERS then
            drawListBody()
        elseif R.tab == TAB_SPOOF then
            drawSpoofBody()
        elseif R.tab == TAB_RANKS then
            drawRanksBody()
        elseif R.tab == TAB_SETTINGS then
            drawSettingsBody()
        end

        -- Footer (green format): enabled checkbox + search + favs, restore + clear all
        -- pinned to the right edge; Purrly square controls, primary buttons solid violet.
        local en = checkbox(14, FOOT_Y + 7, "enabled", S.enabled == true)
        if R.clicked and en ~= (S.enabled == true) then
            S.enabled = en
            S.uiDirty = true
        end
        if R.tab == TAB_SKINS or R.tab == TAB_CHARMS or R.tab == TAB_FINISHERS then
            drawSearchBox()
            if button(FAVS_X, FOOT_Y, FAVS_W, BTN_H, "favs", X.favOnly == true) and R.clicked then
                X.favOnly = not X.favOnly
                R.spage = 1
                S.uiDirty = true
            end
        end
        local clearW = tw("clear all") + 20
        local restoreW = tw("restore") + 20
        local clearX = RIGHT_EDGE + 1 - clearW
        local restoreX = clearX - 7 - restoreW
        if button(restoreX, FOOT_Y, restoreW, BTN_H, "restore", true) and R.clicked then
            restoreSelected()
        end
        if button(clearX, FOOT_Y, clearW, BTN_H, "clear all", true) and R.clicked then
            clearAll()
            setStatus(true, "cleared: restoring every skin...")
            S.uiDirty = true
        end

        -- Hairline above status strip + status line
        R.rect(FULL_X, DIVIDER_Y, FULL_W, 1, PAL.hair, 1, 56)
        drawStatus()

        -- Popup on top of the menu (always last). Hover gating off; if the popup was
        -- already open, only it sees the click, which is then consumed.
        R.modal = false
        if R.popup then
            local p = R.popup
            R.clicked = popupWasOpen and popupClick
            drawPopup(p)
            if R.popupPick then
                local pick = R.popupPick
                R.popupPick = nil
                R.popup = nil
                R.curCombo = nil
                if p.id == "sp_input" and SP then
                    pcall(SP.setInput, CONTROLS[pick])
                    computeModel()
                end
            end
        end
        if popupWasOpen or R.popup then R.clicked = false end

        -- Window drag: grab the title strip
        if R.clicked and not R.capturing then
            local mx, my = R.mx, R.my
            if mx >= R.ox and mx <= R.ox + WIN_W and my >= R.oy and my <= R.oy + 25 then
                dragging = true
                dragDX = mx - UI.x
                dragDY = my - UI.y
            end
        end
        if dragging then
            if R.down then
                local nx = math.floor(R.mx - dragDX)
                local ny = math.floor(R.my - dragDY)
                nx = math.clamp(nx, 60 - WIN_W, math.max(60 - WIN_W, R.viewW - 60))
                ny = math.clamp(ny, 0, math.max(0, R.viewH - 50))
                if nx ~= UI.x or ny ~= UI.y then
                    UI.x, UI.y = nx, ny
                end
            else
                dragging = false
                saveUI()
            end
        end

        R.rel = false
        R.gA = 1
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- FRAME ENTRY: called once per Heartbeat tick from the UI loop
    -- ════════════════════════════════════════════════════════════════════════
    function R.frame(dt, mx, my, mdown, m2down, active)
        local now = os.clock()
        local pmx, pmy = R.pmx, R.pmy
        R.now = now
        R.mx, R.my = mx, my
        R.pmx, R.pmy = mx, my
        R.clicked = mdown and not R.down
        R.clicked2 = m2down and not R.down2
        R.down, R.down2 = mdown, m2down
        -- UI touch stamp: the tick thread defers its blocking getgc/memory scans for a
        -- moment while this is fresh so dragging/hovering the window never freezes.
        if mdown or m2down or (pmx and (mx ~= pmx or my ~= pmy) and R.ox and
            mx >= R.ox - 260 and mx <= R.ox + WIN_W + 260 and
            my >= R.oy - 36 and my <= R.oy + WIN_H + 36) then
            S.uiTouchAt = now
        end
        R.popupPick = nil
        R.pendingToggle = false
        R.sframe += 1
        R.tframe += 1
        R.sn, R.tn = 0, 0
        if not UI.open or R.alpha <= 0.01 then pvHide() end
        if not UI.open and R.alpha <= 0.01 then
            -- Closed and faded: only the toggle key matters. Skip every other poll/draw.
            if R.poolLive then
                R.poolLive = false
                flushPools()
            end
            if not R.capturing and active and R.edge(CFG.toggleKey) then
                UI.open = true
                R.keys = { [CFG.toggleKey] = true }
                saveUI()
            end
            return
        end
        R.poolLive = true

        captureStep()
        R.rankStep(now)

        if R.capturing or not active then
            -- Draw only: no widget actions while listening for a key or when Roblox is unfocused
            R.clicked = false
            R.clicked2 = false
            if S.uiDirty then computeModel() end
            if R.alpha > 0.01 then drawMenu(dt) end
            flushPools()
            return
        end

        -- Keys polled lazily: always toggle; esc/backspace/enter/slash only while the
        -- menu is open; alphanumerics only while a text field has focus.
        local toggl = R.edge(CFG.toggleKey)
        local q = R.focusInput and R.inputsById[R.focusInput]
        local idx = nil
        if toggl then R.pendingToggle = true end
        if UI.open or R.alpha > 0.01 then
            idx = {}
            idx[0x08] = R.edge(0x08)
            idx[0x0D] = R.edge(0x0D)
            idx[0x1B] = R.edge(0x1B)
            idx[0xBF] = R.edge(0xBF)
            if q then
                idx[0x20] = R.edge(0x20)
                for vk = 0x30, 0x39 do idx[vk] = R.edge(vk) end
                for vk = 0x41, 0x5A do idx[vk] = R.edge(vk) end
            end
        end

        -- Toggle (Insert / bound key)
        if R.pendingToggle then
            R.pendingToggle = false
            UI.open = not UI.open
            if not UI.open then
                if R.focusInput then R.focusInput = nil X.focus = false end
                R.popup, R.curCombo = nil, nil
                R.modal = false
                if SP then SP.cancelEdit() end
                pvHide()
                R.keys = { [CFG.toggleKey] = true }
            end
            saveUI()
        end

        -- Alpha / menu offset animation (slide 8px while fading)
        local tgt = UI.open and 1 or 0
        if R.alpha ~= tgt then
            local k = math.max(0.05, math.min(1, dt * 14))
            R.alpha += (tgt - R.alpha) * k
            if math.abs(tgt - R.alpha) < 0.01 then R.alpha = tgt end
        end
        local yTgt = UI.open and 0 or 8
        R.menuYOff += (yTgt - R.menuYOff) * math.max(0.05, math.min(1, dt * 14))

        -- Typing into the focused text field
        local q = R.focusInput and R.inputsById[R.focusInput]
        if q then
            if idx[0x1B] then
                if R.focusInput == "search" then
                    X.query = q.s
                    X.focus = false
                end
                R.focusInput = nil
                S.uiDirty = true
            else
                local before = q.s
                for vk = 0x30, 0x39 do
                    if idx[vk] and #q.s < q.maxLen then q.s = q.s .. string.char(vk) end
                end
                local shift = iskeypressed(0x10) == true or iskeypressed(0xA0) == true
                for vk = 0x41, 0x5A do
                    if idx[vk] and #q.s < q.maxLen then
                        local ch = string.char(vk)
                        if not shift then ch = string.lower(ch) end
                        q.s = q.s .. ch
                    end
                end
                if idx[0x20] and #q.s < q.maxLen then q.s = q.s .. " " end
                if idx[0x08] and #q.s > 0 then q.s = string.sub(q.s, 1, -2) end
                R.focusCursor = #q.s
                if R.focusInput == "search" then
                    if q.s ~= before then
                        X.query = q.s
                        R.spage = 1
                        S.uiDirty = true
                    end
                    if idx[0x0D] then
                        X.focus = false
                        R.focusInput = nil
                    end
                end
            end
        elseif idx[0xBF] and (R.tab == TAB_SKINS or R.tab == TAB_CHARMS or R.tab == TAB_FINISHERS) then
            if not X.focus then
                X.focus = true
                R.focusInput = "search"
                local sq = inputState("search", X.query, SEARCH_MAX)
                R.focusCursor = #sq.s
                S.uiDirty = true
            end
        end

        -- Rebuild the model only when data changed
        if S.uiDirty then
            computeModel()
        elseif R.tab == TAB_SPOOF and SP then
            local key = snapshotSpoof()
            if key ~= R._spKey then
                R._spKey = key
                computeModel()
            end
        end

        -- SP digit typing while editing a stat
        if R.tab == TAB_SPOOF and SP and SP.state.edit and not R.focusInput then
            pcall(SP.keyInput)
        end

        -- Draw
        if R.alpha > 0.01 then
            drawMenu(dt)
        end
        flushPools()
    end

    -- ════════════════════════════════════════════════════════════════════════
    -- BOOTSTRAP / CLEANUP
    -- ════════════════════════════════════════════════════════════════════════
    function R.build()
        UI.x, UI.y = 50, 50
        UI.sortApplied = UI.sortApplied == true
        R.tab = TAB_SKINS
        R.scat = 1
        R.wpage, R.spage = 1, 1
        loadSaved()
        loadRanks()
        if R.rank.enabled then
            R.rank.lastAt = 0
            R.rank.fetchedAt = 0
            R.rank.tried = false
        end
        UI.open = CFG.startOpen ~= false
        R.alpha = UI.open and 1 or 0
        R.menuYOff = UI.open and 0 or 8
        UI._wsel = nil
        computeModel()
        S.uiDirty = false
    end

    function R.removeAll()
        for i = 1, R.smade do
            local it = R.spool[i]
            if it then pcall(function() it.d:Remove() end) end
        end
        for i = 1, R.tmade do
            local it = R.tpool[i]
            if it then pcall(function() it.d:Remove() end) end
        end
        R.spool, R.tpool = {}, {}
        R.smade, R.tmade = 0, 0
    end

    function R.refresh()
        S.uiDirty = true
    end

    function R.placeUI()
        -- positions resolve from UI.x / UI.y at draw time
    end

    return R
end

local R = __installUI()

-- ════════════════════════════════════════════════════════════════════════════
-- UI LOOP (RenderStepped, ~30 Hz idle) + globals + spawn
-- ════════════════════════════════════════════════════════════════════════════
local function uiLoop()
    local uiConn = nil
    local lastUiAt = 0
    local lastFrameAt = 0
    local mouse = nil
    local uiWorld = game.Address or 0
    local vAt = -10
    local lastErr = nil

    local function uiFrame()
        if not S.running or S.dead then return end
        local dm = game.Address or 0
        if dm <= 0x10000 then return end
        if dm ~= uiWorld then
            -- New server: the cached mouse belongs to the old world
            uiWorld = dm
            mouse = nil
            R.keys = {}
            R.popup = nil
            R.curCombo = nil
        end
        if not mouse then
            local lp = Players.LocalPlayer
            mouse = lp and lp:GetMouse()
            if not mouse then return end
        end
        local now = os.clock()
        if now - vAt > 1 then
            vAt = now
            local cam = workspace.CurrentCamera
            local vs = cam and cam.ViewportSize
            if vs then R.viewW, R.viewH = vs.X, vs.Y end
        end
        local dt = math.clamp(now - (lastFrameAt > 0 and lastFrameAt or (now - 0.033)), 0.001, 0.1)
        lastFrameAt = now
        local active = isrbxactive() == true
        local ok, err = pcall(R.frame, dt, mouse.X or 0, mouse.Y or 0,
            ismouse1pressed() == true, ismouse2pressed() == true, active)
        if not ok then
            local msg = tostring(err)
            if msg ~= lastErr then
                lastErr = msg
                log("ui error: %s", msg)
            end
        end
    end

    local function onFrame()
        if not S.running or S.dead then
            -- Never Disconnect inside our own callback: Matcha frees the signal slot
            -- mid-dispatch and the LuaVM dies right after. stop()/finalize() disconnect
            -- S.uiConn from outside; here we just go quiet.
            if S.uiConn == uiConn then S.uiConn = nil end
            uiConn = nil
            return
        end
        -- Draw at full render rate while the menu is visible (drag/hover/fade stay smooth);
        -- when fully closed only poll the toggle key at ~30 Hz.
        local now = os.clock()
        local live = UI.open or R.alpha > 0.01 or R.capturing or R.popup ~= nil
        if not live then
            if now - lastUiAt < 0.033 then return end
            lastUiAt = now
        end
        local ok, err = pcall(uiFrame)
        if not ok then log("ui error: %s", tostring(err)) end
    end

    -- RenderStepped fires once per rendered frame, right before the frame is drawn, so a
    -- Drawing move (window drag, hover, fade) lands on the frame the mouse moved. Matcha's
    -- Heartbeat/Stepped dispatcher only runs at ~20 Hz even while the client renders at
    -- 144+, which capped the menu at ~10-20 fps and made dragging look choppy.
    local okr, rconn = pcall(function()
        return game:GetService("RunService").RenderStepped:Connect(onFrame)
    end)
    if okr and rconn then
        uiConn = rconn
        S.uiConn = rconn
        log("ui loop: renderstepped connected")
        return
    end
    log("ui loop: renderstepped failed (%s) - trying heartbeat", tostring(rconn))
    local okc, conn = pcall(function()
        return game:GetService("RunService").Heartbeat:Connect(onFrame)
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

_G.RivalsUI = R
_G.RivalsSkins = {
    state = S,
    ui = UI,
    rank = R.rank,
    reset = Core.reset,
    pick = pick,
    pickCos = pickCos,
    clearAll = clearAll,
    refreshUI = R.refresh,
    placeUI = R.placeUI,
    saveUI = saveUI,
    invEntries = function()
        return Inv.entries
    end,
    setOpen = function(v)
        UI.open = v == nil and (not UI.open) or v == true
        X.focus = false
        R.focusInput = nil
        R.refresh()
        saveUI()
        return UI.open
    end,
    stop = function()
        S.stopReq = true
        -- Disconnect both callbacks first so nothing from this load can touch memory or
        -- Drawing again, then finalize immediately even if the tick thread was mid-tick.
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
    local learnedOk, learnedErr = pcall(loadLearned)
    if not learnedOk then log("loadLearned failed: %s", tostring(learnedErr)) end
    -- Seed the list from the last live scan so the UI shows every weapon and skin on the
    -- first frame; the boot gate's Core.scan replaces it with the live catalog.
    pcall(Core.loadCatalogCache)
    loadPicks()
    loadCos()
    loadCosState()
    pcall(X.loadAll)
    -- Boot hold: arm the gate before the loop touches the client. tick() stays parked on
    -- the clock alone until CFG.bootHold has passed AND a live character exists, then runs
    -- the FAST32 memory probe and the first Core.scan. Nothing reads memory before that.
    S.bootAt = os.clock()
    S.bootUntil = S.bootAt + CFG.bootHold
    S.bootGateDone = false
    S.parkUntil = S.bootUntil
    -- Ordinary loop: tickYield is plain task.wait, no Heartbeat resume and no parked
    -- coroutine. A teleport tears the whole VM down cleanly.
    while S.running and not S.stopReq do
        if S.parkUntil then
            if os.clock() < S.parkUntil then
                -- Server switch parked: only the clock runs here. No game property reads,
                -- no LocalPlayer/Character lookups, no memory traffic until it settles.
                S.phase = "tick:parked"
                S.inTick = false
                tickYield(0.25)
                continue
            end
            S.parkUntil = nil
        end
        S.phase = "tick:loop"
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
                S.parkUntil = os.clock() + CFG.writeHold
            elseif S.inTickSoft then
                -- Character changed mid-tick (respawn). Do not clear the world quiet
                -- timer: the hold is per-world and a respawn must not restart it.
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
        S.tickAt = os.clock()
        S.phase = "tick:yield"
        tickYield(0.1)
    end
    tickThread = nil
    tickResume.active = false
    finalize()
end)

task.spawn(Cos.watchLoop)

task.spawn(function()
    local ok, err = pcall(R.build)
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
--
-- Hard-won rules for this loader (2026-12-27 freeze investigation):
--   * NEVER call game:IsLoaded(). It is a bridge method call; landing while the client is
--     still joining the new server wedges the client main thread and freezes the LuaVM.
--     Every logged freeze (17:47, 18:03) stopped in the queued chunk before boot.txt got
--     its "handler enter" line, right where the old handler called game:IsLoaded(); every
--     successful handler entry (22 of them) ran with loaded=true. The tick loop already
--     dropped IsLoaded for the same reason.
--   * No task.wait and no task.spawn. Matcha's task.wait can strand a thread forever.
--   * All waiting is done on RunService.Heartbeat callbacks; nothing blocks.
--   * NEVER Disconnect a Heartbeat connection from inside its own callback. Matcha
--     frees the signal slot around the dispatch; the LuaVM dies right after the
--     callback returns (fresh-world reloads froze at tick:parked within 0.4 s).
--     Finished callbacks stay attached behind a boolean guard instead.
--   * boot.txt is written FIRST, before any game access, so a wedge is easy to locate.
pcall(function()
    if type(queue_on_teleport) ~= "function" then return end
    local oldJob = ""
    local oldAddr = 0
    pcall(function() oldJob = tostring(game.JobId or "") end)
    pcall(function() oldAddr = tonumber(game.Address) or 0 end)
    local header = "local OLD_JOB = " .. string.format("%q", oldJob) .. "\nlocal OLD_ADDR = " .. tostring(oldAddr) .. "\n"
    local body = [==[
local function boot(msg)
    pcall(function()
        pcall(makefolder, "rivals_skins")
        local p = "rivals_skins/boot.txt"
        local stamp = "?"
        pcall(function() stamp = os.date("%H:%M:%S") end)
        local line = stamp .. " " .. tostring(msg) .. "\n"
        local okr, cur = pcall(readfile, p)
        if okr and type(cur) == "string" and #cur > 6000 then pcall(writefile, p, "") okr = false end
        if okr then pcall(appendfile, p, line) else pcall(writefile, p, line) end
    end)
end

boot("handler start")

local function field(obj, name)
    local ok, v = pcall(function() return obj[name] end)
    if ok then return v end
    return nil
end

local function isRivals()
    local g = tonumber(field(game, "GameId")) or 0
    local p = tonumber(field(game, "PlaceId")) or 0
    if g == 6035872082 or p == 17625359962 then return true end
    return g == 0 and p == 0
end

local function fetchSource()
    -- Teleport reload always pulls the published GitHub copy; local files are never read.
    -- The ?v= cache-buster keeps raw.githubusercontent from serving a stale edge copy
    -- right after a new upload (raw edges cache for 5 minutes).
    local urls = {
        "https://raw.githubusercontent.com/qrrlindao/rivals-skin-changer/refs/heads/main/rivals_skin_changer_opensrc.lua",
        "https://raw.githubusercontent.com/qrrlindao/rivals-skin-changer/main/rivals_skin_changer_opensrc.lua",
    }
    local okT, stamp = pcall(os.time)
    local q = (okT and type(stamp) == "number") and ("?v=" .. tostring(stamp)) or ""
    for _, base in ipairs(urls) do
        local okH, up = pcall(httpget, base .. q)
        if okH and type(up) == "string" and #up > 1000 then return up end
        local okH2, up2 = pcall(httpget, base)
        if okH2 and type(up2) == "string" and #up2 > 1000 then return up2 end
    end
    return nil
end

local function heartbeat()
    local ok, rs = pcall(function() return RunService end)
    if ok and rs then return rs end
    local okg, rs2 = pcall(function() return game:GetService("RunService") end)
    if okg then return rs2 end
    return nil
end

local loadNow
local attempts = 0

local function scheduleRetry(why)
    if attempts >= 3 then return end
    local rs = heartbeat()
    if not rs then return end
    local n = 0
    local fired = false
    pcall(function()
        rs.Heartbeat:Connect(function()
            if fired then return end
            n += 1
            if n >= 240 then
                fired = true
                -- Never Disconnect a Heartbeat connection from inside its own callback:
                -- Matcha frees the signal slot around the dispatch and the LuaVM dies as
                -- soon as the callback returns. Leaving it attached with a guard is safe.
                pcall(task.spawn, function()
                    local ok, e = pcall(loadNow, why .. " retry#" .. tostring(attempts + 1))
                    if not ok then boot("retry call error: " .. tostring(e)) end
                end)
            end
        end)
    end)
end

loadNow = function(why)
    if _G.__RIVALS_AUTORELOADED then boot("load skipped: guard already set"); return end
    if not isRivals() then boot("abort: not rivals place=" .. tostring(field(game, "PlaceId"))); return end
    _G.__RIVALS_AUTORELOADED = true
    attempts += 1
    local src = fetchSource()
    if not src then
        _G.__RIVALS_AUTORELOADED = nil
        boot("load failed: no source (github empty)")
        scheduleRetry(why)
        return
    end
    boot("loading source bytes=" .. tostring(#src) .. " via " .. tostring(why))
    local chunk, cerr = loadstring(src)
    if not chunk then
        _G.__RIVALS_AUTORELOADED = nil
        boot("loadstring error: " .. tostring(cerr))
        scheduleRetry(why)
        return
    end
    local ok, rerr = pcall(chunk)
    if not ok then
        _G.__RIVALS_AUTORELOADED = nil
        boot("runtime error: " .. tostring(rerr))
        scheduleRetry(why)
        return
    end
    boot("loaded ok: script running")
end

local curAddr = tonumber(field(game, "Address")) or 0
local curJob = tostring(field(game, "JobId") or "")
boot("handler enter job=" .. curJob .. " addr=" .. string.format("%x", curAddr)
    .. " oldJob=" .. tostring(OLD_JOB) .. " oldAddr=" .. string.format("%x", tonumber(OLD_ADDR) or 0))

if _G.__RIVALS_AUTORELOADED then boot("skip: already autorun in this vm"); return end
if not isRivals() then boot("skip: not a rivals server"); return end

-- Wait on the new world's Heartbeat instead of asking the client whether it finished
-- loading. When waitLeave is true (handler ran inside the old DataModel) first wait for the
-- address/job to change, then let the new world settle before loading the script.
local function waitThenLoad(label, waitLeave, maxLeaveSeconds)
    local rs = heartbeat()
    if not rs then
        boot(label .. ": heartbeat unavailable -> loading now")
        local ok, e = pcall(loadNow, label .. " (no heartbeat)")
        if not ok then boot("load call error: " .. tostring(e)) end
        return
    end
    local oa = tonumber(OLD_ADDR) or 0
    local t0 = os.clock()
    local leftAt, leftFrame = (not waitLeave) and t0 or nil, 0
    local n, finished, conn = 0, false, nil
    local okc, cerr = pcall(function()
        conn = rs.Heartbeat:Connect(function()
            if finished then return end
            n += 1
            local now = os.clock()
            if waitLeave and not leftAt then
                local a = tonumber(field(game, "Address")) or 0
                local j = tostring(field(game, "JobId") or "")
                local changed = (oa > 0 and a > 0 and a ~= oa)
                    or (OLD_JOB ~= "" and j ~= "" and j ~= OLD_JOB)
                if changed then
                    leftAt, leftFrame = now, n
                elseif (now - t0) >= maxLeaveSeconds then
                    leftAt, leftFrame = now, n
                    boot(label .. ": world did not change after " .. tostring(maxLeaveSeconds) .. "s")
                end
            end
            if leftAt and n >= leftFrame + 40 and (now - leftAt) >= 2.5 then
                finished = true
                -- Do NOT Disconnect this connection from inside its own callback. That was
                -- the 1v1 killer: every fresh-world reload where the handler disconnected
                -- itself mid-dispatch left the Matcha LuaVM dead (~0.4 s after the load,
                -- trace.txt frozen at tick:parked, zero logs). Leaving it attached with the
                -- `finished` guard above costs one early-return per frame and survives
                -- (verified in a live 1v1: ui frames, tick, watch, watchdog all alive).
                boot(label .. " after " .. tostring(n) .. " frame(s), settle " .. string.format("%.2f", now - leftAt) .. "s")
                -- Hand the 330 KB chunk to its own task thread instead of running it in
                -- the callback body.
                local spawned, serr = pcall(task.spawn, function()
                    local ok2, e2 = pcall(loadNow, label)
                    if not ok2 then boot("load call error: " .. tostring(e2)) end
                end)
                if not spawned then
                    boot("task.spawn failed (" .. tostring(serr) .. ") -> loading inline")
                    local ok, e = pcall(loadNow, label)
                    if not ok then boot("load call error: " .. tostring(e)) end
                end
            end
        end)
    end)
    if not okc then
        boot(label .. ": heartbeat connect error -> loading now (" .. tostring(cerr) .. ")")
        local ok, e = pcall(loadNow, label .. " (connect failed)")
        if not ok then boot("load call error: " .. tostring(e)) end
    end
end

local sameWorld = (tonumber(OLD_ADDR) or 0) > 0 and curAddr == tonumber(OLD_ADDR)
    or (OLD_JOB ~= "" and curJob == OLD_JOB)
if sameWorld then
    waitThenLoad("old world left", true, 60)
else
    waitThenLoad("fresh world", false)
end
]==]
    queue_on_teleport(header .. body)
end)
