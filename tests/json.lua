-- Minimal JSON decoder for the tests. A JSON null becomes nil, so arrays
-- with nulls have holes, the same as on the screen.

local M = {}

local function err(s, i, msg) error(string.format("json: %s at %d near %q", msg, i, s:sub(i, i + 20))) end

local function skip(s, i)
    return s:find("[^ \t\r\n]", i) or #s + 1
end

local value

local function str(s, i)
    local out, j = {}, i + 1
    while true do
        local c = s:sub(j, j)
        if c == "" then err(s, i, "unterminated string") end
        if c == '"' then return table.concat(out), j + 1 end
        if c == "\\" then
            local e = s:sub(j + 1, j + 1)
            local map = {b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/"}
            if e == "u" then
                local cp = tonumber(s:sub(j + 2, j + 5), 16)
                j = j + 6
                if cp >= 0xD800 and cp <= 0xDBFF and s:sub(j, j + 1) == "\\u" then
                    local lo = tonumber(s:sub(j + 2, j + 5), 16)
                    cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                    j = j + 6
                end
                out[#out + 1] = utf8.char(cp)
            else
                out[#out + 1] = map[e] or e
                j = j + 2
            end
        else
            local k = s:find('["\\]', j) or #s + 1
            out[#out + 1] = s:sub(j, k - 1)
            j = k
        end
    end
end

value = function(s, i)
    i = skip(s, i)
    local c = s:sub(i, i)
    if c == "{" then
        local t = {}
        i = skip(s, i + 1)
        if s:sub(i, i) == "}" then return t, i + 1 end
        while true do
            local k
            k, i = str(s, skip(s, i))
            i = skip(s, i)
            if s:sub(i, i) ~= ":" then err(s, i, "expected :") end
            local v
            v, i = value(s, i + 1)
            t[k] = v
            i = skip(s, i)
            local d = s:sub(i, i)
            if d == "}" then return t, i + 1 end
            if d ~= "," then err(s, i, "expected , or }") end
            i = i + 1
        end
    elseif c == "[" then
        local t, n = {}, 0
        i = skip(s, i + 1)
        if s:sub(i, i) == "]" then return t, i + 1 end
        while true do
            local v
            v, i = value(s, i)
            n = n + 1
            t[n] = v
            i = skip(s, i)
            local d = s:sub(i, i)
            if d == "]" then return t, i + 1 end
            if d ~= "," then err(s, i, "expected , or ]") end
            i = i + 1
        end
    elseif c == '"' then
        return str(s, i)
    elseif s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif s:sub(i, i + 3) == "null" then
        return nil, i + 4
    else
        local num = s:match("^-?%d+%.?%d*[eE]?[-+]?%d*", i)
        if not num or num == "" then err(s, i, "unexpected character") end
        return tonumber(num), i + #num
    end
end

function M.decode(s)
    local v = value(s, 1)
    return v
end

return M
