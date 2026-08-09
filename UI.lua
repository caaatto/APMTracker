-- APM Tracker: UI.lua
-- The heads-up display, the minimap button and the settings panel.
--
-- The display refreshes on a throttle, not per frame and never per cast. At
-- five updates a second the number is already indistinguishable from a
-- per-frame one.

local ADDON_NAME, APM = ...

local REFRESH_INTERVAL = 0.2
local PADDING          = 8
local GAP              = 6

-- ── HUD ──────────────────────────────────────────────────────────────────────

local function SavePosition(hud)
    local point, _, _, x, y = hud:GetPoint()
    if not point then return end
    APM.db.hudPosition = { point = point, x = x, y = y }
end

local function RestorePosition(hud)
    local pos = APM.db.hudPosition or APM.DB_DEFAULTS.hudPosition
    hud:ClearAllPoints()
    hud:SetPoint(pos.point or "CENTER", UIParent, pos.point or "CENTER",
        pos.x or 0, pos.y or 0)
end

--- Places the three strings in a row and sizes the frame around them. Called
--- whenever the text or the font changes, which is rarely enough that
--- measuring the strings here costs nothing.
function APM:LayoutHUD()
    local hud = self.hud
    if not hud then return end

    local width = PADDING
    local x     = PADDING

    if hud.label:IsShown() then
        hud.label:ClearAllPoints()
        hud.label:SetPoint("LEFT", hud, "LEFT", x, 0)
        x = x + hud.label:GetStringWidth() + GAP
    end

    hud.value:ClearAllPoints()
    hud.value:SetPoint("LEFT", hud, "LEFT", x, 0)
    x = x + hud.value:GetStringWidth()

    if hud.avg:IsShown() then
        x = x + GAP + GAP
        hud.avg:ClearAllPoints()
        hud.avg:SetPoint("LEFT", hud, "LEFT", x, -1)
        x = x + hud.avg:GetStringWidth()
    end

    width = x + PADDING
    local height = (self.db.hudFontSize or 22) + PADDING * 2
    hud:SetSize(math.max(width, 60), height)
end

--- Recomputes the number and repaints. `force` skips the throttle.
function APM:RefreshHUD(force)
    local hud = self.hud
    if not hud or not hud:IsShown() then return end

    local now = GetTime()
    local primary, _, secondary, secondaryLabel = self:DisplayValues(now)

    local text = self:FormatAPM(primary)
    if hud.valueText ~= text or force then
        hud.valueText = text
        hud.value:SetText(text)
        hud.dirty = true
    end

    local r, g, b = self:ResolveColor(primary)
    hud.value:SetTextColor(r, g, b)

    if self.db.hudShowAverage then
        local sideText = string.format("%s %s",
            self:FormatAPM(secondary), secondaryLabel)
        if hud.avgText ~= sideText or force then
            hud.avgText = sideText
            hud.avg:SetText(sideText)
            hud.dirty = true
        end
    end

    if hud.dirty then
        hud.dirty = false
        self:LayoutHUD()
    end
end

--- Shows or hides the display according to the options and the combat state.
function APM:UpdateHUDVisibility()
    local hud = self.hud
    if not hud then return end

    if not self.db.hudShown then
        hud:Hide()
        return
    end

    if self.db.hudHideOutOfCombat then
        local inCombat = InCombatLockdown() or self.segments.combat ~= nil
        if not inCombat then
            hud:Hide()
            return
        end
    end

    hud:Show()
    self:RefreshHUD(true)
end

function APM:ToggleHUD(state)
    if state == nil then state = not self.db.hudShown end
    self.db.hudShown = state and true or false
    self:UpdateHUDVisibility()
    self:Print("display: %s",
        self.db.hudShown and "|cff44ff44shown|r" or "|cffff4444hidden|r")
end

--- Applies every option that changes how the display looks.
function APM:ApplyHUDSettings()
    local hud = self.hud
    if not hud then return end

    local fontPath = GameFontNormal:GetFont()
    local size     = self.db.hudFontSize or 22

    hud.value:SetFont(fontPath, size, "OUTLINE")
    hud.label:SetFont(fontPath, math.max(10, size * 0.5), "OUTLINE")
    hud.avg:SetFont(fontPath, math.max(9, size * 0.45), "OUTLINE")

    hud:SetScale(self.db.hudScale or 1)

    if self.db.hudBackground then
        hud.bg:SetColorTexture(0, 0, 0, self.db.hudBackgroundAlpha or 0.45)
        hud.bg:Show()
    else
        hud.bg:Hide()
    end

    -- The label says which of the two figures the big number is, so the
    -- display is readable without remembering the setting.
    hud.label:SetText(self.db.hudDisplayMode == "average" and "APM avg" or "APM")
    hud.label:SetShown(self.db.hudShowLabel and true or false)
    hud.avg:SetShown(self.db.hudShowAverage and true or false)

    self:UpdateDragHint()

    hud.dirty = true
    self:UpdateHUDVisibility()
end

--- The drag outline appears while the mouse is on the display and it is
--- unlocked, and at no other time. Switching the background off has to leave
--- nothing behind but the number.
function APM:UpdateDragHint()
    local hud = self.hud
    if not hud or not hud.edges then return end

    local show = (not self.db.hudLocked) and (hud.hovered or hud.dragging)
    for _, tex in ipairs(hud.edges) do
        tex:SetShown(show and true or false)
    end
end

local function HUDTooltip(hud)
    GameTooltip:SetOwner(hud, "ANCHOR_BOTTOMRIGHT")
    GameTooltip:AddLine(APM.NAME, 1, 1, 1)

    local now = GetTime()
    GameTooltip:AddDoubleLine("Live, last " .. math.floor(APM.db.rollingWindow) .. "s",
        APM:FormatAPM(APM:RollingAPM(now)), 0.8, 0.8, 0.8, 1, 1, 1)

    local seg = APM:ActiveSegment()
    if seg then
        GameTooltip:AddDoubleLine(APM.KIND_LABEL[seg.kind] or "Fight",
            APM:FormatAPM(APM:SegmentAPM(seg, now)) .. "  " ..
            APM:FormatDuration(APM:SegmentDuration(seg, now)),
            0.8, 0.8, 0.8, 1, 1, 1)
    end

    if APM.lastFight then
        local f = APM.lastFight
        GameTooltip:AddDoubleLine("Last fight",
            APM:FormatAPM(f.apm or APM:SegmentAPM(f, now)),
            0.8, 0.8, 0.8, 1, 1, 1)
    end

    GameTooltip:AddDoubleLine("Session", APM:FormatAPM(APM:SessionAPM(now)),
        0.8, 0.8, 0.8, 1, 1, 1)

    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Left-click and drag to move", 0.6, 0.6, 0.6)
    GameTooltip:AddLine("Right-click for options", 0.6, 0.6, 0.6)
    GameTooltip:Show()
end

function APM:BuildHUD()
    local hud = CreateFrame("Frame", "APMTrackerHUD", UIParent)
    self.hud = hud

    hud:SetSize(90, 40)
    hud:SetClampedToScreen(true)
    hud:SetMovable(true)
    hud:EnableMouse(true)
    hud:RegisterForDrag("LeftButton")
    hud:SetFrameStrata("MEDIUM")

    hud.bg = hud:CreateTexture(nil, "BACKGROUND")
    hud.bg:SetAllPoints()
    hud.bg:SetColorTexture(0, 0, 0, 0.45)

    -- Where the frame can be grabbed, as four one pixel edges. This used to
    -- be one texture over the whole frame, which was invisible against the
    -- background and became a pale box the moment the background was
    -- switched off. An outline cannot be mistaken for one.
    hud.edges = {}
    for _, side in ipairs({ "TOP", "BOTTOM", "LEFT", "RIGHT" }) do
        local tex = hud:CreateTexture(nil, "OVERLAY")
        tex:SetColorTexture(0.35, 0.70, 1.00, 0.7)
        if side == "TOP" or side == "BOTTOM" then
            tex:SetHeight(1)
            tex:SetPoint(side .. "LEFT")
            tex:SetPoint(side .. "RIGHT")
        else
            tex:SetWidth(1)
            tex:SetPoint("TOP" .. side)
            tex:SetPoint("BOTTOM" .. side)
        end
        tex:Hide()
        hud.edges[#hud.edges + 1] = tex
    end

    local fontPath = GameFontNormal:GetFont()

    hud.label = hud:CreateFontString(nil, "OVERLAY")
    hud.label:SetFont(fontPath, 11, "OUTLINE")
    hud.label:SetText("APM")
    hud.label:SetTextColor(0.7, 0.7, 0.7)

    hud.value = hud:CreateFontString(nil, "OVERLAY")
    hud.value:SetFont(fontPath, 22, "OUTLINE")
    hud.value:SetText("0")

    hud.avg = hud:CreateFontString(nil, "OVERLAY")
    hud.avg:SetFont(fontPath, 10, "OUTLINE")
    hud.avg:SetText("")
    hud.avg:SetTextColor(0.65, 0.65, 0.65)

    hud:SetScript("OnDragStart", function(self)
        if APM.db.hudLocked then return end
        self.dragging = true
        APM:UpdateDragHint()
        self:StartMoving()
    end)

    hud:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self.dragging = false
        APM:UpdateDragHint()
        SavePosition(self)
    end)

    hud:SetScript("OnEnter", function(self)
        self.hovered = true
        APM:UpdateDragHint()
        HUDTooltip(self)
    end)

    hud:SetScript("OnLeave", function(self)
        self.hovered = false
        APM:UpdateDragHint()
        GameTooltip:Hide()
    end)

    hud:SetScript("OnMouseUp", function(_, button)
        if button == "RightButton" then
            APM:ShowContextMenu(hud)
        end
    end)

    hud:SetScript("OnUpdate", function(self, elapsed)
        self.acc = (self.acc or 0) + elapsed
        if self.acc < REFRESH_INTERVAL then return end
        self.acc = 0
        APM:RefreshHUD()
    end)

    RestorePosition(hud)
    return hud
end

-- ── Context menu ─────────────────────────────────────────────────────────────

function APM:ShowContextMenu(owner)
    if not MenuUtil or not MenuUtil.CreateContextMenu then
        self:Print("right-click menu unavailable, use |cffffff00/apm|r instead.")
        return
    end

    local ok, err = pcall(MenuUtil.CreateContextMenu, owner, function(_, root)
        root:CreateTitle(self.NAME)

        root:CreateCheckbox("Lock position",
            function() return self.db.hudLocked end,
            function()
                self.db.hudLocked = not self.db.hudLocked
                self:ApplyHUDSettings()
            end)

        root:CreateCheckbox("Background",
            function() return self.db.hudBackground end,
            function()
                self.db.hudBackground = not self.db.hudBackground
                self:ApplyHUDSettings()
            end)

        root:CreateCheckbox("Show the label",
            function() return self.db.hudShowLabel end,
            function()
                self.db.hudShowLabel = not self.db.hudShowLabel
                self:ApplyHUDSettings()
            end)

        root:CreateCheckbox("Show the second figure",
            function() return self.db.hudShowAverage end,
            function()
                self.db.hudShowAverage = not self.db.hudShowAverage
                self:ApplyHUDSettings()
            end)

        root:CreateDivider()

        local big = root:CreateButton("Big number")
        big:CreateRadio("Live, the rolling window",
            function() return self.db.hudDisplayMode == "live" end,
            function() self:SetDisplayMode("live") end)
        big:CreateRadio("Average of the fight so far",
            function() return self.db.hudDisplayMode == "average" end,
            function() self:SetDisplayMode("average") end)

        root:CreateDivider()

        local colour = root:CreateButton("Colour")
        colour:CreateButton("Pick a colour", function() self:OpenColorPicker() end)
        colour:CreateRadio("Single colour",
            function() return self.db.colorMode == "static" end,
            function() self:SetColorMode("static") end)
        colour:CreateRadio("Class colour",
            function() return self.db.colorMode == "class" end,
            function() self:SetColorMode("class") end)
        colour:CreateRadio("By how high it is",
            function() return self.db.colorMode == "threshold" end,
            function() self:SetColorMode("threshold") end)

        root:CreateDivider()
        root:CreateButton("Timeline of this fight", function()
            self:ToggleHistory(true)
            self:ShowTimelineFor(nil)
        end)
        root:CreateButton("Fight history", function() self:ToggleHistory() end)
        root:CreateButton("Settings", function() self:OpenSettings() end)
        root:CreateButton("Hide the display", function() self:ToggleHUD(false) end)
    end)

    if not ok then
        self:Print("|cffff4444menu error:|r %s", tostring(err))
    end
end

-- ── Colour picker ────────────────────────────────────────────────────────────

function APM:OpenColorPicker()
    local c = self.db.color
    local old = { r = c.r, g = c.g, b = c.b }

    local function apply(r, g, b)
        self:SetColor(r, g, b)
    end

    local info = {
        r = c.r, g = c.g, b = c.b,
        hasOpacity = false,
        swatchFunc = function()
            local r, g, b = ColorPickerFrame:GetColorRGB()
            apply(r, g, b)
        end,
        cancelFunc = function()
            apply(old.r, old.g, old.b)
        end,
    }

    if ColorPickerFrame.SetupColorPickerAndShow then
        ColorPickerFrame:SetupColorPickerAndShow(info)
        return
    end

    -- Pre-11.0 shape of the same dialog.
    ColorPickerFrame.func       = info.swatchFunc
    ColorPickerFrame.cancelFunc = info.cancelFunc
    ColorPickerFrame.hasOpacity = false
    ColorPickerFrame:SetColorRGB(c.r, c.g, c.b)
    ColorPickerFrame:Show()
end

-- ── Minimap button ───────────────────────────────────────────────────────────

function APM:InitMinimapButton()
    local LDB = LibStub and LibStub:GetLibrary("LibDataBroker-1.1", true)
    local Icon = LibStub and LibStub:GetLibrary("LibDBIcon-1.0", true)
    if not LDB or not Icon then return end

    local data = LDB:NewDataObject(ADDON_NAME, {
        type = "data source",
        text = "0",
        icon = "Interface\\Icons\\spell_nature_bloodlust",

        OnClick = function(_, button)
            if button == "RightButton" then
                APM:OpenSettings()
            else
                APM:ToggleHistory()
            end
        end,

        OnTooltipShow = function(tooltip)
            local now = GetTime()
            tooltip:AddLine(APM.NAME, 1, 1, 1)
            tooltip:AddDoubleLine("Live", APM:FormatAPM(APM:RollingAPM(now)),
                0.8, 0.8, 0.8, 1, 1, 1)
            tooltip:AddDoubleLine("Session", APM:FormatAPM(APM:SessionAPM(now)),
                0.8, 0.8, 0.8, 1, 1, 1)
            tooltip:AddLine(" ")
            tooltip:AddLine(APM.ACTION_DEFINITION, 0.6, 0.6, 0.6, true)
            tooltip:AddLine(" ")
            tooltip:AddLine("Left-click for the fight history", 0.5, 0.5, 0.5)
            tooltip:AddLine("Right-click for settings", 0.5, 0.5, 0.5)
        end,
    })

    self.ldb = data
    Icon:Register(ADDON_NAME, data, self.db.minimap)

    -- The broker text is what other display addons show, so it gets the same
    -- throttle as the HUD rather than an update per cast.
    local ticker = CreateFrame("Frame")
    ticker.acc = 0
    ticker:SetScript("OnUpdate", function(self, elapsed)
        self.acc = self.acc + elapsed
        if self.acc < 1 then return end
        self.acc = 0
        data.text = APM:FormatAPM(APM:RollingAPM())
    end)
end

-- ── Settings panel ───────────────────────────────────────────────────────────

local function RegisterSetting(category, key, name, default, varType)
    local variable = "APMTracker_" .. key
    local ok, setting = pcall(Settings.RegisterAddOnSetting,
        category, variable, key, APM.db, varType, name, default)
    if ok and setting then return setting end
    return nil
end

local function AddCheckbox(category, key, name, tooltip, onChange)
    local setting = RegisterSetting(category, key, name,
        APM.DB_DEFAULTS[key], Settings.VarType.Boolean)
    if not setting then return end
    Settings.CreateCheckbox(category, setting, tooltip)
    setting:SetValueChangedCallback(function()
        if onChange then onChange() end
    end)
    return setting
end

local function AddSlider(category, key, name, tooltip, minV, maxV, step, onChange)
    local setting = RegisterSetting(category, key, name,
        APM.DB_DEFAULTS[key], Settings.VarType.Number)
    if not setting then return end
    local options = Settings.CreateSliderOptions(minV, maxV, step)

    -- Without a formatter the slider prints the raw value, and a step of 0.05
    -- lands on numbers like 0.45000000000000001. Whole-number sliders get no
    -- decimals at all.
    local fmt = (step and step < 1) and "%.2f" or "%.0f"
    local ok = pcall(function()
        options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right,
            function(value) return string.format(fmt, value or 0) end)
    end)
    if not ok then
        pcall(function()
            options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right)
        end)
    end
    Settings.CreateSlider(category, setting, options, tooltip)
    setting:SetValueChangedCallback(function()
        if onChange then onChange() end
    end)
    return setting
end

function APM:RegisterSettings()
    if not Settings or not Settings.RegisterVerticalLayoutCategory then return end

    local category = Settings.RegisterVerticalLayoutCategory(self.NAME)
    self.settingsCategory = category

    local function refresh() APM:ApplyHUDSettings() end

    AddCheckbox(category, "hudShown", "Show the display",
        "Show the live APM readout.", function()
            APM:UpdateHUDVisibility()
        end)

    AddCheckbox(category, "hudLocked", "Lock the display",
        "Stops the display from being dragged.", refresh)

    AddCheckbox(category, "hudBackground", "Background",
        "Draw a dark box behind the number.", refresh)

    AddCheckbox(category, "hudShowLabel", "Show the label",
        "Show the word APM next to the number.", refresh)

    AddCheckbox(category, "hudShowAverage", "Show the second figure",
        "Show the other of the two figures, small, next to the big one.",
        refresh)

    -- Which figure leads. The rolling window never stops moving, which is what
    -- makes it a live readout and also what makes it useless for comparing
    -- two pulls; the running average is the other way round.
    local modeSetting = RegisterSetting(category, "hudDisplayMode", "Big number",
        APM.DB_DEFAULTS.hudDisplayMode, Settings.VarType.String)
    if modeSetting then
        local ok = pcall(function()
            Settings.CreateDropdown(category, modeSetting, function()
                local container = Settings.CreateControlTextContainer()
                container:Add("live", "Live",
                    "The rolling window. Moves constantly, shows what you are doing right now.")
                container:Add("average", "Average",
                    "The running average of the fight so far. Settles, and can be compared between pulls.")
                return container:GetData()
            end, "The other figure is shown small beside it.")
        end)
        if ok then modeSetting:SetValueChangedCallback(refresh) end
    end

    AddCheckbox(category, "hudHideOutOfCombat", "Only show in combat",
        "Hide the display while out of combat.", function()
            APM:UpdateHUDVisibility()
        end)

    AddSlider(category, "hudFontSize", "Font size",
        "Size of the number.", 10, 48, 1, refresh)

    AddSlider(category, "hudScale", "Scale",
        "Overall size of the display.", 0.5, 3.0, 0.05, refresh)

    AddSlider(category, "hudBackgroundAlpha", "Background opacity",
        "How solid the box behind the number is.", 0, 1, 0.05, refresh)

    AddSlider(category, "rollingWindow", "Live window in seconds",
        "How far back the live number looks. Shorter reacts faster, longer is steadier.",
        3, 60, 1, refresh)

    AddSlider(category, "minFightDuration", "Shortest fight to keep",
        "Fights shorter than this are not written to the history.",
        3, 60, 1)

    AddCheckbox(category, "recordTimeline", "Record fight timelines",
        "Keep every cast of a fight so the timeline view can show the APM curve and which spell went where.")

    AddSlider(category, "maxTimelines", "Fights that keep a timeline",
        "Older fights keep their summary row but drop the detail, which is what keeps the saved file small.",
        5, 100, 5)

    -- Colour mode as a dropdown. The colour itself is picked from the
    -- right-click menu on the display, or with /apm color.
    local colorSetting = RegisterSetting(category, "colorMode", "Colour of the number",
        APM.DB_DEFAULTS.colorMode, Settings.VarType.String)
    if colorSetting then
        local ok = pcall(function()
            Settings.CreateDropdown(category, colorSetting, function()
                local container = Settings.CreateControlTextContainer()
                container:Add("static", "One colour",
                    "A fixed colour, picked with /apm color.")
                container:Add("class", "Class colour",
                    "Follow the colour of your class.")
                container:Add("threshold", "By how high it is",
                    "Red below the low threshold, green above the high one.")
                return container:GetData()
            end, "Right-click the display to pick the colour itself.")
        end)
        if ok then
            colorSetting:SetValueChangedCallback(refresh)
        end
    end

    AddSlider(category, "thresholdLow", "Low threshold",
        "Below this the number is drawn in the low colour.", 5, 120, 5, refresh)

    AddSlider(category, "thresholdHigh", "High threshold",
        "Above this the number is drawn in the high colour.", 10, 200, 5, refresh)

    Settings.RegisterAddOnCategory(category)
end

-- ── Entry point ──────────────────────────────────────────────────────────────

function APM:InitUI()
    self:BuildHUD()
    self:ApplyHUDSettings()

    local ok, err = pcall(function() self:InitMinimapButton() end)
    if not ok then
        self:Print("|cffff4444minimap error:|r %s", tostring(err))
    end
end
