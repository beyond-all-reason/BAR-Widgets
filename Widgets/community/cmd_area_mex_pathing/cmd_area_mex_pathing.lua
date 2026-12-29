local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Area Mex Pathing",
		desc = "Draw a line to build metal extractors along it, on a fast route. Improves the area mex command.",
		author = "Nixha",
		date = "December 29, 2026",
		version = "1.0.0",
		license = "GNU GPL, v2 or later",
		layer = 0, -- after the resource spot API at -1, and before BAR's Area Mex at 1
		enabled = true,
		control = true, -- gives orders, so it follows the game's rule on that
	}
end

-- BAR's own Area Mex stays on: the button, hotkey and menus are its. This widget handles the order before that one
-- sees it. If this one is off, fails or is not allowed, area mex works as usual.
--
-- orderSpots, planPlacements and the functions they use are from BAR's luaui/Widgets/cmd_area_mex.lua at 901ff2549,
-- by Hobo Joe, Google Frog, NTG, Chojin, Doo, Floris, Tarte, Baldric and eun-ice. BAR's plan is one of those that
-- are compared, so that this widget only does otherwise when it expects to be faster.

local CMD_AREA_MEX = GameCMD.AREA_MEX

local spGetActiveCommand = Spring.GetActiveCommand
local spGetUnitCommands = Spring.GetUnitCommands
local spGetMapDrawMode = Spring.GetMapDrawMode
local spGetUnitPosition = Spring.GetUnitPosition
local spSendCommands = Spring.SendCommands
local taremove = table.remove

local isMetalShown, wasLosShown = false, false
local selectedMex
local pickMexType ---@type function? BAR's own, see watchMexType
local wasActive = false
local selectedUnits = {} ---@type UnitID[]
local mexConstructors = {} ---@type table<UnitID, ResourceSpotConstructor?>
local mexBuildings
local metalSpots

local metalMap = false

---The menus tell BAR's Area Mex which extractor was picked. This listens in, and passes it on.
local function setAreaMexType(uDefID)
	selectedMex = -uDefID
	if pickMexType then
		pickMexType(uDefID)
	end
end

local function watchMexType()
	local areaMex = WG.areamex -- set after this widget starts, and again when BAR's is switched off and on
	if areaMex and areaMex.setAreaMexType and areaMex.setAreaMexType ~= setAreaMexType then
		pickMexType = areaMex.setAreaMexType
		areaMex.setAreaMexType = setAreaMexType
	end
end

---Gets the position of the last command in a unit's queue, or nil if the queue is empty
---@param unitID UnitID
---@return number|nil x
---@return number|nil z
local function getLastQueuedPosition(unitID)
	local queue = spGetUnitCommands(unitID, -1)
	if queue and #queue > 0 then
		local lastCmd = queue[#queue]
		if lastCmd.params and #lastCmd.params >= 3 then
			return lastCmd.params[1], lastCmd.params[3]
		end
	end
	return nil, nil
end

---Finds all builders among selected units that can make the specified building, and gets their average position.
---When useQueueEnd is true, uses the position of the last queued command instead of the unit's current position.
---@param units table selected units
---@param constructorIds table<UnitID, ResourceSpotConstructor?> All mex constructors
---@param buildingId UnitDefID Specific mex that we want to build
---@param useQueueEnd boolean Whether to use the end-of-queue position (for shift-queuing)
---@return { x: number, z: number, unitID: UnitID? }?
local function getAvgPositionOfValidBuilders(units, constructorIds, buildingId, useQueueEnd)
	-- Add highest producing constructors to mainBuilders table + give guard orders to "inferior" constructors
	local builderCount = 0
	local builderID
	local tX, tZ = 0.0, 0.0
	for i = 1, #units do
		local id = units[i]
		local constructor = constructorIds[id]
		if constructor then
			-- iterate over constructor options to see if it can make the chosen extractor
			for _, buildable in pairs(constructor.building) do
				if -buildable == buildingId then -- assume that it's a valid extractor based on previous steps
					local x, z
					if useQueueEnd then
						x, z = getLastQueuedPosition(id)
					end
					if not x then
						local _
						x, _, z = spGetUnitPosition(id)
					end
					if x and z then
						tX, tZ = tX + x, tZ + z
						builderCount = builderCount + 1
						builderID = id
					end
				end
			end
		end
	end

	if builderCount == 0 then
		return
	end
	return { x = tX / builderCount, z = tZ / builderCount, unitID = builderCount == 1 and builderID or nil }
end

---Get all mex spots in an area
---@param x number
---@param z number
---@param radius number
---@return table Array of spots within the specified area
local function getSpotsInArea(x, z, radius)
	local validSpots = {}

	for i = 1, #metalSpots do
		local spot = metalSpots[i]
		local dist = math.distance2dSquared(x, z, spot.x, spot.z)
		if dist < radius * radius then
			validSpots[#validSpots + 1] = spot
		end
	end
	return validSpots
end

local function getAreaSpots(x, z, radius)
	local spots = getSpotsInArea(x, z, radius)
	if WG.skip_allied_upgrade then
		return WG.skip_allied_upgrade.filterOutAlliedSpots(spots, mexBuildings)
	end
	return spots
end

local function getSpotBuildOptions(spot, mex, facing, shift)
	if not (shift and WG.resource_spot_builder.SpotHasExtractorQueued(spot)) then
		return WG.resource_spot_builder.GetExtractorBuildOptions(spot, mex, facing)
	end
end

local function orderSpots(spots, start, mex, facing, shift)
	local pending, route = {}, {}
	for _, spot in ipairs(spots) do
		local positions, owner = getSpotBuildOptions(spot, mex, facing, shift)
		if positions and positions[1] then
			pending[#pending + 1] = {
				spot = spot,
				positions = positions,
				owner = owner,
				placement = math.getClosestPosition(spot.x, spot.z, positions),
				remaining = {},
			}
		end
	end

	local from = start
	while #pending > 0 do
		local bestIndex, bestScore = 1, math.huge
		for i, site in ipairs(pending) do
			local spot = site.spot
			local score = math.distance2dSquared(from.x, from.z, spot.x, spot.z) / spot.worth
			if score < bestScore then
				bestIndex, bestScore = i, score
			end
		end
		local site = taremove(pending, bestIndex)
		route[#route + 1] = site
		from = site.spot
	end
	return route
end

local function distance(a, b)
	return math.sqrt(math.distance2dSquared(a.x, a.z, b.x, b.z))
end

--------------------------------------------------------------------------------
-- Route planning
--
-- orderSpots above gives upstream's route: always the next spot with the least distance² / worth, in a
-- straight line. This part looks for the route that makes the extractors start earning soonest, using the
-- engine's own paths. A route's cost is the sum over its spots of worth * time finished.
--------------------------------------------------------------------------------

local EXACT_MAX_SITES = 9 -- up to here every order is considered; the work doubles with each spot
local MAX_PATH_QUERIES = 400
local PATH_BUDGET_MS = 40 -- a typical area needs 1 to 7 ms
local LARGE_PATH_BUDGET_MS = 80 -- for areas with more than EXACT_MAX_SITES spots
local SEARCH_BUDGET_MS = 30 -- only reached with dozens of spots
local LARGE_SEARCH_BUDGET_MS = 50 -- for areas with more than EXACT_MAX_SITES spots, before the above
local MAX_SHAKES = 60 -- more than this rarely finds anything
local MAX_RUN = 3
local BACKTRACK_FREE = 400 -- how far back along a drawn line is still fine
local BACKTRACK_COST = 20 -- what each elmo further back counts for: hardly ever worth it, but not forbidden
local REACH_SLACK = 24 -- paths end on a coarse grid
local STOP_DELAY = 0.3 -- seconds it keeps going once in build range; measured, as is the next
local LEG_OVERHEAD = 1.2 -- seconds lost to starting and stopping
local WADE_DEPTH = 4 -- up to here water does not slow units down, from gamedata/movedefs.lua
local TERRAIN_STEP = 48 -- how often slope and water are looked at along a path
local GATE = 200 -- how far from the ends of a path around an obstacle its direction is taken, at most
local MAX_CANDIDATES = 8 -- orders that are walked through with real paths before choosing one
local MAX_CHECK_QUERIES = 200
local WHOLE_MAX_SITES = 30 -- above this only one order is checked, with the quickest way to choose placements
local DETOUR = 1.05 -- longer than the straight line by this much counts as going around something

local function elapsedMs(timer)
	return Spring.DiffTimers(Spring.GetTimer(), timer, true)
end

---@return number radius that build range is measured to, as the engine does it
local function getMexRadius(mex)
	local radius = UnitDefs[mex].buildeeBuildRadius or -1
	if radius < 0 then
		local dimensions = Spring.GetUnitDefDimensions(mex)
		radius = dimensions and dimensions.radius or 0
	end
	return radius
end

---Selected builders that can make the extractor, grouped by how they move: what a bot can climb, a vehicle may have
---to go around, and a plane flies over. Each group starts from its builder nearest to its average position: that is
---somewhere a builder really is, while the average itself can be on a cliff or in the sea.
local function getBuilderGroups(mex, useQueueEnd)
	local groups, byMove = {}, {}
	for i = 1, #selectedUnits do
		local id = selectedUnits[i]
		local constructor = mexConstructors[id]
		local canBuild = false
		for _, buildable in pairs(constructor and constructor.building or {}) do
			canBuild = canBuild or -buildable == mex
		end
		local defID = canBuild and Spring.GetUnitDefID(id)
		local def = defID and UnitDefs[defID]
		if def and def.speed > 0 then
			local x, z, _
			if useQueueEnd then
				x, z = getLastQueuedPosition(id)
			end
			if not x then
				x, _, z = spGetUnitPosition(id)
			end
			if x and z then
				local move = def.moveDef and def.moveDef.id or "air"
				local group = byMove[move]
				if not group then
					group = { def = def, units = {}, positions = {}, power = 0 }
					byMove[move] = group
					groups[#groups + 1] = group
				end
				if def.buildDistance < group.def.buildDistance then
					group.def = def -- the one that has to come closest sets the pace
				end
				group.units[#group.units + 1] = id
				group.positions[#group.positions + 1] = { x = x, z = z }
				group.power = group.power + def.buildSpeed
			end
		end
	end
	for _, group in ipairs(groups) do
		local x, z = 0, 0
		for _, pos in ipairs(group.positions) do
			x, z = x + pos.x / #group.positions, z + pos.z / #group.positions
		end
		group.pos = math.getClosestPosition(x, z, group.positions)
	end
	table.sort(groups, function(a, b)
		if #a.units ~= #b.units then
			return #a.units > #b.units
		end
		return a.units[1] < b.units[1]
	end)
	return groups
end

---How much longer a stretch takes than on dry, level ground: the engine slows units down uphill and in shallow
---water (GroundSpeedMod and GetDepthMod in the engine source). Measured to matter more than anything else here.
---@return number length on level ground that takes as long
local function getEffort(moveDef, from, to)
	local length = distance(from, to)
	if length < 1 or moveDef.smClass == 3 then -- a ship
		return length
	end
	local steps = math.ceil(length / TERRAIN_STEP)
	local dirX, dirZ = (to.x - from.x) / length, (to.z - from.z) / length
	local isGround = moveDef.smClass ~= 2 -- hovercraft do not mind water
	local sum = 0
	for i = 1, steps do
		local part = (i - 0.5) / steps
		local x, z = from.x + (to.x - from.x) * part, from.z + (to.z - from.z) * part
		local height = Spring.GetGroundHeight(x, z)
		local factor = 1
		if height > 0 or isGround then
			local nx, _, nz, slope = Spring.GetGroundNormal(x, z)
			local flat = math.sqrt(nx * nx + nz * nz)
			if flat > 0.001 then
				local uphill = math.max(0, -(nx * dirX + nz * dirZ) / flat)
				factor = 1 + uphill * slope * moveDef.slopeMod
			end
			if height < -WADE_DEPTH then
				factor = factor * (1 - (moveDef.depthMod or 0) * height)
			end
		end
		sum = sum + factor
	end
	return sum * length / steps
end

---Effort over a whole path, one way or the other.
local function getPathEffort(moveDef, from, points, backwards)
	local sum, last = 0, from
	for i = 1, #points do
		local point = { x = points[i][1], z = points[i][3] }
		sum = sum + (backwards and getEffort(moveDef, point, last) or getEffort(moveDef, last, point))
		last = point
	end
	return sum
end

---Asks the engine for a path. Unreachable goals give a path to the closest point it could get to.
---@return number? length up to the end of the path
---@return { x: number, z: number }? pathEnd
---@return table? points
local function requestPath(group, from, to)
	local moveDef = group.def.moveDef
	local path = Spring.RequestPath(
		moveDef.id,
		from.x,
		Spring.GetGroundHeight(from.x, from.z),
		from.z,
		to.x,
		Spring.GetGroundHeight(to.x, to.z),
		to.z,
		group.goalRadius
	)
	local points = path and path:GetPathWayPoints()
	if not points or #points == 0 then
		return
	end
	local length, last = 0, from
	for i = 1, #points do
		local point = { x = points[i][1], z = points[i][3] }
		length, last = length + distance(last, point), point
	end
	return length, last, points
end

---Placements on the spot that can be built from where the path ended.
local function placementsInRange(site, pathEnd, range)
	if distance(pathEnd, site.spot) <= range then
		return site.positions
	end
	local positions = {}
	for _, pos in ipairs(site.positions) do
		if distance(pathEnd, pos) <= range then
			positions[#positions + 1] = pos
		end
	end
	return positions
end

---Point at this distance along a path.
local function pointAlong(from, points, wanted)
	local walked, last = 0, from
	for i = 1, #points do
		local point = { x = points[i][1], z = points[i][3] }
		local step = distance(last, point)
		if walked + step >= wanted and step > 0 then
			local part = (wanted - walked) / step
			return { x = last.x + (point.x - last.x) * part, z = last.z + (point.z - last.z) * part }
		end
		walked, last = walked + step, point
	end
	return last
end

---What is kept of a leg: how slow the ground is and, if it goes around something, the points where it leaves
---and arrives and the way in between.
local function describeLeg(from, points, length, straight, rest, effort)
	local slow = length > 0 and effort / length or 1
	if length + rest > straight * DETOUR and length + rest > straight + 16 then
		local gate = math.min(GATE, length / 4)
		return {
			out = pointAlong(from, points, gate),
			into = pointAlong(from, points, length - gate),
			between = length - 2 * gate,
			slow = slow,
		}
	end
	return { slow = slow }
end

---Walks from one stop until the placement is in range.
---@return number walked as on level ground
---@return { x: number, z: number } stop
local function walkTo(from, pos, range, leg)
	local walked, slow = 0, leg and leg.slow or 1
	local dist = distance(from, pos)
	if dist <= range then
		return 0, from
	end
	if leg and leg.out then
		walked = distance(from, leg.out) + leg.between
		from = leg.into
		dist = distance(from, pos)
		if dist <= range then
			return walked * slow, from
		end
	end
	local part = (dist - range) / dist
	return (walked + dist - range) * slow, { x = from.x + (pos.x - from.x) * part, z = from.z + (pos.z - from.z) * part }
end

---Splits off the sites that the group cannot get to, and measures the way to the others.
---@return table[] reachable
---@return table[] unreachable
---@return table<table, number> approach path length to each reachable site
local function checkReach(route, group, budget, gates)
	local reachable, unreachable, approach = {}, {}, {}
	local moveDef = group.def.moveDef
	local canPath = moveDef and moveDef.id
	for _, site in ipairs(route) do
		local isReached = true -- also if it flies, if there is no time left to find out, or no answer
		local length, pathEnd, points
		if canPath and budget.take() then
			length, pathEnd, points = requestPath(group, group.pos, site.spot)
		end
		if length then
			local range = group.goalRadius + REACH_SLACK
			local positions = placementsInRange(site, pathEnd, range)
			if #positions == 0 and site.allPositions then
				-- not from where another group builds it, but maybe from elsewhere
				site.positions = site.allPositions
				positions = placementsInRange(site, pathEnd, range)
			end
			isReached = #positions > 0
			if isReached then
				local rest = distance(pathEnd, site.spot)
				local effort = getPathEffort(moveDef, group.pos, points)
				approach[site] = effort + rest
				site.standing = pathEnd
				gates.start[site] = describeLeg(group.pos, points, length, distance(group.pos, site.spot), rest, effort)
				site.positions = positions
				site.placement = math.getClosestPosition(site.spot.x, site.spot.z, positions)
			end
		end
		local list = isReached and reachable or unreachable
		list[#list + 1] = site
	end
	return reachable, unreachable, approach
end

---Extra distance a leg counts for if it goes back along a drawn line, so that the route follows the line. Going
---back a little is free: spots to both sides are not in a strict order. The same goes for starting further along
---than the first spot, as that one is left for later then.
---@param from table? the site left, nil for the start
local function getBacktrack(from, to)
	if not to.progress then
		return 0
	end
	local back = from and from.progress - to.progress or to.progress
	return math.max(0, back - BACKTRACK_FREE) * BACKTRACK_COST
end

---Travel distances between sites, as on level ground; index 0 is the start. The shortest legs are asked for first, as they are
---the ones a good route uses. What the budget leaves out is estimated from the detours seen so far.
local function measureLegs(sites, group, approach, budget, gates)
	local legs, pairsByLength = { [0] = {} }, {}
	local straightSum, pathSum = 1, 1
	local function record(straight, length)
		straightSum, pathSum = straightSum + straight, pathSum + length
	end
	for i, site in ipairs(sites) do
		legs[i], gates[site] = {}, {}
		if approach[site] then
			legs[0][i] = approach[site]
			record(distance(group.pos, site.spot), approach[site])
		end
		for j = i + 1, #sites do
			pairsByLength[#pairsByLength + 1] = { i, j, distance(site.spot, sites[j].spot) }
		end
	end
	if group.def.moveDef and group.def.moveDef.id then
		table.sort(pairsByLength, function(a, b)
			return a[3] < b[3]
		end)
		for _, pair in ipairs(pairsByLength) do
			if not budget.take() then
				break
			end
			local siteA, siteB = sites[pair[1]], sites[pair[2]]
			local a, b = siteA.spot, siteB.spot
			local length, pathEnd, points = requestPath(group, a, b)
			if not length and siteA.standing then
				a = siteA.standing -- spots in water or on a ledge can be built, but not walked on
				length, pathEnd, points = requestPath(group, a, b)
			end
			if not length or distance(pathEnd, b) > group.goalRadius + REACH_SLACK then
				-- An extractor on the first spot can block the way out too, so try it the other way around
				a, b = siteB.spot, siteA.spot
				siteA, siteB = siteB, siteA
				length, pathEnd, points = requestPath(group, a, b)
				if not length and siteA.standing then
					a = siteA.standing
					length, pathEnd, points = requestPath(group, a, b)
				end
			end
			if length and distance(pathEnd, b) <= group.goalRadius + REACH_SLACK then
				local rest = distance(pathEnd, b)
				local there = getPathEffort(group.def.moveDef, a, points)
				local back = getPathEffort(group.def.moveDef, a, points, true)
				record(pair[3], (there + back) / 2 + rest)
				pair[4], pair[5] = there + rest, back + rest
				if siteA ~= sites[pair[1]] then
					pair[4], pair[5] = pair[5], pair[4]
				end
				local leg = describeLeg(a, points, length, pair[3], rest, there)
				gates[siteA][siteB] = leg
				gates[siteB][siteA] =
					{ out = leg.into, into = leg.out, between = leg.between, slow = length > 0 and back / length or 1 }
			end
		end
	end
	local detour = math.max(1, pathSum / straightSum)
	for i, site in ipairs(sites) do
		legs[0][i] = (legs[0][i] or distance(group.pos, site.spot) * detour) + getBacktrack(nil, site)
		gates.start[site] = gates.start[site] or { slow = detour }
	end
	for _, pair in ipairs(pairsByLength) do
		local estimate = pair[3] * detour
		local first, second = sites[pair[1]], sites[pair[2]]
		legs[pair[1]][pair[2]] = (pair[4] or estimate) + getBacktrack(first, second)
		legs[pair[2]][pair[1]] = (pair[5] or estimate) + getBacktrack(second, first)
		if not pair[4] then
			-- without this, legs there was no time for would look shorter than those that were measured
			gates[first][second], gates[second][first] = { slow = detour }, { slow = detour }
		end
	end
	return legs
end

---Cost of visiting sites in this order: the sum of worth * time finished.
local function routeCost(order, legs, worth, speed, buildTime)
	local time, cost, from = 0, 0, 0
	for i = 1, #order do
		local to = order[i]
		time = time + legs[from][to] / speed + buildTime
		cost = cost + time * worth[to]
		from = to
	end
	return cost
end

---Best possible order, by working out the cheapest way to finish every subset of the sites from every site.
local function solveExact(count, legs, worth, speed, buildTime)
	local bit, total = {}, 2 ^ count - 1
	for i = 1, count do
		bit[i] = 2 ^ (i - 1)
	end
	local cost, nextSite = { [0] = {} }, {}
	for i = 0, count do
		cost[0][i] = 0
	end
	for set = 1, total do
		local members = {}
		local worthLeft = 0
		for i = 1, count do
			if math.floor(set / bit[i]) % 2 == 1 then
				members[#members + 1] = i
				worthLeft = worthLeft + worth[i]
			end
		end
		local setCost, setNext = {}, {}
		for from = 0, count do
			if from == 0 or math.floor(set / bit[from]) % 2 == 0 then
				local best, bestSite = math.huge, members[1]
				for _, to in ipairs(members) do
					-- everything still unbuilt waits for this leg
					local legCost = (legs[from][to] / speed + buildTime) * worthLeft
					local value = legCost + cost[set - bit[to]][to]
					if value < best then
						best, bestSite = value, to
					end
				end
				setCost[from], setNext[from] = best, bestSite
			end
		end
		cost[set], nextSite[set] = setCost, setNext
	end
	local order, set, from = {}, total, 0
	while set > 0 do
		local to = nextSite[set][from]
		order[#order + 1] = to
		set, from = set - bit[to], to
	end
	return order
end

---Greedy order on path distance, as a second starting point for the search.
local function greedyOrder(count, legs, worth)
	local order, used, from = {}, {}, 0
	for i = 1, count do
		local best, bestSite = math.huge, nil
		for to = 1, count do
			if not used[to] then
				local score = legs[from][to] * legs[from][to] / worth[to]
				if not bestSite or score < best then
					best, bestSite = score, to
				end
			end
		end
		order[i], used[bestSite], from = bestSite, true, bestSite
	end
	return order
end

---Search for areas with too many sites for solveExact: improve the order until no single change helps, shake it
---up, and repeat, keeping the best. Works on leg times alone, which makes it fast enough to try thousands of
---orders. As a leg delays everything after it, a change only affects the cost between its two ends.
local function searchOrder(order, legs, worth, speed, buildTime, timer)
	local count = #order
	local legTime = {}
	for from = 0, count do
		legTime[from] = {}
		for to = 1, count do
			legTime[from][to] = from ~= to and legs[from][to] / speed + buildTime or 0
		end
	end

	local current = { [0] = 0 }
	for i = 1, count do
		current[i] = order[i]
	end
	local waiting, upTo = {}, { [0] = 0 } -- worth from here on, and cost up to here
	local function update()
		waiting[count + 1] = 0
		for i = count, 1, -1 do
			waiting[i] = waiting[i + 1] + worth[current[i]]
		end
		for i = 1, count do
			upTo[i] = upTo[i - 1] + legTime[current[i - 1]][current[i]] * waiting[i]
		end
		return upTo[count]
	end

	local window = {}
	---Puts the window in place of sites first to last if that is cheaper.
	local function try(first, last)
		local after = current[last + 1]
		local limit = (after and upTo[last + 1] or upTo[last]) - upTo[first - 1]
		limit = limit - limit * 0.00001
		local cost, left, from = 0, waiting[first], current[first - 1]
		for i = 1, last - first + 1 do
			local to = window[i]
			cost = cost + legTime[from][to] * left
			if cost >= limit then
				return false
			end
			left, from = left - worth[to], to
		end
		if after and cost + legTime[from][after] * left >= limit then
			return false
		end
		for i = 1, last - first + 1 do
			current[first + i - 1] = window[i]
		end
		update()
		return true
	end

	local function improve()
		local improved = true
		while improved and elapsedMs(timer) < LARGE_SEARCH_BUDGET_MS do
			improved = false
			for first = 1, count do
				for last = first + 1, count do
					for i = first, last do
						window[i - first + 1] = current[first + last - i]
					end
					improved = try(first, last) or improved
					-- the first sites of the stretch go last, or the last ones first
					for run = 1, math.min(MAX_RUN, last - first) do
						local size = last - first + 1
						for i = 1, size do
							window[i] = current[first + (i - 1 + run) % size]
						end
						improved = try(first, last) or improved
						for i = 1, size do
							window[i] = current[first + (i - 1 - run) % size]
						end
						improved = try(first, last) or improved
					end
				end
			end
		end
	end

	local seed = 1
	local function random(n) -- products stay below 2^24: engine Lua has 32-bit floats
		seed = (seed * 171) % 30269
		return seed % n + 1
	end

	update()
	improve()
	local best, bestCost = {}, upTo[count]
	for i = 1, count do
		best[i] = current[i]
	end
	for _ = 1, MAX_SHAKES do
		if elapsedMs(timer) >= LARGE_SEARCH_BUDGET_MS then
			break
		end
		-- swap two neighboring stretches of up to a third of the route
		local size = math.max(2, math.floor(count / 3))
		local first = random(count - 1)
		local middle = math.min(count - 1, first + random(size) - 1)
		local last = math.min(count, middle + random(size))
		local shaken = {}
		for i = middle + 1, last do
			shaken[#shaken + 1] = current[i]
		end
		for i = first, middle do
			shaken[#shaken + 1] = current[i]
		end
		for i = 1, #shaken do
			current[first + i - 1] = shaken[i]
		end
		update()
		improve()
		if upTo[count] < bestCost * 0.99999 then
			bestCost = upTo[count]
			for i = 1, count do
				best[i] = current[i]
			end
		else
			for i = 1, count do
				current[i] = best[i]
			end
		end
	end
	return best
end

---Moves runs of one to three sites elsewhere and reverses stretches, for as long as that helps.
local function improveOrder(order, evaluate, timer)
	local count, best = #order, evaluate(order)
	local improved = true
	while improved do
		improved = false
		for first = 1, count do
			if elapsedMs(timer) > SEARCH_BUDGET_MS then
				return order, best
			end
			for last = first + 1, count do
				local candidate = {}
				for i = 1, count do
					candidate[i] = (i >= first and i <= last) and order[first + last - i] or order[i]
				end
				local cost = evaluate(candidate)
				if cost < best * 0.99999 then
					order, best, improved = candidate, cost, true
				end
			end
			for length = 1, math.min(3, count - first) do
				local rest, run = {}, {}
				for i = 1, count do
					local list = (i >= first and i < first + length) and run or rest
					list[#list + 1] = order[i]
				end
				local bestCandidate
				for gap = 0, #rest do
					local candidate = {}
					for i = 1, gap do
						candidate[i] = rest[i]
					end
					for i = 1, length do
						candidate[gap + i] = run[i]
					end
					for i = gap + 1, #rest do
						candidate[length + i] = rest[i]
					end
					local cost = evaluate(candidate)
					if cost < best * 0.99999 then
						bestCandidate, best, improved = candidate, cost, true
					end
				end
				order = bestCandidate or order
			end
		end
	end
	return order, best
end

---Best order found, never worse than the one passed in (sites 1, 2, 3...).
---@param evaluate (fun(order: integer[]): number)? more precise cost than the legs give, to refine the order with
local function findOrder(count, legs, worth, speed, buildTime, evaluate)
	local isExact = not evaluate and count <= EXACT_MAX_SITES
	evaluate = evaluate or function(order)
		return routeCost(order, legs, worth, speed, buildTime)
	end
	local given = {}
	for i = 1, count do
		given[i] = i
	end
	local best, bestCost = given, evaluate(given)
	local start
	if count <= EXACT_MAX_SITES then
		start = solveExact(count, legs, worth, speed, buildTime)
	else
		start = searchOrder(greedyOrder(count, legs, worth), legs, worth, speed, buildTime, Spring.GetTimer())
	end
	local candidates = { start }
	if not isExact then
		local timer = Spring.GetTimer()
		candidates[2] = improveOrder(evaluate(start) < bestCost and start or given, evaluate, timer)
	end
	for _, order in ipairs(candidates) do
		local cost = evaluate(order)
		if cost < bestCost * 0.99999 then -- on a tie, keep the order players know
			best, bestCost = order, cost
		end
	end
	return best, bestCost
end

---The best order and its neighbors: every order with one site moved elsewhere.
---@return table[] orders cheapest first, the one passed in and the given one (sites 1, 2, 3...) always included
local function shortlist(order, evaluate, limit)
	local count = #order
	local given, seen, orders = {}, {}, {}
	for i = 1, count do
		given[i] = i
	end
	local function add(candidate, keep)
		local key = table.concat(candidate, " ")
		if not seen[key] then
			seen[key] = true
			orders[#orders + 1] = { order = candidate, cost = keep and -1 or evaluate(candidate) }
		end
	end
	add(order, true)
	add(given, true)
	if count <= 2 * EXACT_MAX_SITES then
		for from = 1, count do
			for to = 1, count do
				if from ~= to then
					local candidate = {}
					for i = 1, count do
						candidate[i] = order[i]
					end
					table.insert(candidate, to, taremove(candidate, from))
					add(candidate)
				end
			end
		end
	end
	table.sort(orders, function(a, b)
		return a.cost < b.cost
	end)
	local list = {}
	for i = 1, math.min(#orders, math.max(2, limit)) do
		list[i] = orders[i].order
	end
	return list
end

local function newPathBudget(siteCount)
	local queries, timer = 0, Spring.GetTimer()
	local milliseconds = siteCount > EXACT_MAX_SITES and LARGE_PATH_BUDGET_MS or PATH_BUDGET_MS
	return {
		take = function()
			queries = queries + 1
			return queries <= MAX_PATH_QUERIES and elapsedMs(timer) <= milliseconds
		end,
	}
end

---Builders for the area by how they move, with the range they can build the extractor from.
local function getBuilders(mex, facing, shift)
	local groups = getBuilderGroups(mex, shift)
	local mexRadius = getMexRadius(mex)
	for _, group in ipairs(groups) do
		group.mex, group.facing = mex, facing
		group.range = group.def.buildDistance + mexRadius
		-- CBuilderCAI::MoveInBuildRange asks for a path that ends within 90% of build range
		group.goalRadius = 0.9 * group.range
		group.stopRange = math.max(0.7 * group.range, group.range - STOP_DELAY * group.def.speed)
	end
	return groups
end

local DIRECTIONS = 24
local OFF_CENTER = 0.05 -- small cost per elmo off the spot's center, so placements only move for a reason

---Seconds a builder needs to clear away what is in the way of a placement. Builders reclaim trees, rocks and
---wrecks before they build, which often takes about as long as the extractor itself.
local function getClearingTime(pos, main)
	if not pos.clearing then -- reclaim time at a speed of 1, as builders differ
		local _, featureID = Spring.TestBuildOrder(main.mex, pos.x, pos.y, pos.z, main.facing)
		pos.clearing = 0
		if featureID then
			local _, _, _, _, left, reclaimTime = Spring.GetFeatureResources(featureID)
			pos.clearing = (left or 0) * (reclaimTime or 0)
		end
	end
	local speed = main.def.reclaimSpeed or main.def.buildSpeed
	return speed > 0 and pos.clearing / speed or 0
end

---Placements on the rim of a spot, one per direction, and the one nearest its center: those in between
---are never much better. Where something is in the way, the furthest clear one in that direction comes along.
local function pickCandidates(site, main)
	local furthest, clear, candidates = {}, {}, {}
	local positions = site.positions
	local function add(list, direction, pos, reach)
		if not list[direction] or reach > list[direction].reach then
			list[direction] = { pos = pos, reach = reach }
		end
	end
	local function getDirection(pos)
		local dx, dz = pos.x - site.spot.x, pos.z - site.spot.z
		local direction = math.floor((math.atan2(dz, dx) / (2 * math.pi) + 0.5) * DIRECTIONS) % DIRECTIONS
		return direction, dx * dx + dz * dz
	end
	if #positions <= DIRECTIONS then
		return positions
	end
	for _, pos in ipairs(positions) do
		local direction, reach = getDirection(pos)
		add(furthest, direction, pos, reach)
	end
	local center = math.getClosestPosition(site.spot.x, site.spot.z, positions)
	local isBlocked = getClearingTime(center, main) > 0
	candidates[1] = center
	for direction = 0, DIRECTIONS - 1 do
		if furthest[direction] then
			local pos = furthest[direction].pos
			candidates[#candidates + 1] = pos
			isBlocked = getClearingTime(pos, main) > 0 or isBlocked
		end
	end
	if isBlocked then
		for _, pos in ipairs(positions) do
			if getClearingTime(pos, main) == 0 then
				local direction, reach = getDirection(pos)
				add(clear, direction, pos, reach)
			end
		end
		for direction = 0, DIRECTIONS - 1 do
			if clear[direction] and clear[direction].pos ~= furthest[direction].pos then
				candidates[#candidates + 1] = clear[direction].pos
			end
		end
	end
	return candidates
end

---Placements that keep the builder closest to its line, for sites in this order. Neighbors may overlap.
---Each leg counts for the worth still waiting on it.
---@return table[] chosen
---@return fun(placements: table[]): number cost
local function choosePlacements(route, gates, main)
	local count, range = #route, main.stopRange
	local waiting = {}
	for i = count, 1, -1 do
		waiting[i] = (waiting[i + 1] or 0) + route[i].spot.worth
	end
	-- What a placement costs whatever way the builder comes from, as walking distance
	local function siteCost(i, pos)
		local clearing = getClearingTime(pos, main) * main.def.speed
		return (distance(pos, route[i].spot) * OFF_CENTER + clearing) * waiting[i]
	end
	local function placementCost(placements)
		local cost, from = 0, main.pos
		for i = 1, count do
			local walked, stop = walkTo(from, placements[i], range, gates[i])
			cost = cost + walked * waiting[i] + siteCost(i, placements[i])
			from = stop
		end
		return cost
	end

	-- Cheapest way to have built up to each candidate, one spot at a time
	local states = { { cost = 0, stop = main.pos } }
	for i, site in ipairs(route) do
		site.candidates = site.candidates or pickCandidates(site, main)
		local nextStates = {}
		for _, pos in ipairs(site.candidates) do
			local best
			for _, state in ipairs(states) do
				local walked, stop = walkTo(state.stop, pos, range, gates[i])
				local cost = state.cost + walked * waiting[i]
				if not best or cost < best.cost then
					best = { cost = cost, stop = stop, pos = pos, previous = state }
				end
			end
			best.cost = best.cost + siteCost(i, pos)
			nextStates[#nextStates + 1] = best
		end
		states = nextStates
	end
	local state = states[1]
	for _, other in ipairs(states) do
		if other.cost < state.cost then
			state = other
		end
	end
	local chosen = {}
	for i = count, 1, -1 do
		chosen[i], state = state.pos, state.previous
	end
	return chosen, placementCost
end

---Gates for the legs of a route, from those known between sites.
local function routeGates(route, gatesBySite)
	local gates = {}
	for i, site in ipairs(route) do
		local from = i == 1 and gatesBySite.start or gatesBySite[route[i - 1]]
		gates[i] = from and from[site]
	end
	return gates
end

---Follows a path until the placement is in range, so that the stop is somewhere the builder can stand.
---@return number walked
---@return { x: number, z: number } stop
local function followPath(from, points, pos, range)
	local walked, last = 0, from
	for i = 1, #points do
		local point = { x = points[i][1], z = points[i][3] }
		if distance(point, pos) <= range then
			local low, high = 0, 1 -- the part of this stretch that is walked
			for _ = 1, 6 do
				local middle = (low + high) / 2
				local x, z = last.x + (point.x - last.x) * middle, last.z + (point.z - last.z) * middle
				if distance({ x = x, z = z }, pos) <= range then
					high = middle
				else
					low = middle
				end
			end
			local stop = { x = last.x + (point.x - last.x) * high, z = last.z + (point.z - last.z) * high }
			return walked + distance(last, stop), stop
		end
		walked, last = walked + distance(last, point), point
	end
	return walked, last
end

---Placement that comes into range first on the way to the spot, counting time to clear it.
local function findEarliest(site, stop, leg, main)
	local points = { { site.spot.x, 0, site.spot.z } }
	if leg then
		local _, _, path = requestPath(main, stop, site.spot)
		points = path or points
	end
	local best, bestCost
	site.candidates = site.candidates or pickCandidates(site, main)
	for _, pos in ipairs(site.candidates) do
		local walked, last = followPath(stop, points, pos, main.stopRange)
		if distance(last, pos) <= main.stopRange + 1 then
			local cost = walked + getClearingTime(pos, main) * main.def.speed + distance(pos, site.spot) * OFF_CENTER
			if not best or cost < bestCost then
				best, bestCost = pos, cost
			end
		end
	end
	return best
end

---Walks a route with the engine's paths from where the builder will really be standing, which can be around
---the corner already. The gates found are more precise too, so they come along for the final placements.
---@param method "whole"|"early"|"upstream" How to place the extractors. Early: where the builder can start on each
---soonest, whatever comes next. Whole: for the route as a whole, better if the estimated legs are right.
---@return number cost sum of worth * time finished
---@return table gates by leg
---@return table[] placements
local function walkRoute(route, gatesBySite, main, buildTime, method)
	local gates = routeGates(route, gatesBySite)
	local placements = {}
	if method == "whole" then
		placements = choosePlacements(route, gates, main)
	end
	local range = main.stopRange
	local canPath = main.def.moveDef and main.def.moveDef.id
	local stop, time, cost, found = main.pos, 0, 0, {}
	for i, site in ipairs(route) do
		if method == "upstream" then
			placements[i] = site.upstream
		elseif method == "early" then
			placements[i] = findEarliest(site, stop, canPath and gates[i], main)
				or math.getClosestPosition(site.spot.x, site.spot.z, site.positions)
		end
		local pos, walked = placements[i], nil
		if canPath and distance(stop, pos) > range then
			local length, pathEnd, points = requestPath(main, stop, pos)
			local rest = length and distance(pathEnd, pos)
			if length and rest <= main.goalRadius + REACH_SLACK then
				local from = stop
				walked, stop = followPath(from, points, pos, range)
				-- close enough for the last few steps that are not walked
				local effort = getPathEffort(main.def.moveDef, from, points)
				found[i] = describeLeg(from, points, length, distance(from, pos), rest, effort)
				walked = walked * found[i].slow
			end
		end
		if not walked then
			walked, stop = walkTo(stop, pos, range, gates[i])
			found[i] = gates[i]
		end
		time = time + (walked > 0 and LEG_OVERHEAD or 0) + walked / main.def.speed + buildTime
		time = time + getClearingTime(pos, main)
		time = time + getBacktrack(route[i - 1], site) / main.def.speed
		cost = cost + time * site.spot.worth
	end
	return cost, found, placements
end

---Reorders upstream's route for the earliest income, without the sites the group cannot get to.
---@return table[] planned empty if it cannot get to any
---@return table gates
---@return table[] unreachable
local function planRoute(route, main, mex)
	local gates = { start = {} } -- by the site left and the site gone to
	local budget = newPathBudget(#route)
	local sites, unreachable, approach = checkReach(route, main, budget, gates)
	local planned = sites
	if #sites > 1 then
		local legs = measureLegs(sites, main, approach, budget, gates)
		local worth = {}
		for i, site in ipairs(sites) do
			worth[i] = site.spot.worth
		end
		local buildTime = UnitDefs[mex].buildTime / main.power
		-- The legs above run from center to center. This follows the builder from stop to stop instead, which
		-- makes a difference for spots that are not far apart compared to its build range.
		local function evaluate(order)
			local time, cost, stop, last = 0, 0, main.pos, gates.start
			for i = 1, #order do
				local site = sites[order[i]]
				local walked
				walked, stop = walkTo(stop, site.spot, main.stopRange, last[site])
				walked = walked + getBacktrack(sites[order[i - 1]], site)
				time = time + (walked > 0 and LEG_OVERHEAD or 0) + walked / main.def.speed + buildTime
				cost, last = cost + time * site.spot.worth, gates[site]
			end
			return cost
		end
		local order = findOrder(#sites, legs, worth, main.def.speed, buildTime + LEG_OVERHEAD, evaluate)
		-- Both are estimates, so the best few are walked through before choosing one
		local orders = shortlist(order, evaluate, math.min(MAX_CANDIDATES, math.floor(MAX_CHECK_QUERIES / (3 * #sites))))
		if #sites > WHOLE_MAX_SITES then
			orders = { order } -- walking through several this long takes too much time
		end
		local bestCost, bestGates ---@type number?, table?
		for _, candidate in ipairs(orders) do
			local candidateRoute = {}
			for i, site in ipairs(candidate) do
				candidateRoute[i] = sites[site]
			end
			local methods, isGiven = { "early" }, true
			if #sites <= WHOLE_MAX_SITES then
				methods[2] = "whole"
			end
			for i, site in ipairs(candidate) do
				isGiven = isGiven and site == i and sites[site].upstream ~= nil
			end
			if isGiven then
				methods[#methods + 1] = "upstream" -- so that we only do otherwise when it is better
			end
			for _, method in ipairs(methods) do
				local cost, found, placements = walkRoute(candidateRoute, gates, main, buildTime, method)
				if not bestCost or cost < bestCost * 0.9999 then
					planned, bestCost, bestGates = candidateRoute, cost, found
					for i, site in ipairs(candidateRoute) do
						site.chosen = placements[i]
					end
				end
			end
		end
		local from = "start"
		for i, site in ipairs(planned) do
			gates[from][site], from = bestGates[i], site
		end
	end
	return planned, gates, unreachable
end

--------------------------------------------------------------------------------
-- Placement on the spots
--
-- planPlacements below is upstream's: past the first extractor it assumes the builder walks to the middle of
-- each one. It really stops as soon as the extractor is in build range, and leaves for the next from there.
-- This part follows the builder from stop to stop, and picks placements that keep it close to its line.
--------------------------------------------------------------------------------

---Improves upstream's placements for the order they are in.
---@return table[] commands
local function refinePlacements(route, commands, main, gatesBySite, mex, facing)
	local count = #route
	if count == 0 or #commands ~= count then
		return commands -- some spots had no room, keep what upstream made of it
	end
	local given, chosen, isWalked = {}, {}, true
	for i, site in ipairs(route) do
		given[i], chosen[i] = site.placement, site.chosen
		isWalked = isWalked and site.chosen ~= nil
	end
	local placementCost
	if not isWalked then -- otherwise they were compared with real paths already
		chosen, placementCost = choosePlacements(route, routeGates(route, gatesBySite), main)
	end

	-- Neighboring spots can leave too little room for both: those keep, or go back to, upstream's placement,
	-- which has none overlapping. Repeated, as going back can get in the way of the next one.
	local def = UnitDefs[mex]
	local width, depth = def.xsize * Game.squareSize, def.zsize * Game.squareSize
	if facing % 2 == 1 then
		width, depth = depth, width
	end
	local function overlaps(a, b)
		return math.abs(a.x - b.x) < width and math.abs(a.z - b.z) < depth
	end
	local changed = true
	while changed do
		changed = false
		for i = 1, count do
			for j = i + 1, count do
				local reverted = chosen[i] == given[i] and chosen[j] == given[j]
				if not reverted and overlaps(chosen[i], chosen[j]) then
					chosen[i], chosen[j], changed = given[i], given[j], true
				end
			end
		end
	end

	if placementCost and placementCost(chosen) >= placementCost(given) then
		return commands
	end
	for i, pos in ipairs(chosen) do
		local command = commands[i]
		command[2], command[3], command[4] = pos.x, pos.y, pos.z
	end
	return commands
end

--------------------------------------------------------------------------------
-- End of route and placement planning
--------------------------------------------------------------------------------

local function nearbyPlacements(route, site, count, width, depth)
	local neighbors = {}
	for i = 1, count do
		local other = route[i]
		local pos = other.placement
		if
			other ~= site
			and pos
			and math.abs(site.spot.x - pos.x) < Game.extractorRadius + width
			and math.abs(site.spot.z - pos.z) < Game.extractorRadius + depth
		then
			neighbors[#neighbors + 1] = pos
		end
	end
	return neighbors
end

local function overlapsPlacement(pos, neighbors, width, depth)
	for _, other in ipairs(neighbors) do
		if math.abs(pos.x - other.x) < width and math.abs(pos.z - other.z) < depth then
			return true
		end
	end
	return false
end

local function setRemainingDistances(site, following)
	local dx, dz = following.spot.x - site.spot.x, following.spot.z - site.spot.z
	local length = math.max(1, math.sqrt(dx * dx + dz * dz))
	local ux, uz = dx / length, dz / length
	-- Project onto the leg between spot centers to get a lower bound for each remaining route.
	local candidates = {}
	for k, pos in ipairs(following.positions) do
		local tail = following.remaining[k] or 0
		local projection = (pos.x - site.spot.x) * ux + (pos.z - site.spot.z) * uz
		candidates[k] = { pos = pos, tail = tail, bound = projection + tail }
	end
	table.sort(candidates, function(a, b)
		return a.bound < b.bound
	end)
	for j, pos in ipairs(site.positions) do
		local projection = (pos.x - site.spot.x) * ux + (pos.z - site.spot.z) * uz
		local best = math.huge
		for _, candidate in ipairs(candidates) do
			if candidate.bound - projection > best + 1e-7 then
				break
			end
			best = math.min(best, distance(pos, candidate.pos) + candidate.tail)
		end
		site.remaining[j] = best
	end
end

-- Estimate the first stop and departure on flat ground. The engine can start building
-- as soon as the builder is in range, leaving it short of the extractor's center.
local function firstPlacementCost(start, pos, following, range)
	local dist = distance(start, pos)
	local approach = math.max(0, dist - range)
	local stop = start
	if approach > 0 then
		local fraction = approach / dist
		stop = { x = start.x + (pos.x - start.x) * fraction, z = start.z + (pos.z - start.z) * fraction }
	end
	if not following then
		return approach, stop
	end
	local tail = math.huge
	for j, candidate in ipairs(following.positions) do
		tail = math.min(tail, math.max(0, distance(stop, candidate) - range) + (following.remaining[j] or 0))
	end
	return approach + tail, stop
end

---@param start { x: number, z: number, unitID: UnitID? }
---@param mex UnitDefID
local function planPlacements(route, start, mex, facing)
	local def = UnitDefs[mex]
	if not def then
		return {}
	end
	local builderDefID ---@type UnitDefID?
	if start.unitID then
		builderDefID = Spring.GetUnitDefID(start.unitID)
	end
	local builderDef = builderDefID and UnitDefs[builderDefID] ---@type { buildDistance: number }?
	local range = 0.0
	if builderDef then
		local radius = def.buildeeBuildRadius or -1
		if radius < 0 then
			local dimensions = Spring.GetUnitDefDimensions(mex)
			radius = dimensions and dimensions.radius or 0
		end
		range = builderDef.buildDistance + radius
	end

	-- Work backwards: each candidate stores the shortest remaining distance through the ordered spots.
	for i = #route - 1, range > 0 and 2 or 1, -1 do
		setRemainingDistances(route[i], route[i + 1])
	end
	local width, depth = def.xsize * Game.squareSize, def.zsize * Game.squareSize
	if facing % 2 == 1 then
		width, depth = depth, width
	end
	-- Reserve fixed placements before flexible ones, preserving route order within each group.
	local reservations = {}
	for _, site in ipairs(route) do
		if #site.positions == 1 then
			reservations[#reservations + 1] = site
		end
	end
	for _, site in ipairs(route) do
		if #site.positions > 1 then
			reservations[#reservations + 1] = site
		end
	end
	for i, site in ipairs(reservations) do
		local neighbors = nearbyPlacements(reservations, site, i - 1, width, depth)
		if overlapsPlacement(site.placement, neighbors, width, depth) then
			site.placement = nil
			local best = math.huge
			for _, pos in ipairs(site.positions) do
				local dist = distance(site.spot, pos)
				if dist < best and not overlapsPlacement(pos, neighbors, width, depth) then
					site.placement, best = pos, dist
				end
			end
		end
	end

	local commands, from = {}, start
	for i, site in ipairs(route) do
		local neighbors = nearbyPlacements(route, site, #route, width, depth)
		local best ---@type { x: number, y: number, z: number }?
		local bestCost = math.huge ---@type number
		local bestStop = nil
		for j, pos in ipairs(site.positions) do
			local cost, stop
			if i == 1 and range > 0 then
				cost, stop = firstPlacementCost(from, pos, route[2], range)
			else
				local approach = math.max(0, distance(from, pos) - (i == 2 and range or 0))
				cost = approach + (site.remaining[j] or 0)
			end
			if
				(cost < bestCost or (cost == bestCost and pos == site.placement))
				and not overlapsPlacement(pos, neighbors, width, depth)
			then
				best, bestCost, bestStop = pos, cost, stop
			end
		end
		site.placement = best
		if best then
			commands[#commands + 1] = { mex, best.x, best.y, best.z, facing, site.owner }
			from = bestStop or best
		end
	end
	return commands
end

local function getSelectedBuilderIDs()
	local builders = {}
	for i = 1, #selectedUnits do
		local unitID = selectedUnits[i]
		if mexConstructors[unitID] then
			builders[#builders + 1] = unitID
		end
	end
	return builders
end

---@return BuildingInfo[]
local function mapCommandsToBuildingInfos(cmds)
	local buildings = {}
	for i = 1, #cmds do
		local cmd = cmds[i]
		---@type BuildingInfo
		local buildingInfo = {}
		buildingInfo.unitDefID = cmd[1]
		buildingInfo.position = { cmd[2], cmd[3], cmd[4] }
		buildingInfo.facing = cmd[5]
		buildings[#buildings + 1] = buildingInfo
	end
	return buildings
end

---Gives a group its own queue. Like ApplyPreviewCmds of the resource spot builder, which always orders the whole
---selection.
local function giveGroupOrders(units, cmds, shift)
	local _, _, meta = Spring.GetModKeyState()
	for i, cmd in ipairs(cmds) do
		local params = { cmd[2], cmd[3], cmd[4], cmd[5] }
		if meta then -- at the front of the queue
			Spring.GiveOrderToUnitArray(units, CMD.INSERT, { i - 1, -cmd[1], 0, unpack(params) }, { "alt" })
		else
			Spring.GiveOrderToUnitArray(units, -cmd[1], params, (shift or i > 1) and { "shift" } or {})
		end
	end
end

---Builders that cannot make the extractor help those that can, spread evenly.
---@param groups table[] all that can make it, also those that got no orders: they should not follow anyone up a cliff
local function giveGuardOrders(mainBuilders, groups, shift)
	local _, _, meta = Spring.GetModKeyState()
	if meta or #mainBuilders == 0 then
		return
	end
	local isMain, canBuild, count = {}, {}, 0
	for _, id in ipairs(mainBuilders) do
		isMain[id] = true
	end
	for _, group in ipairs(groups) do
		for _, id in ipairs(group.units) do
			canBuild[id] = true
		end
	end
	for _, id in ipairs(selectedUnits) do
		if mexConstructors[id] and not canBuild[id] then
			local isGuarding = false
			for _, cmd in ipairs(shift and spGetUnitCommands(id, 10) or {}) do
				isGuarding = isGuarding or (cmd.id == CMD.GUARD and isMain[cmd.params[1]])
			end
			if not isGuarding then -- the same order again would cancel it
				Spring.GiveOrderToUnit(id, CMD.GUARD, { mainBuilders[count % #mainBuilders + 1] }, shift and { "shift" } or {})
				count = count + 1
			end
		end
	end
end

---Route and placements for one group of builders, or for all of them if there is nothing to tell them apart by.
---@param group table?
---@param shared table<table, table> placements that other groups use already, by spot
---@return table[] commands
---@return integer skipped spots left out as the group cannot get there
---@return boolean isStuck it cannot get to any of them, so the commands are for all
local function planGroup(spots, start, mex, facing, shift, progress, group, shared)
	local route = orderSpots(spots, start, mex, facing, shift)
	if progress then
		local first = math.huge
		for _, site in ipairs(route) do
			first = math.min(first, progress[site.spot])
		end
		for _, site in ipairs(route) do
			site.progress = progress[site.spot] - first
		end
	end
	if not group then
		return planPlacements(route, start, mex, facing), 0, false
	end

	for _, site in ipairs(route) do
		if shared[site.spot] then -- the same placement, so that they help each other
			site.allPositions, site.positions = site.positions, { shared[site.spot] }
			site.placement = shared[site.spot]
		end
	end
	planPlacements(route, start, mex, facing)
	for _, site in ipairs(route) do
		site.upstream = site.placement
		site.remaining = {} -- planPlacements runs again below, maybe in another order
		site.placement = math.getClosestPosition(site.spot.x, site.spot.z, site.positions)
	end
	local planned, gates, unreachable = planRoute(route, group, mex)
	if #planned == 0 and #route > 0 then
		return planPlacements(route, start, mex, facing), #route, true
	end
	local commands = planPlacements(planned, start, mex, facing)
	commands = refinePlacements(planned, commands, group, gates, mex, facing)
	if #commands == #planned then
		for i, site in ipairs(planned) do
			shared[site.spot] = shared[site.spot] or { x = commands[i][2], y = commands[i][3], z = commands[i][4] }
		end
	end
	return commands, #unreachable, false
end

---@param spots table[]
---@param progress table<table, number>? how far along a drawn line each spot is
local function buildSpots(spots, mex, shift, progress)
	local start = getAvgPositionOfValidBuilders(selectedUnits, mexConstructors, mex, shift)
	if not start then
		return
	end
	local facing = Spring.GetBuildFacing() or 1
	local groups = Spring.RequestPath and getBuilders(mex, facing, shift) or {}

	local plans, shared, isAnyoneAble = {}, {}, false
	for i = 1, math.max(1, #groups) do
		local group = groups[i]
		local from = start
		if #groups > 1 then
			from = { x = group.pos.x, z = group.pos.z, unitID = #group.units == 1 and group.units[1] or nil }
		end
		local commands, skipped, isStuck = planGroup(spots, from, mex, facing, shift, progress, group, shared)
		plans[i] = { group = group, commands = commands, skipped = skipped, isStuck = isStuck }
		isAnyoneAble = isAnyoneAble or not isStuck
	end

	local isBuildSplitActive = WG.build_split and WG.build_split.isActive()
	local ordered = {}
	for _, plan in ipairs(plans) do
		local group, commands = plan.group, plan.commands
		if plan.skipped > 0 then
			local name = group.def.translatedHumanName or group.def.name or "builder"
			local outcome = "skipped"
			if plan.isStuck then
				outcome = isAnyoneAble and "it gets no orders" or "ordered anyway"
			end
			Spring.Echo(string.format("Area Mex: %s cannot reach %d of the metal spots, %s", name, plan.skipped, outcome))
		end
		-- One that can do nothing leaves it to the others. If none can, do as told: an order should not be ignored.
		if #commands > 0 and not (plan.isStuck and isAnyoneAble) then
			if shift and isBuildSplitActive then
				local units = #groups > 1 and group.units or getSelectedBuilderIDs()
				WG.build_split.splitBuildings(units, mapCommandsToBuildingInfos(commands), { "shift" })
			elseif #groups > 1 then
				giveGroupOrders(group.units, commands, shift)
				for _, id in ipairs(group.units) do
					ordered[#ordered + 1] = id
				end
			else
				WG.resource_spot_builder.ApplyPreviewCmds(commands, mexConstructors, shift)
			end
		end
	end
	if #groups > 1 then
		giveGuardOrders(ordered, groups, shift)
	end
end

---Gives the orders for these spots, with the extractor that was picked or else the best one.
local function issue(spots, shift, progress)
	-- the picked type can be left over from another selection that could build it
	local mex = selectedMex
	if not mex or not getAvgPositionOfValidBuilders(selectedUnits, mexConstructors, mex, false) then
		mex = WG.resource_spot_builder.GetBestExtractorFromBuilders(selectedUnits, mexConstructors, mexBuildings)
	end

	buildSpots(spots, mex, shift, progress)

	-- with shift the command stays active, and the picked type with it
	if not shift then
		selectedMex = nil
		if WG.gridmenu then
			WG.gridmenu.clearCategory()
		end
	end
end

--------------------------------------------------------------------------------
-- Drawing a line
--
-- Dragging with the command active draws the way the builder should go, and takes every spot within range of it.
-- Scrolling meanwhile changes the range. Holding alt gives the usual circle, or the
-- other way around if set so.
--
-- The command is put away while drawing, as the picture-in-picture minimap shows a circle for it otherwise. That
-- minimap also takes the mouse for itself, so lines on it are followed by looking at the mouse on every update.
--------------------------------------------------------------------------------

local DEFAULT_LINE_RANGE = 600
local MIN_LINE_RANGE, MAX_LINE_RANGE, LINE_RANGE_STEP = 100, 3000, 50
local LINE_POINT_SPACING = 32

local OPTION_RANGE, OPTION_LINE = "area_mex_pathing_range", "area_mex_pathing_line"

local lineRange = DEFAULT_LINE_RANGE
local isLineDefault = true -- otherwise a line is drawn with alt, and a circle without
local line ---@type { points: table[], length: number, nearest: table<table, table>, x: number, y: number, inPip: boolean?, inMiniMap: boolean? }?
local pipPress ---@type { x: number, y: number }? where the mouse went down on the picture-in-picture minimap
local wasLeftDown = false
local framesReleased = 0
local DRAG_PIXELS = 5 -- up to here it is a click, as in gui_pip.lua

---Takes a piece of the line into account: how close it comes to each spot, and how far along that is.
local function measureLinePiece(from, to, lengthBefore)
	local dx, dz = to[1] - from[1], to[3] - from[3]
	local lengthSquared = dx * dx + dz * dz
	for _, spot in ipairs(metalSpots) do
		local part = 0
		if lengthSquared > 0 then
			part = ((spot.x - from[1]) * dx + (spot.z - from[3]) * dz) / lengthSquared
			part = math.max(0, math.min(1, part))
		end
		local dist = distance(spot, { x = from[1] + dx * part, z = from[3] + dz * part })
		local known = line.nearest[spot]
		if not known or dist < known.dist then
			line.nearest[spot] = { dist = dist, progress = lengthBefore + part * math.sqrt(lengthSquared) }
		end
	end
end

---Area of the picture-in-picture minimap on the screen, nil if it is not used.
---@return number? left
---@return number? bottom
---@return number? right
---@return number? top
local function getPipBounds()
	local map = WG.minimap
	if not (map and map.isPipMinimapActive and map.isPipMinimapActive() and map.getScreenBounds and map.getVisibleWorldArea) then
		return
	end
	local left, bottom, right, top = map.getScreenBounds()
	if not left or not bottom or not right or not top or right <= left or top <= bottom then
		return
	end
	-- The bounds can include a strip below the map. The map itself has the proportions of what it shows.
	local worldLeft, worldRight, worldBottom, worldTop = map.getVisibleWorldArea()
	local width, depth = math.abs(worldRight - worldLeft), math.abs(worldTop - worldBottom)
	local rotation = Spring.GetMiniMapRotation and Spring.GetMiniMapRotation() or 0
	if math.abs(math.sin(rotation)) > 0.7 then
		width, depth = depth, width
	end
	local height = (right - left) * depth / math.max(1, width)
	if height < top - bottom and height > 0.7 * (top - bottom) then
		bottom = top - height
	end
	return left, bottom, right, top
end

local function isInPip(x, y)
	local left, bottom, right, top = getPipBounds()
	return left ~= nil and x >= left and x <= right and y >= bottom and y <= top
end

---@return [number, number, number]? position on the map, as PipToWorldCoords in gui_pip.lua
local function getPipPosition(x, y)
	if not isInPip(x, y) then
		return
	end
	local left, bottom, right, top = getPipBounds()
	local dx, dy = (x - left) / (right - left) - 0.5, (y - bottom) / (top - bottom) - 0.5
	local rotation = Spring.GetMiniMapRotation and Spring.GetMiniMapRotation() or 0
	local cos, sin = math.cos(-rotation), math.sin(-rotation)
	dx, dy = dx * cos - dy * sin + 0.5, dx * sin + dy * cos + 0.5
	local worldLeft, worldRight, worldBottom, worldTop = WG.minimap.getVisibleWorldArea()
	local worldX = worldLeft + (worldRight - worldLeft) * dx
	local worldZ = worldBottom + (worldTop - worldBottom) * dy
	return { worldX, Spring.GetGroundHeight(worldX, worldZ), worldZ }
end

local function addLinePoint(x, y, spacing)
	local pos
	if line.inPip then
		pos = getPipPosition(x, y)
	else
		local _
		_, pos = Spring.TraceScreenRay(x, y, true, line.inMiniMap or false, false, true)
	end
	if not pos then
		return
	end
	local last = line.points[#line.points]
	if last then
		local step = math.sqrt((pos[1] - last[1]) ^ 2 + (pos[3] - last[3]) ^ 2)
		if step < spacing then
			return
		end
		measureLinePiece(last, pos, line.length)
		line.length = line.length + step
	else
		measureLinePiece(pos, pos, 0)
	end
	line.points[#line.points + 1] = { pos[1], pos[2], pos[3] }
end

---@return table[] spots within range of the line
---@return table<table, number> progress
local function getLineSpots()
	local spots, progress = {}, {}
	for _, spot in ipairs(metalSpots) do
		local nearest = line.nearest[spot]
		if nearest and nearest.dist <= lineRange then
			spots[#spots + 1], progress[spot] = spot, nearest.progress
		end
	end
	return spots, progress
end

---@return boolean isStarted
local function startLine(x, y, inPip, inMiniMap)
	line = { points = {}, length = 0, nearest = {}, x = x, y = y, inPip = inPip, inMiniMap = inMiniMap }
	addLinePoint(x, y, 0)
	if #line.points == 0 then
		line = nil
		return false
	end
	framesReleased = 0
	Spring.SetActiveCommand(0)
	return true
end

local function finishLine(x, y)
	addLinePoint(x, y, 1)
	if WG.options and WG.options.applyOptionValue and WG.options.getOptionValue then
		local shown = WG.options.getOptionValue(OPTION_RANGE)
		if shown and shown ~= lineRange then -- scrolling changed it
			WG.options.applyOptionValue(OPTION_RANGE, lineRange)
		end
	end
	local spots, progress = getLineSpots()
	line = nil
	local _, _, _, shift = Spring.GetModKeyState()
	if Spring.GetInvertQueueKey and Spring.GetInvertQueueKey() then
		shift = not shift
	end
	if WG.skip_allied_upgrade then
		spots = WG.skip_allied_upgrade.filterOutAlliedSpots(spots, mexBuildings)
	end
	issue(spots, shift, progress)
	if shift then
		Spring.SetActiveCommand("areamex") -- for the next one
	end
end

local function isDrawable()
	local isAltDown = Spring.GetModKeyState()
	return not metalMap and isAltDown ~= isLineDefault and select(2, spGetActiveCommand()) == CMD_AREA_MEX
end

---Follows lines on the picture-in-picture minimap, which does not let others have the mouse.
local function updatePipLine()
	local x, y, isLeftDown, _, isRightDown = Spring.GetMouseState()
	if isLeftDown and not wasLeftDown and not line then
		pipPress = isInPip(x, y) and isDrawable() and { x = x, y = y } or nil
	end
	wasLeftDown = isLeftDown
	if pipPress then
		local isDragged = math.max(math.abs(x - pipPress.x), math.abs(y - pipPress.y)) > DRAG_PIXELS
		if not isLeftDown then
			pipPress = nil -- a click, which is up to the minimap
		elseif isDragged and not line then
			local press = pipPress
			pipPress = nil
			if isDrawable() then
				startLine(press.x, press.y, true)
			end
		end
	end
	if not line then
		return
	end
	if line.inPip then
		if isRightDown then
			line = nil
		elseif isLeftDown then
			line.x, line.y = x, y
			addLinePoint(x, y, LINE_POINT_SPACING)
		else
			finishLine(x, y)
		end
	elseif not isLeftDown then
		-- MouseRelease comes first, unless it got lost
		framesReleased = framesReleased + 1
		if framesReleased > 3 then
			line = nil
		end
	end
end

function widget:MousePress(x, y, button)
	if line then
		line = button == 1 and line or nil -- another button cancels
		return true
	end
	-- Over the menus the cursor is the plain arrow, as cmd_extractor_snap.lua has it
	if button ~= 1 or not isDrawable() or isInPip(x, y) or Spring.GetMouseCursor() == "cursornormal" then
		return false
	end
	return startLine(x, y, false, Spring.IsAboveMiniMap(x, y))
end

function widget:MouseMove(x, y)
	if line and not line.inPip then
		line.x, line.y = x, y
		addLinePoint(x, y, LINE_POINT_SPACING)
	end
end

function widget:MouseRelease(x, y, button)
	if line and not line.inPip and button == 1 then
		finishLine(x, y)
	end
	return -1
end

function widget:KeyPress(key)
	if line and key == 27 then -- escape: there is no command to cancel meanwhile
		line = nil
		return true
	end
	return false
end

function widget:MouseWheel(up)
	if not line then
		return false
	end
	lineRange = lineRange + (up and LINE_RANGE_STEP or -LINE_RANGE_STEP)
	lineRange = math.max(MIN_LINE_RANGE, math.min(MAX_LINE_RANGE, lineRange))
	return true
end

function widget:DrawWorld()
	if not line then
		return
	end
	local points = line.points
	gl.DepthTest(false)
	gl.LineWidth(3)
	gl.Color(1, 0.85, 0.2, 0.9)
	gl.BeginEnd(GL.LINE_STRIP, function()
		for _, point in ipairs(points) do
			gl.Vertex(point[1], point[2] + 8, point[3])
		end
	end)
	for _, spot in ipairs((getLineSpots())) do
		gl.DrawGroundCircle(spot.x, spot.y or 0, spot.z, 60, 24)
	end
	-- how far it reaches, at both ends
	gl.LineWidth(1.5)
	gl.Color(1, 0.85, 0.2, 0.45)
	local first, last = points[1], points[#points]
	gl.DrawGroundCircle(first[1], first[2], first[3], lineRange, 64)
	gl.DrawGroundCircle(last[1], last[2], last[3], lineRange, 64)
	gl.LineWidth(1)
	gl.Color(1, 1, 1, 1)
	gl.DepthTest(true)
end

---Shows the line on the minimap, also when it is drawn in the world. The picture-in-picture minimap calls this too.
function widget:DrawInMiniMap(sizeX, sizeY)
	if not line then
		return
	end
	local rotation = Spring.GetMiniMapRotation and Spring.GetMiniMapRotation() or 0
	local quarter = math.floor(rotation / math.pi * 2 + 0.5) % 4
	local function toMiniMap(x, z)
		local partX, partZ = x / Game.mapSizeX, z / Game.mapSizeZ
		if quarter == 1 then
			partX, partZ = partZ, 1 - partX
		elseif quarter == 2 then
			partX, partZ = 1 - partX, 1 - partZ
		elseif quarter == 3 then
			partX, partZ = 1 - partZ, partX
		end
		return partX * sizeX, (1 - partZ) * sizeY
	end
	local points, spots = line.points, getLineSpots()
	gl.Color(1, 0.85, 0.2, 1)
	gl.LineWidth(2)
	gl.BeginEnd(GL.LINE_STRIP, function()
		for _, point in ipairs(points) do
			gl.Vertex(toMiniMap(point[1], point[3]))
		end
	end)
	for _, spot in ipairs(spots) do
		gl.BeginEnd(GL.LINE_LOOP, function()
			for i = 0, 11 do
				local angle = i * math.pi / 6
				gl.Vertex(toMiniMap(spot.x + 90 * math.cos(angle), spot.z + 90 * math.sin(angle)))
			end
		end)
	end
	gl.LineWidth(1)
	gl.Color(1, 1, 1, 1)
end

function widget:DrawScreen()
	if line then
		local text = string.format("%d metal spots within %d (scroll to change)", #getLineSpots(), lineRange)
		gl.Text(text, line.x + 24, line.y - 8, 16, "o")
	end
end

local areOptionsShown = false

---Adds the settings to the options window, which can start after this widget.
local function showOptions()
	if areOptionsShown or not (WG.options and WG.options.addOptions) then
		return
	end
	areOptionsShown = true
	WG.options.addOptions({
		{
			id = OPTION_RANGE,
			widgetname = "Area Mex Pathing",
			name = "Distance from the line",
			description = "Metal spots up to this far from the drawn line are taken. Scrolling while drawing changes it too.",
			type = "slider",
			min = MIN_LINE_RANGE,
			max = MAX_LINE_RANGE,
			step = LINE_RANGE_STEP,
			value = lineRange,
			onchange = function(_, value)
				lineRange = value
			end,
		},
		{
			id = OPTION_LINE,
			widgetname = "Area Mex Pathing",
			name = "Draw a line by default",
			description = "On: drag for a line, alt-drag for a circle.\nOff: drag for a circle, alt-drag for a line.",
			type = "bool",
			value = isLineDefault,
			onchange = function(_, value)
				isLineDefault = value
			end,
		},
	})
end

local function hideOptions()
	if areOptionsShown and WG.options and WG.options.removeOptions then
		WG.options.removeOptions({ OPTION_RANGE, OPTION_LINE })
	end
	areOptionsShown = false
end

function widget:GetConfigData()
	return { lineRange = lineRange, isLineDefault = isLineDefault }
end

function widget:SetConfigData(data)
	lineRange = math.max(MIN_LINE_RANGE, math.min(MAX_LINE_RANGE, tonumber(data.lineRange) or DEFAULT_LINE_RANGE))
	isLineDefault = data.isLineDefault ~= false
end

---Keeps showing the metal while a line is drawn. BAR's Area Mex does so otherwise, but the command is away then.
local function updateMetalView()
	if line then
		local mode = spGetMapDrawMode()
		if mode ~= "metal" then
			wasLosShown = mode == "los"
			spSendCommands("ShowMetalMap")
			isMetalShown = true
		end
	elseif isMetalShown then
		isMetalShown = false
		spSendCommands("ShowStandard")
		if wasLosShown then
			spSendCommands("togglelos")
		end
	end
end

function widget:Initialize()
	local builder, finder = WG.resource_spot_builder, WG.resource_spot_finder
	if not (builder and finder and builder.GetExtractorBuildOptions and builder.ApplyPreviewCmds) then
		Spring.Echo("Area Mex Pathing: the mex/geo resource spot API is missing or has changed, disabling")
		widgetHandler:RemoveWidget()
		return
	end

	metalSpots = finder.metalSpotsList
	metalMap = finder.isMetalMap
	mexBuildings = builder.GetMexBuildings()
	mexConstructors = builder.GetMexConstructors()
	selectedUnits = Spring.GetSelectedUnits() or {}
	watchMexType()
	showOptions()
end

function widget:Shutdown()
	hideOptions()
	if WG.areamex and WG.areamex.setAreaMexType == setAreaMexType then
		WG.areamex.setAreaMexType = pickMexType
	end
	line = nil
	updateMetalView()
end

function widget:CommandNotify(id, params, options)
	if id ~= CMD_AREA_MEX or metalMap then
		return false
	end

	local cmdX, _, cmdZ, cmdRadius = params[1], params[2], params[3], params[4]
	if not cmdRadius or cmdRadius <= 0 then
		return true
	end

	issue(getAreaSpots(cmdX, cmdZ, cmdRadius), options.shift)
	return true
end

function widget:Update()
	watchMexType()
	showOptions()
	updatePipLine()
	-- drop the picked mex type when the command is cancelled; only on leaving it, as the menus set the type
	-- before they activate the command
	local isActive = select(2, spGetActiveCommand()) == CMD_AREA_MEX or line ~= nil -- it is put away while drawing
	if wasActive and not isActive then
		selectedMex = nil
	end
	wasActive = isActive
	updateMetalView()
end

function widget:SelectionChanged(sel)
	selectedUnits = sel
end

widget.findOrder = findOrder -- for tests
