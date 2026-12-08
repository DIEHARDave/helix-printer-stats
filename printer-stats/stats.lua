-- Print statistics from Moonraker's job history. Pure Lua with no helix
-- calls, so tests can run it on a PC against real history dumps.
--
--   local st = stats.new({zone = "US Pacific", palette = palette})
--   stats.add(st, job)            -- for each job, oldest first
--   local view = stats.summary(st, totals, opts)
--
-- `view` is a flat table of strings and numbers that main.lua copies into
-- subjects.

local tz = require("tz")

local M = {}

local FAILED = {
    error = "Errors",
    klippy_shutdown = "Klipper shutdowns",
    klippy_disconnect = "Klipper disconnects",
    interrupted = "Interrupted",
    server_exit = "Moonraker stopped",
}
local FAILED_ORDER = {"error", "klippy_shutdown", "klippy_disconnect", "interrupted", "server_exit"}

-- Grams per meter when a file has no weight: 1.75 mm filament at PLA's 1.24 g/cm3
local GRAMS_PER_M = 2.98
local EARLY_S = 300

M.WEEKDAYS = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
M.MONTHS = {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

-- Formatting ---------------------------------------------------------------------

local function round(x) return math.floor(x + 0.5) end

local function thousands(n)
    local s = string.format("%.0f", n)
    local neg = s:sub(1, 1) == "-"
    if neg then s = s:sub(2) end
    s = s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
    return (neg and "-" or "") .. s
end
M.thousands = thousands

local function one_decimal(x)
    local s = string.format("%.1f", x)
    return (s:gsub("%.0$", ""))
end

function M.duration(s)
    s = s or 0
    if s < 3600 then return string.format("%.0f m", math.max(0, round(s / 60))) end
    local h = math.floor(s / 3600)
    if h >= 100 then return thousands(h) .. " h" end
    return string.format("%d h %d m", h, math.floor((s % 3600) / 60))
end

function M.length(mm)
    local m = (mm or 0) / 1000
    if m < 1000 then return thousands(m) .. " m" end
    return string.format("%.2f km", m / 1000)
end

function M.weight(g)
    g = g or 0
    if g < 1000 then return thousands(g) .. " g" end
    if g < 100000 then return one_decimal(g / 1000) .. " kg" end
    return thousands(g / 1000) .. " kg"
end

local function pct(part, whole)
    if not whole or whole <= 0 then return 0 end
    return round(100 * part / whole)
end

local function money(cur, x) return (cur or "$") .. string.format("%.2f", x) end

-- File name without folders and the G-code extension
function M.short_name(path)
    local s = tostring(path or "?"):match("([^/]+)$") or "?"
    return (s:gsub("%.b?gcode$", ""):gsub("%.gco$", ""))
end

-- Colors -------------------------------------------------------------------------

local function parse_hex(s)
    if type(s) ~= "string" then return nil end
    local h = s:match("^#?(%x%x%x%x%x%x)")
    if not h then return nil end
    return tonumber(h:sub(1, 2), 16), tonumber(h:sub(3, 4), 16), tonumber(h:sub(5, 6), 16)
end

-- Index of the palette color nearest to hex (redmean distance), or nil
function M.nearest(palette, hex)
    local r, g, b = parse_hex(hex)
    if not r then return nil end
    local best, best_d
    for i, p in ipairs(palette) do
        local rm = (r + p.r) / 2
        local dr, dg, db = r - p.r, g - p.g, b - p.b
        local d = (2 + rm / 256) * dr * dr + 4 * dg * dg + (2 + (255 - rm) / 256) * db * db
        if not best_d or d < best_d then best, best_d = i, d end
    end
    return best
end

-- Slicer metadata ----------------------------------------------------------------

-- filament_type comes as a JSON list in a string ('["PLA", "PETG"]'), as
-- 'PLA;PETG', or as one plain name.
function M.parse_types(v)
    local out = {}
    if type(v) == "table" then
        for i, x in pairs(v) do
            if type(i) == "number" and type(x) == "string" then out[i] = x end
        end
        return out
    end
    if type(v) ~= "string" or v == "" then return out end
    if v:find('"') then
        for s in v:gmatch('"(.-)"') do out[#out + 1] = s end
    else
        for s in (v .. ";"):gmatch("([^;]*);") do out[#out + 1] = s end
    end
    return out
end

local function material_name(s)
    s = tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return "Unknown" end
    return s:upper()
end

-- Numbers of a list that may have holes (JSON nulls)
local function numbers(t)
    local out = {}
    if type(t) ~= "table" then return out end
    for i, x in pairs(t) do
        if type(i) == "number" and type(x) == "number" then out[i] = x end
    end
    return out
end

-- Accumulation -------------------------------------------------------------------

function M.new(opts)
    opts = opts or {}
    return {
        zone = opts.zone or "UTC",
        palette = opts.palette or {},
        -- {[spool id] = {color = "#RRGGBB", material = "PLA", per_g = price}} from Spoolman
        spools = opts.spools or {},
        jobs = 0,
        counted = 0,
        completed = 0,
        cancelled = 0,
        failed = 0,
        reasons = {},
        early = 0,
        print_s = 0,
        total_s = 0,
        filament_mm = 0,
        grams = 0,
        color_g = {},
        color_known_g = 0,
        material_g = {},
        files = {},
        bad_files = {},
        layers = 0,
        layers_jobs = 0,
        days = {},
        longest = nil,
        heaviest = nil,
        first_t = nil,
        last_t = nil,
        streak = 0,
        best_streak = 0,
        weekday = {0, 0, 0, 0, 0, 0, 0},
        hours = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
        night = 0,
        months = {},
        est_n = 0,
        est_ratio = 0,
        est_close = 0,
        spool_g = {},
        unpriced_g = 0,
    }
end

-- Grams a job used: the slicer's weight scaled by how much of the file
-- printed, else an estimate from the length. Also the share that printed.
local function job_grams(job, md)
    local used = tonumber(job.filament_used) or 0
    local total = tonumber(md.filament_total)
    local wt = tonumber(md.filament_weight_total)
    if wt and wt > 0 and total and total > 0 then
        local ratio = math.min(used / total, 1)
        return wt * ratio, ratio
    end
    return used / 1000 * GRAMS_PER_M, nil
end

function M.add(st, job)
    if type(job) ~= "table" then return end
    local status = job.status
    st.jobs = st.jobs + 1
    if status == "in_progress" then return end
    st.counted = st.counted + 1

    local md = type(job.metadata) == "table" and job.metadata or {}
    local print_s = tonumber(job.print_duration) or 0
    local total_s = tonumber(job.total_duration) or print_s
    local name = M.short_name(job.filename)
    local start = tonumber(job.start_time)

    -- Results
    if status == "completed" then
        st.completed = st.completed + 1
        st.streak = st.streak + 1
        if st.streak > st.best_streak then st.best_streak = st.streak end
    else
        st.streak = 0
        if status == "cancelled" then
            st.cancelled = st.cancelled + 1
        else
            st.failed = st.failed + 1
            local key = FAILED[status] and status or "error"
            st.reasons[key] = (st.reasons[key] or 0) + 1
        end
        if print_s < EARLY_S then st.early = st.early + 1 end
    end

    -- Time and filament
    st.print_s = st.print_s + print_s
    st.total_s = st.total_s + total_s
    st.filament_mm = st.filament_mm + (tonumber(job.filament_used) or 0)
    local grams, ratio = job_grams(job, md)
    st.grams = st.grams + grams

    -- Spools Moonraker recorded for the job
    local spools = {}
    for _, aux in pairs(type(job.auxiliary_data) == "table" and job.auxiliary_data or {}) do
        if type(aux) == "table" and aux.provider == "spoolman" and aux.name == "spool_ids" then
            for _, id in pairs(numbers(aux.value)) do spools[#spools + 1] = id end
        end
    end

    -- Colors and materials, per filament of the file. Files without
    -- per-filament weights count whole: under their only color and type,
    -- else under the job's only Spoolman spool.
    -- Snapmaker's firmware keeps filament_weight and filament_colour
    -- ("#RRGGBB;#RRGGBB") instead.
    local weights = numbers(md.filament_weights)
    if not next(weights) then weights = numbers(md.filament_weight) end
    local colors = type(md.filament_colors) == "table" and md.filament_colors
        or (type(md.extruder_colors) == "table" and md.extruder_colors)
        or M.parse_types(md.filament_colour)
    local types = M.parse_types(md.filament_type)
    -- The value every entry shares, or nil
    local function same(t)
        local v = nil
        for _, x in pairs(t) do
            if v == nil then v = x elseif x ~= v then return nil end
        end
        return v
    end
    local one_type, one_color = same(types), same(colors)
    local spool = #spools == 1 and st.spools[spools[1]] or nil
    local parts = {}
    if ratio and next(weights) then
        for i, w in pairs(weights) do
            if w > 0 then parts[#parts + 1] = {g = w * ratio, color = colors[i], type = types[i] or one_type} end
        end
    elseif grams > 0 then
        parts[1] = {g = grams, color = one_color or (spool and spool.color),
                    type = one_type or (spool and spool.material)}
    end
    for _, p in ipairs(parts) do
        local idx = M.nearest(st.palette, p.color)
        if idx then
            st.color_g[idx] = (st.color_g[idx] or 0) + p.g
            st.color_known_g = st.color_known_g + p.g
        end
        local mat = material_name(p.type)
        st.material_g[mat] = (st.material_g[mat] or 0) + p.g
    end
    if #spools > 0 then
        for _, id in ipairs(spools) do
            st.spool_g[id] = (st.spool_g[id] or 0) + grams / #spools
        end
    else
        st.unpriced_g = st.unpriced_g + grams
    end

    -- Records
    st.files[name] = (st.files[name] or 0) + 1
    if status ~= "completed" then st.bad_files[name] = (st.bad_files[name] or 0) + 1 end
    -- Layers: from the slicer's object and layer heights, times the share
    -- that printed (a job without a slicer weight counts whole only if it
    -- completed)
    local oh, lh = tonumber(md.object_height), tonumber(md.layer_height)
    if oh and lh and oh > 0 and lh > 0 then
        local flh = tonumber(md.first_layer_height) or lh
        if flh <= 0 or flh > oh then flh = lh end
        local n = 1 + math.max(0, (oh - flh) / lh)
        local share = ratio or (status == "completed" and 1 or 0)
        st.layers = st.layers + n * share
        st.layers_jobs = st.layers_jobs + 1
    end
    if status == "completed" then
        if not st.longest or print_s > st.longest.s then st.longest = {s = print_s, name = name} end
        if not st.heaviest or grams > st.heaviest.g then st.heaviest = {g = grams, name = name} end
    end

    -- When
    if start and start > 0 then
        if not st.first_t or start < st.first_t then st.first_t = start end
        if not st.last_t or start > st.last_t then st.last_t = start end
        local y, m, _, hour, wd = tz.localtime(st.zone, start)
        st.weekday[wd + 1] = st.weekday[wd + 1] + 1
        st.hours[hour // 2 + 1] = st.hours[hour // 2 + 1] + 1
        if hour < 5 then st.night = st.night + 1 end
        local key = y * 12 + (m - 1)
        local mo = st.months[key] or {n = 0, s = 0}
        mo.n = mo.n + 1
        mo.s = mo.s + print_s
        st.months[key] = mo
        -- Per local day, for the busiest day (a job counts on its start day)
        local _, _, d = tz.localtime(st.zone, start)
        local dkey = y * 10000 + m * 100 + d
        local day = st.days[dkey] or {n = 0, s = 0}
        day.n = day.n + 1
        day.s = day.s + print_s
        st.days[dkey] = day
    end

    -- Slicer estimate
    local est = tonumber(md.estimated_time)
    if status == "completed" and est and est > 60 and print_s > 60 then
        local r = print_s / est
        st.est_n = st.est_n + 1
        st.est_ratio = st.est_ratio + r
        if math.abs(r - 1) <= 0.10 then st.est_close = st.est_close + 1 end
    end
end

-- Summary ------------------------------------------------------------------------

local MILESTONES = {
    {key = "prints", steps = {1, 10, 50, 100, 250, 500, 1000, 2500, 5000, 10000},
     label = function(n) return thousands(n) .. (n == 1 and " print" or " prints") end},
    {key = "hours", steps = {10, 100, 250, 500, 1000, 2500, 5000, 10000, 25000},
     label = function(n) return thousands(n) .. " hours" end},
    {key = "kg", steps = {1, 5, 10, 25, 50, 100, 250, 500},
     label = function(n) return thousands(n) .. " kg" end},
    {key = "km", steps = {1, 5, 10, 25, 50, 100, 250},
     label = function(n) return thousands(n) .. " km of filament" end},
}

-- Longest first; the first one the filament reaches is the comparison
local LANDMARKS = {
    {42195, "a marathon"},
    {8849, "Mount Everest"},
    {2737, "the Golden Gate Bridge"},
    {828, "the Burj Khalifa"},
    {443, "the Empire State Building"},
    {330, "the Eiffel Tower"},
    {93, "the Statue of Liberty"},
    {12, "a school bus"},
}

local function fun_length(m)
    for _, l in ipairs(LANDMARKS) do
        if m >= l[1] then
            local times = m / l[1]
            if times < 1.05 then return "That's as long as " .. l[2] end
            return string.format("That's %s %s times over", l[2], one_decimal(times))
        end
    end
    if m >= 1 then return string.format("That's %s m of filament so far", one_decimal(m)) end
    return ""
end

local function fun_time(s)
    local days = s / 86400
    if days >= 2 then return string.format("%s days of nonstop printing", one_decimal(days)) end
    if s >= 3600 then return string.format("%s hours of nonstop printing", one_decimal(s / 3600)) end
    return ""
end

local function top(map, n)
    local list = {}
    for k, v in pairs(map) do list[#list + 1] = {k = k, v = v} end
    table.sort(list, function(a, b)
        if a.v ~= b.v then return a.v > b.v end
        return tostring(a.k) < tostring(b.k)
    end)
    local out = {}
    for i = 1, math.min(n, #list) do out[i] = list[i] end
    return out, #list
end

-- totals: server.history.totals' job_totals (or nil). It survives deleted
-- jobs, so hours, length and job count come from it when present.
-- Spool prices come from the spools given to new().
-- opts: currency, price_kg, watts, kwh_price.
function M.summary(st, totals, opts)
    opts = opts or {}
    local v = {}
    totals = type(totals) == "table" and totals or {}

    local print_s = tonumber(totals.total_print_time) or st.print_s
    local total_s = tonumber(totals.total_time) or st.total_s
    local mm = tonumber(totals.total_filament_used) or st.filament_mm
    local jobs = tonumber(totals.total_jobs) or st.jobs
    if jobs < st.jobs then jobs = st.jobs end
    -- Weight comes from the jobs still listed; scale it to the totals' length
    local grams = st.grams
    if st.filament_mm > 0 and mm > st.filament_mm then grams = grams * mm / st.filament_mm end
    local finished = st.completed + st.cancelled + st.failed

    -- Overview and the tile
    v.ov_hours = M.duration(print_s)
    v.ov_hours_sub = "printing, " .. M.duration(total_s) .. " with pauses and heating"
    v.ov_len = M.length(mm)
    v.ov_weight = M.weight(grams)
    v.ov_prints = thousands(jobs)
    v.ov_success = finished > 0 and (pct(st.completed, finished) .. "%") or "-"
    -- Whole hours: "40 h 33 m" wraps on a 1x1 tile
    v.tile_big = print_s >= 3600 and (thousands(math.floor(print_s / 3600)) .. " h") or M.duration(print_s)
    v.tile_line = string.format("%s prints - %s ok", thousands(jobs), v.ov_success)
    v.tile_line2 = M.length(mm) .. " - " .. M.weight(grams)

    -- Results
    v.r_ok_bar = pct(st.completed, finished)
    v.r_cancel_bar = pct(st.cancelled, finished)
    v.r_fail_bar = pct(st.failed, finished)
    v.r_ok_text = string.format("Completed %s - %d%%", thousands(st.completed), v.r_ok_bar)
    v.r_cancel_text = string.format("Canceled %s - %d%%", thousands(st.cancelled), v.r_cancel_bar)
    v.r_fail_text = string.format("Failed %s - %d%%", thousands(st.failed), v.r_fail_bar)
    local reasons = {}
    for _, k in ipairs(FAILED_ORDER) do
        if st.reasons[k] then reasons[#reasons + 1] = FAILED[k] .. " " .. st.reasons[k] end
    end
    v.r_reasons = #reasons > 0 and table.concat(reasons, " - ") or "No failures"
    v.r_early = string.format("Stopped in the first 5 minutes: %s (first-layer trouble?)", thousands(st.early))

    -- Colors
    local colors = top(st.color_g, 5)
    for k = 1, 5 do
        local c = colors[k]
        if c then
            local p = st.palette[c.k]
            v["c" .. k .. "_idx"] = c.k
            v["c" .. k .. "_bar"] = pct(c.v, st.color_known_g)
            v["c" .. k .. "_text"] = string.format("%s%s - %s - %d%%",
                p.name:sub(1, 1):upper(), p.name:sub(2), M.weight(c.v), pct(c.v, st.color_known_g))
        else
            v["c" .. k .. "_idx"] = -1
            v["c" .. k .. "_bar"] = 0
            v["c" .. k .. "_text"] = ""
        end
    end

    if st.color_known_g <= 0 then
        v.c_note = "The slicer did not record filament colors in these prints"
    elseif st.color_known_g >= 0.95 * st.grams then
        v.c_note = "By weight, matched to the nearest named color"
    else
        v.c_note = string.format("By weight, for the %s of %s whose color the slicer recorded",
            M.weight(st.color_known_g), M.weight(st.grams))
    end

    -- Materials
    local mats, nmats = top(st.material_g, 5)
    for k = 1, 5 do
        local m = mats[k]
        if m then
            v["m" .. k .. "_bar"] = pct(m.v, st.grams)
            v["m" .. k .. "_text"] = string.format("%s - %s - %d%%", m.k, M.weight(m.v), pct(m.v, st.grams))
        else
            v["m" .. k .. "_bar"] = -1
            v["m" .. k .. "_text"] = ""
        end
    end
    v.m_more = nmats > 5 and string.format("and %d more", nmats - 5) or ""

    -- Records
    -- Moonraker's longest_print survives deleted jobs but has no file name
    -- (and counts every job, not only completed ones): use it when it beats
    -- the jobs still listed.
    local tot_longest = tonumber(totals.longest_print) or 0
    if tot_longest > 0 and (not st.longest or tot_longest > st.longest.s) then
        v.rec_longest = "Longest print: " .. M.duration(tot_longest)
    else
        v.rec_longest = st.longest and ("Longest print: " .. M.duration(st.longest.s) .. " - " .. st.longest.name)
            or "Longest print: -"
    end
    v.rec_heaviest = st.heaviest and ("Heaviest print: " .. M.weight(st.heaviest.g) .. " - " .. st.heaviest.name)
        or "Heaviest print: -"
    local files = top(st.files, 1)
    v.rec_most = (files[1] and files[1].v >= 2)
        and string.format("Printed most: %s (%sx)", files[1].k, thousands(files[1].v))
        or "Printed most: no file printed twice yet"
    v.rec_streak = string.format("Success streak: %s now - best %s", thousands(st.streak), thousands(st.best_streak))
    if st.first_t then
        local y, m, d = tz.localtime(st.zone, st.first_t)
        v.rec_since = string.format("First print in the history: %04d-%02d-%02d", y, m, d)
    else
        v.rec_since = "First print in the history: -"
    end
    -- Fun records
    local nem = top(st.bad_files, 1)
    v.rec_nemesis = (nem[1] and nem[1].v >= 2)
        and string.format("Nemesis: %s - stopped you %s times", nem[1].k, thousands(nem[1].v))
        or "Nemesis: none yet - no file failed twice"
    v.rec_layers = st.layers_jobs > 0
        and ("Layers printed: " .. thousands(st.layers)
             .. (st.layers_jobs < st.counted
                 and string.format(" (from %s of %s prints)", thousands(st.layers_jobs), thousands(st.counted))
                 or ""))
        or "Layers printed: - (no layer heights in the files)"
    local best_day, best_key = nil, nil
    for k, d in pairs(st.days) do
        -- Most prints started; a long print would push hours past 24
        if not best_day or d.n > best_day.n or (d.n == best_day.n and (d.s > best_day.s
            or (d.s == best_day.s and k > best_key))) then best_day, best_key = d, k end
    end
    v.rec_day = best_day
        and string.format("Busiest day: %04d-%02d-%02d - %s %s started", best_key // 10000, best_key // 100 % 100,
                          best_key % 100, thousands(best_day.n), best_day.n == 1 and "print" or "prints")
        or "Busiest day: -"
    v.rec_wait = "Heating and pauses: " .. M.duration(math.max(0, total_s - print_s))
    v.rec_avg = st.counted > 0
        and string.format("Average print: %s - %s", M.duration(st.print_s / st.counted), M.weight(st.grams / st.counted))
        or "Average print: -"

    -- Milestones
    local have = {prints = jobs, hours = print_s / 3600, kg = grams / 1000, km = mm / 1e6}
    local earned, all, best_next, latest = 0, 0, nil, {}
    for _, ms in ipairs(MILESTONES) do
        local cur = have[ms.key]
        local top_earned = nil
        for _, n in ipairs(ms.steps) do
            all = all + 1
            if cur >= n then
                earned = earned + 1
                top_earned = n
            else
                local p = cur / n
                if not best_next or p > best_next.p then best_next = {p = p, text = ms.label(n)} end
                break
            end
        end
        if top_earned then latest[#latest + 1] = ms.label(top_earned) end
    end
    v.ms_count = string.format("%d of %d badges", earned, all)
    v.ms_recent = #latest > 0 and ("Earned: " .. table.concat(latest, ", ")) or "No badges yet: print something!"
    if best_next then
        v.ms_next = string.format("Next: %s - %d%% there", best_next.text, math.floor(best_next.p * 100))
        v.ms_next_bar = math.floor(best_next.p * 100)
    else
        v.ms_next = "Every badge earned. Wow."
        v.ms_next_bar = 100
    end
    v.ms_fun_len = fun_length(mm / 1000)
    v.ms_fun_time = fun_time(print_s)

    -- When
    local wmax, wbest = 0, nil
    for i = 1, 7 do
        if st.weekday[i] > wmax then wmax, wbest = st.weekday[i], i end
    end
    -- Bars run Monday to Sunday
    for k = 1, 7 do
        local i = k % 7 + 1
        v["wd" .. k] = wmax > 0 and pct(st.weekday[i], wmax) or 0
    end
    local hmax, hbest = 0, nil
    for i = 1, 12 do
        if st.hours[i] > hmax then hmax, hbest = st.hours[i], i end
    end
    for i = 1, 12 do v["hb" .. i] = hmax > 0 and pct(st.hours[i], hmax) or 0 end
    if wbest then
        v.when_text = string.format("Busiest day: %s - busiest time: %02d:00-%02d:00",
            M.WEEKDAYS[wbest], (hbest - 1) * 2, (hbest * 2) % 24)
    else
        v.when_text = "No prints yet"
    end
    v.when_night = string.format("Night-owl prints (started midnight to 5 am): %s", thousands(st.night))

    -- Per month: the 12 months up to the newest print
    local last_key = nil
    if st.last_t then
        local y, m = tz.localtime(st.zone, st.last_t)
        last_key = y * 12 + (m - 1)
    end
    local mmax, mbest = 0, nil
    for k = 1, 12 do
        local key = last_key and (last_key - 12 + k)
        local mo = key and st.months[key]
        if mo and mo.n > mmax then mmax, mbest = mo.n, key end
    end
    for k = 1, 12 do
        local key = last_key and (last_key - 12 + k)
        local mo = key and st.months[key]
        v["mo" .. k] = (mo and mmax > 0) and pct(mo.n, mmax) or 0
        v["mol" .. k] = key and M.MONTHS[key % 12 + 1] or ""
    end
    if mbest then
        local mo = st.months[mbest]
        v.mo_text = string.format("Busiest month: %s %d - %s prints - %s",
            M.MONTHS[mbest % 12 + 1], mbest // 12, thousands(mo.n), M.duration(mo.s))
    else
        v.mo_text = "No prints yet"
    end

    -- Slicer estimate
    if st.est_n >= 3 then
        local r = st.est_ratio / st.est_n
        local d = round(math.abs(r - 1) * 100)
        if d < 2 then
            v.est_text = "Prints finish right on the slicer's estimate"
        elseif r > 1 then
            v.est_text = string.format("Prints take %d%% longer than the slicer says", d)
        else
            v.est_text = string.format("Prints finish %d%% sooner than the slicer says", d)
        end
        v.est_text2 = string.format("%d%% of %s completed prints finished within 10%% of the estimate",
            pct(st.est_close, st.est_n), thousands(st.est_n))
    else
        v.est_text = "Not enough completed prints with a slicer estimate yet"
        v.est_text2 = ""
    end

    -- Cost and power
    local cur = opts.currency or "$"
    local per_g = (tonumber(opts.price_kg) or 0) / 1000
    local fil, priced_g = 0, 0
    local unpriced = st.unpriced_g
    for id, g in pairs(st.spool_g) do
        local p = st.spools[id] and st.spools[id].per_g
        if p then
            fil = fil + g * p
            priced_g = priced_g + g
        else
            unpriced = unpriced + g
        end
    end
    fil = fil + unpriced * per_g
    local watts = tonumber(opts.watts) or 0
    local kwh = total_s / 3600 * watts / 1000
    local power = kwh * (tonumber(opts.kwh_price) or 0)
    v.cost_fil = "Filament: about " .. money(cur, fil)
    if watts > 0 then
        v.cost_pow = string.format("Power: about %s (%s kWh at %d W)", money(cur, power), thousands(kwh), watts)
    else
        v.cost_pow = "Power: set the printer's watts in the settings"
    end
    v.cost_total = "Total: about " .. money(cur, fil + (watts > 0 and power or 0))
    if priced_g > 0 then
        v.cost_note = string.format("Spoolman prices cover %d%% of the filament; the rest uses %s per kg",
            pct(priced_g, priced_g + unpriced), money(cur, per_g * 1000))
    elseif per_g > 0 then
        v.cost_note = string.format("At %s per kg (set in the settings)", money(cur, per_g * 1000))
    else
        v.cost_note = "Set a filament price per kg in the settings, or add prices in Spoolman"
    end
    return v
end

return M
