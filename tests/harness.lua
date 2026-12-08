-- Off-device test: runs printer-stats/main.lua against a fake `helix` API
-- fed with a saved Moonraker history, and checks the time-zone math and the
-- manifest.
--
--   lua tests/harness.lua <plugin dir> [history dir]
--
-- The history dir holds hist_<name>.json (GET /server/history/list?limit=N)
-- and tot_<name>.json (GET /server/history/totals) files; without one the
-- run uses a small built-in history. Async calls of the real API return at
-- once here: this proves the Lua runs and maps data to subjects, nothing
-- about the XML or the real API's timing.

local dir = arg[1] or "printer-stats"
local hist_dir = arg[2]
package.path = dir .. "/?.lua;" .. "tests/?.lua;" .. package.path

local json = require("json")
local tz = require("tz")

local failures = 0
local function check(cond, msg)
    if cond then
        print("ok   " .. msg)
    else
        failures = failures + 1
        print("FAIL " .. msg)
    end
end

local function read(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local s = f:read("a")
    f:close()
    return s
end

-- Time zones -------------------------------------------------------------------------

local function utc(y, m, d, h, mi) return tz._days_from_civil(y, m, d) * 86400 + h * 3600 + (mi or 0) * 60 end

do
    local y, m, d = tz._civil_from_days(tz._days_from_civil(2026, 12, 6))
    check(y == 2026 and m == 12 and d == 6, "civil date round trip")
    -- US: DST 2026-03-08 10:00 UTC (02:00 PST) to 2026-11-01 09:00 UTC (02:00 PDT)
    check(tz.offset("US Pacific", utc(2026, 3, 8, 9, 59)) == -480, "US Pacific standard before DST start")
    check(tz.offset("US Pacific", utc(2026, 3, 8, 10, 0)) == -420, "US Pacific daylight at DST start")
    check(tz.offset("US Pacific", utc(2026, 11, 1, 8, 59)) == -420, "US Pacific daylight before DST end")
    check(tz.offset("US Pacific", utc(2026, 11, 1, 9, 0)) == -480, "US Pacific standard at DST end")
    check(tz.offset("US Arizona", utc(2026, 7, 1, 0)) == -420, "Arizona has no DST")
    -- EU: 2026-03-29 01:00 UTC to 2026-10-25 01:00 UTC
    check(tz.offset("Central Europe", utc(2026, 3, 29, 0, 59)) == 60, "CET before")
    check(tz.offset("Central Europe", utc(2026, 3, 29, 1, 0)) == 120, "CEST at start")
    check(tz.offset("Central Europe", utc(2026, 10, 25, 1, 0)) == 60, "CET at end")
    -- AU east: DST ends 2026-04-05 03:00 AEDT = 2026-04-04 16:00 UTC; starts 2026-10-04 02:00 AEST = 10-03 16:00 UTC
    check(tz.offset("Australia Eastern", utc(2026, 4, 4, 15, 59)) == 660, "AEDT before end")
    check(tz.offset("Australia Eastern", utc(2026, 4, 4, 16, 0)) == 600, "AEST after end")
    check(tz.offset("Australia Eastern", utc(2026, 10, 3, 16, 0)) == 660, "AEDT at start")
    -- NZ: starts 2026-09-27 02:00 NZST = 09-26 14:00 UTC
    check(tz.offset("New Zealand", utc(2026, 9, 26, 13, 59)) == 720, "NZST before start")
    check(tz.offset("New Zealand", utc(2026, 9, 26, 14, 0)) == 780, "NZDT at start")
    local yy, mm, dd, hh, wd = tz.localtime("US Pacific", utc(2026, 12, 7, 3, 30))
    check(yy == 2026 and mm == 12 and dd == 6 and hh == 19 and wd == 0, "localtime: 2026-12-06 19:xx Sunday in LA")
    check(tz.offset("no such zone", 0) == 0, "unknown zone = UTC")
end

-- Manifest -------------------------------------------------------------------------

local manifest = json.decode(read(dir .. "/manifest.json"))
local settings = {}
for _, s in ipairs(manifest.settings) do settings[s.key] = s end
do
    local names = tz.names()
    local opts = settings.time_zone.options
    local same = #names == #opts
    for i = 1, #names do same = same and names[i] == opts[i] end
    check(same, "manifest time_zone options match tz.lua (" .. #names .. ")")
end

-- Fake helix -------------------------------------------------------------------------

local function make_helix(history, totals, values)
    local H = {subjects = {}, handlers = {}, watches = {}, toasts = {}, calls = {}, timers = {}}
    local function subject(kind, name, init)
        assert(name:match("^[a-z0-9_-]+$") and #name <= 48, "bad subject name " .. name)
        assert(not H.subjects[name], "subject twice: " .. name)
        local s = {v = init}
        function s:get() return self.v end
        function s:set(v)
            assert(kind ~= "int" or math.type(v) == "integer" or (type(v) == "number" and v == math.floor(v)),
                "int subject " .. name .. " set to " .. tostring(v))
            assert(kind ~= "string" or type(v) == "string", "string subject " .. name .. " set to " .. tostring(v))
            assert(kind ~= "string" or #v <= 1023, "string too long: " .. name)
            self.v = v
        end
        function s:observe() end
        H.subjects[name] = s
        return s
    end
    local cfg = {}
    for k, s in pairs(settings) do cfg[k] = s.default end
    for k, v in pairs(values or {}) do cfg[k] = v end
    local helix = {
        subject = {
            int = function(n, i) return subject("int", n, i or 0) end,
            string = function(n, i) return subject("string", n, i or "") end,
        },
        ui = {
            on = function(n, fn) H.handlers[n] = fn end,
            overlay = function() return {is_open = function() return true end, close = function() end} end,
            toast = function(m) H.toasts[#H.toasts + 1] = m end,
        },
        widget = function(id, hooks) H.widget = hooks end,
        printer = {
            get = function(n) if n == "connected" then return true end return "standby" end,
            watch = function(n, fn) H.watches[n] = fn end,
        },
        settings = {
            get = function(k)
                assert(settings[k], "undeclared setting " .. k)
                return cfg[k]
            end,
            on_change = function(k, fn)
                assert(settings[k], "on_change on undeclared setting " .. k)
            end,
        },
        timer = {
            after = function(ms, fn)
                local t = {fn = fn}
                function t:cancel() self.fn = nil end
                H.timers[#H.timers + 1] = t
                return t
            end,
        },
        log = {debug = print, info = print, warn = function(m) print("WARN " .. m) end,
               error = function(m) print("ERROR " .. m) end},
        moonraker = {
            call = function(method, params)
                H.calls[#H.calls + 1] = method
                if method == "server.history.totals" then
                    return {jsonrpc = "2.0", id = 1, result = {job_totals = totals}}
                elseif method == "server.history.list" then
                    local out = {}
                    for i = params.start + 1, math.min(params.start + params.limit, #history) do
                        out[#out + 1] = history[i]
                    end
                    return {count = #out, jobs = out}
                elseif method == "server.info" then
                    return {components = {"history", "spoolman"}}
                elseif method == "server.spoolman.proxy" then
                    local list = {}
                    for id = 1, 120 do
                        list[#list + 1] = {id = id, price = (id % 3 == 0) and nil or 18.99,
                                           initial_weight = 1000,
                                           filament = {weight = 1000, material = "PETG", color_hex = "FFA500"}}
                    end
                    return {response = list}
                end
                return nil, "unknown method " .. method
            end,
        },
    }
    return helix, H
end

local function run(name, history, totals, values)
    print("== " .. name .. " (" .. #history .. " jobs)")
    local helix, H = make_helix(history, totals, values)
    _G.helix = helix
    for k in pairs(package.loaded) do
        if k == "stats" or k == "palette" or k == "tz" then package.loaded[k] = nil end
    end
    local chunk = assert(loadfile(dir .. "/main.lua"))
    chunk()
    local s = function(n) return H.subjects[n] and H.subjects[n].v end
    check(s("loading") == 0, name .. ": loading done")
    check(s("status"):match("jobs in the history"), name .. ": status '" .. s("status") .. "'")
    check(s("tile_big") ~= "-", name .. ": tile '" .. s("tile_big") .. "' / '" .. s("tile_line") .. "' / '"
          .. s("tile_line2") .. "'")
    local keys = {}
    for k in pairs(H.subjects) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        if not k:match("^wd%d") and not k:match("^hb%d") and not k:match("^mol?%d") then
            print(string.format("     %-14s %s", k, tostring(s(k))))
        end
    end
    local bars = {}
    for k = 1, 7 do bars[#bars + 1] = s("wd" .. k) end
    print("     weekdays Mon-Sun " .. table.concat(bars, " "))
    bars = {}
    for k = 1, 12 do bars[#bars + 1] = s("hb" .. k) end
    print("     2-hour blocks    " .. table.concat(bars, " "))
    bars = {}
    for k = 1, 12 do bars[#bars + 1] = s("mol" .. k) .. "=" .. s("mo" .. k) end
    print("     months           " .. table.concat(bars, " "))
    -- Every int bar is 0..100, or -1 for a hidden row
    local ok = true
    for k, sub in pairs(H.subjects) do
        if type(sub.v) == "number" and (k:match("bar$") or k:match("^wd%d") or k:match("^hb%d") or k:match("^mo%d")) then
            if sub.v < -1 or sub.v > 100 then ok = false; print("     bad bar " .. k .. "=" .. sub.v) end
        end
    end
    check(ok, name .. ": bars in range")
    -- Tile sizes
    H.widget.on_size(1, 1, 100, 100)
    check(s("compact") == 1 and s("tall") == 0, name .. ": 1x1 tile is compact")
    H.widget.on_size(2, 2, 200, 200)
    check(s("compact") == 0 and s("tall") == 1, name .. ": 2x2 tile is tall")
    -- A print ending schedules a new read
    H.watches.print_state("printing")
    H.watches.print_state("complete")
    check(#H.timers > 0, name .. ": a finished print schedules a new read")
    -- Refresh handler runs a new read
    local before = #H.calls
    H.handlers.refresh()
    check(#H.calls > before, name .. ": Read again reads the history")
    return H
end

-- Built-in history
local function job(id, status, start, dur, md, used, spools)
    return {job_id = id, status = status, start_time = start, end_time = start + dur, print_duration = dur,
            total_duration = dur + 300, filament_used = used or 1000, filename = "dir/part" .. (id % 3) .. ".gcode",
            metadata = md or {}, auxiliary_data = spools and {{provider = "spoolman", name = "spool_ids", value = spools}} or {}}
end
local base = utc(2026, 11, 2, 18, 0)
local mini = {
    job(1, "completed", base, 3600, {filament_total = 1000, filament_weight_total = 3, filament_weights = {0, 3},
        filament_colors = {"#000000", "#FF0000"}, filament_type = '["PLA", "PETG"]', estimated_time = 3300}, 1000, {1}),
    job(2, "cancelled", base + 86400, 120, {filament_total = 2000, filament_weight_total = 6,
        filament_weights = {6}, filament_colors = {"#FFFFFF"}, filament_type = "PLA"}, 100),
    job(3, "klippy_shutdown", base + 2 * 86400, 900, {}, 500),
    job(4, "completed", base + 3 * 86400, 7200, {filament_total = 1000, filament_weight_total = 3,
        filament_weights = {1.5, 1.5}, filament_colors = {"#0000FF", "#00FF00"}, filament_type = "PLA;PLA",
        estimated_time = 7000, object_height = 10, layer_height = 0.2, first_layer_height = 0.2}, 1000, {2, 3}),
    job(5, "completed", base + 4 * 86400, 1800, {estimated_time = 2000}, 400),
    job(6, "in_progress", base + 5 * 86400, 10, {}, 0),
}
local H = run("built-in", mini, nil, {watts = 120, time_zone = "US Pacific"})
local s = function(n) return H.subjects[n].v end
check(s("r_ok_text") == "Completed 3 - 60%", "built-in: completed 3 of 5 finished")
check(s("r_reasons") == "Klipper shutdowns 1", "built-in: failure reason")
check(s("rec_streak") == "Success streak: 2 now - best 2", "built-in: streak")
check(s("m1_text"):match("^PLA"), "built-in: PLA is the top material")
check(s("c1_idx") > 0, "built-in: a top color")
check(s("cost_pow"):match("120 W"), "built-in: power at 120 W")
check(s("rec_longest"):match(" %- part1$"), "built-in: longest print is a listed job '" .. s("rec_longest") .. "'")
check(s("rec_nemesis") == "Nemesis: none yet - no file failed twice", "built-in: no nemesis")
check(s("rec_layers") == "Layers printed: 50 (from 1 of 5 prints)",
      "built-in: 50 layers '" .. s("rec_layers") .. "'")
check(s("rec_day") == "Busiest day: 2026-11-05 - 1 print started", "built-in: busiest day '" .. s("rec_day") .. "'")
check(s("rec_wait") == "Heating and pauses: 25 m", "built-in: heating and pauses '" .. s("rec_wait") .. "'")

-- Moonraker's longest_print wins when a longer job was deleted from the history
H = run("totals longest", mini, {total_jobs = 9, longest_print = 36000}, {time_zone = "US Pacific"})
local longest = H.subjects.rec_longest.v
check(longest == "Longest print: " .. require("stats").duration(36000), "totals: longest_print used '" .. longest .. "'")
-- ...and loses when a listed job is longer
H = run("totals shorter", mini, {total_jobs = 6, longest_print = 60}, {time_zone = "US Pacific"})
check(H.subjects.rec_longest.v:match(" %- part1$"), "totals: a listed job beats a shorter longest_print")

-- Real histories
if hist_dir then
    local p = io.popen('ls "' .. hist_dir .. '"')
    for f in p:lines() do
        local name = f:match("^hist_(.+)%.json$")
        if name then
            local h = json.decode(read(hist_dir .. "/" .. f))
            h = h.result or h
            local t = read(hist_dir .. "/tot_" .. name .. ".json")
            t = t and json.decode(t)
            t = t and (t.result or t).job_totals
            -- Moonraker lists newest first by default; the plugin reads oldest first
            local jobs = h.jobs
            table.sort(jobs, function(a, b) return (a.start_time or 0) < (b.start_time or 0) end)
            local clock = os.clock()
            run(name, jobs, t, {time_zone = "US Pacific", watts = 150})
            print(string.format("     (%.0f ms on this PC)", (os.clock() - clock) * 1000))
        end
    end
    p:close()
end

print(failures == 0 and "ALL OK" or (failures .. " FAILED"))
os.exit(failures == 0 and 0 or 1)
