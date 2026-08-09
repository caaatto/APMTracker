-- APM Tracker: Tracker.lua
-- Cast capture, the rolling ring buffer and fight segmentation.
--
-- The hot path here is one function: OnCastSucceeded. It appends a timestamp
-- and increments counters, nothing else. Every division, every format and
-- every comparison against a threshold happens in the throttled display
-- refresh, never per cast.

local ADDON_NAME, APM = ...

local GetTime = GetTime

-- Roughly 40 minutes of very fast play. Older entries fall out of the ring
-- long before anything reads them, because the live window is seconds wide.
APM.RING_SIZE = 4096

-- Ceiling on the per-fight timeline. A four hour session cannot be made to
-- grow one fight's arrays without bound; past this the fight still counts, it
-- just stops collecting detail.
APM.MAX_TIMELINE_EVENTS = 6000

-- Combat drops and re-enters constantly on dungeon trash. Two segments closer
-- together than this are the same fight, and merging them keeps the history
-- from filling with three-second entries.
APM.COMBAT_MERGE_GAP = 5

-- Spell IDs that fire UNIT_SPELLCAST_SUCCEEDED without the player pressing
-- anything. Deliberately empty: the list has to come from real logs, which is
-- what "/apm spells" is for. Guessing at it produces a wrong denylist that
-- then silently under-counts.
APM.BUILTIN_IGNORED = {
}

APM.BUILTIN_IGNORED_COUNT = 0
for _ in pairs(APM.BUILTIN_IGNORED) do
    APM.BUILTIN_IGNORED_COUNT = APM.BUILTIN_IGNORED_COUNT + 1
end

-- ── State ────────────────────────────────────────────────────────────────────

-- Tracker state. Kept in one table so tests can snapshot and restore it.
APM.tr = {
    ring           = {},
    head           = 0,   -- index of the most recent write
    count          = 0,   -- entries currently in the ring
    sessionActions = 0,
    sessionStart   = 0,
    spellCounts    = {},
    lastCastGUID   = nil,
    lastSpellID    = nil,
    lastCastTime   = 0,
    droppedRepeat  = 0,
    droppedIgnored = 0,
}

-- The three windows run in parallel: a boss pull is inside a combat segment
-- and possibly inside a Mythic+ run as well, and each answers a different
-- question. A cast counts towards every segment that is open.
APM.segments = {
    combat    = nil,
    encounter = nil,
    challenge = nil,
}

APM.lastFight = nil

-- ── Ring buffer ──────────────────────────────────────────────────────────────

function APM:ResetRing()
    local tr = self.tr
    tr.ring  = {}
    tr.head  = 0
    tr.count = 0
end

--- Appends one timestamp. Timestamps must arrive in ascending order, which
--- GetTime() guarantees.
function APM:PushTimestamp(ts)
    local tr = self.tr
    local head = tr.head + 1
    if head > self.RING_SIZE then head = 1 end
    tr.head = head
    tr.ring[head] = ts
    if tr.count < self.RING_SIZE then
        tr.count = tr.count + 1
    end
end

--- Number of actions at or after `cutoff`. Walks backwards from the newest
--- entry and stops at the first one that is too old, so the cost is the number
--- of actions inside the window, not the size of the ring.
function APM:CountSince(cutoff)
    local tr    = self.tr
    local ring  = tr.ring
    local head  = tr.head
    local size  = self.RING_SIZE
    local found = 0

    for i = 0, tr.count - 1 do
        local idx = head - i
        if idx < 1 then idx = idx + size end
        local ts = ring[idx]
        if not ts or ts < cutoff then break end
        found = found + 1
    end
    return found
end

-- ── Segments ─────────────────────────────────────────────────────────────────

function APM:NewSegment(kind, name, now)
    return {
        kind      = kind,
        name      = name,
        startTime = now,
        endTime   = nil,
        actions   = 0,

        -- Two flat arrays rather than a list of tables: appending a number to
        -- an array produces no garbage, one table per cast would.
        ts = {},   -- seconds from the start of this segment
        sp = {},   -- spell ID at the same index

        -- A Mythic+ run is half an hour long and its individual pulls are
        -- already covered by the combat segments inside it, so it collects
        -- totals only.
        detail = (kind ~= "challenge"),
    }
end

--- Appends one cast to a segment's timeline.
local function AppendEvent(seg, now, spellID, limit)
    if not seg or not seg.detail then return end
    local n = #seg.ts
    if n >= limit then return end
    seg.ts[n + 1] = now - seg.startTime
    seg.sp[n + 1] = spellID
end

--- Elapsed seconds of a segment, running or finished.
function APM:SegmentDuration(seg, now)
    if not seg then return 0 end
    return (seg.endTime or now or GetTime()) - seg.startTime
end

-- ── Cast capture ─────────────────────────────────────────────────────────────

function APM:IsIgnored(spellID)
    if self.BUILTIN_IGNORED[spellID] then return true end
    return self.db and self.db.ignoreList and self.db.ignoreList[spellID] or false
end

--- The hot path. Called once per completed cast.
---@param spellID number
---@param castGUID string|nil  used to drop duplicate events for one cast
---@param now number|nil       injected by the tests, GetTime() otherwise
function APM:OnCastSucceeded(spellID, castGUID, now)
    local tr = self.tr
    now = now or GetTime()

    if self:IsIgnored(spellID) then
        tr.droppedIgnored = tr.droppedIgnored + 1
        return false
    end

    -- Some spells deliver the event twice for one cast. The same cast GUID and
    -- spell ID arriving inside a few frames is that, not a second keypress.
    if castGUID and castGUID == tr.lastCastGUID and spellID == tr.lastSpellID
        and (now - tr.lastCastTime) < 0.05 then
        tr.droppedRepeat = tr.droppedRepeat + 1
        return false
    end

    tr.lastCastGUID = castGUID
    tr.lastSpellID  = spellID
    tr.lastCastTime = now

    self:PushTimestamp(now)
    tr.sessionActions = tr.sessionActions + 1

    if self.db and self.db.trackSpellUsage then
        tr.spellCounts[spellID] = (tr.spellCounts[spellID] or 0) + 1
    end

    local segs  = self.segments
    local limit = self.MAX_TIMELINE_EVENTS
    local keepTimeline = not self.db or self.db.recordTimeline

    if segs.combat then
        segs.combat.actions = segs.combat.actions + 1
        if keepTimeline then AppendEvent(segs.combat, now, spellID, limit) end
    end
    if segs.encounter then
        segs.encounter.actions = segs.encounter.actions + 1
        if keepTimeline then AppendEvent(segs.encounter, now, spellID, limit) end
    end
    if segs.challenge then
        segs.challenge.actions = segs.challenge.actions + 1
    end

    return true
end

-- ── Combat segmentation ──────────────────────────────────────────────────────

function APM:OnCombatStart(now)
    now = now or GetTime()
    local seg = self.segments.combat

    -- Still inside the merge gap of the previous drop: same fight, carry on.
    if seg and seg.pendingEnd then
        seg.pendingEnd     = nil
        seg.pendingActions = nil
        return seg
    end

    seg = self:NewSegment("combat", "Combat", now)
    self.segments.combat = seg
    return seg
end

function APM:OnCombatEnd(now)
    now = now or GetTime()
    local seg = self.segments.combat
    if not seg or seg.pendingEnd then return end

    -- Do not close yet. Note where the fight would end and how many actions
    -- it had at that point, so casts during the gap cannot inflate it if the
    -- segment turns out to be finished after all.
    seg.pendingEnd     = now
    seg.pendingActions = seg.actions
    seg.pendingEvents  = #seg.ts

    C_Timer.After(self.COMBAT_MERGE_GAP, function()
        APM:FinalizeCombatIfIdle()
    end)
end

--- Closes a pending combat segment. Called by the merge-gap timer, and
--- directly by the tests.
function APM:FinalizeCombatIfIdle()
    local seg = self.segments.combat
    if not seg or not seg.pendingEnd then return nil end

    seg.endTime = seg.pendingEnd
    seg.actions = seg.pendingActions or seg.actions

    -- Casts that happened during the merge gap are past the end of the fight,
    -- so they leave the timeline with the same cut that took them off the
    -- action count.
    local keep = seg.pendingEvents
    if keep then
        for i = #seg.ts, keep + 1, -1 do
            seg.ts[i], seg.sp[i] = nil, nil
        end
    end

    seg.pendingEnd, seg.pendingActions, seg.pendingEvents = nil, nil, nil

    self.segments.combat = nil
    self:FileSegment(seg)
    return seg
end

-- ── Encounter and Mythic+ segmentation ───────────────────────────────────────

function APM:OnEncounterStart(encounterID, name, difficultyID, groupSize, now)
    local seg = self:NewSegment("encounter", name or "Encounter", now or GetTime())
    seg.encounterID  = encounterID
    seg.difficultyID = difficultyID
    seg.groupSize    = groupSize
    self.segments.encounter = seg
    return seg
end

function APM:OnEncounterEnd(encounterID, name, difficultyID, groupSize, success, now)
    local seg = self.segments.encounter
    if not seg then return nil end

    seg.endTime = now or GetTime()
    -- A ninety-second wipe and a ninety-second kill are not comparable, so the
    -- outcome is part of the record.
    seg.success = (success == 1 or success == true)
    if name then seg.name = name end

    self.segments.encounter = nil
    self:FileSegment(seg)
    return seg
end

function APM:OnChallengeStart(now)
    local name = "Mythic+"
    local zone = GetInstanceInfo and GetInstanceInfo()
    if zone then name = zone end
    local seg = self:NewSegment("challenge", name, now or GetTime())
    self.segments.challenge = seg
    return seg
end

function APM:OnChallengeEnd(now)
    local seg = self.segments.challenge
    if not seg then return nil end
    seg.endTime = now or GetTime()
    seg.success = true
    self.segments.challenge = nil
    self:FileSegment(seg)
    return seg
end

-- ── History writes ───────────────────────────────────────────────────────────

--- Files a finished segment and then lets go of its timeline. The stored
--- record has its own copy, so keeping the segment's arrays alive until the
--- next fight would sit on a few thousand numbers for nothing.
function APM:FileSegment(seg)
    -- Set before filing: the refresh that RecordFight triggers can read it.
    self.lastFight = seg
    local rec = self:RecordFight(seg)
    seg.ts, seg.sp = nil, nil
    return rec
end

--- Files a finished segment into the per-character history. Segments that are
--- too short or produced nothing are dropped: they are noise, and they would
--- push real fights out of the capped list.
function APM:RecordFight(seg)
    if not seg or not self.db then return nil end

    local dur = self:SegmentDuration(seg, seg.endTime)
    if dur < (self.db.minFightDuration or 10) then return nil end
    if (seg.actions or 0) <= 0 then return nil end

    local chr = self:GetCharDB()
    if not chr then return nil end

    local rec = {
        t       = time(),               -- wall clock, for display only
        kind    = seg.kind,
        name    = seg.name,
        dur     = dur,
        actions = seg.actions,
        apm     = seg.actions / dur * 60,
        success = seg.success,
        diff    = seg.difficultyID,
        size    = seg.groupSize,
    }

    -- The timeline is stored rounded to a tenth of a second. Nothing is drawn
    -- at a finer resolution than that, and the full floats would triple the
    -- size of the saved file for digits nobody sees.
    local events = seg.ts and #seg.ts or 0
    if self.db.recordTimeline and events > 0 then
        if events > (self.db.maxStoredTimelineEvents or 2000) then
            -- Storing the first two thousand and dropping the rest would draw
            -- a chart that lies about the shape of the fight, so it keeps
            -- none and says so.
            rec.tlSkipped = true
        else
            local ts, sp = {}, {}
            for i = 1, events do
                ts[i] = math.floor(seg.ts[i] * 10 + 0.5) / 10
                sp[i] = seg.sp[i]
            end
            rec.ts, rec.sp = ts, sp
        end
    end

    local fights = chr.fights
    fights[#fights + 1] = rec

    local cap = self.db.maxFights or 500
    while #fights > cap do
        table.remove(fights, 1)
    end

    self:PruneTimelines(fights)

    if self.OnFightRecorded then self:OnFightRecorded(rec) end
    return rec
end

--- Drops the timelines of all but the newest few fights. The summary rows
--- stay: those are five numbers each and worth keeping five hundred of.
function APM:PruneTimelines(fights)
    local keep = (self.db and self.db.maxTimelines) or 20
    local seen = 0
    for i = #fights, 1, -1 do
        local f = fights[i]
        if f.ts then
            seen = seen + 1
            if seen > keep then
                f.ts, f.sp = nil, nil
            end
        end
    end
end

-- ── Reset and demo ───────────────────────────────────────────────────────────

--- Clears the live window, the session totals and any open segments.
function APM:ResetTracking()
    local tr = self.tr
    self:ResetRing()
    tr.sessionActions = 0
    tr.sessionStart   = GetTime()
    tr.spellCounts    = {}
    tr.droppedRepeat  = 0
    tr.droppedIgnored = 0
    tr.lastCastGUID   = nil
    tr.lastSpellID    = nil
    tr.lastCastTime   = 0
    self.segments.combat    = nil
    self.segments.encounter = nil
    self.segments.challenge = nil
end

--- Fills the live window with synthetic casts so the display can be checked
--- on demand instead of waiting for a fight.
function APM:ForceDemo()
    local now    = GetTime()
    local window = self.db.rollingWindow
    local target = 90                      -- APM the demo should show
    local n      = math.floor(target / 60 * window)

    for i = n, 1, -1 do
        self:PushTimestamp(now - (i - 1) * (window / math.max(n, 1)))
        self.tr.sessionActions = self.tr.sessionActions + 1
    end
    if self.RefreshHUD then self:RefreshHUD(true) end
    self:Print("fed %d synthetic casts into the live window, expect about %d APM.",
        n, target)
end

-- ── Events ───────────────────────────────────────────────────────────────────

function APM:InitTracker()
    self.tr.sessionStart = GetTime()

    local f = CreateFrame("Frame")
    self.trackerFrame = f

    -- The unit-filtered registration is handled engine side. Registering the
    -- plain event instead would deliver every group member's casts to Lua and
    -- then throw them away here.
    f:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")

    f:RegisterEvent("PLAYER_REGEN_DISABLED")   -- entering combat
    f:RegisterEvent("PLAYER_REGEN_ENABLED")    -- leaving combat
    f:RegisterEvent("ENCOUNTER_START")
    f:RegisterEvent("ENCOUNTER_END")
    f:RegisterEvent("CHALLENGE_MODE_START")
    f:RegisterEvent("CHALLENGE_MODE_COMPLETED")

    f:SetScript("OnEvent", function(_, event, ...)
        if event == "UNIT_SPELLCAST_SUCCEEDED" then
            local _, castGUID, spellID = ...
            APM:OnCastSucceeded(spellID, castGUID)

        elseif event == "PLAYER_REGEN_DISABLED" then
            APM:OnCombatStart()
            if APM.UpdateHUDVisibility then APM:UpdateHUDVisibility() end

        elseif event == "PLAYER_REGEN_ENABLED" then
            APM:OnCombatEnd()
            if APM.UpdateHUDVisibility then APM:UpdateHUDVisibility() end

        elseif event == "ENCOUNTER_START" then
            local encounterID, name, difficultyID, groupSize = ...
            APM:OnEncounterStart(encounterID, name, difficultyID, groupSize)

        elseif event == "ENCOUNTER_END" then
            local encounterID, name, difficultyID, groupSize, success = ...
            APM:OnEncounterEnd(encounterID, name, difficultyID, groupSize, success)

        elseif event == "CHALLENGE_MODE_START" then
            APM:OnChallengeStart()

        elseif event == "CHALLENGE_MODE_COMPLETED" then
            APM:OnChallengeEnd()
        end
    end)
end
