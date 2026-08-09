-- APM Tracker: Stats.lua
-- Everything derived from the raw timestamps: the live figure, the per-segment
-- averages, history aggregates and the colour the number is drawn in.
--
-- Nothing here is called from an event handler. It all runs from the throttled
-- display refresh, from the history window, or from the tests.

local ADDON_NAME, APM = ...

-- Under this many seconds a segment average is meaningless: three casts in the
-- first half second would read as several hundred APM and then collapse.
local MIN_SEGMENT_SECONDS = 3

-- ── The live figure ──────────────────────────────────────────────────────────

--- Actions per minute over the trailing window. Ramps up at the start of a
--- fight and decays after the last cast, which is what a live readout should
--- do — it is a speedometer, not a total.
function APM:RollingAPM(now)
    now = now or GetTime()
    local window = (self.db and self.db.rollingWindow) or 10
    local count  = self:CountSince(now - window)
    return count / window * 60
end

-- ── Averages ─────────────────────────────────────────────────────────────────

--- Average over a segment, running or finished.
function APM:SegmentAPM(seg, now)
    if not seg then return 0 end
    local dur = self:SegmentDuration(seg, now)
    if dur < MIN_SEGMENT_SECONDS then return 0 end
    return seg.actions / dur * 60
end

--- Average over everything since login or the last reset.
function APM:SessionAPM(now)
    now = now or GetTime()
    local dur = now - self.tr.sessionStart
    if dur < MIN_SEGMENT_SECONDS then return 0 end
    return self.tr.sessionActions / dur * 60
end

--- The segment the average next to the live number refers to. An encounter is
--- more specific than the combat it sits inside, so it wins.
function APM:ActiveSegment()
    return self.segments.encounter or self.segments.combat
end

--- Average to show beside the live number, with a label for it. Falls back to
--- the fight that just ended, then to the session, so the slot is never empty
--- once anything has happened.
---@return number apm, string label
function APM:CurrentAverage(now)
    now = now or GetTime()

    local seg = self:ActiveSegment()
    if seg then
        local apm = self:SegmentAPM(seg, now)
        if apm > 0 then
            return apm, seg.kind == "encounter" and "boss" or "fight"
        end
    end

    if self.lastFight then
        local last = self.lastFight
        local apm  = last.apm or self:SegmentAPM(last, now)
        if apm and apm > 0 then
            return apm, "last"
        end
    end

    return self:SessionAPM(now), "session"
end

--- The two figures the display shows, in the order it shows them. Which one
--- leads is the user's choice: the rolling window never stops moving, the
--- running average settles and is the one worth comparing between pulls.
---@return number primary, string primaryLabel, number secondary, string secondaryLabel
function APM:DisplayValues(now)
    now = now or GetTime()

    local live = self:RollingAPM(now)
    local avg, avgLabel = self:CurrentAverage(now)

    if self.db and self.db.hudDisplayMode == "average" then
        return avg, avgLabel, live, "live"
    end
    return live, "live", avg, avgLabel
end

-- ── Timelines ────────────────────────────────────────────────────────────────

--- The APM curve of one fight: what the live readout would have shown at each
--- point in it. Uses the same trailing window as the live figure, so the curve
--- and the number the player watched during the fight agree — including the
--- ramp at the start, which is real and not an artefact.
---@param ts table    cast offsets in seconds, ascending
---@param duration number
---@param samples number  points to produce, at least 2
---@param window number   trailing window in seconds
---@return table curve, number peak
---@param from number|nil  start of the slice to plot, defaults to 0
---@param to number|nil    end of the slice, defaults to the whole duration
function APM:BuildAPMCurve(ts, duration, samples, window, from, to)
    samples  = math.max(2, math.floor(samples or 120))
    window   = window or (self.db and self.db.rollingWindow) or 10
    duration = math.max(duration or 0, 0.1)

    from = from or 0
    to   = to or duration
    local span = math.max(to - from, 0.1)

    local curve, peak = {}, 0
    local n  = ts and #ts or 0
    local lo, hi = 1, 1

    -- Both pointers only ever move forward, so the whole curve costs one pass
    -- over the casts no matter how many samples are asked for.
    for i = 1, samples do
        local t = from + span * (i - 1) / (samples - 1)
        while hi <= n and ts[hi] <= t do hi = hi + 1 end
        while lo < hi and ts[lo] <= t - window do lo = lo + 1 end

        local value = (hi - lo) / window * 60
        curve[i] = value
        if value > peak then peak = value end
    end

    return curve, peak
end

--- The slice of a fight the timeline is showing. Zoom 1 is the whole fight;
--- past that the view can be panned, and both values are clamped here rather
--- than at every call site. The floor of two seconds stops the chart being
--- zoomed down to a single cast with nothing around it.
---@return number start, number length, number zoom
function APM:TimelineView(duration, zoom, start)
    duration = math.max(duration or 0, 0.1)

    local maxZoom = math.max(1, duration / 2)
    zoom = math.min(math.max(tonumber(zoom) or 1, 1), maxZoom)

    local length = duration / zoom
    start = math.min(math.max(tonumber(start) or 0, 0),
        math.max(0, duration - length))

    return start, length, zoom
end

--- One lane per spell, most used first, with the times it was cast at.
--- Everything past `maxLanes` is folded into a single trailing lane so the
--- counts still add up to the fight's total.
function APM:SpellBreakdown(rec, maxLanes)
    local lanes, byID = {}, {}
    local ts = rec and rec.ts
    local sp = rec and rec.sp
    if not ts or not sp then return lanes end

    for i = 1, #sp do
        local id   = sp[i]
        local lane = byID[id]
        if not lane then
            lane = { spellID = id, count = 0, times = {} }
            byID[id] = lane
            lanes[#lanes + 1] = lane
        end
        lane.count = lane.count + 1
        lane.times[lane.count] = ts[i]
    end

    -- Tie broken by spell ID: without it, equal counts sort in whatever order
    -- the hash walk produced and the lanes jump around between refreshes.
    table.sort(lanes, function(a, b)
        if a.count == b.count then return a.spellID < b.spellID end
        return a.count > b.count
    end)

    if maxLanes and #lanes > maxLanes then
        local other = { spellID = 0, count = 0, times = {}, isOther = true }
        for i = maxLanes + 1, #lanes do
            local lane = lanes[i]
            other.count = other.count + lane.count
            for j = 1, #lane.times do
                other.times[#other.times + 1] = lane.times[j]
            end
        end
        table.sort(other.times)
        for i = #lanes, maxLanes + 1, -1 do
            lanes[i] = nil
        end
        lanes[#lanes + 1] = other
    end

    return lanes
end

--- The fight in progress, shaped like a stored record so the timeline view
--- can draw a running fight and a finished one with the same code. `ts` and
--- `sp` are the live arrays and must only be read.
function APM:LiveFightRecord(now)
    now = now or GetTime()

    local seg = self:ActiveSegment()
    if not seg or not seg.detail then return nil end

    local dur = self:SegmentDuration(seg, now)
    if dur <= 0 then return nil end

    return {
        live    = true,
        kind    = seg.kind,
        name    = seg.name,
        dur     = dur,
        actions = seg.actions,
        apm     = self:SegmentAPM(seg, now),
        ts      = seg.ts,
        sp      = seg.sp,
    }
end

-- ── History aggregates ───────────────────────────────────────────────────────

--- Fights for a character, newest first. Always a fresh table: derived data
--- written back onto the saved table ends up serialised into SavedVariables
--- and grows the file forever.
function APM:GetFights(filterKind)
    local chr = self:GetCharDB()
    if not chr then return {} end

    local out = {}
    for i = #chr.fights, 1, -1 do
        local f = chr.fights[i]
        if not filterKind or f.kind == filterKind then
            out[#out + 1] = f
        end
    end
    return out
end

--- Best, average and total over a list of fight records.
function APM:SummarizeFights(fights)
    local summary = { count = 0, best = 0, avg = 0, actions = 0, duration = 0 }
    if not fights then return summary end

    for _, f in ipairs(fights) do
        summary.count    = summary.count + 1
        summary.actions  = summary.actions + (f.actions or 0)
        summary.duration = summary.duration + (f.dur or 0)
        if (f.apm or 0) > summary.best then summary.best = f.apm end
    end

    -- Weighted by time, not the mean of the per-fight numbers: a four-second
    -- pull should not carry the same weight as a six-minute boss.
    if summary.duration > 0 then
        summary.avg = summary.actions / summary.duration * 60
    end
    return summary
end

-- ── Formatting ───────────────────────────────────────────────────────────────

function APM:FormatAPM(value)
    if not value or value <= 0 then return "0" end
    if value < 10 then return string.format("%.1f", value) end
    return string.format("%.0f", value)
end

function APM:FormatDuration(seconds)
    seconds = math.floor(seconds or 0)
    local m = math.floor(seconds / 60)
    local s = seconds % 60
    if m > 0 then
        return string.format("%d:%02d", m, s)
    end
    return string.format("%ds", s)
end

function APM:FormatBytes(bytes)
    bytes = bytes or 0
    if bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / 1024 / 1024)
    elseif bytes >= 1024 then
        return string.format("%.0f KB", bytes / 1024)
    end
    return string.format("%d B", bytes)
end

APM.KIND_LABEL = {
    combat    = "Combat",
    encounter = "Boss",
    challenge = "Mythic+",
}

-- ── Colour ───────────────────────────────────────────────────────────────────

local function ClassColor()
    local _, classFile = UnitClass("player")
    if not classFile then return nil end
    if C_ClassColor and C_ClassColor.GetClassColor then
        local c = C_ClassColor.GetClassColor(classFile)
        if c then return c.r, c.g, c.b end
    end
    local c = RAID_CLASS_COLORS and RAID_CLASS_COLORS[classFile]
    if c then return c.r, c.g, c.b end
    return nil
end

--- Colour for the number, given the value being shown.
---@return number r, number g, number b
function APM:ResolveColor(value)
    local db = self.db
    if not db then return 1, 1, 1 end

    local mode = db.colorMode

    if mode == "class" then
        local r, g, b = ClassColor()
        if r then return r, g, b end
        -- No class yet, during early login. Fall through to the fixed colour.

    elseif mode == "threshold" then
        local c
        if (value or 0) < (db.thresholdLow or 30) then
            c = db.colorLow
        elseif (value or 0) < (db.thresholdHigh or 60) then
            c = db.colorMid
        else
            c = db.colorHigh
        end
        if c then return c.r, c.g, c.b end
    end

    local c = db.color
    if c then return c.r, c.g, c.b end
    return 1, 1, 1
end

--- The same colour as an escape sequence, for chat and tooltips.
function APM:ColorCode(value)
    local r, g, b = self:ResolveColor(value)
    return string.format("|cff%02x%02x%02x", r * 255, g * 255, b * 255)
end
