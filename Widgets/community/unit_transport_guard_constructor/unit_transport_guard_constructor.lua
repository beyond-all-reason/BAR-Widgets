local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Transport Constructor Guard",
		desc = "Light transports told to guard a constructor carry it between its queued jobs when that beats walking",
		author = "Nixhah",
		version = "1.0.0",
		date = "December 2026",
		license = "GNU GPL, v2 or later",
		layer = -3, -- its right click comes before the one of Tractor Beam Load (-2)
		enabled = true,
		control = true, -- gives orders: not loaded in games that forbid unit control widgets
	}
end

-- How it works
--   The guard order itself is the assignment, and stays in the transport's queue. Loads and unloads are inserted
--   in front of it, so any plain order from the player takes the transport back, and the guard resumes by itself.
--   A constructor that guards another one belongs where that one works. The transport
--   that guards it flies it there. A transport never carries anyone but the constructor it guards.
--   The constructor is held with WAIT from just before pickup until it is set down. That makes it stand still, and
--   the engine clears the queue of a unit that is set down unless WAIT is in front (CUnit::DetachUnit).
--   BAR's Preserve Commands widget still rewrites the queue then, without orders that target a unit, so the whole
--   queue is given again after it.

local GUARD_ON_RIGHT_CLICK = true -- right click on a constructor guards it; false: loads it, as without this widget
local MIN_SAVING = 2 -- seconds a flight has to save over walking
local HANDLING_TIME = 5 -- seconds spent on descending, docking, setting down and speeding up
local HOLD_DISTANCE = 260 -- elmos from the constructor at which it is told to stand still
local SCAN_FRAMES = 6 -- between looks for work
local CHECK_FRAMES = 6 -- between looks at whether a trip still makes sense
local PATH_LIFETIME = 150 -- frames a walking distance is remembered
local PICKUP_TIMEOUT = 40 * 30 -- frames
local RETRY_FRAMES = 8 * 30 -- before trying again after something went wrong
local MAX_UNLOAD_TRIES = 4
local MAX_REMAINING_WALK = 400 -- elmos to walk at most from a landing spot that is out of reach
local NO_SPOT_FRAMES = 2 * 30 -- before looking for a landing spot again when there was none
local LIGHT_TRANSPORT_MASS = 750
local MAX_GUARD_CHAIN = 4 -- constructors guarding constructors guarding constructors
local LEAD_TIME = 8 -- seconds ahead a leader on foot is met
local LOOKAHEAD = 12 -- orders of the constructor that are looked at

local CMD_GUARD = CMD.GUARD
local CMD_INSERT = CMD.INSERT
local CMD_LOAD_UNITS = CMD.LOAD_UNITS
local CMD_MOVE = CMD.MOVE
local CMD_RECLAIM = CMD.RECLAIM
local CMD_REMOVE = CMD.REMOVE
local CMD_REPAIR = CMD.REPAIR
local CMD_RESURRECT = CMD.RESURRECT
local CMD_UNLOAD_UNIT = CMD.UNLOAD_UNIT
local CMD_WAIT = CMD.WAIT
local OPT_ALT = CMD.OPT_ALT
local OPT_SHIFT = CMD.OPT_SHIFT

local spGetGameFrame = Spring.GetGameFrame
local spGetGroundHeight = Spring.GetGroundHeight
local spGetUnitCommandCount = Spring.GetUnitCommandCount
local spGetUnitCommands = Spring.GetUnitCommands
local spGetUnitCurrentCommand = Spring.GetUnitCurrentCommand
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitTransporter = Spring.GetUnitTransporter
local spGiveOrderToUnit = Spring.GiveOrderToUnit
local spValidUnitID = Spring.ValidUnitID

local sqrt, max, min, abs = math.sqrt, math.max, math.min, math.abs
local HUGE = math.huge

local gameCMD = GameCMD or {}
local isLoad = { [CMD_LOAD_UNITS] = true }
local isUnload = { [CMD_UNLOAD_UNIT] = true, [CMD.UNLOAD_UNITS] = true }
-- the tractor beam option replaces the load order with its own
if gameCMD.TRANSPORT_LOAD_UNIT then
	isLoad[gameCMD.TRANSPORT_LOAD_UNIT] = true
end
if gameCMD.TRANSPORT_LOAD_WAIT then
	isUnload[gameCMD.TRANSPORT_LOAD_WAIT] = true
end

local isTargetJob = { [CMD_REPAIR] = true, [CMD_RECLAIM] = true, [CMD_RESURRECT] = true }

---@class LightTransport
---@field speed number
---@field size number
---@field mass number
---@field capacity number
local lightTransport = {} ---@type table<integer, LightTransport>

---@class Passenger
---@field speed number
---@field range number
---@field radius number
---@field xsize number
---@field mass number
---@field moveDef table
local constructor = {} ---@type table<integer, Passenger>

local tractorBeams = Spring.GetModOptions().beta_tractorbeam == true

for unitDefID, ud in pairs(UnitDefs) do
	if ud.isTransport and ud.canFly then
		local light
		if tractorBeams then
			light = tonumber(ud.customParams.transporterseats) == 1
		else
			light = ud.transportMass <= LIGHT_TRANSPORT_MASS
		end
		if light and ud.speed > 0 then
			lightTransport[unitDefID] = {
				speed = ud.speed,
				size = ud.transportSize,
				mass = ud.transportMass,
				capacity = ud.transportCapacity,
			}
		end
	elseif
		ud.isBuilder
		and not ud.isFactory
		and not ud.canFly
		and ud.speed > 0
		and ud.buildDistance > 0
		and ud.moveDef
		and ud.moveDef.id
		and not ud.cantBeTransported
	then
		constructor[unitDefID] = {
			speed = ud.speed,
			range = ud.buildDistance,
			radius = ud.radius,
			xsize = ud.xsize,
			mass = ud.mass,
			moveDef = ud.moveDef,
		}
	end
end

---@class Trip
---@field constructorID integer
---@field loaded boolean
---@field started integer
---@field ordered integer frame of the last order to the transport
---@field tries integer unload orders given
---@field jobKey string? the job the drop was picked for
---@field dropX number? where it is being set down
---@field dropZ number?

---@class Hold a constructor that is, or is about to be, held with WAIT
---@field ordered integer frame of the last WAIT given or taken back
---@field release boolean? the WAIT is to be taken back
---@field selected boolean? was selected when it was picked up

local myTeamID = Spring.GetMyTeamID()
local transports = {} ---@type table<integer, LightTransport> own light transports
local builders = {} ---@type table<integer, Passenger> own constructors
local trips = {} ---@type table<integer, Trip> by transport
local holds = {} ---@type table<integer, Hold> by constructor
local restores = {} ---@type table<integer, table[]> queues to give back on the next frame, by constructor
local coolDown = {} ---@type table<integer, integer> constructor -> frame it is left alone until
local delivered = {} ---@type table<integer, { key: string?, frame: integer }> last job each constructor was carried to
local paths = {} ---@type table<integer, { key: string, expires: integer, length: number }> by constructor
local selection = {} ---@type table<integer, boolean>
local selectionCount = 0
local onlyTransports = false -- nothing but light transports is selected
local grace = 30 -- frames until an order has surely arrived

local function distance2D(ax, az, bx, bz)
	local dx, dz = ax - bx, az - bz
	return sqrt(dx * dx + dz * dz)
end

local function updateGrace()
	local ping = select(6, Spring.GetPlayerInfo(Spring.GetMyPlayerID(), false)) or 0
	local _, speedFactor = Spring.GetGameSpeed()
	grace = 20 + math.ceil(min(ping, 3) * 30 * 2 * max(1, speedFactor or 1))
end

--------------------------------------------------------------------------------
-- Reading queues

---@class Guard
---@field target integer
---@field loads integer[] tags of load orders in front of the guard
---@field unloads integer[] tags of unload orders in front of the guard
---@field loadTarget integer?

---What the transport guards, if nothing but loading and unloading comes before it.
---@return Guard?
local function readGuard(transportID)
	local guard = { loads = {}, unloads = {} }
	for i = 1, spGetUnitCommandCount(transportID) or 0 do
		local cmdID, _, tag, param1, param2 = spGetUnitCurrentCommand(transportID, i)
		if cmdID == CMD_GUARD then
			guard.target = param1
			return guard
		elseif isLoad[cmdID] and param1 and not param2 then
			guard.loads[#guard.loads + 1] = tag
			guard.loadTarget = param1
		elseif isUnload[cmdID] then
			guard.unloads[#guard.unloads + 1] = tag
		else
			return nil
		end
	end
end

local function isWaiting(unitID)
	local cmdID, _, tag = spGetUnitCurrentCommand(unitID, 1)
	return cmdID == CMD_WAIT, tag
end

local function buildRadius(ud)
	local radius = ud.buildeeBuildRadius
	return radius and radius >= 0 and radius or ud.radius
end

---@class Job
---@field key string
---@field x number
---@field z number
---@field reach number how close the constructor has to be

---Where an order needs the constructor to be, or nil if that is not a place.
---@return Job?
local function jobOf(command, passenger)
	local id, params = command.id, command.params
	local x, z, reach
	if id < 0 then
		if not params[3] then
			return nil
		end
		x, z, reach = params[1], params[3], passenger.range + buildRadius(UnitDefs[-id])
	elseif id == CMD_MOVE then
		if not params[3] then
			return nil
		end
		x, z, reach = params[1], params[3], 0
	elseif isTargetJob[id] then
		if #params == 4 then
			x, z, reach = params[1], params[3], max(params[4], passenger.range)
		else
			local targetID = params[1]
			local _
			if targetID and targetID >= Game.maxUnits then
				local featureID = targetID - Game.maxUnits
				if not Spring.ValidFeatureID(featureID) then
					return nil
				end
				x, _, z = Spring.GetFeaturePosition(featureID)
				reach = passenger.range + (Spring.GetFeatureRadius(featureID) or 0)
			elseif targetID and spValidUnitID(targetID) then
				local speed = select(4, Spring.GetUnitVelocity(targetID))
				if speed and speed > 0.1 then
					return nil -- it would have moved on
				end
				x, _, z = spGetUnitPosition(targetID)
				reach = passenger.range + (Spring.GetUnitRadius(targetID) or 0)
			end
		end
	end
	if not x then
		return nil
	end
	return { key = id .. ":" .. math.floor(x) .. ":" .. math.floor(z), x = x, z = z, reach = reach }
end

---The engine puts an order of its own in front of a build order to clear a tree or rock from the spot.
local function isClearing(command, following)
	if command.id ~= CMD_RECLAIM or #command.params ~= 1 or not following or following.id >= 0 or not following.params[3] then
		return false
	end
	local featureID = command.params[1] - Game.maxUnits
	if featureID < 0 or not Spring.ValidFeatureID(featureID) then
		return false
	end
	local x, _, z = Spring.GetFeaturePosition(featureID)
	local ud = UnitDefs[-following.id]
	local margin = max(ud.xsize, ud.zsize) * 4 + (Spring.GetFeatureRadius(featureID) or 0) + 16
	return abs(x - following.params[1]) < margin and abs(z - following.params[3]) < margin
end

---Matches the engine, which measures build range in 3D.
local function isInReach(x, y, z, job)
	local dx, dy, dz = x - job.x, y - spGetGroundHeight(job.x, job.z), z - job.z
	local reach = max(job.reach, 48)
	return dx * dx + dy * dy + dz * dz <= reach * reach
end

local function isOnTrip(constructorID)
	for _, trip in pairs(trips) do
		if trip.constructorID == constructorID then
			return true
		end
	end
	return false
end

---While a leader works, the engine puts an order of its own in front of the guard order: to repair the same building.
local function isHelping(cmdID, targetID, leaderID)
	if not isTargetJob[cmdID] or not targetID or not spValidUnitID(leaderID) then
		return false
	end
	local _, leaderTarget = Spring.GetUnitWorkerTask(leaderID)
	return leaderTarget == targetID
end

---Whom a constructor assists.
---@return integer?
local function leaderOf(constructorID)
	local first = isWaiting(constructorID) and holds[constructorID] and 2 or 1
	local cmdID, _, _, targetID = spGetUnitCurrentCommand(constructorID, first)
	if cmdID == CMD_GUARD then
		return targetID
	end
	local nextID, _, _, leaderID = spGetUnitCurrentCommand(constructorID, first + 1)
	return nextID == CMD_GUARD and isHelping(cmdID, targetID, leaderID) and leaderID or nil
end

local readJobs ---@type function

---Where a constructor has to be to assist another: where that one works or is flown to, else where it is.
---@return Job? job
---@return Job? nextJob
---@return table[]? commands of the one it assists
local function readGuardJobs(leaderID, passenger, depth)
	local ud = spValidUnitID(leaderID) and UnitDefs[spGetUnitDefID(leaderID)]
	if not ud or not ud.isBuilder or ud.speed == 0 or depth > MAX_GUARD_CHAIN then
		return nil
	end
	local leader = constructor[ud.id] or { range = ud.buildDistance, speed = ud.speed }
	local job, nextJob, commands = readJobs(leaderID, leader, depth)
	local x, y, z = spGetUnitPosition(leaderID)

	-- the same place, but in reach of the assistant
	local function shared(place)
		return place
			and {
				key = "guard:" .. place.key,
				x = place.x,
				z = place.z,
				reach = place.reach > leader.range and place.reach - leader.range + passenger.range or passenger.range,
			}
	end

	if job and (spGetUnitTransporter(leaderID) or isOnTrip(leaderID) or isInReach(x, y, z, job)) then
		return shared(job), shared(nextJob), commands
	end
	if job then
		-- it walks: meet it on the way, as assistants would walk back to it from its job
		local distance = max(1, distance2D(x, z, job.x, job.z))
		local ahead = min(1, leader.speed * LEAD_TIME / distance)
		x, z = x + (job.x - x) * ahead, z + (job.z - z) * ahead
	end
	local key = string.format("%d:%d:%d", leaderID, math.floor(x / 256), math.floor(z / 256))
	return shared({ key = key, x = x, z = z, reach = 0 }), nil, commands
end

---The current job and the one after it, and the orders they come from.
---@return Job? job
---@return Job? nextJob
---@return table[]? commands
function readJobs(constructorID, passenger, depth)
	local commands = spGetUnitCommands(constructorID, LOOKAHEAD)
	if not commands then
		return nil
	end
	local job
	for i = 1, #commands do
		local command = commands[i]
		if command.id == CMD_WAIT then
			if i > 1 or not holds[constructorID] then
				return job, nil, commands -- the player's own
			end
		elseif
			not command.options.internal
			and not isClearing(command, commands[i + 1])
			and not (
				commands[i + 1]
				and commands[i + 1].id == CMD_GUARD
				and isHelping(command.id, command.params[1], commands[i + 1].params[1])
			)
		then -- the engine's own steps lead to the order behind them
			if command.id == CMD_GUARD and not job then
				return readGuardJobs(command.params[1], passenger, (depth or 0) + 1)
			end
			local found = jobOf(command, passenger)
			if job or not found then
				return job, found, commands
			end
			job = found
		end
	end
	return job, nil, commands
end

---Building, repairing, reclaiming or resurrecting right now: not to be disturbed.
local function isWorking(unitID)
	return Spring.GetUnitWorkerTask(unitID) ~= nil
end

--------------------------------------------------------------------------------
-- Deciding

local function canCarry(transportID, transport, constructorID, passenger)
	local api = WG.TransportAPI
	if tractorBeams and api then
		return api.CanPassengerFitInTransporter(transportID, constructorID, api.GetPendingSeats(transportID))
	end
	local cargo = Spring.GetUnitIsTransporting(transportID)
	return cargo ~= nil
		and #cargo == 0
		and passenger.xsize <= transport.size * Game.footprintScale
		and passenger.mass <= transport.mass
end

---Walking distance to a job. Unreachable jobs count as infinitely far: flying is the only way.
local function walkingDistance(constructorID, passenger, x, y, z, job)
	local frame = spGetGameFrame()
	local cached = paths[constructorID]
	if cached and cached.key == job.key and cached.expires > frame then
		return cached.length
	end
	local length = 0
	local goalY = spGetGroundHeight(job.x, job.z)
	local path = Spring.RequestPath(passenger.moveDef.id, x, y, z, job.x, goalY, job.z, max(job.reach, 16))
	local points = path and path:GetPathWayPoints()
	local fromX, fromZ = x, z
	if points then
		for i = 1, #points do
			length = length + distance2D(fromX, fromZ, points[i][1], points[i][3])
			fromX, fromZ = points[i][1], points[i][3]
		end
	end
	local short = distance2D(fromX, fromZ, job.x, job.z)
	if short > job.reach + 128 then
		length = HUGE
	else
		length = max(0, length - max(0, job.reach - short)) -- paths lead to the middle, it stops when in reach
	end
	paths[constructorID] = { key = job.key, expires = frame + PATH_LIFETIME, length = length }
	return length
end

---Set down for this job a moment ago: a landing spot that turned out too far is not worth another flight.
local function wasJustDelivered(constructorID, job, frame)
	local last = delivered[constructorID]
	return last ~= nil and last.key == job.key and frame - last.frame < RETRY_FRAMES
end

---Seconds to the next job over this many elmos, on foot or by air.
local function legTime(length, transport, passenger)
	return min(length / passenger.speed, HANDLING_TIME + length / transport.speed)
end

---Seconds the job after this one gains: a drop can be on its side of the job, while walking stops on the near side.
local function headStart(x, z, transport, passenger, job, nextJob)
	if not nextJob then
		return 0
	end
	local distance = max(1, distance2D(x, z, job.x, job.z))
	local stop = min(job.reach * 0.9, distance) / distance
	local stopX, stopZ = job.x + (x - job.x) * stop, job.z + (z - job.z) * stop
	local after = max(0, distance2D(stopX, stopZ, nextJob.x, nextJob.z) - nextJob.reach)
	local between = distance2D(job.x, job.z, nextJob.x, nextJob.z)
	local afterDrop = min(after, max(0, between - job.reach * 0.85 - nextJob.reach * 0.9))
	return legTime(after, transport, passenger) - legTime(afterDrop, transport, passenger)
end

---Seconds saved by flying to the job, nil if walking is as good.
local function savingOf(transportID, transport, constructorID, passenger, job, nextJob)
	local x, y, z = spGetUnitPosition(constructorID)
	local tx, _, tz = spGetUnitPosition(transportID)
	if not x or not tx or isInReach(x, y, z, job) then
		return nil
	end
	local straight = max(0, distance2D(x, z, job.x, job.z) - job.reach)
	local flying = (distance2D(x, z, tx, tz) + straight) / transport.speed + HANDLING_TIME
	flying = flying - headStart(x, z, transport, passenger, job, nextJob)
	local saving = straight / passenger.speed - flying
	if saving < MIN_SAVING then
		-- a detour or a cliff can still make it worth it
		saving = walkingDistance(constructorID, passenger, x, y, z, job) / passenger.speed - flying
	end
	return saving >= MIN_SAVING and saving or nil
end

---Rectangles that are going to be built on soon.
local function plannedBuildings(commands)
	local list = {}
	for i = 1, #commands do
		local command = commands[i]
		local ud = command.id < 0 and UnitDefs[-command.id]
		if ud and command.params[3] then
			local halfX, halfZ = ud.xsize * 4, ud.zsize * 4
			if (command.params[4] or 0) % 2 == 1 then
				halfX, halfZ = halfZ, halfX
			end
			list[#list + 1] = { x = command.params[1], z = command.params[3], halfX = halfX, halfZ = halfZ }
		end
	end
	return list
end

---Whether the constructor can be set down here. Goes by the terrain: TestMoveOrder fails out of sight.
local function isClear(x, z, passenger, planned, constructorID, transportID)
	if x < 32 or z < 32 or x > Game.mapSizeX - 32 or z > Game.mapSizeZ - 32 then
		return false
	end
	local moveDef = passenger.moveDef
	local slope = select(4, Spring.GetGroundNormal(x, z))
	if moveDef.maxSlope and slope and slope > moveDef.maxSlope * 0.9 then
		return false
	end
	local height = spGetGroundHeight(x, z)
	if height < 0 and moveDef.smClass ~= Game.speedModClasses.Hover then
		local depth = min(moveDef.depth or 0, 20) -- transports cannot lift units under water again
		if -height > depth then
			return false
		end
	end
	local margin = math.ceil(passenger.radius / 8) * 8 + 4 -- what the engine keeps clear, and a little more
	for i = 1, #planned do
		local spot = planned[i]
		if abs(x - spot.x) < spot.halfX + margin and abs(z - spot.z) < spot.halfZ + margin then
			return false
		end
	end
	local units = Spring.GetUnitsInCylinder(x, z, margin)
	for i = 1, #units do
		local unitID = units[i]
		if unitID ~= constructorID and unitID ~= transportID then
			local ud = UnitDefs[spGetUnitDefID(unitID)]
			if not ud or not ud.canFly then
				return false
			end
		end
	end
	local features = Spring.GetFeaturesInCylinder(x, z, margin)
	for i = 1, #features do
		if Spring.GetFeatureBlocking(features[i]) then
			return false
		end
	end
	return true
end

---The place to set the constructor down: soon there, and well placed for the job after it.
---In reach of the job, or in the closest clearing if there is no room for that, as in a forest.
---@return number? x
---@return number? z
---@return number? remaining elmos left to walk from there
local function pickDrop(transportID, transport, constructorID, passenger, job, nextJob, commands)
	local fromX, _, fromZ = spGetUnitPosition(transportID)
	local planned = plannedBuildings(commands or {})
	for otherID, trip in pairs(trips) do
		if otherID ~= transportID and trip.dropX then
			planned[#planned + 1] = { x = trip.dropX, z = trip.dropZ, halfX = passenger.radius, halfZ = passenger.radius }
		end
	end
	local bestX, bestZ, bestCost, bestRemaining

	local function try(radius, steps)
		for step = 0, radius == 0 and 0 or steps - 1 do
			local angle = step * 2 * math.pi / steps
			local x, z = job.x + radius * math.cos(angle), job.z + radius * math.sin(angle)
			local inReach = isInReach(x, spGetGroundHeight(x, z), z, job)
			local remaining = inReach and 0 or max(1, radius - job.reach)
			local cost = distance2D(fromX, fromZ, x, z) / transport.speed + remaining / passenger.speed
			if nextJob then
				local walk = max(0, distance2D(x, z, nextJob.x, nextJob.z) - nextJob.reach * 0.9)
				cost = cost + min(walk / passenger.speed, HANDLING_TIME)
			end
			if
				(not bestCost or cost < bestCost)
				and (inReach or radius > job.reach)
				and isClear(x, z, passenger, planned, constructorID, transportID)
			then
				bestX, bestZ, bestCost, bestRemaining = x, z, cost, remaining
			end
		end
	end

	-- the usual places, then every gap in reach, then further and further out
	if job.reach > 0 then
		for _, share in ipairs({ 0.85, 0.6, 0.4 }) do
			try(job.reach * share, 24)
		end
		if not bestX then
			for share = 0.95, 0.2, -0.075 do
				try(job.reach * share, 48)
			end
		end
	else
		for radius = 0, 48, 24 do
			try(radius, 24)
		end
	end
	for radius = job.reach + 24, job.reach + MAX_REMAINING_WALK, 24 do
		if bestX then
			break
		end
		try(radius, 32)
	end
	return bestX, bestZ, bestRemaining
end

---A place to set the constructor down close to where the transport is now.
local function pickDropHere(transportID, constructorID, passenger)
	local x, _, z = spGetUnitPosition(transportID)
	for radius = 0, 800, 40 do
		for step = 0, radius == 0 and 0 or 11 do
			local angle = step * math.pi / 6
			local px, pz = x + radius * math.cos(angle), z + radius * math.sin(angle)
			if isClear(px, pz, passenger, {}, constructorID, transportID) then
				return px, pz
			end
		end
	end
	return x, z
end

--------------------------------------------------------------------------------
-- Acting

local function insertFirst(unitID, cmdID, ...)
	spGiveOrderToUnit(unitID, CMD_INSERT, { 0, cmdID, 0, ... }, OPT_ALT)
end

local function removeTags(unitID, tags)
	if tags[1] then
		spGiveOrderToUnit(unitID, CMD_REMOVE, tags, 0)
	end
end

---Keeps WAIT in front of the constructor's queue. WAIT toggles, so it is never given twice in a row.
local function hold(constructorID, frame)
	local held = holds[constructorID]
	if not held then
		held = { ordered = -HUGE }
		holds[constructorID] = held
	end
	held.release = nil
	if frame - held.ordered > grace and not isWaiting(constructorID) then
		spGiveOrderToUnit(constructorID, CMD_WAIT, {}, 0)
		held.ordered = frame
	end
end

local function releaseHold(constructorID)
	if holds[constructorID] then
		holds[constructorID].release = true
	end
end

---Takes WAIT back, also one that has not arrived yet.
local function updateReleases(frame)
	for constructorID, held in pairs(holds) do
		if held.release and not spGetUnitTransporter(constructorID) then
			local waiting, tag = isWaiting(constructorID)
			if waiting then
				spGiveOrderToUnit(constructorID, CMD_REMOVE, { tag }, 0)
				holds[constructorID] = nil
			elseif frame - held.ordered > grace then
				holds[constructorID] = nil
			end
		end
	end
end

---With repeat on, finished loads and unloads come back behind the guard.
local function clearRepeated(transportID)
	local states = Spring.GetUnitStates(transportID)
	if not states or not states["repeat"] then
		return
	end
	local tags, behind = {}, false
	for i = 1, spGetUnitCommandCount(transportID) do
		local cmdID, _, tag = spGetUnitCurrentCommand(transportID, i)
		if behind and (isLoad[cmdID] or isUnload[cmdID]) then
			tags[#tags + 1] = tag
		end
		behind = behind or cmdID == CMD_GUARD
	end
	removeTags(transportID, tags)
end

local function endTrip(transportID, retryAt)
	local trip = trips[transportID]
	trips[transportID] = nil
	coolDown[trip.constructorID] = retryAt or coolDown[trip.constructorID]
	releaseHold(trip.constructorID)
	if spValidUnitID(transportID) then
		clearRepeated(transportID)
	end
end

local function updatePickup(transportID, trip, guard, frame)
	local constructorID = trip.constructorID
	local transport = transports[transportID]
	local passenger = constructor[spGetUnitDefID(constructorID)]
	local boarding = Spring.GetUnitRulesParam(constructorID, "inLoadAnim") == transportID
	if boarding then
		hold(constructorID, frame)
		return
	end
	if #guard.loads == 0 and frame - trip.ordered > grace then
		endTrip(transportID, frame + RETRY_FRAMES) -- the game refused it or gave up
		return
	end
	if frame - trip.started > PICKUP_TIMEOUT then
		removeTags(transportID, guard.loads)
		endTrip(transportID, frame + RETRY_FRAMES)
		return
	end
	local working = isWorking(constructorID)
	if working or (frame + transportID) % CHECK_FRAMES == 0 then
		local job, nextJob = readJobs(constructorID, passenger)
		local x, y, z = spGetUnitPosition(constructorID)
		if working or not job or isInReach(x, y, z, job) then
			-- also cancels a load that has not arrived yet: it is seen in the queue later
			if #guard.loads > 0 then
				removeTags(transportID, guard.loads)
				endTrip(transportID)
			end
			return
		end
		if trip.jobKey ~= job.key then
			if not savingOf(transportID, transport, constructorID, passenger, job, nextJob) and #guard.loads > 0 then
				removeTags(transportID, guard.loads)
				endTrip(transportID)
				return
			end
			trip.jobKey = job.key
		end
	end
	local x, _, z = spGetUnitPosition(constructorID)
	local tx, _, tz = spGetUnitPosition(transportID)
	if distance2D(x, z, tx, tz) < HOLD_DISTANCE and #guard.loads > 0 then
		hold(constructorID, frame)
	end
end

local function updateDelivery(transportID, trip, guard, frame)
	local constructorID = trip.constructorID
	hold(constructorID, frame)
	if #guard.loads > 0 then
		return -- a tractor beam is still lifting; an unload in front of the load would pick it up again
	end
	local ordered = #guard.unloads > 0
	if frame - trip.ordered <= grace or (ordered and (frame + transportID) % CHECK_FRAMES ~= 0) then
		return
	end

	local passenger = constructor[spGetUnitDefID(constructorID)]
	local job, nextJob, commands = readJobs(constructorID, passenger)
	local jobKey = job and job.key or "none"
	if ordered and trip.jobKey == jobKey then
		return
	end
	if trip.jobKey ~= jobKey then
		trip.tries = 0
	end
	if trip.tries >= MAX_UNLOAD_TRIES then
		endTrip(transportID, frame + RETRY_FRAMES)
		return
	end

	local x, z
	if job and trip.tries < MAX_UNLOAD_TRIES - 1 then
		x, z = pickDrop(transportID, transports[transportID], constructorID, passenger, job, nextJob, commands)
	end
	if not x then
		x, z = pickDropHere(transportID, constructorID, passenger)
	end
	trip.dropX, trip.dropZ = x, z
	insertFirst(transportID, CMD_UNLOAD_UNIT, x, spGetGroundHeight(x, z), z)
	removeTags(transportID, guard.unloads)
	trip.jobKey = jobKey
	trip.tries = trip.tries + 1
	trip.ordered = frame
end

local function updateTrips(frame)
	for transportID, trip in pairs(trips) do
		local constructorID = trip.constructorID
		local guard = readGuard(transportID)
		local carrier = spGetUnitTransporter(constructorID)
		if not spValidUnitID(constructorID) then
			endTrip(transportID)
		elseif not guard or guard.target ~= constructorID then
			endTrip(transportID) -- the player has other plans
		elseif carrier == transportID then
			if not trip.loaded then
				trip.loaded = true
				trip.ordered = -HUGE
				trip.jobKey = nil
			end
			updateDelivery(transportID, trip, guard, frame)
		elseif carrier then
			removeTags(transportID, guard.loads)
			endTrip(transportID)
		elseif trip.loaded then
			delivered[constructorID] = { key = trip.jobKey, frame = frame }
			endTrip(transportID)
		else
			updatePickup(transportID, trip, guard, frame)
		end
	end
end

local function newTrip(transportID, constructorID, loaded, frame, jobKey)
	trips[transportID] = {
		constructorID = constructorID,
		loaded = loaded,
		started = frame,
		ordered = loaded and -HUGE or frame,
		tries = 0,
		jobKey = jobKey,
	}
end

---Seconds until a constructor is done with what it builds, nil if it builds nothing.
local function timeLeft(constructorID)
	local buildingID = Spring.GetUnitIsBuilding(constructorID)
	local isBuilt, progress = false, nil
	if buildingID then
		isBuilt, progress = Spring.GetUnitIsBeingBuilt(buildingID)
	end
	if not isBuilt or not progress then
		return nil
	end
	local speed = UnitDefs[spGetUnitDefID(constructorID)].buildSpeed
	return UnitDefs[spGetUnitDefID(buildingID)].buildTime * (1 - progress) / max(1, speed)
end

---The leader is gone from this place before the assistant arrives: better wait and fly to the next one.
local function comesTooLate(transportID, transport, constructorID, job, nextJob)
	local leaderID = leaderOf(constructorID)
	if not leaderID or not nextJob or distance2D(job.x, job.z, nextJob.x, nextJob.z) < nextJob.reach + job.reach then
		return false
	end
	local left = timeLeft(leaderID)
	if not left then
		return false
	end
	local x, _, z = spGetUnitPosition(constructorID)
	local tx, _, tz = spGetUnitPosition(transportID)
	local way = distance2D(tx, tz, x, z) + distance2D(x, z, job.x, job.z)
	return left < way / transport.speed + HANDLING_TIME
end

---@return number? saving seconds, nil if there is nothing to do for this constructor
---@return string? jobKey
local function rate(transportID, transport, constructorID, frame)
	local passenger = builders[constructorID]
	if
		not passenger
		or frame < (coolDown[constructorID] or 0)
		or spGetUnitTransporter(constructorID)
		or holds[constructorID]
		or restores[constructorID]
		or isOnTrip(constructorID)
		or Spring.GetUnitIsBeingBuilt(constructorID)
		or Spring.GetUnitIsStunned(constructorID)
		or isWorking(constructorID)
		or not canCarry(transportID, transport, constructorID, passenger)
	then
		return nil
	end
	local job, nextJob, commands = readJobs(constructorID, passenger)
	if
		not job
		or wasJustDelivered(constructorID, job, frame)
		or comesTooLate(transportID, transport, constructorID, job, nextJob)
	then
		return nil
	end
	local saving = savingOf(transportID, transport, constructorID, passenger, job, nextJob)
	if not saving then
		return nil
	end
	-- no pickup without a place to go: only the walk that is left can spoil it
	local x, _, remaining = pickDrop(transportID, transport, constructorID, passenger, job, nextJob, commands)
	saving = x and (remaining == 0 or saving < HUGE) and saving - remaining / passenger.speed
	if not saving or saving < MIN_SAVING then
		coolDown[constructorID] = frame + NO_SPOT_FRAMES
		return nil
	end
	return saving, job.key
end

local function findWork(frame)
	local best = {} ---@type table<integer, { transportID: integer, saving: number, jobKey: string }> by constructor
	for transportID, transport in pairs(transports) do
		local cmdID, _, _, constructorID = spGetUnitCurrentCommand(transportID, 1)
		if
			cmdID == CMD_GUARD
			and not trips[transportID]
			and builders[constructorID]
			and not Spring.GetUnitIsBeingBuilt(transportID)
		then
			if spGetUnitTransporter(constructorID) == transportID then
				if frame >= (coolDown[constructorID] or 0) then
					newTrip(transportID, constructorID, true, frame)
				end
			else
				local saving, jobKey = rate(transportID, transport, constructorID, frame)
				if saving and (not best[constructorID] or saving > best[constructorID].saving) then
					best[constructorID] = { transportID = transportID, saving = saving, jobKey = jobKey }
				end
			end
		end
	end
	for constructorID, pick in pairs(best) do
		newTrip(pick.transportID, constructorID, false, frame, pick.jobKey)
		insertFirst(pick.transportID, CMD_LOAD_UNITS, constructorID)
	end
end

---Gives a queue back in one go. The first order replaces whatever is there, WAIT included.
local function restoreQueue(constructorID, commands)
	local orders = {}
	for i = 1, #commands do
		local command = commands[i]
		if not command.options.internal and not (i == 1 and command.id == CMD_WAIT) then
			local coded = command.options.coded
			local shifted = coded % (2 * OPT_SHIFT) >= OPT_SHIFT
			if #orders == 0 and shifted then
				coded = coded - OPT_SHIFT
			elseif #orders > 0 and not shifted then
				coded = coded + OPT_SHIFT
			end
			orders[#orders + 1] = { command.id, command.params, coded }
		end
	end
	if orders[1] then
		Spring.GiveOrderArrayToUnit(constructorID, orders)
		holds[constructorID] = nil
	else
		releaseHold(constructorID)
	end
end

--------------------------------------------------------------------------------
-- Callins

local function addUnit(unitID, unitDefID, teamID)
	if teamID == myTeamID and lightTransport[unitDefID] then
		transports[unitID] = lightTransport[unitDefID]
	end
	if teamID == myTeamID and constructor[unitDefID] then
		builders[unitID] = constructor[unitDefID]
	end
end

local function forgetUnit(unitID)
	transports[unitID] = nil
	builders[unitID] = nil
	holds[unitID] = nil
	restores[unitID] = nil
	coolDown[unitID] = nil
	delivered[unitID] = nil
	paths[unitID] = nil
	if trips[unitID] then
		releaseHold(trips[unitID].constructorID)
		trips[unitID] = nil
	end
end

local function reset()
	transports, builders, trips, holds, restores = {}, {}, {}, {}, {}
	coolDown, delivered, paths = {}, {}, {}
	myTeamID = Spring.GetMyTeamID()
	local units = Spring.GetTeamUnits(myTeamID)
	for i = 1, #units do
		addUnit(units[i], spGetUnitDefID(units[i]), myTeamID)
	end
end

function widget:Initialize()
	if Spring.IsReplay() or Spring.GetSpectatingState() then
		widgetHandler:RemoveWidget()
		return
	end
	reset()
	updateGrace()
	widget:SelectionChanged(Spring.GetSelectedUnits())
end

function widget:Shutdown()
	for constructorID in pairs(holds) do
		local waiting, tag = isWaiting(constructorID)
		if waiting and not spGetUnitTransporter(constructorID) then
			spGiveOrderToUnit(constructorID, CMD_REMOVE, { tag }, 0)
		end
	end
end

function widget:PlayerChanged()
	if Spring.GetSpectatingState() then
		widgetHandler:RemoveWidget()
	elseif Spring.GetMyTeamID() ~= myTeamID then
		reset()
	end
end

function widget:GameFrame(frame)
	for constructorID, commands in pairs(restores) do
		restores[constructorID] = nil
		if spValidUnitID(constructorID) then
			restoreQueue(constructorID, commands)
			-- until this arrives, Preserve Commands may have put back orders from before the flight
			coolDown[constructorID] = max(coolDown[constructorID] or 0, frame + grace)
		end
	end
	if frame % 60 == 0 then
		updateGrace()
	end
	if next(trips) then
		updateTrips(frame)
	end
	if next(holds) then
		updateReleases(frame)
	end
	if frame % SCAN_FRAMES == 0 and next(transports) then
		findWork(frame)
	end
end

function widget:UnitLoaded(unitID, unitDefID, unitTeam, transportID)
	local trip = trips[transportID]
	if trip and trip.constructorID == unitID then
		holds[unitID] = holds[unitID] or { ordered = -HUGE }
		holds[unitID].selected = selection[unitID]
	end
end

function widget:UnitUnloaded(unitID, unitDefID, unitTeam, transportID)
	local held = holds[unitID]
	if not held or unitTeam ~= myTeamID then
		return
	end
	-- the queue is still whole here; it is given back a frame later, after Preserve Commands has had its turn
	restores[unitID] = spGetUnitCommands(unitID, -1)
	-- the engine deselects passengers: undo that unless the player has picked something else since
	if held.selected and selectionCount == 0 then
		Spring.SelectUnitArray({ unitID }, true)
	end
end

function widget:SelectionChanged(units)
	selection, selectionCount = {}, #units
	onlyTransports = #units > 0
	for i = 1, #units do
		selection[units[i]] = true
		onlyTransports = onlyTransports and lightTransport[spGetUnitDefID(units[i])] ~= nil
	end
end

function widget:DefaultCommand(targetType, targetID)
	if
		GUARD_ON_RIGHT_CLICK
		and onlyTransports
		and targetType == "unit"
		and constructor[spGetUnitDefID(targetID)]
		and Spring.GetUnitTeam(targetID) == myTeamID
		and not Spring.GetUnitIsBeingBuilt(targetID)
	then
		return CMD_GUARD
	end
end

function widget:UnitCreated(unitID, unitDefID, unitTeam)
	addUnit(unitID, unitDefID, unitTeam)
end

function widget:UnitGiven(unitID, unitDefID, newTeam)
	addUnit(unitID, unitDefID, newTeam)
end

function widget:UnitTaken(unitID)
	forgetUnit(unitID)
end

function widget:UnitDestroyed(unitID)
	forgetUnit(unitID)
end
