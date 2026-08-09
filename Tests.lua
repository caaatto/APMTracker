-- APM Tracker: Tests.lua
-- In-game test suite. Run with:  /apm test
-- Results are printed to the chat frame.
--
-- Everything that touches saved data runs against a throwaway database and a
-- throwaway tracker state, so a test run cannot damage real history. Time is
-- injected rather than read, which is why the tracker functions all take an
-- optional `now`.

local ADDON_NAME, APM = ...

-- ── Minimal test runner ──────────────────────────────────────────────────────

local Suite = {}
Suite.__index = Suite

function Suite.new(name)
    return setmetatable({ name = name, passed = 0, failed = 0, results = {} }, Suite)
end

function Suite:assert(label, condition, got, expected)
    if condition then
        self.passed = self.passed + 1
        table.insert(self.results, { ok = true, label = label })
    else
        self.failed = self.failed + 1
        local detail = ""
        if got ~= nil or expected ~= nil then
            detail = string.format(" (got %s, expected %s)",
                tostring(got), tostring(expected))
        end
        table.insert(self.results, { ok = false, label = label, detail = detail })
    end
end

function Suite:eq(label, got, expected)
    self:assert(label, got == expected, got, expected)
end

function Suite:neq(label, got, notExpected)
    self:assert(label, got ~= notExpected, got, "not " .. tostring(notExpected))
end

function Suite:approx(label, got, expected, tolerance)
    tolerance = tolerance or 0.01
    local ok = type(got) == "number" and math.abs(got - expected) <= tolerance
    self:assert(label, ok, got, expected)
end

function Suite:print()
    print("|cff33ccffAPM Tracker Tests|r - " .. self.name)
    for _, r in ipairs(self.results) do
        if r.ok then
            print(string.format("  |cff00ff00[PASS]|r %s", r.label))
        else
            print(string.format("  |cffff0000[FAIL]|r %s%s", r.label, r.detail or ""))
        end
    end
    local color = self.failed == 0 and "|cff00ff00" or "|cffff4444"
    print(string.format("%s  %d/%d passed|r", color, self.passed,
        self.passed + self.failed))
end

-- ── Sandbox ──────────────────────────────────────────────────────────────────

--- Swaps the live database and tracker state for throwaway ones, runs the
--- body, then restores. Restores even when the body errors, otherwise one
--- broken test would leave the addon pointing at a fake database.
local function Sandboxed(fn)
    local saved = {
        db        = APM.db,
        tr        = APM.tr,
        segments  = APM.segments,
        charKey   = APM.charKeyOverride,
        lastFight = APM.lastFight,
    }

    APM.db = APM.ApplyDefaults({}, APM.DB_DEFAULTS)
    APM.tr = {
        ring = {}, head = 0, count = 0,
        sessionActions = 0, sessionStart = 0,
        spellCounts = {},
        lastCastGUID = nil, lastSpellID = nil, lastCastTime = 0,
        droppedRepeat = 0, droppedIgnored = 0,
    }
    APM.segments       = { combat = nil, encounter = nil, challenge = nil }
    APM.charKeyOverride = "TestChar-TestRealm"
    APM.lastFight       = nil

    local ok, err = pcall(fn)

    APM.db              = saved.db
    APM.tr              = saved.tr
    APM.segments        = saved.segments
    APM.charKeyOverride = saved.charKey
    APM.lastFight       = saved.lastFight

    if not ok then error(err, 0) end
end

-- ── Ring buffer ──────────────────────────────────────────────────────────────

local function runRingTests()
    local s = Suite.new("Ring buffer")

    Sandboxed(function()
        s:eq("empty ring counts nothing", APM:CountSince(0), 0)

        for i = 1, 10 do
            APM:PushTimestamp(100 + i)
        end
        s:eq("ten pushes are stored", APM.tr.count, 10)
        s:eq("all ten are inside a wide window", APM:CountSince(0), 10)
        s:eq("cutoff at 105 keeps six", APM:CountSince(105), 6)
        s:eq("cutoff past the newest keeps none", APM:CountSince(200), 0)

        -- The walk stops at the first entry that is too old, so entries must
        -- go in ascending order for the count to be right.
        s:eq("cutoff exactly on an entry includes it", APM:CountSince(110), 1)

        APM:ResetRing()
        s:eq("reset empties the ring", APM.tr.count, 0)
        s:eq("reset clears the count", APM:CountSince(0), 0)
    end)

    Sandboxed(function()
        -- Overfill it: the oldest entries must fall out without disturbing
        -- the count of recent ones.
        local size = APM.RING_SIZE
        for i = 1, size + 50 do
            APM:PushTimestamp(i)
        end
        s:eq("ring never grows past its size", APM.tr.count, size)
        s:eq("head wrapped around", APM.tr.head, 50)
        s:eq("the newest 10 are still countable",
            APM:CountSince(size + 41), 10)
    end)

    s:print()
    return s.failed
end

-- ── Cast capture ─────────────────────────────────────────────────────────────

local function runCaptureTests()
    local s = Suite.new("Cast capture")

    Sandboxed(function()
        s:eq("a cast is counted", APM:OnCastSucceeded(100, "cast-1", 10), true)
        s:eq("session total went up", APM.tr.sessionActions, 1)

        -- The same cast GUID arriving again within a few frames is one cast
        -- delivered twice, not a second keypress.
        s:eq("a duplicate event is dropped",
            APM:OnCastSucceeded(100, "cast-1", 10.02), false)
        s:eq("the duplicate was counted as dropped", APM.tr.droppedRepeat, 1)
        s:eq("session total did not move", APM.tr.sessionActions, 1)

        -- The same spell pressed again later is a real second action.
        s:eq("the same spell later counts",
            APM:OnCastSucceeded(100, "cast-2", 11), true)
        s:eq("session total went up again", APM.tr.sessionActions, 2)

        APM.db.ignoreList[999] = true
        s:eq("an ignored spell is dropped",
            APM:OnCastSucceeded(999, "cast-3", 12), false)
        s:eq("the ignore was counted", APM.tr.droppedIgnored, 1)
        s:eq("ignored casts stay out of the total", APM.tr.sessionActions, 2)

        s:eq("spell tally recorded the counted spell", APM.tr.spellCounts[100], 2)
        s:eq("spell tally ignored the denied spell", APM.tr.spellCounts[999], nil)
    end)

    s:print()
    return s.failed
end

-- ── Rolling figure ───────────────────────────────────────────────────────────

local function runRollingTests()
    local s = Suite.new("Rolling APM")

    Sandboxed(function()
        APM.db.rollingWindow = 10

        s:eq("nothing recorded reads as zero", APM:RollingAPM(100), 0)

        -- Twenty actions inside a ten second window is 120 per minute.
        for i = 1, 20 do
            APM:PushTimestamp(90 + i * 0.5)
        end
        s:approx("20 actions in 10s reads as 120", APM:RollingAPM(100), 120)

        -- Ten seconds later the window is empty again, without anyone
        -- clearing anything.
        s:eq("the figure decays on its own", APM:RollingAPM(111), 0)

        -- A wider window over the same casts reads lower.
        APM.db.rollingWindow = 20
        s:approx("20 actions in a 20s window reads as 60",
            APM:RollingAPM(100), 60)
    end)

    s:print()
    return s.failed
end

-- ── Segmentation ─────────────────────────────────────────────────────────────

local function runSegmentTests()
    local s = Suite.new("Segmentation")

    -- Trash pulls that drop combat for a second or two are one fight, not
    -- twenty. Without the merge the history fills with noise.
    Sandboxed(function()
        APM:OnCombatStart(0)
        for i = 1, 30 do APM:OnCastSucceeded(1, "c" .. i, i * 0.5) end

        APM:OnCombatEnd(15)
        s:neq("combat is not closed straight away", APM.segments.combat, nil)
        s:eq("it is marked as ending", APM.segments.combat.pendingEnd, 15)

        APM:OnCombatStart(17)
        s:eq("re-entering combat clears the pending end",
            APM.segments.combat.pendingEnd, nil)
        s:eq("and keeps the same start time", APM.segments.combat.startTime, 0)

        APM:OnCombatEnd(40)
        local seg = APM:FinalizeCombatIfIdle()
        s:neq("the merged fight is closed", seg, nil)
        s:eq("its length spans both halves", seg.endTime - seg.startTime, 40)
        s:eq("nothing is left open", APM.segments.combat, nil)
    end)

    -- Casts during the gap must not inflate a fight that turns out to be over.
    Sandboxed(function()
        APM:OnCombatStart(0)
        for i = 1, 10 do APM:OnCastSucceeded(1, "c" .. i, i) end
        APM:OnCombatEnd(20)

        APM:OnCastSucceeded(1, "after", 21)
        s:eq("the open segment still saw the later cast",
            APM.segments.combat.actions, 11)

        local seg = APM:FinalizeCombatIfIdle()
        s:eq("but the closed fight does not count it", seg.actions, 10)
        s:eq("and ends where combat actually dropped", seg.endTime, 20)
    end)

    -- Encounters are a separate window that lives inside combat.
    Sandboxed(function()
        APM:OnCombatStart(0)
        APM:OnEncounterStart(2001, "Test Boss", 16, 20, 5)
        for i = 1, 60 do APM:OnCastSucceeded(1, "e" .. i, 5 + i) end

        s:eq("the encounter counted the casts", APM.segments.encounter.actions, 60)
        s:eq("so did the combat segment around it",
            APM.segments.combat.actions, 60)

        local seg = APM:OnEncounterEnd(2001, "Test Boss", 16, 20, 1, 65)
        s:eq("the encounter closed", APM.segments.encounter, nil)
        s:eq("a kill is stored as a kill", seg.success, true)
        s:eq("the difficulty came through", seg.diff or seg.difficultyID, 16)
        s:approx("its APM is actions over its own length",
            APM:SegmentAPM(seg, 65), 60 / 60 * 60)
        s:neq("the combat segment is still running", APM.segments.combat, nil)
    end)

    Sandboxed(function()
        APM:OnEncounterStart(2002, "Wipe Boss", 16, 20, 0)
        APM:OnCastSucceeded(1, "w1", 10)
        local seg = APM:OnEncounterEnd(2002, "Wipe Boss", 16, 20, 0, 90)
        s:eq("a wipe is stored as a wipe", seg.success, false)
    end)

    s:print()
    return s.failed
end

-- ── History ──────────────────────────────────────────────────────────────────

local function runHistoryTests()
    local s = Suite.new("History")

    local function fakeSegment(kind, name, startTime, endTime, actions)
        local seg = APM:NewSegment(kind, name, startTime)
        seg.endTime = endTime
        seg.actions = actions
        return seg
    end

    Sandboxed(function()
        APM.db.minFightDuration = 10

        local short = APM:RecordFight(fakeSegment("combat", "Trash", 0, 4, 20))
        s:eq("a fight below the minimum is not stored", short, nil)

        local empty = APM:RecordFight(fakeSegment("combat", "Idle", 0, 60, 0))
        s:eq("a fight with no actions is not stored", empty, nil)

        local rec = APM:RecordFight(fakeSegment("combat", "Pull", 0, 60, 90))
        s:neq("a real fight is stored", rec, nil)
        s:approx("its APM is actions over minutes", rec.apm, 90)

        local chr = APM:GetCharDB()
        s:eq("it landed in the character's list", #chr.fights, 1)
    end)

    Sandboxed(function()
        APM.db.minFightDuration = 1
        APM.db.maxFights = 3

        for i = 1, 5 do
            APM:RecordFight(fakeSegment("combat", "Fight " .. i, 0, 60, i * 10))
        end

        local chr = APM:GetCharDB()
        s:eq("the list is capped", #chr.fights, 3)
        s:eq("the oldest entries were dropped first", chr.fights[1].name, "Fight 3")
        s:eq("the newest is still there", chr.fights[3].name, "Fight 5")

        -- GetFights hands back a fresh, newest-first copy. Writing derived
        -- data onto the saved table would serialise it into SavedVariables.
        local fights = APM:GetFights()
        s:eq("GetFights returns newest first", fights[1].name, "Fight 5")
        s:neq("GetFights does not hand out the saved table", fights, chr.fights)
    end)

    Sandboxed(function()
        -- Weighted by time, not the mean of the per-fight figures: a six
        -- second pull must not weigh as much as a one minute boss.
        local summary = APM:SummarizeFights({
            { dur = 60, actions = 60, apm = 60 },
            { dur = 6,  actions = 30, apm = 300 },
        })
        s:eq("both fights counted", summary.count, 2)
        s:eq("the best is the best", summary.best, 300)
        s:approx("the average is weighted by time", summary.avg, 90 / 66 * 60)

        local none = APM:SummarizeFights({})
        s:eq("an empty list averages to zero", none.avg, 0)
        s:eq("and counts nothing", none.count, 0)
    end)

    s:print()
    return s.failed
end

-- ── Timelines ────────────────────────────────────────────────────────────────

local function runTimelineTests()
    local s = Suite.new("Timelines")

    Sandboxed(function()
        APM:OnCombatStart(0)
        APM:OnCastSucceeded(100, "a", 1)
        APM:OnCastSucceeded(200, "b", 2)
        APM:OnCastSucceeded(100, "c", 3)

        local seg = APM.segments.combat
        s:eq("three casts are on the timeline", #seg.ts, 3)
        s:eq("offsets are measured from the fight start", seg.ts[2], 2)
        s:eq("the spell is kept alongside the time", seg.sp[2], 200)

        -- A cast during the merge gap belongs to neither this fight nor the
        -- next one, and has to leave the timeline with the same cut that
        -- takes it off the action count.
        APM.db.minFightDuration = 5
        APM:OnCombatEnd(10)
        APM:OnCastSucceeded(300, "d", 11)
        s:eq("the open segment still collected it", #seg.ts, 4)

        APM:FinalizeCombatIfIdle()
        local rec = APM:GetFights()[1]
        s:eq("the stored fight cut it off again", #rec.ts, 3)
        s:eq("and the spell array was cut with it", #rec.sp, 3)

        -- The record has its own copy, so the segment must not sit on a
        -- second one until the next fight starts.
        s:eq("the filed segment let go of its timeline", seg.ts, nil)
        s:eq("and of its spells", seg.sp, nil)
    end)

    Sandboxed(function()
        -- Half an hour of Mythic+ is not a readable timeline and the pulls
        -- inside it are already covered by the combat segments.
        APM:OnChallengeStart(0)
        APM:OnCastSucceeded(100, "a", 1)
        s:eq("a Mythic+ run collects totals only",
            #APM.segments.challenge.ts, 0)
        s:eq("but still counts the action",
            APM.segments.challenge.actions, 1)
    end)

    Sandboxed(function()
        APM.db.minFightDuration = 5

        APM:OnCombatStart(0)
        APM:OnCastSucceeded(100, "a", 1.2345)
        APM:OnCastSucceeded(100, "b", 9.99)
        APM:OnCombatEnd(20)
        APM:FinalizeCombatIfIdle()

        local rec = APM:GetFights()[1]
        s:neq("the fight was stored", rec, nil)
        s:eq("the timeline came with it", #rec.ts, 2)
        s:eq("times are rounded to a tenth", rec.ts[1], 1.2)
        s:eq("rounding goes to the nearest tenth", rec.ts[2], 10.0)

    end)

    Sandboxed(function()
        -- The stored copy must not be the segment's own arrays, or a later
        -- write to a live segment would reach into saved data.
        APM.db.minFightDuration = 1

        local seg = APM:NewSegment("combat", "Copy check", 0)
        seg.endTime = 60
        seg.actions = 3
        seg.ts = { 1, 2, 3 }
        seg.sp = { 100, 100, 100 }

        local rec = APM:RecordFight(seg)
        s:eq("the stored timeline is a separate array", rec.ts ~= seg.ts, true)
        s:eq("and so is the spell array", rec.sp ~= seg.sp, true)

        seg.ts[1] = 99
        s:eq("writing to the segment does not reach the record", rec.ts[1], 1)
    end)

    Sandboxed(function()
        APM.db.minFightDuration = 1
        APM.db.maxTimelines = 2

        for i = 1, 4 do
            local seg = APM:NewSegment("combat", "Fight " .. i, 0)
            seg.endTime = 60
            seg.actions = 10
            seg.ts = { 1, 2, 3 }
            seg.sp = { 100, 100, 100 }
            APM:RecordFight(seg)
        end

        local chr = APM:GetCharDB()
        s:eq("all four fights are stored", #chr.fights, 4)
        s:eq("the oldest lost its timeline", chr.fights[1].ts, nil)
        s:eq("the second oldest too", chr.fights[2].ts, nil)
        s:neq("the newest two kept theirs", chr.fights[3].ts, nil)
        s:neq("including the newest", chr.fights[4].ts, nil)
        s:eq("the summary of a pruned fight survives", chr.fights[1].actions, 10)
    end)

    Sandboxed(function()
        APM:OnCombatStart(0)
        APM:OnCastSucceeded(100, "a", 1)
        local live = APM:LiveFightRecord(30)
        s:neq("a running fight can be viewed", live, nil)
        s:eq("it is marked as running", live.live, true)
        s:eq("its length is measured to now", live.dur, 30)
        s:eq("it exposes the running timeline", #live.ts, 1)
    end)

    s:print()
    return s.failed
end

-- ── Storage bounds ───────────────────────────────────────────────────────────

--- Everything here answers one question: can the addon be made to grow
--- without limit? Each test drives it far past any realistic session and
--- checks that the totals stop rising.
local function runStorageTests()
    local s = Suite.new("Storage bounds")

    Sandboxed(function()
        -- A fight that never ends must not grow its arrays without bound.
        APM:OnCombatStart(0)
        for i = 1, APM.MAX_TIMELINE_EVENTS + 500 do
            APM:OnCastSucceeded(100 + (i % 20), "x" .. i, i * 0.1)
        end

        s:eq("the timeline stops at its ceiling",
            #APM.segments.combat.ts, APM.MAX_TIMELINE_EVENTS)
        s:eq("the spell array stops with it",
            #APM.segments.combat.sp, APM.MAX_TIMELINE_EVENTS)
        s:eq("the actions keep counting past it",
            APM.segments.combat.actions, APM.MAX_TIMELINE_EVENTS + 500)
        s:eq("the ring buffer is still capped", APM.tr.count, APM.RING_SIZE)
        s:eq("the spell tally is bounded by distinct spells",
            (function() local n = 0 for _ in pairs(APM.tr.spellCounts) do n = n + 1 end return n end)(),
            20)
    end)

    Sandboxed(function()
        -- A fight too big to draw keeps its summary and drops the detail,
        -- rather than storing a chart that would lie about its shape.
        APM.db.minFightDuration = 1
        APM.db.maxStoredTimelineEvents = 50

        local seg = APM:NewSegment("combat", "Marathon", 0)
        seg.endTime = 600
        seg.actions = 100
        for i = 1, 100 do seg.ts[i] = i seg.sp[i] = 100 end

        local rec = APM:RecordFight(seg)
        s:neq("the fight is still stored", rec, nil)
        s:eq("but without a timeline", rec.ts, nil)
        s:eq("and says why", rec.tlSkipped, true)
        s:eq("the summary survives in full", rec.actions, 100)

        local small = APM:NewSegment("combat", "Normal", 0)
        small.endTime = 60
        small.actions = 10
        for i = 1, 10 do small.ts[i] = i small.sp[i] = 100 end
        local kept = APM:RecordFight(small)
        s:eq("a fight under the ceiling keeps its timeline", #kept.ts, 10)
        s:eq("and is not flagged", kept.tlSkipped, nil)
    end)

    Sandboxed(function()
        -- Two thousand fights through the real path: the stored totals have
        -- to level off, not creep.
        APM.db.minFightDuration = 1
        APM.db.maxFights = 50
        APM.db.maxTimelines = 5

        local clock = 0
        local function fight()
            APM:OnCombatStart(clock)
            for i = 1, 30 do
                clock = clock + 1
                APM:OnCastSucceeded(100 + (i % 5), "c" .. i, clock)
            end
            clock = clock + 1
            APM:OnCombatEnd(clock)
            APM:FinalizeCombatIfIdle()
            clock = clock + 10
        end

        for _ = 1, 60 do fight() end
        local chr  = APM:GetCharDB()
        local size = APM:EstimateSize(APM.db)

        for _ = 1, 2000 do fight() end
        local grownSize = APM:EstimateSize(APM.db)

        s:eq("the fight list stays at its cap", #chr.fights, 50)

        local timelines = 0
        for _, f in ipairs(chr.fights) do
            if f.ts then timelines = timelines + 1 end
        end
        s:eq("only the newest few keep a timeline", timelines, 5)
        s:eq("and they are the newest ones",
            chr.fights[#chr.fights].ts ~= nil, true)
        s:eq("not the oldest", chr.fights[1].ts, nil)

        -- Two thousand more fights may not add a single byte.
        s:eq("the stored size stopped growing", grownSize, size)
    end)

    Sandboxed(function()
        -- Lowering a cap has to take effect on the next login, not only after
        -- the next fight ends.
        APM.db.minFightDuration = 1
        for i = 1, 40 do
            local seg = APM:NewSegment("combat", "Fight " .. i, 0)
            seg.endTime = 60
            seg.actions = 5
            seg.ts = { 1, 2, 3 }
            seg.sp = { 100, 100, 100 }
            APM:RecordFight(seg)
        end

        local chr = APM:GetCharDB()
        s:eq("forty fights are stored", #chr.fights, 40)

        APM.db.maxFights    = 10
        APM.db.maxTimelines = 2
        local _, timelines, fights = APM:RunStorageHousekeeping()

        s:eq("housekeeping enforced the new fight cap", #chr.fights, 10)
        s:eq("and reported what it dropped", fights, 30)

        local kept = 0
        for _, f in ipairs(chr.fights) do
            if f.ts then kept = kept + 1 end
        end
        s:eq("timelines were cut to the new cap", kept, 2)
        s:assert("and that was reported too", timelines > 0, timelines)
    end)

    Sandboxed(function()
        -- A login that never fought leaves an empty entry behind. Thirty alts
        -- of those are pure waste.
        APM.db.chars = {
            ["Ghost-Realm"]  = { fights = {} },
            ["Broken-Realm"] = {},
            ["Real-Realm"]   = { fights = { { t = 1, kind = "combat", dur = 60,
                                              actions = 10, apm = 10 } } },
        }

        local chars = APM:RunStorageHousekeeping()
        s:eq("two empty entries were dropped", chars, 2)
        s:eq("the one with data stayed", APM.db.chars["Real-Realm"] ~= nil, true)
        s:eq("the empty one is gone", APM.db.chars["Ghost-Realm"], nil)
        s:eq("and so is the malformed one", APM.db.chars["Broken-Realm"], nil)
    end)

    Sandboxed(function()
        -- Purging is the answer to alts piling up, since one character's
        -- history is not something to delete behind the user's back.
        APM.charKeyOverride = "Main-Realm"
        APM.db.chars = {
            ["Main-Realm"] = { fights = { { t = 1, actions = 1 } } },
            ["Alt1-Realm"] = { fights = { { t = 1, actions = 1 } } },
            ["Alt2-Realm"] = { fights = { { t = 1, actions = 1 } } },
        }

        local removed, bytes = APM:PurgeCharacters("others")
        s:eq("both alts were removed", removed, 2)
        s:assert("and that freed something", bytes > 0, bytes)
        s:eq("the current character was left alone",
            APM.db.chars["Main-Realm"] ~= nil, true)

        removed = APM:PurgeCharacters("me")
        s:eq("purging this character removes it too", removed, 1)
        s:eq("leaving nothing", next(APM.db.chars), nil)
    end)

    Sandboxed(function()
        s:assert("an empty database still measures something",
            APM:EstimateSize(APM.db) > 0)
        s:eq("a number costs its digits", APM:EstimateSize(12345), 6)
        s:eq("a nil costs nothing", APM:EstimateSize(nil), 0)

        -- A cycle must not send the estimator into a loop.
        local a = {}
        a.self = a
        s:assert("a cycle terminates", APM:EstimateSize(a) > 0)
    end)

    s:print()
    return s.failed
end

-- ── Curve and spell breakdown ────────────────────────────────────────────────

local function runCurveTests()
    local s = Suite.new("Curve and breakdown")

    Sandboxed(function()
        -- One cast a second for a minute is sixty a minute, and the curve
        -- should say so everywhere except during the opening ramp.
        local ts = {}
        for i = 1, 60 do ts[i] = i end

        local curve, peak = APM:BuildAPMCurve(ts, 60, 61, 10)
        s:eq("one sample per requested point", #curve, 61)
        s:eq("nothing has happened at t=0", curve[1], 0)
        s:approx("the window is full after 10s", curve[11], 60)
        s:approx("and stays there to the end", curve[61], 60)
        s:approx("the peak is the highest point", peak, 60)

        -- Halfway through the ramp only half the window has casts in it.
        s:approx("at 5s the window is half full", curve[6], 30)

        -- A wider window over the same casts is smoother, not higher.
        local slow = APM:BuildAPMCurve(ts, 60, 61, 20)
        s:approx("a 20s window reads the same steady rate", slow[41], 60)
        s:approx("but ramps for twice as long", slow[11], 30)
    end)

    Sandboxed(function()
        -- Zooming plots a slice of the fight instead of the whole thing, at
        -- the same number of columns, which is what makes detail appear.
        local ts = {}
        for i = 1, 60 do ts[i] = i end

        local slice = APM:BuildAPMCurve(ts, 60, 21, 10, 30, 40)
        s:eq("a slice still fills the chart", #slice, 21)
        s:approx("and reads the same rate as the whole fight", slice[1], 60)
        s:approx("across the slice", slice[21], 60)

        -- A slice over a gap in the casting has to show the gap.
        local gapped = { 1, 2, 3, 4, 5, 50, 51, 52 }
        local quiet  = APM:BuildAPMCurve(gapped, 60, 11, 10, 20, 30)
        s:eq("a quiet stretch reads as quiet", quiet[6], 0)
    end)

    Sandboxed(function()
        -- The view has to clamp at both ends, and never zoom past a couple of
        -- seconds of fight.
        local start, length, zoom = APM:TimelineView(120, 1, 0)
        s:eq("zoom 1 shows the whole fight", length, 120)
        s:eq("starting at the beginning", start, 0)
        s:eq("at zoom 1", zoom, 1)

        start, length = APM:TimelineView(120, 4, 0)
        s:eq("zooming in shortens the view", length, 30)
        s:eq("and stays at the start", start, 0)

        start, length = APM:TimelineView(120, 4, 200)
        s:eq("panning past the end clamps", start, 90)
        s:eq("keeping the view full", length, 30)

        start = APM:TimelineView(120, 4, -50)
        s:eq("panning before the start clamps too", start, 0)

        local _, _, z = APM:TimelineView(120, 0.2, 0)
        s:eq("zooming out past the whole fight clamps", z, 1)

        local _, len, deep = APM:TimelineView(120, 1000, 0)
        s:eq("zooming in stops at two seconds", len, 2)
        s:eq("with the zoom clamped to match", deep, 60)

        -- A fight of no length must not divide by zero.
        local s2, l2, z2 = APM:TimelineView(0, 5, 3)
        s:eq("a zero length fight still produces a view", l2 > 0, true)
        s:eq("starting at zero", s2, 0)
        s:eq("at zoom 1", z2, 1)
    end)

    Sandboxed(function()
        local empty, peak = APM:BuildAPMCurve({}, 60, 20, 10)
        s:eq("an empty fight still produces a curve", #empty, 20)
        s:eq("which is flat at zero", empty[10], 0)
        s:eq("with no peak", peak, 0)

        local tiny = APM:BuildAPMCurve({ 1 }, 0, 1, 10)
        s:eq("a degenerate request still returns two points", #tiny, 2)
    end)

    Sandboxed(function()
        local rec = { ts = { 1, 2, 3, 4, 5 }, sp = { 100, 100, 200, 100, 300 } }

        local lanes = APM:SpellBreakdown(rec)
        s:eq("three distinct spells", #lanes, 3)
        s:eq("the most used one leads", lanes[1].spellID, 100)
        s:eq("with its count", lanes[1].count, 3)
        s:eq("and the times it was cast at", #lanes[1].times, 3)
        s:eq("first cast time is kept", lanes[1].times[1], 1)
        -- Equal counts are broken by spell ID, otherwise the lanes reshuffle
        -- on every refresh.
        s:eq("ties sort by spell ID", lanes[2].spellID, 200)
        s:eq("deterministically", lanes[3].spellID, 300)

        local folded = APM:SpellBreakdown(rec, 1)
        s:eq("folding leaves one lane plus the rest", #folded, 2)
        s:eq("the rest is marked as such", folded[2].isOther, true)
        s:eq("and carries the leftover count", folded[2].count, 2)
        s:eq("its times are in order", folded[2].times[1], 3)
        s:eq("all of them", folded[2].times[2], 5)
        s:eq("nothing was lost", folded[1].count + folded[2].count, 5)

        local none = APM:SpellBreakdown({ dur = 10 })
        s:eq("a fight without a timeline breaks down to nothing", #none, 0)
    end)

    s:print()
    return s.failed
end

-- ── Which figure the display leads with ──────────────────────────────────────

local function runDisplayModeTests()
    local s = Suite.new("Display mode")

    Sandboxed(function()
        APM.db.rollingWindow = 10

        -- Ten casts in the last ten seconds reads as 60 live, while the fight
        -- as a whole has been going at 100.
        for i = 1, 10 do APM:PushTimestamp(90 + i) end
        APM:OnCombatStart(40)
        APM.segments.combat.actions = 100

        APM.db.hudDisplayMode = "live"
        local primary, primaryLabel, secondary, secondaryLabel = APM:DisplayValues(100)
        s:approx("live mode leads with the rolling window", primary, 60)
        s:eq("labelled as live", primaryLabel, "live")
        s:approx("and keeps the average beside it", secondary, 100)
        s:eq("labelled with the segment", secondaryLabel, "fight")

        APM.db.hudDisplayMode = "average"
        primary, primaryLabel, secondary, secondaryLabel = APM:DisplayValues(100)
        s:approx("average mode leads with the fight average", primary, 100)
        s:eq("labelled with the segment", primaryLabel, "fight")
        s:approx("and moves the live figure beside it", secondary, 60)
        s:eq("labelled as live", secondaryLabel, "live")

        -- A boss is more specific than the combat it sits inside, so it wins.
        APM:OnEncounterStart(1, "Boss", 16, 20, 60)
        APM.segments.encounter.actions = 80
        local _, label = APM:DisplayValues(100)
        s:eq("a boss outranks the combat around it", label, "boss")
    end)

    Sandboxed(function()
        s:eq("an unknown mode is refused", APM:SetDisplayMode("sideways"), false)
        s:eq("and leaves the setting alone", APM.db.hudDisplayMode, "live")
        s:eq("a known one is taken", APM:SetDisplayMode("average"), true)
        s:eq("and applied", APM.db.hudDisplayMode, "average")
    end)

    s:print()
    return s.failed
end

-- ── Colour and formatting ────────────────────────────────────────────────────

local function runColorTests()
    local s = Suite.new("Colour and formatting")

    Sandboxed(function()
        APM.db.colorMode    = "threshold"
        APM.db.thresholdLow  = 30
        APM.db.thresholdHigh = 60
        APM.db.colorLow  = { r = 1, g = 0, b = 0 }
        APM.db.colorMid  = { r = 0, g = 1, b = 0 }
        APM.db.colorHigh = { r = 0, g = 0, b = 1 }

        local r = APM:ResolveColor(10)
        s:eq("below the low threshold is the low colour", r, 1)
        local _, g = APM:ResolveColor(45)
        s:eq("between the thresholds is the middle colour", g, 1)
        local _, _, b = APM:ResolveColor(90)
        s:eq("above the high threshold is the high colour", b, 1)
        local _, _, edge = APM:ResolveColor(60)
        s:eq("exactly on the high threshold is already high", edge, 1)

        APM.db.colorMode = "static"
        APM.db.color = { r = 0.5, g = 0.25, b = 0.125 }
        local sr, sg, sb = APM:ResolveColor(999)
        s:eq("a fixed colour ignores the value, red", sr, 0.5)
        s:eq("a fixed colour ignores the value, green", sg, 0.25)
        s:eq("a fixed colour ignores the value, blue", sb, 0.125)
    end)

    Sandboxed(function()
        local r, g, b = APM:ParseColor("255 128 0")
        s:eq("0-255 input, red", r, 1)
        s:approx("0-255 input, green", g, 128 / 255)
        s:eq("0-255 input, blue", b, 0)

        r, g, b = APM:ParseColor("ff8000")
        s:eq("hex input, red", r, 1)
        s:approx("hex input, green", g, 128 / 255)
        s:eq("hex input, blue", b, 0)

        r, g, b = APM:ParseColor("#00ff00")
        s:eq("hex with a hash, green", g, 1)

        r = APM:ParseColor("1 0.5 0")
        s:eq("0-1 input is left alone", r, 1)

        s:eq("nonsense is rejected", APM:ParseColor("banana"), nil)
        s:eq("a missing component is rejected", APM:ParseColor("255 128"), nil)
    end)

    Sandboxed(function()
        s:eq("zero formats as zero", APM:FormatAPM(0), "0")
        s:eq("nil formats as zero", APM:FormatAPM(nil), "0")
        s:eq("a small figure keeps a decimal", APM:FormatAPM(4.28), "4.3")
        s:eq("a large figure is rounded", APM:FormatAPM(87.4), "87")

        s:eq("under a minute is seconds", APM:FormatDuration(42), "42s")
        s:eq("over a minute is minutes and seconds", APM:FormatDuration(95), "1:35")
        s:eq("a round minute pads the seconds", APM:FormatDuration(120), "2:00")
    end)

    s:print()
    return s.failed
end

-- ── Entry point ──────────────────────────────────────────────────────────────

function APM:RunTests()
    print("|cff33ccffAPM Tracker|r -- running tests ---------------------")

    local failed = 0
    failed = failed + runRingTests()
    failed = failed + runCaptureTests()
    failed = failed + runRollingTests()
    failed = failed + runSegmentTests()
    failed = failed + runHistoryTests()
    failed = failed + runTimelineTests()
    failed = failed + runStorageTests()
    failed = failed + runCurveTests()
    failed = failed + runDisplayModeTests()
    failed = failed + runColorTests()

    print("----------------------------------------------------")
    if failed == 0 then
        print("|cff00ff00All tests passed.|r")
    else
        print(string.format("|cffff4444%d test(s) FAILED.|r", failed))
    end
    return failed
end
