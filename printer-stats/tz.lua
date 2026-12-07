-- Local time without os.date: the plugin sandbox has no os library, and
-- Moonraker does not report the printer's time zone, so the user picks one
-- in the settings. Zones with daylight saving time follow their region's
-- rules (US, EU, south-east Australia, New Zealand).

local M = {}

-- name, minutes from UTC (standard time), daylight saving rule
M.ZONES = {
    {"UTC", 0},
    {"US Eastern", -300, "us"},
    {"US Central", -360, "us"},
    {"US Mountain", -420, "us"},
    {"US Arizona", -420},
    {"US Pacific", -480, "us"},
    {"US Alaska", -540, "us"},
    {"US Hawaii", -600},
    {"Canada Atlantic", -240, "us"},
    {"Canada Newfoundland", -210, "us"},
    {"Mexico City", -360},
    {"Brazil (Sao Paulo)", -180},
    {"Argentina", -180},
    {"UK / Ireland / Portugal", 0, "eu"},
    {"Central Europe", 60, "eu"},
    {"Eastern Europe", 120, "eu"},
    {"Turkey", 180},
    {"Moscow", 180},
    {"Gulf (Dubai)", 240},
    {"India", 330},
    {"China / Singapore", 480},
    {"Japan / Korea", 540},
    {"Australia Western", 480},
    {"Australia Central", 570, "au"},
    {"Australia Queensland", 600},
    {"Australia Eastern", 600, "au"},
    {"New Zealand", 720, "nz"},
}
for h = -12, 14 do
    if h ~= 0 then
        M.ZONES[#M.ZONES + 1] = {string.format("UTC%+d", h), h * 60}
    end
end

local by_name = {}
for _, z in ipairs(M.ZONES) do by_name[z[1]] = z end

function M.names()
    local out = {}
    for i, z in ipairs(M.ZONES) do out[i] = z[1] end
    return out
end

-- Days since 1970-01-01 for a civil date, and back (Howard Hinnant's
-- algorithms, proleptic Gregorian).
local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = (153 * mp + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468
end

local function civil_from_days(z)
    z = z + 719468
    local era = (z >= 0 and z or z - 146096) // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp < 10 and mp + 3 or mp - 9
    if m <= 2 then y = y + 1 end
    return y, m, d
end

-- 0 = Sunday
local function weekday(days) return (days + 4) % 7 end

local function days_in_month(y, m)
    if m == 12 then return 31 end
    return days_from_civil(y, m + 1, 1) - days_from_civil(y, m, 1)
end

-- Day of month of the n-th Sunday (n = -1: the last one)
local function sunday(y, m, n)
    if n == -1 then
        local last = days_in_month(y, m)
        return last - weekday(days_from_civil(y, m, last))
    end
    local first = 1 + (7 - weekday(days_from_civil(y, m, 1))) % 7
    return first + 7 * (n - 1)
end

-- UTC seconds of a local wall-clock time at offset `off` minutes
local function utc_of(y, m, d, hour, off)
    return days_from_civil(y, m, d) * 86400 + hour * 3600 - off * 60
end

-- Is daylight saving time on at UTC second t?
local function dst_on(rule, off, t)
    local y = civil_from_days(math.floor((t + off * 60) / 86400))
    if rule == "us" then
        local a = utc_of(y, 3, sunday(y, 3, 2), 2, off)
        local b = utc_of(y, 11, sunday(y, 11, 1), 2, off + 60)
        return t >= a and t < b
    elseif rule == "eu" then
        local a = days_from_civil(y, 3, sunday(y, 3, -1)) * 86400 + 3600
        local b = days_from_civil(y, 10, sunday(y, 10, -1)) * 86400 + 3600
        return t >= a and t < b
    elseif rule == "au" then
        local stop = utc_of(y, 4, sunday(y, 4, 1), 3, off + 60)
        local start = utc_of(y, 10, sunday(y, 10, 1), 2, off)
        return t < stop or t >= start
    elseif rule == "nz" then
        local stop = utc_of(y, 4, sunday(y, 4, 1), 3, off + 60)
        local start = utc_of(y, 9, sunday(y, 9, -1), 2, off)
        return t < stop or t >= start
    end
    return false
end

-- Offset in minutes from UTC for zone `name` at UTC second t
function M.offset(name, t)
    local z = by_name[name] or M.ZONES[1]
    local off = z[2]
    if z[3] and dst_on(z[3], off, t) then off = off + 60 end
    return off
end

-- Local date of UTC second t: year, month, day, hour (0-23), weekday (0 = Sunday)
function M.localtime(name, t)
    local lt = math.floor(t + M.offset(name, t) * 60)
    local days = lt // 86400
    local y, m, d = civil_from_days(days)
    return y, m, d, (lt % 86400) // 3600, weekday(days)
end

M._days_from_civil = days_from_civil
M._civil_from_days = civil_from_days

return M
