-- Printer Statistics: reads Moonraker's print history and shows totals,
-- results, colors, materials, records, milestones, when you print, per-month
-- totals, slicer-estimate accuracy and cost.
--
-- Moonraker's history methods are not on HelixScreen's read-only list, so
-- the plugin needs the moonraker_write permission to read them (and
-- Spoolman's spool prices through Moonraker). It never writes anything.

local stats = require("stats")
local palette = require("palette")

local PAGE = 50          -- jobs per history request
local MAX_PAGES = 400    -- 20,000 jobs: a stop in case a server ignores `start`
local AFTER_PRINT_MS = 15000

-- Subjects -------------------------------------------------------------------------

local S = {}
local function str(name, init) S[name] = helix.subject.string(name, init or "") end
local function int(name, init) S[name] = helix.subject.int(name, init or 0) end

-- Tile
str("tile_big", "-")
str("tile_line", "Reading the history")
str("tile_line2", "")
int("compact", 0)
int("tall", 0)
-- Page state
str("status", "")
int("loading", 0)
-- Overview
for _, k in ipairs({"ov_hours", "ov_hours_sub", "ov_len", "ov_weight", "ov_prints", "ov_success"}) do str(k, "-") end
-- Results
for _, k in ipairs({"r_ok_text", "r_cancel_text", "r_fail_text", "r_reasons", "r_early"}) do str(k) end
for _, k in ipairs({"r_ok_bar", "r_cancel_bar", "r_fail_bar"}) do int(k) end
-- Colors and materials
for k = 1, 5 do
    int("c" .. k .. "_idx", -1)
    int("c" .. k .. "_bar")
    str("c" .. k .. "_text")
    int("m" .. k .. "_bar", -1)
    str("m" .. k .. "_text")
end
str("m_more")
str("c_note")
-- Records and milestones
for _, k in ipairs({"rec_longest", "rec_heaviest", "rec_most", "rec_streak", "rec_avg", "rec_since",
                    "rec_nemesis", "rec_layers", "rec_day", "rec_wait",
                    "ms_count", "ms_recent", "ms_next", "ms_fun_len", "ms_fun_time"}) do str(k) end
int("ms_next_bar")
-- When and per month
for k = 1, 7 do int("wd" .. k) end
for k = 1, 12 do
    int("hb" .. k)
    int("mo" .. k)
    str("mol" .. k)
end
for _, k in ipairs({"when_text", "when_night", "mo_text", "est_text", "est_text2",
                    "cost_fil", "cost_pow", "cost_total", "cost_note"}) do str(k) end

local function publish(view)
    for k, v in pairs(view) do
        local s = S[k]
        if s then s:set(v) end
    end
end

-- Moonraker --------------------------------------------------------------------------

-- Some HelixScreen builds hand back the whole JSON-RPC message instead of
-- its result.
local ENVELOPE = {jsonrpc = true, id = true, result = true, error = true}
local function unwrap(res, err)
    if type(res) ~= "table" then return res, err end
    -- A message (jsonrpc/id, or the mock printer's bare {result = ...})
    -- holds nothing but envelope keys.
    local envelope = res.result ~= nil or res.error ~= nil
    for k in pairs(res) do
        if not ENVELOPE[k] then envelope = false end
    end
    if envelope then
        if res.error ~= nil then
            local e = res.error
            return nil, type(e) == "table" and tostring(e.message) or tostring(e)
        end
        return res.result
    end
    return res, err
end

local function rpc(method, params)
    if params == nil then return unwrap(helix.moonraker.call(method)) end
    return unwrap(helix.moonraker.call(method, params))
end

-- Every Spoolman spool: price per gram (the spool's own price, else its
-- filament's, over the spool's starting weight), color and material.
local function spoolman_spools()
    local info = rpc("server.info")
    local has = false
    for _, c in pairs(type(info) == "table" and type(info.components) == "table" and info.components or {}) do
        if c == "spoolman" then has = true end
    end
    if not has then return nil end
    local res, err = rpc("server.spoolman.proxy", {request_method = "GET", path = "/v1/spool",
                                                   use_v2_response = true})
    if type(res) ~= "table" then
        helix.log.warn("Spoolman: " .. tostring(err))
        return nil
    end
    local list = res.response
    if res.error ~= nil or type(list) ~= "table" then return nil end
    local spools = {}
    for _, sp in pairs(list) do
        if type(sp) == "table" and type(sp.id) == "number" then
            local fil = type(sp.filament) == "table" and sp.filament or {}
            local price = tonumber(sp.price) or tonumber(fil.price)
            local weight = tonumber(sp.initial_weight) or tonumber(fil.weight)
            spools[sp.id] = {
                per_g = (price and price > 0 and weight and weight > 0) and price / weight or nil,
                color = type(fil.color_hex) == "string" and fil.color_hex or nil,
                material = type(fil.material) == "string" and fil.material or nil,
            }
        end
    end
    return spools
end

-- Reading the history ----------------------------------------------------------------

local loading = false
local again = false
local last = nil     -- {st, totals}: kept so a price setting needs no new read

local function opts()
    return {
        currency = helix.settings.get("currency"),
        price_kg = helix.settings.get("price_kg"),
        watts = helix.settings.get("watts"),
        kwh_price = helix.settings.get("kwh_price"),
    }
end

local function show()
    if not last then return end
    local ok, view = pcall(stats.summary, last.st, last.totals, opts())
    if ok then
        publish(view)
    else
        helix.log.error("summary: " .. tostring(view))
    end
end

local function load()
    if loading then
        again = true
        return
    end
    loading = true
    S.loading:set(1)
    S.status:set("Reading the print history...")

    local tot = rpc("server.history.totals")
    local totals = type(tot) == "table" and tot.job_totals or nil
    local want = totals and tonumber(totals.total_jobs) or nil

    local spools = helix.settings.get("use_spoolman") and spoolman_spools() or nil
    local st = stats.new({zone = helix.settings.get("time_zone"), palette = palette, spools = spools})
    local start, failed = 0, nil
    local pages, first_id = 0, nil
    while true do
        local res, err = rpc("server.history.list", {limit = PAGE, start = start, order = "asc"})
        if type(res) ~= "table" then
            failed = err or "no answer"
            break
        end
        local jobs = type(res.jobs) == "table" and res.jobs or {}
        -- The same first job twice means the server ignored `start`.
        local id = type(jobs[1]) == "table" and jobs[1].job_id or nil
        if id ~= nil and id == first_id then
            helix.log.warn("history: the same page came back twice; stopping")
            break
        end
        first_id = id
        pages = pages + 1
        local n = 0
        for _, job in ipairs(jobs) do
            n = n + 1
            local ok, e = pcall(stats.add, st, job)
            if not ok then helix.log.warn("job " .. tostring(job.job_id) .. ": " .. tostring(e)) end
        end
        start = start + n
        if n < PAGE or pages >= MAX_PAGES then break end
        S.status:set(want and string.format("Reading the print history... %d of %d", start, want)
                     or string.format("Reading the print history... %d", start))
    end

    if failed then
        S.status:set("Could not read the print history: " .. tostring(failed))
        if not last then S.tile_line:set("No history") end
        helix.log.warn("history: " .. tostring(failed))
    else
        last = {st = st, totals = totals}
        show()
        S.status:set(string.format("%s jobs in the history", stats.thousands(st.jobs)))
        helix.log.info(string.format("read %d jobs", st.jobs))
    end
    loading = false
    S.loading:set(0)
    if again then
        again = false
        load()
    end
end

-- Read again after a print ends: Moonraker writes the job when it finishes.
local after_timer = nil
local function load_later(ms)
    if after_timer then after_timer:cancel() end
    after_timer = helix.timer.after(ms, function()
        after_timer = nil
        load()
    end)
end

local was_printing = false
helix.printer.watch("print_state", function(state)
    local printing = state == "printing" or state == "paused"
    if was_printing and not printing then load_later(AFTER_PRINT_MS) end
    was_printing = printing
end)

helix.printer.watch("connected", function(c)
    if c then load_later(2000) end
end)

-- Settings: the time zone changes the grouping, so it reads again; the
-- prices only change the summary.
helix.settings.on_change("time_zone", function() load_later(1000) end)
helix.settings.on_change("use_spoolman", function() load_later(1000) end)
for _, key in ipairs({"currency", "price_kg", "watts", "kwh_price"}) do
    helix.settings.on_change(key, function() show() end)
end

-- The page and the tile ------------------------------------------------------------

local overlay = nil
helix.ui.on("open", function()
    if overlay and overlay.is_open() then return end
    overlay = helix.ui.overlay("printer-stats__page", {
        on_close = function() overlay = nil end,
    })
end)

helix.ui.on("refresh", function()
    if loading then
        helix.ui.toast("Already reading the print history")
        return
    end
    load()
end)

helix.widget("tile", {
    on_size = function(cols, rows)
        S.compact:set((cols < 2 and rows < 2) and 1 or 0)
        S.tall:set(rows >= 2 and 1 or 0)
    end,
})

function on_unload()
    if after_timer then after_timer:cancel() end
end

was_printing = (function()
    local s = helix.printer.get("print_state")
    return s == "printing" or s == "paused"
end)()
-- Not connected yet: the connected watch reads it once Moonraker is there.
if helix.printer.get("connected") == true then load() end
