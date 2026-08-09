-- APM Tracker: History.lua
-- The per-fight list, the timeline of a single fight, and the trend across
-- fights.
--
-- One window, one pane per view, one tab strip. Switching views is a single
-- Show/Hide of the pane. Everything a refresh creates is parented to its own
-- pane, never to the window, or it bleeds through onto the other tabs.

local ADDON_NAME, APM = ...

local ROW_COUNT   = 14
local ROW_HEIGHT  = 20
local GRAPH_MAX   = 30    -- fights shown in the trend
local WINDOW_W    = 620
local WINDOW_H    = 440
local LIVE_TICK   = 0.5   -- how often a running fight redraws

-- Timeline geometry. The chart and the spell lanes share one horizontal
-- range, which is the whole point: a spike in the curve lines up with the
-- ticks underneath it.
local T_HEADER_H = 20
local T_CHART_H  = 120
local T_GUTTER   = 150    -- left column, holds the lane labels
local T_LANE_H   = 16
local T_AXIS_H   = 18
local T_COL_W    = 3      -- horizontal resolution of both curve and ticks

local KIND_COLOR = {
    combat    = { 0.85, 0.85, 0.85 },
    encounter = { 1.00, 0.82, 0.00 },
    challenge = { 0.75, 0.55, 1.00 },
}

local LANE_COLORS = {
    { 0.40, 0.75, 1.00 }, { 1.00, 0.75, 0.30 }, { 0.55, 0.90, 0.55 },
    { 1.00, 0.55, 0.60 }, { 0.75, 0.65, 1.00 }, { 0.45, 0.90, 0.90 },
    { 0.95, 0.85, 0.45 }, { 0.85, 0.60, 0.85 },
}
local OTHER_COLOR = { 0.55, 0.55, 0.55 }

-- ── Small building blocks ────────────────────────────────────────────────────

local function Backdrop(frame, r, g, b, a)
    local tex = frame:CreateTexture(nil, "BACKGROUND")
    tex:SetAllPoints()
    tex:SetColorTexture(r, g, b, a)
    return tex
end

local function Border(frame, a)
    for _, side in ipairs({ "TOP", "BOTTOM", "LEFT", "RIGHT" }) do
        local tex = frame:CreateTexture(nil, "BORDER")
        tex:SetColorTexture(0.4, 0.4, 0.4, a or 0.8)
        if side == "TOP" or side == "BOTTOM" then
            tex:SetHeight(1)
            tex:SetPoint(side .. "LEFT")
            tex:SetPoint(side .. "RIGHT")
        else
            tex:SetWidth(1)
            tex:SetPoint("TOP" .. side)
            tex:SetPoint("BOTTOM" .. side)
        end
    end
end

local function Label(parent, size, justify)
    local fs = parent:CreateFontString(nil, "OVERLAY")
    fs:SetFont(GameFontNormal:GetFont(), size or 12, "")
    fs:SetJustifyH(justify or "LEFT")
    return fs
end

-- ── Deleting stored data ─────────────────────────────────────────────────────

-- A typed command is deliberate, a click is not, so the button asks first.
-- The whole message is built by the caller and passed as one argument, since
-- the dialog only carries two of them.
StaticPopupDialogs["APMTRACKER_PURGE"] = {
    text         = "%s",
    button1      = YES,
    button2      = NO,
    timeout      = 0,
    whileDead    = true,
    hideOnEscape = true,
    preferredIndex = 3,

    OnAccept = function()
        local _, bytes = APM:PurgeCharacters("me")
        APM:Print("cleared this character's history, about %s freed.",
            APM:FormatBytes(bytes))

        APM.selectedFight  = nil
        APM.selectedLive   = false
        APM.historyOffset  = 0
        APM.timelineZoom   = 1
        APM.timelineStart  = 0
        APM:RefreshHistory()
    end,
}

function APM:ConfirmPurge()
    local chr   = self:GetCharDB()
    local count = (chr and type(chr.fights) == "table") and #chr.fights or 0
    local key   = self:CharKey() or "this character"

    if count == 0 then
        self:Print("nothing stored for %s yet.", key)
        return
    end

    StaticPopup_Show("APMTRACKER_PURGE", string.format(
        "Delete the stored fight history for %s?\n\n"
        .. "%d fights, about %s. This cannot be undone.",
        key, count, self:FormatBytes(self:EstimateSize(chr))))
end

-- ── Window ───────────────────────────────────────────────────────────────────

local function BuildTab(window, index, text, view)
    local tab = CreateFrame("Button", nil, window)
    tab:SetSize(110, 24)
    tab:SetPoint("TOPLEFT", window, "TOPLEFT", 14 + (index - 1) * 114, -38)

    tab.bg = Backdrop(tab, 0.15, 0.15, 0.15, 0.9)
    Border(tab, 0.5)

    tab.text = Label(tab, 12, "CENTER")
    tab.text:SetPoint("CENTER")
    tab.text:SetText(text)

    tab.view = view
    tab:SetScript("OnClick", function() APM:SetHistoryView(view) end)
    return tab
end

function APM:BuildHistoryWindow()
    local w = CreateFrame("Frame", "APMTrackerHistory", UIParent)
    self.historyWindow = w

    w:SetSize(WINDOW_W, WINDOW_H)
    w:SetPoint("CENTER")
    w:SetFrameStrata("HIGH")
    w:SetClampedToScreen(true)
    w:SetMovable(true)
    w:EnableMouse(true)
    w:RegisterForDrag("LeftButton")
    w:SetScript("OnDragStart", w.StartMoving)
    w:SetScript("OnDragStop", w.StopMovingOrSizing)
    w:Hide()

    Backdrop(w, 0.05, 0.05, 0.06, 0.94)
    Border(w, 0.9)

    tinsert(UISpecialFrames, "APMTrackerHistory")

    w.title = Label(w, 15)
    w.title:SetPoint("TOPLEFT", 14, -12)
    w.title:SetText(self.NAME)

    w.subtitle = Label(w, 11)
    w.subtitle:SetPoint("TOPRIGHT", -34, -14)
    w.subtitle:SetTextColor(0.55, 0.55, 0.55)
    w.subtitle:SetText("")

    local close = CreateFrame("Button", nil, w, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 2, 2)

    local function pane()
        local p = CreateFrame("Frame", nil, w)
        p:SetPoint("TOPLEFT", 12, -66)
        p:SetPoint("BOTTOMRIGHT", -12, 34)
        p:Hide()
        return p
    end

    w.listPane     = pane()
    w.timelinePane = pane()
    w.trendPane    = pane()

    w.tabs = {
        BuildTab(w, 1, "Fights",   "list"),
        BuildTab(w, 2, "Timeline", "timeline"),
        BuildTab(w, 3, "Trend",    "trend"),
    }

    w.clear = CreateFrame("Button", nil, w)
    w.clear:SetSize(120, 24)
    w.clear:SetPoint("TOPRIGHT", w, "TOPRIGHT", -14, -38)

    w.clear.bg = Backdrop(w.clear, 0.16, 0.10, 0.10, 0.9)
    Border(w.clear, 0.5)

    w.clear.text = Label(w.clear, 12, "CENTER")
    w.clear.text:SetPoint("CENTER")
    w.clear.text:SetText("Clear history")
    w.clear.text:SetTextColor(0.85, 0.55, 0.55)

    w.clear:SetScript("OnEnter", function(self)
        self.bg:SetColorTexture(0.30, 0.12, 0.12, 0.95)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOMLEFT")
        GameTooltip:AddLine("Clear history", 1, 1, 1)
        GameTooltip:AddLine("Deletes every stored fight for this character.",
            0.8, 0.8, 0.8, true)
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Other characters are left alone. "
            .. "Use /apm purge others for those.", 0.5, 0.5, 0.5, true)
        GameTooltip:Show()
    end)

    w.clear:SetScript("OnLeave", function(self)
        self.bg:SetColorTexture(0.16, 0.10, 0.10, 0.9)
        GameTooltip:Hide()
    end)

    w.clear:SetScript("OnClick", function() APM:ConfirmPurge() end)

    w.footer = Label(w, 11)
    w.footer:SetPoint("BOTTOMLEFT", 14, 12)
    w.footer:SetTextColor(0.7, 0.7, 0.7)

    self:BuildHistoryList(w.listPane)
    self:BuildTimeline(w.timelinePane)
    self:BuildTrend(w.trendPane)

    -- A running fight has to redraw on a clock of its own: no event fires
    -- while it is going, and per-cast redraws would be pointless work.
    w:SetScript("OnUpdate", function(self, elapsed)
        self.acc = (self.acc or 0) + elapsed
        if self.acc < LIVE_TICK then return end
        self.acc = 0
        if APM.historyView == "timeline" and APM.selectedLive then
            APM:RefreshTimeline()
        elseif APM.historyView == "list" and APM:ActiveSegment() then
            APM:RefreshHistoryList()
        end
    end)

    self.historyView   = "list"
    self.historyOffset = 0
    return w
end

function APM:SetHistoryView(view)
    local w = self.historyWindow
    if not w then return end

    self.historyView = view
    w.listPane:SetShown(view == "list")
    w.timelinePane:SetShown(view == "timeline")
    w.trendPane:SetShown(view == "trend")

    for _, tab in ipairs(w.tabs) do
        local active = tab.view == view
        tab.bg:SetColorTexture(active and 0.24 or 0.12, active and 0.24 or 0.12,
            active and 0.30 or 0.12, 0.9)
        tab.text:SetTextColor(active and 1 or 0.6, active and 1 or 0.6,
            active and 1 or 0.6)
    end

    self:RefreshHistory()
end

function APM:ToggleHistory(state)
    if not self.historyWindow then
        local ok, err = pcall(function() self:BuildHistoryWindow() end)
        if not ok then
            self:Print("|cffff4444history error:|r %s", tostring(err))
            return
        end
        self:SetHistoryView("list")
    end

    local w = self.historyWindow
    if state == nil then state = not w:IsShown() end

    if state then
        w:Show()
        self:RefreshHistory()
    else
        w:Hide()
    end
end

--- Opens the timeline on a specific fight. `nil` means the one in progress,
--- or the most recent one if nothing is running.
function APM:ShowTimelineFor(rec)
    if not self.historyWindow then
        self:ToggleHistory(true)
        if not self.historyWindow then return end
    end
    self.historyWindow:Show()

    -- A different fight starts zoomed out. Carrying a zoom from one fight to
    -- the next would land somewhere arbitrary in a fight of another length.
    self.timelineZoom, self.timelineStart = 1, 0

    if rec == nil then
        if self:LiveFightRecord() then
            self.selectedLive, self.selectedFight = true, nil
        else
            self.selectedLive = false
            self.selectedFight = self:GetFights()[1]
        end
    elseif rec.live then
        self.selectedLive, self.selectedFight = true, nil
    else
        self.selectedLive, self.selectedFight = false, rec
    end

    self:SetHistoryView("timeline")
end

-- ── Fight list ───────────────────────────────────────────────────────────────

local COLUMNS = {
    { key = "when",    text = "When",    x = 4,   w = 110, justify = "LEFT"  },
    { key = "what",    text = "Fight",   x = 118, w = 220, justify = "LEFT"  },
    { key = "dur",     text = "Length",  x = 342, w = 60,  justify = "RIGHT" },
    { key = "actions", text = "Actions", x = 406, w = 70,  justify = "RIGHT" },
    { key = "apm",     text = "APM",     x = 480, w = 70,  justify = "RIGHT" },
}

--- What the list shows: the fight in progress on top, then the stored ones.
--- Hands the stored list back as well, so a refresh that needs both does not
--- build the copy twice.
---@return table rows, table stored
function APM:HistoryRows()
    local stored = self:GetFights()
    local rows   = {}

    local live = self:LiveFightRecord()
    if live then rows[1] = live end
    for _, f in ipairs(stored) do
        rows[#rows + 1] = f
    end

    return rows, stored
end

function APM:BuildHistoryList(pane)
    for _, col in ipairs(COLUMNS) do
        local fs = Label(pane, 11, col.justify)
        fs:SetPoint("TOPLEFT", pane, "TOPLEFT", col.x, 0)
        fs:SetWidth(col.w)
        fs:SetText(col.text)
        fs:SetTextColor(0.55, 0.55, 0.55)
    end

    pane.rows = {}
    for i = 1, ROW_COUNT do
        local row = CreateFrame("Button", nil, pane)
        row:SetSize(560, ROW_HEIGHT)
        row:SetPoint("TOPLEFT", pane, "TOPLEFT", 0, -16 - (i - 1) * ROW_HEIGHT)

        row.stripe = row:CreateTexture(nil, "BACKGROUND")
        row.stripe:SetAllPoints()
        row.stripe:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.03 or 0)

        row.selected = row:CreateTexture(nil, "ARTWORK")
        row.selected:SetAllPoints()
        row.selected:SetColorTexture(0.3, 0.6, 1, 0.18)
        row.selected:Hide()

        row:SetHighlightTexture("Interface\\Buttons\\WHITE8X8")
        local hl = row:GetHighlightTexture()
        if hl then hl:SetVertexColor(1, 1, 1, 0.07) end

        row.cells = {}
        for _, col in ipairs(COLUMNS) do
            local fs = Label(row, 12, col.justify)
            fs:SetPoint("LEFT", row, "LEFT", col.x, 0)
            fs:SetWidth(col.w)
            row.cells[col.key] = fs
        end

        row:SetScript("OnClick", function(self)
            if self.record then APM:ShowTimelineFor(self.record) end
        end)

        pane.rows[i] = row
    end

    pane.empty = Label(pane, 12, "CENTER")
    pane.empty:SetPoint("CENTER", pane, "CENTER", 0, 20)
    pane.empty:SetTextColor(0.5, 0.5, 0.5)
    pane.empty:SetText("No fights recorded yet.")
    pane.empty:Hide()

    pane.hint = Label(pane, 10, "LEFT")
    pane.hint:SetPoint("BOTTOMLEFT", pane, "BOTTOMLEFT", 4, 2)
    pane.hint:SetTextColor(0.45, 0.45, 0.45)
    pane.hint:SetText("Click a fight for its timeline")

    pane:EnableMouseWheel(true)
    pane:SetScript("OnMouseWheel", function(_, delta)
        local maxOffset = math.max(0, #APM:HistoryRows() - ROW_COUNT)
        APM.historyOffset = math.min(maxOffset,
            math.max(0, (APM.historyOffset or 0) - delta))
        APM:RefreshHistoryList()
    end)
end

local function FormatWhen(rec)
    if rec.live then return "now" end
    if not rec.t then return "" end
    return date("%d.%m. %H:%M", rec.t)
end

function APM:RefreshHistoryList()
    local w    = self.historyWindow
    local pane = w.listPane

    local rows, stored = self:HistoryRows()
    local offset = math.min(self.historyOffset or 0,
        math.max(0, #rows - ROW_COUNT))
    self.historyOffset = offset

    pane.empty:SetShown(#rows == 0)

    for i = 1, ROW_COUNT do
        local row = pane.rows[i]
        local f   = rows[i + offset]
        row.record = f

        if f then
            local c    = KIND_COLOR[f.kind] or KIND_COLOR.combat
            local name = f.name or "?"
            if f.kind == "encounter" and not f.live then
                name = name .. (f.success and "  |cff44ff44kill|r" or "  |cffff4444wipe|r")
            elseif f.live then
                name = name .. "  |cff33ccffrunning|r"
            end

            row.cells.when:SetText(FormatWhen(f))
            row.cells.when:SetTextColor(0.55, 0.55, 0.55)
            row.cells.what:SetText(name)
            row.cells.what:SetTextColor(c[1], c[2], c[3])
            row.cells.dur:SetText(self:FormatDuration(f.dur))
            row.cells.dur:SetTextColor(0.8, 0.8, 0.8)
            row.cells.actions:SetText(tostring(f.actions or 0))
            row.cells.actions:SetTextColor(0.8, 0.8, 0.8)
            row.cells.apm:SetText(self:FormatAPM(f.apm))

            local r, g, b = self:ResolveColor(f.apm)
            row.cells.apm:SetTextColor(r, g, b)

            local isSelected = (f.live and self.selectedLive)
                or (not f.live and self.selectedFight == f)
            row.selected:SetShown(isSelected and true or false)
            row:Show()
        else
            row:Hide()
        end
    end

    -- The running fight is deliberately left out of the totals: it is not
    -- finished, and letting it into "best" would post a peak from a pull that
    -- has been going for four seconds.
    local summary = self:SummarizeFights(stored)
    w.footer:SetText(string.format(
        "%d fights    best %s    average %s    %d actions over %s",
        summary.count, self:FormatAPM(summary.best), self:FormatAPM(summary.avg),
        summary.actions, self:FormatDuration(summary.duration)))
end

-- ── Timeline ─────────────────────────────────────────────────────────────────

function APM:BuildTimeline(pane)
    pane.header = Label(pane, 13, "LEFT")
    pane.header:SetPoint("TOPLEFT", pane, "TOPLEFT", 0, 0)

    pane.headerRight = Label(pane, 11, "RIGHT")
    pane.headerRight:SetPoint("TOPRIGHT", pane, "TOPRIGHT", 0, -2)
    pane.headerRight:SetTextColor(0.55, 0.55, 0.55)

    -- The plot area. Curve and lanes both measure their x from this frame, so
    -- a spike and the cast that caused it sit in the same column.
    local chart = CreateFrame("Frame", nil, pane)
    chart:SetPoint("TOPLEFT", pane, "TOPLEFT", T_GUTTER, -T_HEADER_H)
    chart:SetPoint("TOPRIGHT", pane, "TOPRIGHT", 0, -T_HEADER_H)
    chart:SetHeight(T_CHART_H)
    chart:EnableMouse(true)
    pane.chart = chart

    chart.columns = {}

    chart.baseline = chart:CreateTexture(nil, "ARTWORK")
    chart.baseline:SetColorTexture(0.4, 0.4, 0.4, 0.8)
    chart.baseline:SetHeight(1)
    chart.baseline:SetPoint("BOTTOMLEFT")
    chart.baseline:SetPoint("BOTTOMRIGHT")

    chart.avgLine = chart:CreateTexture(nil, "OVERLAY")
    chart.avgLine:SetColorTexture(1, 1, 1, 0.3)
    chart.avgLine:SetHeight(1)
    chart.avgLine:Hide()

    chart.cursor = chart:CreateTexture(nil, "OVERLAY")
    chart.cursor:SetColorTexture(1, 1, 1, 0.35)
    chart.cursor:SetWidth(1)
    chart.cursor:SetPoint("TOP")
    chart.cursor:SetPoint("BOTTOM")
    chart.cursor:Hide()

    chart.readout = Label(chart, 11, "RIGHT")
    chart.readout:SetPoint("TOPRIGHT", chart, "TOPRIGHT", -2, -2)
    chart.readout:SetTextColor(1, 1, 1)
    chart.readout:Hide()

    -- Which slice of the fight is on screen. Only appears once the chart is
    -- zoomed in, since at zoom 1 it would always be full width.
    pane.scroll = CreateFrame("Frame", nil, pane)
    pane.scroll:SetHeight(4)
    pane.scroll:SetPoint("TOPLEFT", pane, "TOPLEFT",
        T_GUTTER, -T_HEADER_H - T_CHART_H - 3)
    pane.scroll:SetPoint("TOPRIGHT", pane, "TOPRIGHT",
        0, -T_HEADER_H - T_CHART_H - 3)

    pane.scroll.track = pane.scroll:CreateTexture(nil, "BACKGROUND")
    pane.scroll.track:SetAllPoints()
    pane.scroll.track:SetColorTexture(1, 1, 1, 0.06)

    pane.scroll.thumb = pane.scroll:CreateTexture(nil, "ARTWORK")
    pane.scroll.thumb:SetColorTexture(0.45, 0.70, 1.00, 0.55)
    pane.scroll:Hide()

    -- Y axis labels live in the gutter, so they cannot overlap the curve.
    pane.peakLabel = Label(pane, 11, "RIGHT")
    pane.peakLabel:SetPoint("TOPRIGHT", pane, "TOPLEFT", T_GUTTER - 6, -T_HEADER_H)
    pane.peakLabel:SetTextColor(0.6, 0.6, 0.6)

    pane.zeroLabel = Label(pane, 11, "RIGHT")
    pane.zeroLabel:SetPoint("TOPRIGHT", pane, "TOPLEFT",
        T_GUTTER - 6, -T_HEADER_H - T_CHART_H + 4)
    pane.zeroLabel:SetTextColor(0.6, 0.6, 0.6)
    pane.zeroLabel:SetText("0")

    pane.avgLabel = Label(pane, 11, "RIGHT")
    pane.avgLabel:SetTextColor(0.8, 0.8, 0.8)
    pane.avgLabel:Hide()

    pane.lanes = {}

    pane.axisLabels = {}
    for i = 1, 5 do
        local fs = Label(pane, 10, "CENTER")
        fs:SetTextColor(0.5, 0.5, 0.5)
        fs:SetWidth(60)
        pane.axisLabels[i] = fs
    end

    pane.empty = Label(pane, 12, "CENTER")
    pane.empty:SetPoint("CENTER")
    pane.empty:SetTextColor(0.5, 0.5, 0.5)
    pane.empty:Hide()

    chart:SetScript("OnEnter", function(self)
        self.hover = true
        self.cursor:Show()
        self.readout:Show()
    end)

    chart:SetScript("OnLeave", function(self)
        self.hover = false
        self.cursor:Hide()
        self.readout:Hide()
    end)

    -- Wheel zooms around whatever the cursor is over, so the moment being
    -- examined stays under the pointer instead of sliding away. Shift and
    -- wheel walks along the fight instead, a quarter of the visible window
    -- at a time.
    chart:EnableMouseWheel(true)
    chart:SetScript("OnMouseWheel", function(self, delta)
        local width = self:GetWidth()
        local left  = self:GetLeft()
        if not left or not width or width <= 0 or not self.duration then return end

        if IsShiftKeyDown() then
            local step  = (self.viewLength or 0) * 0.25
            local start = APM:TimelineView(self.duration, APM.timelineZoom,
                (APM.timelineStart or 0) - delta * step)
            if start ~= APM.timelineStart then
                APM.timelineStart = start
                APM:RefreshTimeline()
            end
            return
        end

        local x    = GetCursorPosition() / self:GetEffectiveScale()
        local frac = math.min(math.max((x - left) / width, 0), 1)
        local atCursor = (self.viewStart or 0) + frac * (self.viewLength or 0)

        local zoom = (APM.timelineZoom or 1) * (delta > 0 and 1.3 or (1 / 1.3))
        local _, length, clamped = APM:TimelineView(self.duration, zoom, 0)

        APM.timelineZoom  = clamped
        APM.timelineStart = atCursor - frac * length
        APM:RefreshTimeline()
    end)

    -- Drag to pan. The chart has no other use for a left click.
    chart:SetScript("OnMouseDown", function(self, button)
        if button ~= "LeftButton" then return end
        if (APM.timelineZoom or 1) <= 1 then return end
        self.panning  = true
        self.panX     = GetCursorPosition() / self:GetEffectiveScale()
        self.panStart = APM.timelineStart or 0
    end)

    chart:SetScript("OnMouseUp", function(self)
        self.panning = false
    end)

    chart:SetScript("OnUpdate", function(self)
        local left  = self:GetLeft()
        local width = self:GetWidth()
        if not left or not width or width <= 0 then return end

        local x = GetCursorPosition() / self:GetEffectiveScale()

        if self.panning then
            local perPixel = (self.viewLength or 0) / width
            local start = APM:TimelineView(self.duration, APM.timelineZoom,
                self.panStart - (x - self.panX) * perPixel)
            if start ~= APM.timelineStart then
                APM.timelineStart = start
                APM:RefreshTimeline()
            end
        end

        if not self.hover or not self.curve then return end

        local rel = math.min(math.max(x - left, 0), width)
        self.cursor:ClearAllPoints()
        self.cursor:SetPoint("TOP", self, "TOPLEFT", rel, 0)
        self.cursor:SetPoint("BOTTOM", self, "BOTTOMLEFT", rel, 0)

        local frac = rel / width
        local idx  = math.min(#self.curve,
            math.max(1, math.floor(frac * (#self.curve - 1)) + 1))

        self.readout:SetText(string.format("%s    %s APM",
            APM:FormatDuration((self.viewStart or 0) + frac * (self.viewLength or 0)),
            APM:FormatAPM(self.curve[idx])))
    end)
end

--- Columns are created lazily but always on the chart, so they go away with
--- the pane instead of showing through on another tab.
local function GetColumn(chart, index)
    local col = chart.columns[index]
    if col then return col end
    col = chart:CreateTexture(nil, "ARTWORK")
    chart.columns[index] = col
    return col
end

local function GetLane(pane, index)
    local lane = pane.lanes[index]
    if lane then return lane end

    lane = CreateFrame("Frame", nil, pane)
    lane:SetHeight(T_LANE_H)

    lane.icon = lane:CreateTexture(nil, "ARTWORK")
    lane.icon:SetSize(T_LANE_H - 4, T_LANE_H - 4)
    lane.icon:SetPoint("LEFT", lane, "LEFT", 2, 0)
    lane.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

    lane.name = Label(lane, 11, "LEFT")
    lane.name:SetPoint("LEFT", lane, "LEFT", T_LANE_H + 2, 0)
    lane.name:SetWidth(T_GUTTER - T_LANE_H - 44)
    lane.name:SetWordWrap(false)

    lane.count = Label(lane, 11, "RIGHT")
    lane.count:SetPoint("LEFT", lane, "LEFT", T_GUTTER - 42, 0)
    lane.count:SetWidth(36)
    lane.count:SetTextColor(0.6, 0.6, 0.6)

    lane.ticks = {}
    pane.lanes[index] = lane
    return lane
end

local function GetTick(lane, index)
    local tick = lane.ticks[index]
    if tick then return tick end
    tick = lane:CreateTexture(nil, "ARTWORK")
    lane.ticks[index] = tick
    return tick
end

--- The record the timeline is currently pointed at.
function APM:SelectedRecord()
    if self.selectedLive then
        return self:LiveFightRecord()
    end
    return self.selectedFight
end

function APM:RefreshTimeline()
    local w    = self.historyWindow
    local pane = w.timelinePane
    local rec  = self:SelectedRecord()

    local function blank(message)
        pane.empty:SetText(message)
        pane.empty:Show()
        pane.header:SetText("")
        pane.headerRight:SetText("")
        pane.peakLabel:SetText("")
        pane.zeroLabel:Hide()
        pane.chart:Hide()
        pane.scroll:Hide()
        pane.avgLabel:Hide()
        for _, lane in ipairs(pane.lanes) do lane:Hide() end
        for _, fs in ipairs(pane.axisLabels) do fs:Hide() end
        w.footer:SetText("")
    end

    if not rec then
        blank("Pick a fight in the Fights tab.")
        return
    end
    if not rec.ts or #rec.ts == 0 then
        if rec.tlSkipped then
            blank("This fight was too long to keep a timeline for.\n"
                .. "Its summary is in the Fights tab.")
        else
            blank("This fight has no timeline.\n"
                .. "Only the newest few keep one, to hold the saved file down.")
        end
        return
    end

    pane.empty:Hide()
    pane.chart:Show()
    pane.zeroLabel:Show()

    local chart = pane.chart
    local width = chart:GetWidth()

    -- On the very first draw the pane may not have been measured yet, and a
    -- width of nothing would rasterise the whole fight into two columns. Give
    -- the layout a frame and come back, but do not chase it forever.
    if not width or width < 50 then
        pane.retry = (pane.retry or 0) + 1
        if pane.retry <= 3 then
            C_Timer.After(0, function() APM:RefreshHistory() end)
            return
        end
    end
    pane.retry = 0
    width = math.max(width or 0, 50)

    local duration = math.max(rec.dur or 0, 0.1)
    local window   = self.db.rollingWindow or 10

    local columns = math.max(2, math.floor(width / T_COL_W))

    local viewStart, viewLength, zoom =
        self:TimelineView(duration, self.timelineZoom, self.timelineStart)
    self.timelineZoom, self.timelineStart = zoom, viewStart
    local viewEnd = viewStart + viewLength

    -- The height scale always comes from the whole fight, never from the
    -- visible slice. Rescaling to the slice would make a quiet stretch look
    -- exactly as busy as the peak of the pull, which is the one thing this
    -- chart must not do.
    local curve, peak = self:BuildAPMCurve(rec.ts, duration, columns, window)
    peak = math.max(peak, 1)
    if zoom > 1 then
        curve = self:BuildAPMCurve(rec.ts, duration, columns, window,
            viewStart, viewEnd)
    end

    chart.curve      = curve
    chart.duration   = duration
    chart.viewStart  = viewStart
    chart.viewLength = viewLength

    -- Header
    local kindLabel = self.KIND_LABEL[rec.kind] or "Fight"
    local outcome   = ""
    if rec.live then
        outcome = "  |cff33ccffrunning|r"
    elseif rec.kind == "encounter" then
        outcome = rec.success and "  |cff44ff44kill|r" or "  |cffff4444wipe|r"
    end
    pane.header:SetText(string.format("%s  |cff888888%s|r%s",
        rec.name or "?", kindLabel, outcome))

    local c = KIND_COLOR[rec.kind] or KIND_COLOR.combat
    pane.header:SetTextColor(c[1], c[2], c[3])
    pane.headerRight:SetText(string.format("%s    %d actions    %s APM average",
        self:FormatDuration(duration), rec.actions or 0, self:FormatAPM(rec.apm)))

    -- Curve, drawn as columns. One texture per column beats one line segment
    -- per sample and never leaves gaps between the pieces.
    for i = 1, columns do
        local col = GetColumn(chart, i)
        local h   = math.max(1, curve[i] / peak * (T_CHART_H - 4))

        col:ClearAllPoints()
        col:SetSize(T_COL_W - 1, h)
        col:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", (i - 1) * T_COL_W, 1)

        local r, g, b = self:ResolveColor(curve[i])
        col:SetColorTexture(r, g, b, 0.85)
        col:Show()
    end
    for i = columns + 1, #chart.columns do
        chart.columns[i]:Hide()
    end

    pane.peakLabel:SetText(self:FormatAPM(peak))

    -- The fight's own average, as a line across the curve.
    local avg = rec.apm or 0
    if avg > 0 then
        local y = 1 + avg / peak * (T_CHART_H - 4)
        chart.avgLine:ClearAllPoints()
        chart.avgLine:SetPoint("BOTTOMLEFT", chart, "BOTTOMLEFT", 0, y)
        chart.avgLine:SetPoint("BOTTOMRIGHT", chart, "BOTTOMRIGHT", 0, y)
        chart.avgLine:Show()

        pane.avgLabel:ClearAllPoints()
        pane.avgLabel:SetPoint("RIGHT", chart, "BOTTOMLEFT", -6, y)
        pane.avgLabel:SetText(self:FormatAPM(avg))
        pane.avgLabel:Show()
    else
        chart.avgLine:Hide()
        pane.avgLabel:Hide()
    end

    -- Spell lanes
    local maxLanes = self.db.timelineLanes or 8
    local room     = math.floor((pane:GetHeight() - T_HEADER_H - T_CHART_H
        - T_AXIS_H - 14) / T_LANE_H)
    maxLanes = math.max(1, math.min(maxLanes, room))

    local lanes = self:SpellBreakdown(rec, maxLanes)
    local top   = -T_HEADER_H - T_CHART_H - 12

    for i, entry in ipairs(lanes) do
        local lane = GetLane(pane, i)
        lane:ClearAllPoints()
        lane:SetPoint("TOPLEFT", pane, "TOPLEFT", 0, top - (i - 1) * T_LANE_H)
        lane:SetPoint("TOPRIGHT", pane, "TOPRIGHT", 0, top - (i - 1) * T_LANE_H)

        local color = entry.isOther and OTHER_COLOR
            or LANE_COLORS[((i - 1) % #LANE_COLORS) + 1]

        if entry.isOther then
            lane.icon:Hide()
            lane.name:SetText("everything else")
        else
            lane.icon:SetTexture(self:SpellIcon(entry.spellID))
            lane.icon:Show()
            lane.name:SetText(self:SpellName(entry.spellID))
        end
        lane.name:SetTextColor(color[1], color[2], color[3])
        lane.count:SetText(tostring(entry.count))

        -- Casts are bucketed to the column grid before being drawn: a spell
        -- pressed forty times in one second is one mark, not forty stacked
        -- textures in the same pixel.
        local buckets, order = {}, {}
        for _, t in ipairs(entry.times) do
            if t >= viewStart and t <= viewEnd then
                local b = math.floor((t - viewStart) / viewLength * (columns - 1)) + 1
                if b < 1 then b = 1 elseif b > columns then b = columns end
                if not buckets[b] then
                    buckets[b] = true
                    order[#order + 1] = b
                end
            end
        end

        for j, b in ipairs(order) do
            local tick = GetTick(lane, j)
            tick:ClearAllPoints()
            tick:SetSize(T_COL_W - 1, T_LANE_H - 6)
            tick:SetPoint("LEFT", lane, "LEFT", T_GUTTER + (b - 1) * T_COL_W, 0)
            tick:SetColorTexture(color[1], color[2], color[3], 0.9)
            tick:Show()
        end
        for j = #order + 1, #lane.ticks do
            lane.ticks[j]:Hide()
        end

        lane:Show()
    end
    for i = #lanes + 1, #pane.lanes do
        pane.lanes[i]:Hide()
    end

    -- Time axis, sharing the chart's x range and its visible slice.
    for i, fs in ipairs(pane.axisLabels) do
        local frac = (i - 1) / (#pane.axisLabels - 1)
        fs:ClearAllPoints()
        fs:SetPoint("BOTTOM", pane, "BOTTOMLEFT",
            T_GUTTER + frac * width, 0)
        fs:SetText(self:FormatDuration(viewStart + frac * viewLength))
        fs:Show()
    end

    -- Where the visible slice sits in the whole fight.
    local scroll = pane.scroll
    if zoom > 1 and width > 0 then
        local thumbW   = math.max(20, width * (viewLength / duration))
        local maxStart = math.max(duration - viewLength, 0.0001)
        local x        = (width - thumbW) * (viewStart / maxStart)

        scroll.thumb:ClearAllPoints()
        scroll.thumb:SetPoint("TOPLEFT", scroll, "TOPLEFT", x, 0)
        scroll.thumb:SetPoint("BOTTOMLEFT", scroll, "BOTTOMLEFT", x, 0)
        scroll.thumb:SetWidth(thumbW)
        scroll:Show()
    else
        scroll:Hide()
    end

    if zoom > 1 then
        w.footer:SetText(string.format(
            "%s to %s of %s    shift and wheel to move along, or drag"
            .. "    wheel to zoom back out",
            self:FormatDuration(viewStart), self:FormatDuration(viewEnd),
            self:FormatDuration(duration)))
    else
        w.footer:SetText(string.format(
            "curve is a rolling %d second window, the same one the display uses"
            .. "    wheel over the chart to zoom in",
            math.floor(window)))
    end
end

-- ── Trend across fights ──────────────────────────────────────────────────────

function APM:BuildTrend(pane)
    pane.bars = {}

    pane.axis = pane:CreateTexture(nil, "ARTWORK")
    pane.axis:SetColorTexture(0.4, 0.4, 0.4, 0.8)
    pane.axis:SetHeight(1)
    pane.axis:SetPoint("BOTTOMLEFT", pane, "BOTTOMLEFT", 0, 18)
    pane.axis:SetPoint("BOTTOMRIGHT", pane, "BOTTOMRIGHT", 0, 18)

    pane.avgLine = pane:CreateTexture(nil, "ARTWORK")
    pane.avgLine:SetColorTexture(1, 1, 1, 0.25)
    pane.avgLine:SetHeight(1)
    pane.avgLine:Hide()

    pane.maxLabel = Label(pane, 11, "LEFT")
    pane.maxLabel:SetPoint("TOPLEFT", pane, "TOPLEFT", 0, 0)
    pane.maxLabel:SetTextColor(0.55, 0.55, 0.55)

    pane.avgLabel = Label(pane, 11, "LEFT")
    pane.avgLabel:SetTextColor(0.7, 0.7, 0.7)
    pane.avgLabel:Hide()

    pane.empty = Label(pane, 12, "CENTER")
    pane.empty:SetPoint("CENTER")
    pane.empty:SetTextColor(0.5, 0.5, 0.5)
    pane.empty:SetText("No fights recorded yet.")
    pane.empty:Hide()
end

local function GetBar(pane, index)
    local bar = pane.bars[index]
    if bar then return bar end

    bar = CreateFrame("Button", nil, pane)
    bar.tex = bar:CreateTexture(nil, "ARTWORK")
    bar.tex:SetAllPoints()

    bar:SetScript("OnClick", function(self)
        if self.record then APM:ShowTimelineFor(self.record) end
    end)

    pane.bars[index] = bar
    return bar
end

function APM:RefreshTrend()
    local w    = self.historyWindow
    local pane = w.trendPane

    local all   = self:GetFights()           -- newest first
    local shown = {}
    for i = math.min(#all, GRAPH_MAX), 1, -1 do
        shown[#shown + 1] = all[i]           -- oldest of the slice on the left
    end

    pane.empty:SetShown(#shown == 0)

    local summary = self:SummarizeFights(shown)
    local peak    = math.max(summary.best, 1)

    local width  = pane:GetWidth()
    local height = pane:GetHeight() - 40
    local slot   = width / math.max(#shown, 1)
    local barW   = math.max(4, slot - 3)

    for i, f in ipairs(shown) do
        local bar = GetBar(pane, i)
        local h   = math.max(1, (f.apm or 0) / peak * height)

        bar.record = f
        bar:SetSize(barW, h)
        bar:ClearAllPoints()
        bar:SetPoint("BOTTOMLEFT", pane, "BOTTOMLEFT", (i - 1) * slot + 1, 19)

        local r, g, b = self:ResolveColor(f.apm)
        bar.tex:SetColorTexture(r, g, b, f.kind == "encounter" and 1 or 0.7)
        bar:Show()
    end

    for i = #shown + 1, #pane.bars do
        pane.bars[i]:Hide()
    end

    pane.maxLabel:SetText(string.format("peak %s APM", self:FormatAPM(peak)))

    if summary.avg > 0 and #shown > 0 then
        local y = 19 + summary.avg / peak * height
        pane.avgLine:ClearAllPoints()
        pane.avgLine:SetPoint("BOTTOMLEFT", pane, "BOTTOMLEFT", 0, y)
        pane.avgLine:SetPoint("BOTTOMRIGHT", pane, "BOTTOMRIGHT", 0, y)
        pane.avgLine:Show()

        pane.avgLabel:ClearAllPoints()
        pane.avgLabel:SetPoint("BOTTOMLEFT", pane, "BOTTOMLEFT", 2, y + 2)
        pane.avgLabel:SetText(string.format("average %s", self:FormatAPM(summary.avg)))
        pane.avgLabel:Show()
    else
        pane.avgLine:Hide()
        pane.avgLabel:Hide()
    end

    w.footer:SetText(string.format(
        "last %d fights    best %s    average %s    click a bar for its timeline",
        #shown, self:FormatAPM(summary.best), self:FormatAPM(summary.avg)))
end

-- ── Refresh entry point ──────────────────────────────────────────────────────

function APM:RefreshHistory()
    local w = self.historyWindow
    if not w or not w:IsShown() then return end

    w.subtitle:SetText(self:CharKey() or "")

    -- Each view only redraws when it is the one on screen.
    if self.historyView == "timeline" then
        self:RefreshTimeline()
    elseif self.historyView == "trend" then
        self:RefreshTrend()
    else
        self:RefreshHistoryList()
    end
end

--- Called by the tracker whenever a fight is filed.
function APM:OnFightRecorded(rec)
    self.historyOffset = 0

    -- The fight that was being watched live has just become a stored one.
    -- Following it over keeps the timeline on screen instead of blanking it.
    if self.selectedLive and rec then
        self.selectedLive  = false
        self.selectedFight = rec
    end

    self:RefreshHistory()
end
