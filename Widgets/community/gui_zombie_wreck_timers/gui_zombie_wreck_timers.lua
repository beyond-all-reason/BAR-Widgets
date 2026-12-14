local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name    = "Zombie Wreck Timers",
		desc    = "When the Zombies modoption is on, shows a countdown over each wreck until it reanimates. Reacts instantly when a corpse is reclaimed or resurrected. Display only.",
		author  = "SethDGamre + Egzothicki",
		date    = "August 2026",
		license = "GNU GPL, v2 or later",
		layer   = 10,
		enabled = true,
	}
end

local textSize    = 16
local heightBonus = 25
local maxDrawDist = 5500
local warnSeconds = 15

local ZOMBIE_REZ_FRAME_PARAM = "zombie_rez_frame"

-- royal purple ladder: white with plenty of time, purple as the rise nears
local COL_FAR    = { 0.95, 0.95, 0.95 } -- > 2 min
local COL_NEAR   = { 0.62, 0.44, 1.00 } -- 2..1 min
local COL_CLOSE  = { 0.47, 0.24, 0.95 } -- 60..15s
local COL_MIST   = { 0.36, 0.12, 0.85 } -- < 15s, pulsing
local COL_HIDDEN = { 0.45, 0.15, 0.90 } -- "?" for wrecks in the fog
local TIMER_ALPHA = 0.85

local gameSpeed = Game.gameSpeed
local maxDistSq = maxDrawDist * maxDrawDist
local syncInterval = gameSpeed
local touchPollInterval = 6 -- frames between tamper-detection polls (~5x per second)

local spGetFeaturePosition   = Spring.GetFeaturePosition
local spGetFeatureRulesParam = Spring.GetFeatureRulesParam
local spGetFeatureResources  = Spring.GetFeatureResources
local spGetFeatureHealth     = Spring.GetFeatureHealth
local spIsPosInLos           = Spring.IsPosInLos
local spGetGameFrame         = Spring.GetGameFrame
local spGetCameraPosition    = Spring.GetCameraPosition
local spIsGUIHidden          = Spring.IsGUIHidden
local spValidFeatureID       = Spring.ValidFeatureID
local spGetFeatureDefID      = Spring.GetFeatureDefID

local glPushMatrix = gl.PushMatrix
local glPopMatrix  = gl.PopMatrix
local glTranslate  = gl.Translate
local glBillboard  = gl.Billboard
local glText       = gl.Text
local glDepthTest  = gl.DepthTest
local glColor      = gl.Color

local floor = math.floor
local ceil = math.ceil
local max = math.max
local min = math.min
local sin   = math.sin
local abs   = math.abs
local log   = math.log
local round = math.round
local format = string.format

local tracked = {}
local trackedCount = 0

local HEAP_NAME_SUFFIX = "_heap"
local isHeapDef = {}
for featureDefID, featureDef in pairs(FeatureDefs) do
	if featureDef.customParams.category == "heaps" or featureDef.name:sub(-#HEAP_NAME_SUFFIX) == HEAP_NAME_SUFFIX then
		isHeapDef[featureDefID] = true
	end
end

-- Game state panel, fed by the game rules params the zombie gadget publishes
local TECH_LEVEL_PARAM = "zombie_tech_level"
local LAB_MULTIPLIER_PARAM = "zombie_factory_buildpower_multiplier"
local TECH_LEVEL_MIN = 0.5 -- the gadget's tech estimate range
local TECH_LEVEL_MAX = 4.5
local LAB_MULTIPLIER_MAX = 1.7 ^ 4.5 -- the gadget's lab buildpower multiplier at tech 4.5
local HEAP_DELAY_MULTIPLIER_PARAM = "zombie_heap_respawn_delay_multiplier"
local heapDelayMultiplier = 2

local PANEL_MODES = { "None", "Basic", "Advanced" }
local PANEL_OPTION_ID = "zombie_wreck_timers__panelMode"
local PANEL_ROWS = {
	tech = { label = "Tech", advancedOnly = true },
	labs = { label = "Labs" },
}
local PANEL_ROW_ORDER = { "tech", "labs" }
local PANEL_VALUE_SAMPLES = { tech = "4.5 / 4.5", labs = "10.9x / 10.9x" }

local PANEL_SIZE_FRAC = 0.98 -- element height as a fraction of the top bar height
local PANEL_ANCHOR_MARGIN = 12
local PANEL_ICON = "icons/inverted/skull.png"
local PANEL_ICON_FRAC = 0.62
local PANEL_PAD_FRAC = 0.16
local PANEL_GAP_FRAC = 0.14
local PANEL_BAR_WIDTH_FRAC = 3.0 -- in element heights
local PANEL_BAR_HEIGHT_FRAC = 0.13
local PANEL_FONT_FRAC = { [1] = 0.32, [2] = 0.28 } -- by row count
local PANEL_ROW_OFFSETS = { [1] = { 0 }, [2] = { 0.22, -0.22 } } -- in element heights from the center
local PANEL_FILL_SPEED = 4 -- bar fill eases toward its target at this rate per second
local PANEL_SKEW_SIDE_PAD_FRAC = 0.7 -- the skewed bottom cut eats into the sides, so pad them by this much of it
local PANEL_CORNER_FRAC = 0.16
local PANEL_TEXT_BASELINE_FRAC = 0.36 -- font:Print draws from the baseline, this centers the text vertically
local PANEL_FALLBACK_HEIGHT = 34 -- when there is no top bar to size against, at 1080p
local PANEL_FALLBACK_X_FRAC = 0.8
local REFERENCE_SCREEN_HEIGHT = 1080
-- bar color ramps from light to deep purple as it fills, the same ladder as the ramp indicator
local BAR_COLOR_RAMP = {
	{ 0.86, 0.74, 1.00 },
	{ 0.78, 0.60, 0.97 },
	{ 0.70, 0.46, 0.94 },
	{ 0.62, 0.33, 0.90 },
	{ 0.54, 0.22, 0.83 },
	{ 0.46, 0.12, 0.73 },
	{ 0.38, 0.05, 0.60 },
	{ 0.30, 0.00, 0.48 },
}
local TOOLTIP_NAME = "zombiewrecktimers_tech"

local CONFIG_VERSION = 2 -- settings without a version hold a "Basic" nobody picked

local panelMode = "None"
local panel = { x = 0, y = 0, w = 0, h = 34 }
local panelUserPos = nil
local panelDrag = nil
local shownFill = { tech = 0, labs = 0 }
local lastDrawClock = os.clock()
local vsx, vsy = Spring.GetViewGeometry()

local spGetGameRulesParam = Spring.GetGameRulesParam
local glTexture = gl.Texture
local glTexRect = gl.TexRect
local glRect = gl.Rect
local glGetTextWidth = gl.GetTextWidth
local glScale = gl.Scale
local glCreateList = gl.CreateList
local glCallList = gl.CallList
local glDeleteList = gl.DeleteList

local ZOMBIE_COUNT_MODES = { "No", "Numeric", "Symbolic (skulls)" }
local COUNT_MODE = { OFF = 1, NUMERIC = 2, SKULLS = 3 }
local ZOMBIE_COUNT_OPTION_ID = "zombie_wreck_timers__zombieCountMode"
local WAS_ZOMBIE_PARAM = "wasZombie"
local PACK_ZOMBIE_MODES = { hydra = true, akumu = true }
local PACK_ENABLE_PARAM = "zombie_enable_hydra"
local SUBSTITUTE_POOL_PARAM = "zombie_wraith_respawn_pool"
local PACK_SETTING_PARAMS = {
	zombie_minimum_spawns = "smallest",
	zombie_maximum_spawns = "largest",
	zombie_minimum_spawn_growth_rate = "smallestGrowthRate",
	zombie_maximum_spawn_growth_rate = "largestGrowthRate",
	zombie_bottom_band_delay = "smallestGrowthDelayMinutes",
	zombie_maximum_spawn_growth_delay = "largestGrowthDelayMinutes",
	zombie_spawn_count_cap = "cap",
}
local PACK_GROWTH_RATE_DEFAULT = 1.04
local packSettings = { -- the gadget's defaults
	smallest = 2,
	largest = 6,
	smallestGrowthRate = PACK_GROWTH_RATE_DEFAULT,
	largestGrowthRate = PACK_GROWTH_RATE_DEFAULT,
	smallestGrowthDelayMinutes = 15,
	largestGrowthDelayMinutes = 10,
	cap = 15,
}
local FRAMES_PER_MINUTE = gameSpeed * 60
local COUNT_TEXT_SIZE = textSize * 0.75
local COUNT_TEXT_OFFSET = -textSize * 0.95
local SKULL_ICON = "icons/skull.png" -- light face, dark lines
local SKULL_ICON_DARK = PANEL_ICON -- dark face, light lines
local SKULL_ROWS = { { 1 }, { 2 }, { 3 }, { 4 }, { 3, 2 } } -- skulls per row, by skull count
local SKULL_SCALE_START = 2 -- average pack size that shows 1 skull
local SKULL_SIZE_SMALLEST = 5
local SKULL_SIZE_LARGEST = 20
local SKULL_POWER_SMALLEST = 55 -- about a Grunt
local SKULL_POWER_LARGEST = 28500 -- about a Behemoth
local SKULL_GAP_FRAC = 0.15 -- in skull sizes
local SKULL_OUTLINE_FRAC = 0.06 -- in skull sizes
local SKULL_OUTLINE_OFFSETS = { { -1, -1 }, { -1, 1 }, { 1, -1 }, { 1, 1 } } -- in outline widths
local SKULL_NO_OFFSET = { { 0, 0 } }
local SKULL_TOP_OFFSET = -textSize * 0.3

local zombieCountMode = COUNT_MODE.OFF
local packSkull = {} -- wreck or heap featureDefID -> skull size and darkness, only for units that rise as a pack
local packSmallest, packLargest, packText, packSkullCount
local skullScaleEnd = SKULL_SCALE_START
local skullLists = {} -- skull count -> display lists at skull size 1, hanging from y = 0

local function skullForPower(power)
	local strength = log(power / SKULL_POWER_SMALLEST) / log(SKULL_POWER_LARGEST / SKULL_POWER_SMALLEST)
	strength = max(0, min(1, strength))
	return {
		size = SKULL_SIZE_SMALLEST + (SKULL_SIZE_LARGEST - SKULL_SIZE_SMALLEST) * strength,
		darkness = strength,
	}
end

-- reads the customParams in the gadget's order, so the same unitDef wins
local function readPackSettings()
	local packsEnabled = PACK_ZOMBIE_MODES[Spring.GetModOptions().zombies] == true
	local hasSubstitutePool = false
	for unitDefID = 1, #UnitDefs do
		local unitDef = UnitDefs[unitDefID]
		local customParams = unitDef.customParams
		for paramName, settingName in pairs(PACK_SETTING_PARAMS) do
			packSettings[settingName] = tonumber(customParams[paramName]) or packSettings[settingName]
		end
		local packOverride = tonumber(customParams[PACK_ENABLE_PARAM])
		if packOverride then
			packsEnabled = packOverride == 1
		end
		hasSubstitutePool = hasSubstitutePool or customParams[SUBSTITUTE_POOL_PARAM] ~= nil

		local wreckDef = unitDef.speed > 0 and FeatureDefNames[unitDef.corpse]
		if wreckDef then
			local skull = skullForPower(unitDef.power)
			packSkull[wreckDef.id] = skull
			local heapDef = isHeapDef[wreckDef.deathFeatureID] and FeatureDefs[wreckDef.deathFeatureID]
				or FeatureDefNames[unitDef.name .. HEAP_NAME_SUFFIX]
			if heapDef then
				packSkull[heapDef.id] = skull
			end
		end
	end

	packSettings.smallest = max(1, floor(packSettings.smallest))
	packSettings.largest = max(packSettings.smallest, floor(packSettings.largest))
	packSettings.cap = max(packSettings.largest, floor(packSettings.cap))
	packSettings.smallestGrowthDelayMinutes = max(0, packSettings.smallestGrowthDelayMinutes)
	packSettings.largestGrowthDelayMinutes = max(0, packSettings.largestGrowthDelayMinutes)
	if packSettings.smallestGrowthRate <= 0 then
		packSettings.smallestGrowthRate = PACK_GROWTH_RATE_DEFAULT
	end
	if packSettings.largestGrowthRate <= 0 then
		packSettings.largestGrowthRate = PACK_GROWTH_RATE_DEFAULT
	end

	-- with a substitute pool the gadget raises other units, so the count can't be known here
	if not packsEnabled or hasSubstitutePool then
		packSkull = {}
	end
end

-- the pack range grows with the game clock, as in the gadget's getSmallestPack and getSpawnCountMaximum
local function packRangeAt(minutes)
	local settings = packSettings
	local largestGrowthMinutes = max(0, minutes - settings.largestGrowthDelayMinutes)
	local largest = min(settings.cap, round(settings.largest * settings.largestGrowthRate ^ largestGrowthMinutes))
	local smallestGrowthMinutes = max(0, minutes - settings.smallestGrowthDelayMinutes)
	local smallest = min(round(settings.smallest * settings.smallestGrowthRate ^ smallestGrowthMinutes), largest)
	return smallest, largest
end

-- the skull scale ends at the average pack of the minute the largest pack reaches the cap
local function getSkullScaleEnd()
	local settings = packSettings
	if settings.largestGrowthRate > 1 and settings.largest < settings.cap then
		local growthMinutes = log(settings.cap / settings.largest) / log(settings.largestGrowthRate)
		local smallest, largest = packRangeAt(settings.largestGrowthDelayMinutes + growthMinutes)
		return (smallest + largest) / 2
	end

	if settings.smallestGrowthRate > 1 then
		return settings.largest -- the smallest pack grows until it meets the largest
	end

	return (settings.smallest + settings.largest) / 2
end

local function updatePackRange(frame)
	local smallest, largest = packRangeAt(frame / FRAMES_PER_MINUTE)
	if smallest == packSmallest and largest == packLargest then
		return
	end

	packSmallest, packLargest = smallest, largest
	if smallest == largest then
		packText = format("x%d", largest)
	else
		packText = format("x%d-%d", smallest, largest)
	end

	local skullCountMax = #SKULL_ROWS
	local scaleSpan = skullScaleEnd - SKULL_SCALE_START
	if scaleSpan > 0 then
		local skullCount = ceil(((smallest + largest) / 2 - SKULL_SCALE_START) * skullCountMax / scaleSpan)
		packSkullCount = max(1, min(skullCountMax, skullCount))
	else
		packSkullCount = skullCountMax
	end
end

local function drawSkullRows(skullCount, icon, offsets)
	local rows = SKULL_ROWS[skullCount]
	local step = 1 + SKULL_GAP_FRAC
	glTexture(icon)
	for rowIndex = 1, #rows do
		local rowCount = rows[rowIndex]
		local left = -(rowCount * step - SKULL_GAP_FRAC) / 2
		local top = -(rowIndex - 1) * step
		for column = 0, rowCount - 1 do
			for offsetIndex = 1, #offsets do
				local offset = offsets[offsetIndex]
				local x = left + column * step + offset[1] * SKULL_OUTLINE_FRAC
				local y = top + offset[2] * SKULL_OUTLINE_FRAC
				glTexRect(x, y - 1, x + 1, y)
			end
		end
	end
	glTexture(false)
end

local function createSkullLists()
	for skullCount = 1, #SKULL_ROWS do
		skullLists[skullCount] = {
			outline = glCreateList(drawSkullRows, skullCount, SKULL_ICON, SKULL_OUTLINE_OFFSETS),
			light = glCreateList(drawSkullRows, skullCount, SKULL_ICON, SKULL_NO_OFFSET),
			dark = glCreateList(drawSkullRows, skullCount, SKULL_ICON_DARK, SKULL_NO_OFFSET),
		}
	end
end

local function deleteSkullLists()
	for _, lists in pairs(skullLists) do
		glDeleteList(lists.outline)
		glDeleteList(lists.light)
		glDeleteList(lists.dark)
	end
	skullLists = {}
end

-- the dark skull is faded in over the light one, so the face darkens while its lines light up
local function drawSkulls(skull, r, g, b, alpha)
	local lists = skullLists[packSkullCount]
	glTranslate(0, SKULL_TOP_OFFSET, 0)
	glScale(skull.size, skull.size, 1)
	glColor(0, 0, 0, alpha)
	glCallList(lists.outline)
	glColor(r, g, b, alpha)
	glCallList(lists.light)
	if skull.darkness > 0 then
		glColor(r, g, b, alpha * skull.darkness)
		glCallList(lists.dark)
	end
end

local function untrackFeature(featureID)
	if tracked[featureID] then
		tracked[featureID] = nil
		trackedCount = trackedCount - 1
	end
end

local function tryAddFeature(featureID, knownCreation)
	if tracked[featureID] then
		return
	end

	local spawnFrame = spGetFeatureRulesParam(featureID, ZOMBIE_REZ_FRAME_PARAM)
	if not spawnFrame then
		return
	end

	local x, y, z = spGetFeaturePosition(featureID)
	if not x then
		return
	end

	local data = {
		spawnFrame = spawnFrame,
		x = x,
		y = y,
		z = z,
		hidden = false,
	}
	-- seen from birth: the param minus now is this corpse's exact full delay,
	-- which is what the gadget re-arms to when the corpse gets touched
	if knownCreation then
		local frame = spGetGameFrame()
		if spawnFrame > frame then
			data.delayFrames = spawnFrame - frame
		end
	end
	local featureDefID = spGetFeatureDefID(featureID)
	data.skull = packSkull[featureDefID]
	data.wasZombie = spGetFeatureRulesParam(featureID, WAS_ZOMBIE_PARAM) == 1
	if isHeapDef[featureDefID] then
		data.isHeap = true
		-- a heap's timer runs until it turns into a wreck, which then waits its own delay
		if data.delayFrames and heapDelayMultiplier > 0 then
			data.wreckDelayFrames = floor(data.delayFrames / heapDelayMultiplier)
		end
	end
	tracked[featureID] = data
	trackedCount = trackedCount + 1
end

local function syncTrackedFeature(featureID, data, frame)
	local spawnFrame = spGetFeatureRulesParam(featureID, ZOMBIE_REZ_FRAME_PARAM)

	if not spawnFrame or not spValidFeatureID(featureID) then
		-- unreadable: gone for real (we can see the spot), or just fogged
		if spIsPosInLos(data.x, data.y, data.z) then
			untrackFeature(featureID)
		else
			data.hidden = true -- timer may get reset unseen: show "?"
		end
		return
	end

	local x, y, z = spGetFeaturePosition(featureID)
	if not x then
		if spIsPosInLos(data.x, data.y, data.z) then
			untrackFeature(featureID)
		else
			data.hidden = true
		end
		return
	end

	if frame > spawnFrame + gameSpeed then
		untrackFeature(featureID)
		return
	end

	if data.spawnFrame ~= spawnFrame then
		data.displaySec = nil
		data.predictedFrame = nil -- the gadget published the real reset; it wins
	end

	if data.hidden then
		data.lastMetal = nil -- fog gap: reseed before trusting change detection
	end
	data.hidden = false
	data.spawnFrame = spawnFrame
	data.wasZombie = spGetFeatureRulesParam(featureID, WAS_ZOMBIE_PARAM) == 1
	data.x = x
	data.y = y
	data.z = z
end

-- The gadget postpones the spawn to (last touch + full delay) whenever a build
-- step hits the corpse, but only publishes the new frame once the old one
-- expires. Reclaim and resurrect progress are visible on screen, so watch them
-- and predict the reset instantly; the published value reconciles it later.
local function pollTampering(frame)
	for featureID, data in pairs(tracked) do
		if not data.hidden and data.delayFrames then
			local metal, _, _, _, reclaimLeft = spGetFeatureResources(featureID)
			if metal then
				local _, _, rezProgress = spGetFeatureHealth(featureID)
				reclaimLeft = reclaimLeft or 1
				rezProgress = rezProgress or 0
				if data.lastMetal and (abs(metal - data.lastMetal) > 0.01
					or abs(reclaimLeft - data.lastReclaimLeft) > 0.0001
					or abs(rezProgress - data.lastRezProgress) > 0.0001) then
					data.predictedFrame = frame + data.delayFrames
				end
				data.lastMetal = metal
				data.lastReclaimLeft = reclaimLeft
				data.lastRezProgress = rezProgress
			end
		end
	end
end

local function getDisplayText(data, remainingSec)
	if data.displaySec == remainingSec then
		return data.text
	end

	local text
	if remainingSec >= 60 then
		text = format("%d:%02d", floor(remainingSec / 60), remainingSec % 60)
	else
		text = format("%d", remainingSec)
	end
	if data.isHeap and not data.wreckDelayFrames then
		text = text .. "+"
	end

	data.displaySec = remainingSec
	data.text = text
	return text
end

local function getPanelFont()
	return WG["fonts"] and WG["fonts"].getFont and WG["fonts"].getFont(2)
end

local function panelTextWidth(text, fontSize)
	local font = getPanelFont()
	return ((font and font:GetTextWidth(text)) or glGetTextWidth(text) or 0) * fontSize
end

local function readHeapDelayMultiplier()
	for _, unitDef in pairs(UnitDefs) do
		heapDelayMultiplier = tonumber(unitDef.customParams[HEAP_DELAY_MULTIPLIER_PARAM]) or heapDelayMultiplier
	end
end

local function isAdvanced()
	return panelMode == "Advanced"
end

local function visibleRows()
	local rows = {}
	for i = 1, #PANEL_ROW_ORDER do
		local key = PANEL_ROW_ORDER[i]
		if isAdvanced() or not PANEL_ROWS[key].advancedOnly then
			rows[#rows + 1] = key
		end
	end
	return rows
end

local function updatePanel()
	local topbar = WG["topbar"]
	local topbarPos = topbar and topbar.GetPosition and topbar.GetPosition()
	local freeArea = topbar and topbar.GetFreeArea and topbar.GetFreeArea()
	local s
	if topbarPos and freeArea then
		local barHeight = vsy - topbarPos[2]
		s = floor(barHeight * PANEL_SIZE_FRAC)
		panel.y = floor(topbarPos[2] + (barHeight - s) * 0.5)
		local baseX = freeArea[1]
		for _, name in ipairs({ "converter_usage", "energy_conversion_meter" }) do
			local other = WG[name] and WG[name].GetPosition and WG[name].GetPosition()
			if other and other[3] and other[3] > baseX then
				baseX = other[3]
			end
		end
		panel.x = floor(baseX + PANEL_ANCHOR_MARGIN)
	else
		s = floor(PANEL_FALLBACK_HEIGHT * max(0.7, vsy / REFERENCE_SCREEN_HEIGHT))
		panel.y = vsy - s - 4
		panel.x = floor(vsx * PANEL_FALLBACK_X_FRAC)
	end
	panel.h = s

	local skewConfig = topbar and topbar.GetSkewConfig and topbar.GetSkewConfig()
	panel.skew = (skewConfig and skewConfig.useSkew)
			and { blx = s * skewConfig.skewTan, brx = -(s * skewConfig.skewTan) }
		or nil
	local sidePad = panel.skew and floor(s * skewConfig.skewTan * PANEL_SKEW_SIDE_PAD_FRAC) or 0
	panel.rows = visibleRows()
	local rowCount = #panel.rows
	panel.pad = max(3, floor(s * PANEL_PAD_FRAC)) + sidePad
	panel.gap = floor(s * PANEL_GAP_FRAC)
	panel.icon = floor(s * PANEL_ICON_FRAC)
	panel.font = s * (PANEL_FONT_FRAC[rowCount] or PANEL_FONT_FRAC[2])
	panel.rowOffsets = PANEL_ROW_OFFSETS[rowCount] or PANEL_ROW_OFFSETS[2]
	panel.labelWidth = 0
	panel.valueWidth = 0
	for i = 1, rowCount do
		local key = panel.rows[i]
		panel.labelWidth = max(panel.labelWidth, ceil(panelTextWidth(PANEL_ROWS[key].label, panel.font)))
		if isAdvanced() then
			local sampleWidth = ceil(panelTextWidth(PANEL_VALUE_SAMPLES[key], panel.font))
			panel.valueWidth = max(panel.valueWidth, sampleWidth)
		end
	end
	panel.barWidth = floor(s * PANEL_BAR_WIDTH_FRAC)
	panel.barHeight = max(2, floor(s * PANEL_BAR_HEIGHT_FRAC))
	panel.w = panel.pad + panel.icon + panel.gap + panel.labelWidth + panel.gap + panel.barWidth + panel.pad
	if isAdvanced() then
		panel.w = panel.w + panel.gap + panel.valueWidth
	end

	if panelUserPos then
		panel.x = floor(max(0, min(panelUserPos[1] * vsx, vsx - panel.w)))
		panel.y = floor(max(0, min(panelUserPos[2] * vsy, vsy - panel.h)))
	end
end

local function readTechState()
	local techLevel = spGetGameRulesParam(TECH_LEVEL_PARAM)
	if not techLevel then
		return nil
	end
	return techLevel, spGetGameRulesParam(LAB_MULTIPLIER_PARAM) or 1
end

local function panelShown()
	return panelMode ~= "None" and readTechState() ~= nil
end

local function drawPanelElement()
	local flowDraw = WG.FlowUI and WG.FlowUI.Draw
	local x1, y1, x2, y2 = panel.x, panel.y, panel.x + panel.w, panel.y + panel.h
	if flowDraw and flowDraw.Element then
		flowDraw.Element(x1, y1, x2, y2, 1, 1, 1, 1, 1, 1, 1, 1, nil, nil, nil, nil, nil, panel.skew)
	elseif flowDraw and flowDraw.RectRound then
		local corner = floor(panel.h * PANEL_CORNER_FRAC)
		flowDraw.RectRound(x1, y1, x2, y2, corner, 1, 1, 1, 1, { 0, 0, 0, 0.62 }, { 0.14, 0.14, 0.14, 0.62 })
	else
		glColor(0, 0, 0, 0.55)
		glRect(x1, y1, x2, y2)
	end
end

local function drawPanelText(text, x, y, fontSize)
	local font = getPanelFont()
	if font then
		font:Begin()
		font:SetTextColor(0.9, 0.9, 0.9, 0.95)
		font:SetOutlineColor(0, 0, 0, 1)
		font:Print(text, x, y - fontSize * PANEL_TEXT_BASELINE_FRAC, fontSize, "o")
		font:End()
	else
		glColor(0.9, 0.9, 0.9, 0.95)
		glText(text, x, y, fontSize, "vo")
	end
end

local function rampColor(fill)
	local steps = #BAR_COLOR_RAMP
	local position = 1 + max(0, min(1, fill)) * (steps - 1)
	local lower = BAR_COLOR_RAMP[floor(position)]
	local upper = BAR_COLOR_RAMP[min(steps, floor(position) + 1)]
	local t = position - floor(position)
	return lower[1] + (upper[1] - lower[1]) * t, lower[2] + (upper[2] - lower[2]) * t, lower[3] + (upper[3] - lower[3]) * t
end

local function drawPanelBar(x, y, fill)
	local half = panel.barHeight / 2
	glColor(0, 0, 0, 0.5)
	glRect(x, y - half, x + panel.barWidth, y + half)
	if fill > 0 then
		local r, g, b = rampColor(fill)
		glColor(r, g, b, 0.95)
		glRect(x, y - half, x + panel.barWidth * fill, y + half)
	end
end

local function panelTooltip(techLevel, labMultiplier)
	return format(
		"Zombie tech %.1f of %.1f, estimated from the strongest team's army\n"
			.. "Zombie lab build speed %.1fx, cap %.1fx at tech %.1f",
		techLevel,
		TECH_LEVEL_MAX,
		labMultiplier,
		LAB_MULTIPLIER_MAX,
		TECH_LEVEL_MAX
	)
end

local function drawGameStatePanel()
	local techLevel, labMultiplier = readTechState()
	if panelMode == "None" or not techLevel then
		return
	end
	updatePanel()

	local now = os.clock()
	local ease = min(1, (now - lastDrawClock) * PANEL_FILL_SPEED)
	lastDrawClock = now
	local targetFill = {
		tech = (techLevel - TECH_LEVEL_MIN) / (TECH_LEVEL_MAX - TECH_LEVEL_MIN),
		labs = (labMultiplier - 1) / (LAB_MULTIPLIER_MAX - 1),
	}
	local values = {
		tech = format("%.1f / %.1f", techLevel, TECH_LEVEL_MAX),
		labs = format("%.1fx / %.1fx", labMultiplier, LAB_MULTIPLIER_MAX),
	}
	for key, target in pairs(targetFill) do
		target = max(0, min(1, target))
		shownFill[key] = shownFill[key] + (target - shownFill[key]) * ease
	end

	drawPanelElement()

	local s = panel.h
	local cy = panel.y + s * 0.5
	local iconX = panel.x + panel.pad
	local half = panel.icon / 2
	local iconR, iconG, iconB = rampColor(shownFill.labs)
	glColor(iconR, iconG, iconB, 1)
	glTexture(PANEL_ICON)
	glTexRect(iconX, cy - half, iconX + panel.icon, cy + half)
	glTexture(false)

	local labelX = iconX + panel.icon + panel.gap
	local barX = labelX + panel.labelWidth + panel.gap
	local valueX = barX + panel.barWidth + panel.gap
	for i = 1, #panel.rows do
		local key = panel.rows[i]
		local rowY = cy + panel.rowOffsets[i] * s
		drawPanelText(PANEL_ROWS[key].label, labelX, rowY, panel.font)
		drawPanelBar(barX, rowY, shownFill[key])
		if isAdvanced() then
			drawPanelText(values[key], valueX, rowY, panel.font)
		end
	end
	glColor(1, 1, 1, 1)

	if WG["tooltip"] and WG["tooltip"].AddTooltip then
		WG["tooltip"].AddTooltip(
			TOOLTIP_NAME,
			{ panel.x, panel.y, panel.x + panel.w, panel.y + panel.h },
			panelTooltip(techLevel, labMultiplier),
			nil,
			"Zombies"
		)
	end
end

local function panelModeIndex()
	for i = 1, #PANEL_MODES do
		if PANEL_MODES[i] == panelMode then
			return i
		end
	end
	return 1
end

local function registerOptions()
	if not (WG["options"] and WG["options"].addOptions) then
		return
	end
	WG["options"].addOptions({
		{
			id = PANEL_OPTION_ID,
			widgetname = "Zombie Wreck Timers",
			name = "Zombie game state panel",
			description = "Top bar panel with the zombies' current tech state.\nBasic: a bar for how fast zombie labs build.\nAdvanced: adds the tech estimate and the numbers.\nDrag the panel to move it.",
			type = "select",
			options = PANEL_MODES,
			value = panelModeIndex(),
			onchange = function(_, value)
				panelMode = PANEL_MODES[value] or panelMode
			end,
		},
		{
			id = ZOMBIE_COUNT_OPTION_ID,
			widgetname = "Zombie Wreck Timers",
			name = "Show how many zombies",
			description = "In Hydra and Akumu, shows under each timer how many zombies the wreck can raise.\nNumeric: the range the game picks from right now.\nSymbolic: 1 to 5 skulls, more as packs grow toward the lobby's biggest. Stronger units get bigger, darker skulls.\nWrecks that raise a single zombie show nothing.",
			type = "select",
			options = ZOMBIE_COUNT_MODES,
			value = zombieCountMode,
			onchange = function(_, value)
				zombieCountMode = ZOMBIE_COUNT_MODES[value] and value or zombieCountMode
			end,
		},
	})
end

local function unregisterOptions()
	if WG["options"] and WG["options"].removeOptions then
		WG["options"].removeOptions({ PANEL_OPTION_ID, ZOMBIE_COUNT_OPTION_ID })
	end
end

function widget:Initialize()
	local zombies = Spring.GetModOptions().zombies
	if not zombies or zombies == "disabled" then
		widgetHandler:RemoveWidget(self)
		return
	end

	registerOptions()
	readHeapDelayMultiplier()
	readPackSettings()
	skullScaleEnd = getSkullScaleEnd()
	updatePackRange(spGetGameFrame())
	createSkullLists()

	-- corpses found at game start were queued this frame, so their delay is
	-- exact too; after a mid-game /luaui reload it is unknown -> no prediction
	local knownCreation = spGetGameFrame() <= 1
	for _, featureID in ipairs(Spring.GetAllFeatures()) do
		tryAddFeature(featureID, knownCreation)
	end
end

function widget:FeatureCreated(featureID, allyTeamID)
	tryAddFeature(featureID, true)
end

function widget:FeatureDestroyed(featureID)
	untrackFeature(featureID)
end

function widget:GameFrame(frame)
	if frame % touchPollInterval == 2 then
		pollTampering(frame)
	end

	if frame % syncInterval ~= 11 then
		return
	end

	updatePackRange(frame)
	for featureID, data in pairs(tracked) do
		syncTrackedFeature(featureID, data, frame)
	end
end

function widget:DrawWorld()
	if trackedCount == 0 or spIsGUIHidden() then
		return
	end

	local frame = spGetGameFrame()
	local camX, camY, camZ = spGetCameraPosition()
	local showPacks = zombieCountMode ~= COUNT_MODE.OFF and packLargest > 1

	glDepthTest(false)
	for featureID, data in pairs(tracked) do
		local dx = data.x - camX
		local dy = data.y - camY
		local dz = data.z - camZ
		if (dx * dx + dy * dy + dz * dz) < maxDistSq then
			local text, r, g, b, a

			if data.hidden then
				-- out of sight: the timer may have been reset unseen
				text = "?"
				r, g, b = COL_HIDDEN[1], COL_HIDDEN[2], COL_HIDDEN[3]
				a = TIMER_ALPHA
			else
				local spawnFrame = data.spawnFrame
				if data.predictedFrame and data.predictedFrame > spawnFrame then
					spawnFrame = data.predictedFrame
				end
				local remainingFrames = spawnFrame - frame
				if remainingFrames >= 0 then
					remainingFrames = remainingFrames + (data.wreckDelayFrames or 0)
					local remainingSec = floor(remainingFrames / gameSpeed)
					text = getDisplayText(data, remainingSec)

					local c = COL_FAR
					a = TIMER_ALPHA
					if remainingSec < warnSeconds then
						c = COL_MIST
						a = 0.6 + 0.4 * sin(frame * 0.35)
					elseif remainingSec < 60 then
						c = COL_CLOSE
					elseif remainingSec < 120 then
						c = COL_NEAR
					end
					r, g, b = c[1], c[2], c[3]
					if not spIsPosInLos(data.x, data.y, data.z) then
						a = a * 0.6
					end
				end
			end

			if text then
				glPushMatrix()
				glTranslate(data.x, data.y + heightBonus, data.z)
				glBillboard()
				glColor(r, g, b, a)
				glText(text, 0, 0, textSize, "con")
				local skull = data.skull
				if showPacks and skull and not data.wasZombie and not data.hidden then
					if zombieCountMode == COUNT_MODE.NUMERIC then
						glColor(r, g, b, a)
						glText(packText, 0, COUNT_TEXT_OFFSET, COUNT_TEXT_SIZE, "con")
					else
						drawSkulls(skull, r, g, b, min(1, a / TIMER_ALPHA))
					end
				end
				glPopMatrix()
			end
		end
	end
	glColor(1, 1, 1, 1)
	glDepthTest(true)
end

function widget:Shutdown()
	unregisterOptions()
	deleteSkullLists()
	if WG["tooltip"] and WG["tooltip"].RemoveTooltip then
		WG["tooltip"].RemoveTooltip(TOOLTIP_NAME)
	end
end

function widget:GetConfigData()
	return {
		panelUserPos = panelUserPos,
		panelMode = panelMode,
		zombieCountMode = zombieCountMode,
		configVersion = CONFIG_VERSION,
	}
end

function widget:SetConfigData(data)
	local pos = data and data.panelUserPos
	if type(pos) == "table" and tonumber(pos[1]) and tonumber(pos[2]) then
		panelUserPos = { pos[1], pos[2] }
	end
	local mode = data and data.panelMode
	if mode == "Basic" and not data.configVersion then
		mode = nil
	end
	for i = 1, #PANEL_MODES do
		if PANEL_MODES[i] == mode then
			panelMode = mode
		end
	end
	local savedCountMode = data and data.zombieCountMode
	if ZOMBIE_COUNT_MODES[savedCountMode] then
		zombieCountMode = savedCountMode
	end
end

function widget:ViewResize()
	vsx, vsy = Spring.GetViewGeometry()
	updatePanel()
end

function widget:MousePress(mx, my, button)
	if button ~= 1 or spIsGUIHidden() or not panelShown() then
		return false
	end
	if mx >= panel.x and mx <= panel.x + panel.w and my >= panel.y and my <= panel.y + panel.h then
		panelDrag = { mx - panel.x, my - panel.y }
		return true
	end
	return false
end

function widget:MouseMove(mx, my)
	if panelDrag then
		panelUserPos = { (mx - panelDrag[1]) / vsx, (my - panelDrag[2]) / vsy }
		return true
	end
end

function widget:MouseRelease()
	panelDrag = nil
	return false
end

function widget:DrawScreen()
	if spIsGUIHidden() then
		return
	end
	drawGameStatePanel()
end
