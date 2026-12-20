-- Orchard AI: drives your vineyard / olive / coffee machine row by row on its own.
-- Author: FS Modding
OrchardAI = {}

-- ---------------------------------------------------------------- settings
OrchardAI.WORK_SPEED = 10          -- km/h in the rows
OrchardAI.TURN_SPEED = 7          -- km/h on the headland
OrchardAI.TURN_RADIUS = 4.0       -- m, smallest turn the machine can drive
OrchardAI.HEADLAND = 4.0          -- m driven past the row end before turning (also the straight run into the next row)
OrchardAI.ENTRY_SPEED = 4         -- km/h while lining up with the next row
OrchardAI.DEFAULT_SPACING = 2.8   -- m between rows, used when rows are taught by hand
OrchardAI.LOOKAHEAD = 3.5         -- m, how far ahead the steering looks
OrchardAI.STEER_GAIN = 2.2
OrchardAI.STEER_SIGN = -1         -- flip with vaSteerSign if the machine steers the wrong way
OrchardAI.SEARCH_RADIUS = 80      -- m, vine rows searched around the machine
OrchardAI.FULL_LEVEL = 1.0        -- pause only when the harvest tank is full
OrchardAI.UNLOAD_IDLE_TIME = 1000 -- ms without fill-level changes before resuming
OrchardAI.APPROACH = 10           -- m before the first row where the drive from the farm ends
OrchardAI.OBSTACLE_DISTANCE = 8   -- m in front of the machine checked for vehicles
OrchardAI.OBSTACLE_TIMEOUT = 20000 -- ms waiting for an obstacle before giving up
OrchardAI.STUCK_TIME = 2500       -- ms with throttle but no movement = stuck
OrchardAI.REVERSE_TIME = 3000     -- ms driving back when stuck
OrchardAI.MAX_TRIES = 4           -- free-up attempts before skipping ahead

-- ---------------------------------------------------------------- state
OrchardAI.vehicle = nil
OrchardAI.path = nil              -- { {x=, z=, work=, row=}, ... }
OrchardAI.index = 1
OrchardAI.working = false
OrchardAI.rowsTotal = 0
OrchardAI.teach = {}              -- hand taught points A, B, C
OrchardAI.loggedInput = false

-- small math helpers (do not depend on game helpers that may be missing)
local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function len2(x, z)
    return math.sqrt(x * x + z * z)
end

local atan2 = math.atan2 or function(y, x) return math.atan(y, x) end

local function notify(text)
    g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_INFO, text)
end

local function warn(text)
    g_currentMission:addIngameNotification(FSBaseMission.INGAME_NOTIFICATION_CRITICAL, text)
end

local function getControlledVehicle()
    if g_localPlayer ~= nil and g_localPlayer.getCurrentVehicle ~= nil then
        local v = g_localPlayer:getCurrentVehicle()
        if v ~= nil then return v end
    end
    local m = g_currentMission
    if m ~= nil and m.controlledVehicle ~= nil then return m.controlledVehicle end
    return nil
end

local function collect(vehicle, list, seen)
    if vehicle == nil or seen[vehicle] then return end
    seen[vehicle] = true
    table.insert(list, vehicle)
    if vehicle.getAttachedImplements ~= nil then
        for _, impl in ipairs(vehicle:getAttachedImplements()) do
            collect(impl.object, list, seen)
        end
    end
end

local function allVehicles(root)
    local list = {}
    collect(root, list, {})
    return list
end

local function steerNode(vehicle)
    return vehicle.steeringCenterNode or vehicle.rootNode
end

-- ---------------------------------------------------------------- rows from the game (vine system)

-- ---------------------------------------------------------------- which crop: machine and plantation

local function fruitName(index)
    if g_fruitTypeManager == nil or type(index) ~= "number" then return nil end
    local ft = g_fruitTypeManager:getFruitTypeByIndex(index)
    return ft ~= nil and ft.name or nil
end

-- collects fruit type indices from the spec tables of an object
local function collectFruits(object, out)
    for key, spec in pairs(object) do
        if type(key) == "string" and string.sub(key, 1, 5) == "spec_" and type(spec) == "table" then
            for k, v in pairs(spec) do
                if type(k) == "string" and not string.find(string.lower(k), "current", 1, true) then
                    local lk = string.lower(k)
                    if lk == "fruittype" or lk == "fruittypeindex" then
                        if type(v) == "number" then out[v] = true
                        elseif type(v) == "table" and type(v.index) == "number" then out[v.index] = true end
                    elseif (lk == "fruittypes" or lk == "fruittypeindices") and type(v) == "table" then
                        for a, b in pairs(v) do
                            if type(b) == "number" then out[b] = true
                            elseif type(a) == "number" and b == true then out[a] = true
                            elseif type(b) == "table" and type(b.index) == "number" then out[b.index] = true end
                        end
                    end
                end
            end
        end
    end
end

-- crop names (GRAPE, OLIVE, COFFEE...) the machine can harvest; nil = unknown (no limit)
function OrchardAI:machineCrops(vehicle)
    local found = {}
    for _, v in ipairs(allVehicles(vehicle)) do collectFruits(v, found) end
    local names, list = {}, {}
    for index in pairs(found) do
        local n = fruitName(index)
        if n ~= nil then names[n] = true; table.insert(list, n) end
    end
    -- machine names as a backup: grape / olive / coffee specs
    if #list == 0 then
        for _, v in ipairs(allVehicles(vehicle)) do
            for key in pairs(v) do
                if type(key) == "string" and string.sub(key, 1, 5) == "spec_" then
                    local k = string.lower(key)
                    if string.find(k, "olive", 1, true) then names.OLIVE = true end
                    if string.find(k, "coffee", 1, true) then names.COFFEE = true end
                    if string.find(k, "grape", 1, true) then names.GRAPE = true end
                end
            end
        end
        for n in pairs(names) do table.insert(list, n) end
    end
    table.sort(list)
    Logging.info("[OrchardAI] %s harvests: %s", vehicle:getName(), #list > 0 and table.concat(list, ", ") or "unknown (all plantations allowed)")
    return #list > 0 and names or nil
end

-- crop name of a plantation
function OrchardAI:plantationCrop(placeable)
    if placeable.oaCrop ~= nil then return placeable.oaCrop or nil end
    local found = {}
    collectFruits(placeable, found)
    local name = nil
    for index in pairs(found) do name = fruitName(index) or name end
    placeable.oaCrop = name or false
    Logging.info("[OrchardAI] plantation %s grows %s", placeable.getName ~= nil and placeable:getName() or "?", tostring(name))
    return name
end

-- only plantations of the crop this machine harvests
function OrchardAI:plantationAllowed(placeable)
    local allowed = self.allowedCrops
    if allowed == nil then return true end
    local crop = self:plantationCrop(placeable)
    if crop == nil then return true end
    return allowed[crop] == true
end

local function clipRowsToFarmland(rows, farmlandId, referenceX, referenceZ)
    local farmlandManager = g_farmlandManager
    if farmlandId == nil or farmlandManager == nil or farmlandManager.getFarmlandIdAtWorldPosition == nil then
        return nil
    end

    local clippedRows = {}
    local sampleStep = 0.25
    local edgeInset = 0.5
    for _, row in ipairs(rows) do
        local rowX, rowZ = row.bx - row.ax, row.bz - row.az
        local rowLength = len2(rowX, rowZ)
        if rowLength > edgeInset * 2 then
            local ux, uz = rowX / rowLength, rowZ / rowLength
            local intervals = {}
            local intervalStart, intervalEnd
            local sampleCount = math.ceil(rowLength / sampleStep)

            local function finishInterval()
                if intervalStart ~= nil then
                    table.insert(intervals, { start = intervalStart, finish = intervalEnd })
                    intervalStart, intervalEnd = nil, nil
                end
            end

            for i = 0, sampleCount do
                local distance = math.min(rowLength, i * sampleStep)
                local x, z = row.ax + ux * distance, row.az + uz * distance
                if farmlandManager:getFarmlandIdAtWorldPosition(x, z) == farmlandId then
                    if intervalStart == nil then intervalStart = distance end
                    intervalEnd = distance
                else
                    finishInterval()
                end
            end
            finishInterval()

            local referenceDistance = clamp(
                (referenceX - row.ax) * ux + (referenceZ - row.az) * uz, 0, rowLength)
            local bestInterval, bestDistance = nil, math.huge
            for _, interval in ipairs(intervals) do
                local distance = math.max(interval.start - referenceDistance,
                    referenceDistance - interval.finish, 0)
                if distance < bestDistance then
                    bestInterval, bestDistance = interval, distance
                end
            end

            if bestInterval ~= nil and bestInterval.finish - bestInterval.start > edgeInset * 2 then
                local startDistance = bestInterval.start + edgeInset
                local endDistance = bestInterval.finish - edgeInset
                table.insert(clippedRows, {
                    ax = row.ax + ux * startDistance,
                    az = row.az + uz * startDistance,
                    bx = row.ax + ux * endDistance,
                    bz = row.az + uz * endDistance,
                    off = row.off,
                })
            end
        end
    end

    return clippedRows
end

local function fruitSampleArea(row, distance, sampleWidth)
    local rowX, rowZ = row.bx - row.ax, row.bz - row.az
    local rowLength = len2(rowX, rowZ)
    local ux, uz = rowX / rowLength, rowZ / rowLength
    local px, pz = -uz, ux
    local halfLength, halfWidth = 1, sampleWidth * 0.5
    local cx, cz = row.ax + ux * distance, row.az + uz * distance
    return cx - ux * halfLength - px * halfWidth,
        cz - uz * halfLength - pz * halfWidth,
        cx + ux * halfLength - px * halfWidth,
        cz + uz * halfLength - pz * halfWidth,
        cx - ux * halfLength + px * halfWidth,
        cz - uz * halfLength + pz * halfWidth
end

local function findFruitTypeFromDensity(rows, spacing)
    if g_fruitTypeManager == nil or g_fruitTypeManager.getFruitTypes == nil
        or FSDensityMapUtil == nil or FSDensityMapUtil.getFruitArea == nil then
        return nil, nil
    end

    local candidateRows = {}
    for _, row in ipairs(rows) do
        if len2(row.bx - row.ax, row.bz - row.az) > 2 then
            table.insert(candidateRows, row)
        end
    end
    local rowCount = math.min(9, #candidateRows)
    if rowCount == 0 then return nil, nil end
    local sampleWidth = math.max(0.6, math.min(1.2, spacing * 0.4))
    local sampleFractions = { 0.15, 0.325, 0.5, 0.675, 0.85 }
    local bestType, bestHits, bestValue = nil, 0, 0

    for _, fruitType in pairs(g_fruitTypeManager:getFruitTypes()) do
        local name = type(fruitType.name) == "string" and string.upper(fruitType.name) or nil
        if type(fruitType.index) == "number" and name ~= nil
            and name ~= "GRASS" and name ~= "MEADOW" then
            local hits, totalValue = 0, 0
            for sampleRow = 1, rowCount do
                local rowIndex = math.floor((sampleRow - 0.5) * #candidateRows / rowCount) + 1
                local row = candidateRows[rowIndex]
                local rowLength = len2(row.bx - row.ax, row.bz - row.az)
                for _, fraction in ipairs(sampleFractions) do
                    local c1x, c1z, c2x, c2z, c3x, c3z =
                        fruitSampleArea(row, rowLength * fraction, sampleWidth)
                    local value = FSDensityMapUtil.getFruitArea(fruitType.index,
                        c1x, c1z, c2x, c2z, c3x, c3z, true, true)
                    if type(value) == "number" and value > 10 then
                        hits = hits + 1
                        totalValue = totalValue + value
                    end
                end
            end
            if hits > bestHits or (hits == bestHits and totalValue > bestValue) then
                bestType, bestHits, bestValue = fruitType, hits, totalValue
            end
        end
    end

    if bestHits > 0 then return bestType.index, bestType.name end
    return nil, nil
end

local function trimRowsToFruit(rows, fruitTypeIndex, spacing)
    if fruitTypeIndex == nil or FSDensityMapUtil == nil or FSDensityMapUtil.getFruitArea == nil then
        return 0, false, 0, 0, 0
    end

    local sampleLength = 2
    local sampleWidth = math.max(0.6, math.min(1.2, spacing * 0.4))
    local sampleStep = 1
    local trimmedCount = 0
    local sampleCountTotal, positiveSamples, maxFruitValue = 0, 0, 0

    for _, row in ipairs(rows) do
        local rowX, rowZ = row.bx - row.ax, row.bz - row.az
        local rowLength = len2(rowX, rowZ)
        if rowLength > sampleLength then
            local ux, uz = rowX / rowLength, rowZ / rowLength
            local px, pz = -uz, ux
            local intervals = {}
            local intervalStart, intervalEnd, missed = nil, nil, 0
            local sampleCount = math.ceil(rowLength / sampleStep)

            local function finishInterval()
                if intervalStart ~= nil then
                    table.insert(intervals, {
                        start = math.max(0, intervalStart - sampleLength * 0.5),
                        finish = math.min(rowLength, intervalEnd + sampleLength * 0.5),
                    })
                    intervalStart, intervalEnd, missed = nil, nil, 0
                end
            end

            for i = 0, sampleCount do
                local distance = math.min(rowLength, i * sampleStep)
                local c1x, c1z, c2x, c2z, c3x, c3z =
                    fruitSampleArea(row, distance, sampleWidth)
                local fruitValue = FSDensityMapUtil.getFruitArea(fruitTypeIndex,
                    c1x, c1z, c2x, c2z, c3x, c3z, true, true)

                if type(fruitValue) == "number" then
                    sampleCountTotal = sampleCountTotal + 1
                    maxFruitValue = math.max(maxFruitValue, fruitValue)
                end
                if type(fruitValue) == "number" and fruitValue > 10 then
                    positiveSamples = positiveSamples + 1
                    if intervalStart == nil then intervalStart = distance end
                    intervalEnd = distance
                    missed = 0
                elseif intervalStart ~= nil then
                    missed = missed + 1
                    if missed >= 2 then finishInterval() end
                end
            end
            finishInterval()

            if #intervals > 0 then
                local firstInterval = intervals[1]
                local lastInterval = intervals[#intervals]
                row.ax = row.ax + ux * firstInterval.start
                row.az = row.az + uz * firstInterval.start
                row.bx = row.ax + ux * (lastInterval.finish - firstInterval.start)
                row.bz = row.az + uz * (lastInterval.finish - firstInterval.start)
                trimmedCount = trimmedCount + 1
            end
        end
    end

    return trimmedCount, true, sampleCountTotal, positiveSamples, maxFruitValue
end

-- The detected lines are either exactly on a planted row or exactly between two rows, but not every
-- part of the plantation has lines between the rows, and the fruit density cannot tell them apart
-- (harvested rows have none, and bushes reach over to the lines between the rows). So the planted rows
-- are found with a grid: it starts at the line the machine stands on, has the row spacing as step
-- and is fitted through the lines near it. The line closest to each grid position is a planted row.
local function keepPlantedRows(rows, fruitTypeIndex, spacing, machineOffset)
    if #rows < 3 or spacing == nil or spacing < 0.5 then return rows, false end

    local scores = {}
    local densityAvailable = fruitTypeIndex ~= nil and FSDensityMapUtil ~= nil and FSDensityMapUtil.getFruitArea ~= nil
    for i, row in ipairs(rows) do
        local sum, count = 0, 0
        local rowLength = len2(row.bx - row.ax, row.bz - row.az)
        if densityAvailable and rowLength > 1 then
            for distance = 1, rowLength - 1, 2 do
                local c1x, c1z, c2x, c2z, c3x, c3z = fruitSampleArea(row, distance, 0.5)
                local value = FSDensityMapUtil.getFruitArea(fruitTypeIndex, c1x, c1z, c2x, c2z, c3x, c3z, true, true)
                if type(value) == "number" then sum, count = sum + value, count + 1 end
            end
        end
        scores[i] = count > 0 and sum / count or 0
    end

    local anchor, anchorDistance = 1, math.huge
    for i, row in ipairs(rows) do
        local d = math.abs(row.off - machineOffset)
        if d < anchorDistance then anchor, anchorDistance = i, d end
    end

    -- Lines come from the vine areas in the map data, which can reach past the plants. Lines outside the
    -- outermost line with any fruit are not rows; the machine's own line always stays.
    local first, last = anchor, anchor
    for i = 1, #rows do
        if scores[i] > 0 then first, last = math.min(first, i), math.max(last, i) end
    end
    if first > 1 or last < #rows then
        local innerRows, innerScores = {}, {}
        for i, row in ipairs(rows) do
            if i >= first and i <= last then
                table.insert(innerRows, row)
                table.insert(innerScores, scores[i])
            end
        end
        Logging.info("[OrchardAI] %d of %d lines lie outside the area with fruit and are ignored", #rows - #innerRows, #rows)
        anchor = anchor - first + 1
        rows, scores = innerRows, innerScores
        if #rows < 3 then return rows, false end
    end

    -- Fit a grid (row spacing and position) through the lines that sit near it, starting from the
    -- line the machine stands on. Fitting over the whole plantation averages out the noise of the
    -- single lines; chaining from line to line would carry that noise on.
    local origin = rows[anchor].off
    local missing = 0
    for _ = 1, 5 do
        local n, sumK, sumOff, sumKK, sumKOff = 0, 0, 0, 0, 0
        for _, row in ipairs(rows) do
            local k = math.floor((row.off - origin) / spacing + 0.5)
            if math.abs(row.off - (origin + k * spacing)) <= spacing * 0.3 then
                n, sumK, sumOff = n + 1, sumK + k, sumOff + row.off
                sumKK, sumKOff = sumKK + k * k, sumKOff + k * row.off
            end
        end
        local denominator = n * sumKK - sumK * sumK
        if n < 3 or denominator == 0 then break end
        spacing = (n * sumKOff - sumK * sumOff) / denominator
        origin = (sumOff - spacing * sumK) / n
    end

    -- per grid position the line closest to it is the planted row
    local planted, bestForSlot = {}, {}
    for i, row in ipairs(rows) do
        local k = math.floor((row.off - origin) / spacing + 0.5)
        local d = math.abs(row.off - (origin + k * spacing))
        if d <= spacing * 0.25 and (bestForSlot[k] == nil or d < bestForSlot[k].d) then
            bestForSlot[k] = { i = i, d = d }
        end
    end
    local firstSlot, lastSlot = math.huge, -math.huge
    for k, best in pairs(bestForSlot) do
        planted[best.i] = true
        firstSlot, lastSlot = math.min(firstSlot, k), math.max(lastSlot, k)
    end
    if firstSlot > lastSlot then
        Logging.warning("[OrchardAI] no line fits the row grid, keeping all lines")
        return rows, false
    end
    for k = firstSlot, lastSlot do
        if bestForSlot[k] == nil then missing = missing + 1 end
    end

    local result, description = {}, {}
    for i, row in ipairs(rows) do
        row.score, row.planted = scores[i], planted[i] == true
        if row.planted then table.insert(result, row) end
        table.insert(description, string.format("%.2f:%.0f%s", row.off, scores[i], row.planted and "*" or ""))
    end
    Logging.info("[OrchardAI] row classification: grid through the line at %.2f, spacing %.2f m, %d planted rows of %d lines, %d grid positions without a line (offset:density, * = planted): %s",
        rows[anchor].off, spacing, #result, #rows, missing, table.concat(description, " "))
    return result, true
end

-- returns list of rows { ax, az, bx, bz } (centre lines) or nil
function OrchardAI:rowsFromVineSystem(vehicle, atX, atZ)
    local system = g_currentMission.vineSystem
    if system == nil or system.nodes == nil then
        Logging.info("[OrchardAI] no vine system found")
        return nil
    end

    local vx, _, vz = getWorldTranslation(vehicle.rootNode)
    if atX ~= nil then vx, vz = atX, atZ end
    local segments = {}
    for node, placeable in pairs(system.nodes) do
        if type(node) == "number" and entityExists(node) and placeable ~= nil and placeable.getVineAreaByNode ~= nil
            and OrchardAI:plantationAllowed(placeable) then
            local sx, sz, wx, wz, hx, hz = placeable:getVineAreaByNode(node)
            if sx ~= nil and hx ~= nil then
                -- area = parallelogram start / width / height
                local cx = sx + (wx - sx) * 0.5 + (hx - sx) * 0.5
                local cz = sz + (wz - sz) * 0.5 + (hz - sz) * 0.5
                -- all segments are kept: rows can be much longer than the search radius.
                -- the radius is only used to find the plantation the machine stands in
                table.insert(segments, { sx = sx, sz = sz, wx = wx, wz = wz, hx = hx, hz = hz, cx = cx, cz = cz, placeable = placeable })
            end
        end
    end
    if #segments == 0 then
        Logging.info("[OrchardAI] vine system found, but no rows near the machine")
        return nil
    end

    -- plantation of the segment closest to the machine
    local nearest, nearestD = nil, math.huge
    for _, sg in ipairs(segments) do
        local d = len2(sg.cx - vx, sg.cz - vz)
        if d < nearestD then nearest, nearestD = sg, d end
    end
    if nearestD > self.SEARCH_RADIUS then
        Logging.info("[OrchardAI] nearest plantation is %.0f m away, too far", nearestD)
        return nil
    end
    local kept = {}
    for _, sg in ipairs(segments) do
        if sg.placeable == nearest.placeable then table.insert(kept, sg) end
    end
    segments = kept

    -- row direction: one of the two edges of the area. The right one lines the segment
    -- centres up into few long rows, the wrong one into many short lines across the rows.
    local function countLines(dx, dz)
        local px, pz = -dz, dx
        local offs = {}
        for _, sg in ipairs(segments) do table.insert(offs, sg.cx * px + sg.cz * pz) end
        table.sort(offs)
        local lines = 1
        for i = 2, #offs do
            if offs[i] - offs[i - 1] > 0.6 then lines = lines + 1 end
        end
        return lines
    end
    local e1x, e1z = nearest.wx - nearest.sx, nearest.wz - nearest.sz
    local e2x, e2z = nearest.hx - nearest.sx, nearest.hz - nearest.sz
    local l1, l2 = len2(e1x, e1z), len2(e2x, e2z)
    e1x, e1z, e2x, e2z = e1x / l1, e1z / l1, e2x / l2, e2z / l2
    local n1, n2 = countLines(e1x, e1z), countLines(e2x, e2z)
    local useSecond = n2 < n1
    -- strongest hint: the machine stands in a row, so the row runs the way the machine faces
    local fx, _, fz = localDirectionToWorld(vehicle.rootNode, 0, 0, 1)
    local d1, d2 = math.abs(fx * e1x + fz * e1z), math.abs(fx * e2x + fz * e2z)
    local how = "line test"
    if math.max(d1, d2) > 0.8 then
        useSecond = d2 > d1
        how = "machine heading"
    end
    local dx, dz = e1x, e1z
    if useSecond then dx, dz = e2x, e2z end
    local px, pz = -dz, dx                     -- perpendicular
    Logging.info("[OrchardAI] row direction: edge 1 -> %d lines (heading %.2f), edge 2 -> %d lines (heading %.2f), using edge %d by %s",
        n1, d1, n2, d2, useSecond and 2 or 1, how)

    -- merge segments that lie on the same line into one row
    -- sorted by offset so the result does not depend on the order the game hands out the segments
    for _, sg in ipairs(segments) do sg.off = sg.cx * px + sg.cz * pz end
    table.sort(segments, function(a, b) return a.off < b.off end)
    local rows = {}
    for _, sg in ipairs(segments) do
        local off = sg.off
        local corners = {
            { sg.sx, sg.sz }, { sg.wx, sg.wz }, { sg.hx, sg.hz },
            { sg.wx + sg.hx - sg.sx, sg.wz + sg.hz - sg.sz },
        }
        local tmin, tmax = math.huge, -math.huge
        for _, c in ipairs(corners) do
            local t = c[1] * dx + c[2] * dz
            tmin, tmax = math.min(tmin, t), math.max(tmax, t)
        end
        local row = nil
        for _, r in ipairs(rows) do
            if math.abs(r.off - off) < 1.0 then row = r break end
        end
        if row == nil then
            table.insert(rows, { off = off, offSum = off, offCount = 1, tmin = tmin, tmax = tmax })
        else
            row.offSum = row.offSum + off
            row.offCount = row.offCount + 1
            row.off = row.offSum / row.offCount
            row.tmin = math.min(row.tmin, tmin)
            row.tmax = math.max(row.tmax, tmax)
        end
    end
    table.sort(rows, function(a, b) return a.off < b.off end)

    local out = {}
    for _, r in ipairs(rows) do
        table.insert(out, {
            ax = px * r.off + dx * r.tmin, az = pz * r.off + dz * r.tmin,
            bx = px * r.off + dx * r.tmax, bz = pz * r.off + dz * r.tmax,
            off = r.off,
        })
    end
    local cropName = self:plantationCrop(nearest.placeable)
    local fruitType = cropName ~= nil and g_fruitTypeManager ~= nil
        and g_fruitTypeManager.getFruitTypeByName ~= nil
        and g_fruitTypeManager:getFruitTypeByName(cropName) or nil
    if fruitType == nil and self.allowedCrops ~= nil and g_fruitTypeManager ~= nil
        and g_fruitTypeManager.getFruitTypeByName ~= nil then
        local onlyAllowedCrop
        for name in pairs(self.allowedCrops) do
            if onlyAllowedCrop ~= nil then
                onlyAllowedCrop = nil
                break
            end
            onlyAllowedCrop = name
        end
        if onlyAllowedCrop ~= nil then
            cropName = onlyAllowedCrop
            fruitType = g_fruitTypeManager:getFruitTypeByName(onlyAllowedCrop)
        end
    end
    local fruitTypeIndex = fruitType ~= nil and fruitType.index or nil
    local farmlandManager = g_farmlandManager
    local referenceFarmlandId = farmlandManager ~= nil
        and farmlandManager.getFarmlandIdAtWorldPosition ~= nil
        and farmlandManager:getFarmlandIdAtWorldPosition(vx, vz) or nil
    local rawRowCount = #out
    out = clipRowsToFarmland(out, referenceFarmlandId, vx, vz)
    if out == nil then
        Logging.warning("[OrchardAI] farmland under the harvester could not be determined; refusing unbounded row endpoints")
        return nil
    end
    if #out == 0 then
        Logging.warning("[OrchardAI] no vine rows fall inside farmland %s", tostring(referenceFarmlandId))
        return nil
    end
    Logging.info("[OrchardAI] retained %d of %d row lines inside farmland %s",
        #out, rawRowCount, tostring(referenceFarmlandId))

    local offsets = {}
    for _, row in ipairs(out) do
        table.insert(offsets, ((row.ax + row.bx) * 0.5) * px + ((row.az + row.bz) * 0.5) * pz)
    end
    table.sort(offsets)
    -- The detected lines alternate between planted rows and the gaps between them. A planted row
    -- is not necessarily halfway between its two gap lines, so a single gap says little about the
    -- row spacing: measure from every second line instead (planted row to planted row).
    local rowGaps = {}
    for i = 3, #offsets do
        local gap = offsets[i] - offsets[i - 2]
        if gap > 2 then table.insert(rowGaps, gap) end
    end
    table.sort(rowGaps)
    local medianGap = rowGaps[math.max(1, math.floor(#rowGaps / 2 + 0.5))]
    self.spacing = medianGap ~= nil and medianGap or self.DEFAULT_SPACING

    if fruitTypeIndex == nil then
        fruitTypeIndex, cropName = findFruitTypeFromDensity(out, self.spacing)
        if fruitTypeIndex ~= nil then
            Logging.info("[OrchardAI] inferred plantation crop %s (index %s) from density",
                tostring(cropName), tostring(fruitTypeIndex))
        end
    end
    local refinedRows, fruitScanAvailable, sampleCount, positiveSamples, maxFruitValue =
        trimRowsToFruit(out, fruitTypeIndex, self.spacing)
    if not fruitScanAvailable then
        Logging.warning("[OrchardAI] fruit-density data unavailable for %s; keeping farmland-clipped endpoints",
            tostring(cropName))
    elseif refinedRows < #out then
        Logging.warning("[OrchardAI] fruit density refined %d of %d row endpoints; remaining rows keep farmland-clipped endpoints",
            refinedRows, #out)
    end
    local classified
    out, classified = keepPlantedRows(out, fruitTypeIndex, self.spacing, vx * px + vz * pz)
    if classified then
        local plantedGaps = {}
        for i = 2, #out do table.insert(plantedGaps, out[i].off - out[i - 1].off) end
        table.sort(plantedGaps)
        self.spacing = plantedGaps[math.max(1, math.floor(#plantedGaps / 2 + 0.5))] or self.spacing
        Logging.info("[OrchardAI] %d planted rows, spacing %.2f m", #out, self.spacing)
    end
    Logging.info("[OrchardAI] fruit-density scan for %s (index %s): %d/%d samples above 10, maximum %.2f; refined %d/%d rows",
        tostring(cropName), tostring(fruitTypeIndex), positiveSamples, sampleCount, maxFruitValue, refinedRows, #out)
    notify(string.format(g_i18n:getText("oa_fruitScan"), tostring(cropName or "?"),
        tostring(fruitTypeIndex or "?"), positiveSamples, sampleCount, maxFruitValue, refinedRows, #out))
    Logging.info("[OrchardAI] %d vine segments merged into %d rows, spacing %.2f m; fruit data refined %d row endpoints on farmland %s",
        #segments, #out, self.spacing, refinedRows, tostring(referenceFarmlandId))
    return out
end

-- ---------------------------------------------------------------- rows taught by hand

-- A = start of first row, B = end of first row, C = any point in the last row
function OrchardAI:rowsFromTeach()
    local t = self.teach
    if t.A == nil or t.B == nil or t.C == nil then return nil end
    local dx, dz = t.B.x - t.A.x, t.B.z - t.A.z
    local len = len2(dx, dz)
    if len < 5 then return nil end
    dx, dz = dx / len, dz / len
    local px, pz = -dz, dx
    local side = (t.C.x - t.A.x) * px + (t.C.z - t.A.z) * pz
    local spacing = self.DEFAULT_SPACING
    local count = math.floor(math.abs(side) / spacing + 0.5) + 1
    local sign = side >= 0 and 1 or -1
    local rows = {}
    for i = 0, count - 1 do
        local o = i * spacing * sign
        table.insert(rows, {
            ax = t.A.x + px * o, az = t.A.z + pz * o,
            bx = t.B.x + px * o, bz = t.B.z + pz * o,
            off = o,
        })
    end
    self.spacing = spacing
    local trimmed = self:trimRowsToVines(rows, dx, dz, px, pz)
    Logging.info("[OrchardAI] taught rows: %d rows, %.1f m long, %.2f m apart, %d rows measured from the plants", count, len, spacing, trimmed)
    return rows
end

-- each row gets its own length: start and end are taken from the plants found on that row line
function OrchardAI:trimRowsToVines(rows, dx, dz, px, pz)
    local system = g_currentMission.vineSystem
    if system == nil or system.nodes == nil then return 0 end
    local centres = {}
    for node, placeable in pairs(system.nodes) do
        if type(node) == "number" and entityExists(node) and placeable ~= nil and placeable.getVineAreaByNode ~= nil
            and OrchardAI:plantationAllowed(placeable) then
            local sx, sz, wx, wz, hx, hz = placeable:getVineAreaByNode(node)
            if sx ~= nil and hx ~= nil then
                local corners = { { sx, sz }, { wx, wz }, { hx, hz }, { wx + hx - sx, wz + hz - sz } }
                local tmin, tmax, off = math.huge, -math.huge, 0
                for _, c in ipairs(corners) do
                    local t = c[1] * dx + c[2] * dz
                    tmin, tmax = math.min(tmin, t), math.max(tmax, t)
                    off = off + (c[1] * px + c[2] * pz) * 0.25
                end
                table.insert(centres, { off = off, tmin = tmin, tmax = tmax })
            end
        end
    end
    local trimmed = 0
    for _, r in ipairs(rows) do
        local roff = r.ax * px + r.az * pz
        local tmin, tmax = math.huge, -math.huge
        for _, c in ipairs(centres) do
            if math.abs(c.off - roff) < 1.0 then
                tmin, tmax = math.min(tmin, c.tmin), math.max(tmax, c.tmax)
            end
        end
        if tmax > tmin then
            r.ax, r.az = px * roff + dx * tmin, pz * roff + dz * tmin
            r.bx, r.bz = px * roff + dx * tmax, pz * roff + dz * tmax
            trimmed = trimmed + 1
        end
    end
    return trimmed
end

-- ---------------------------------------------------------------- path

local function addTurn(path, ex, ez, dx, dz, nx, nz, radius, headland, row, direct)
    -- from row end (ex, ez) heading (dx, dz) to next row start (nx, nz) heading back.
    -- rows can end at different places, so the turn starts past the end that sticks out more
    local te, tn = ex * dx + ez * dz, nx * dx + nz * dz
    local tmax = math.max(te, tn) + headland
    local p1x, p1z = ex + dx * (tmax - te), ez + dz * (tmax - te)
    local p2x, p2z = nx + dx * (tmax - tn), nz + dz * (tmax - tn)
    -- straight out of the row
    local outSteps = math.max(1, math.floor((tmax - te) / 3))
    for i = 1, outSteps do
        local f = i / outSteps
        table.insert(path, { x = ex + (p1x - ex) * f, z = ez + (p1z - ez) * f, work = false, row = row })
    end
    local cx, cz = (p1x + p2x) * 0.5, (p1z + p2z) * 0.5
    local half = len2(p1x - cx, p1z - cz)
    if half < 0.01 then return end
    local lx, lz = (p2x - cx) / half, (p2z - cz) / half      -- sideways, towards the next row

    if half >= radius or direct then
        -- Use a direct half-turn instead of looping around a bulb when rows are close.
        for i = 1, 11 do
            local a = math.pi * i / 12
            table.insert(path, {
                x = cx - lx * half * math.cos(a) + dx * radius * math.sin(a),
                z = cz - lz * half * math.cos(a) + dz * radius * math.sin(a),
                work = false, row = row,
            })
        end
    else
        -- next row too close for the turning circle: bulb turn.
        -- swing out away from the next row, go round a big circle on the headland, come back into the next row
        local k = math.sqrt(radius * radius - half * half)
        local ox, oz = cx + dx * k, cz + dz * k               -- centre of the big circle
        local a1 = atan2(-k, -half)                           -- angle of the exit point
        local a2 = atan2(-k, half) - 2 * math.pi              -- angle of the entry point, going the long way round
        local steps = 20
        for i = 1, steps - 1 do
            local a = a1 + (a2 - a1) * i / steps
            table.insert(path, {
                x = ox + lx * radius * math.cos(a) + dx * radius * math.sin(a),
                z = oz + lz * radius * math.cos(a) + dz * radius * math.sin(a),
                work = false, row = row,
            })
        end
    end
    table.insert(path, { x = p2x, z = p2z, work = false, row = row })

    -- straight run into the next row, with points close together so it lines up exactly
    local inSteps = math.max(2, math.floor((tmax - tn) / 1.5))
    for i = 0, inSteps - 1 do
        local f = i / inSteps
        table.insert(path, { x = p2x + (nx - p2x) * f, z = p2z + (nz - p2z) * f, work = false, row = row, entry = true })
    end
end

-- Pick one-way rows by physical offset, not candidate-list position. This
-- tolerates missing or extra detected lines without selecting a half-row.
local function rowOrder(rows, first, spacing)
    local n = #rows
    local function offset(i)
        return rows[i].off or (i - 1) * spacing
    end

    local firstOffset = offset(first)
    local leftDistance = math.abs(firstOffset - offset(1))
    local rightDistance = math.abs(offset(n) - firstOffset)
    local dir = rightDistance >= leftDistance and 1 or -1
    local order, used = { first }, { [first] = true }
    local targetSpacing = spacing * 2
    local tolerance = spacing * 0.35

    -- Each row is found relative to the row picked before it, not relative to the first row.
    -- Otherwise a small error in the spacing adds up until a line between two rows is closer to the target.
    local currentOffset = firstOffset
    for _ = 1, n do
        local targetOffset = currentOffset + dir * targetSpacing
        local best, bestDistance = nil, math.huge
        for i = 1, n do
            local rowOffset = offset(i)
            if not used[i] and (rowOffset - currentOffset) * dir > 0 then
                local distance = math.abs(rowOffset - targetOffset)
                if distance < bestDistance then
                    best, bestDistance = i, distance
                end
            end
        end
        if best == nil then break end
        if bestDistance > tolerance then
            Logging.warning("[OrchardAI] no line within %.2f m of offset %.2f (nearest %.2f m off), row skipped",
                tolerance, targetOffset, bestDistance)
            currentOffset = targetOffset
        else
            table.insert(order, best)
            used[best] = true
            currentOffset = offset(best)
        end
    end
    -- Rows are worked outwards from the machine, so the first row without anything left to harvest
    -- means the rest has been harvested already. The scan found no fruit on it at all.
    for k = 2, #order do
        local score = rows[order[k]].score
        if score ~= nil and score <= 0 then
            Logging.info("[OrchardAI] row %d of %d (offset %.2f) has nothing to harvest, stopping the route after row %d",
                k, #order, offset(order[k]), k - 1)
            for j = #order, k, -1 do table.remove(order, j) end
            break
        end
    end
    Logging.info("[OrchardAI] row offsets: first %.2f, spacing %.2f, picked %s",
        firstOffset, spacing, table.concat((function()
            local t = {}
            for _, i in ipairs(order) do t[#t + 1] = string.format("%.2f", offset(i)) end
            return t
        end)(), " "))

    return order
end

function OrchardAI:buildPath(vehicle, rows)
    local vx, _, vz = getWorldTranslation(vehicle.rootNode)
    local n = #rows
    local spacing = self.spacing or self.DEFAULT_SPACING

    -- start on the row closest to the machine, from where it stands, in the direction it faces
    local fx, _, fz = localDirectionToWorld(vehicle.rootNode, 0, 0, 1)
    local first, firstDist, startAtA, startT = 1, math.huge, true, 0
    for i, r in ipairs(rows) do
        local rx, rz = r.bx - r.ax, r.bz - r.az
        local rl = len2(rx, rz)
        if rl > 0.01 then
            local ux, uz = rx / rl, rz / rl
            local t = clamp((vx - r.ax) * ux + (vz - r.az) * uz, 0, rl)
            local cx, cz = r.ax + ux * t, r.az + uz * t
            local d = len2(vx - cx, vz - cz)
            if d < firstDist then
                first, firstDist = i, d
                startAtA = (fx * ux + fz * uz) >= 0      -- facing towards B: drive A -> B
                startT = startAtA and t or (rl - t)
            end
        end
    end
    self.startSkip = startT
    self.plan = {
        rows = rows,
        order = rowOrder(rows, first, spacing),
        startAtA = startAtA,
        spacing = spacing,
    }
    self.turnVariant = {}
    return self:generatePath()
end

-- turn shapes tried one after another when a turn is blocked: { extra radius, extra headland }
OrchardAI.TURN_VARIANTS = {
    { 0, 0, true }, -- short U-turn before trying the wider bulb turn
    { 0, 0 },      -- bulb turn with the configured radius
    { 0, 3 },      -- further out on the headland
    { 2, 0 },      -- wider circle
    { 2, 4 },      -- wider and further out
    { 0, 3, true },  -- turn the other way: straight towards the next row, further out
    { -1, -1.5 },  -- tighter and closer to the rows
}

function OrchardAI:generatePath()
    local plan = self.plan
    local rows, order = plan.rows, plan.order
    local path = {}
    self.turnStarts = {}
    local fromA = plan.startAtA
    local count = 0
    for k, current in ipairs(order) do
        count = count + 1
        local r = rows[current]
        local sx, sz, ex, ez = r.ax, r.az, r.bx, r.bz
        if not fromA then sx, sz, ex, ez = r.bx, r.bz, r.ax, r.az end
        local len = len2(ex - sx, ez - sz)
        if len < 0.5 then len = 0.5 end
        local dx, dz = (ex - sx) / len, (ez - sz) / len
        -- points along the row every 3 m
        local steps = math.max(1, math.floor(len / 3))
        local skipLen = (count == 1) and (self.startSkip or 0) + 2 or 0
        for i = 0, steps do
            local t = i / steps
            if t * len >= skipLen or i == steps then
                table.insert(path, {
                    x = sx + (ex - sx) * t, z = sz + (ez - sz) * t,
                    work = true, row = count,
                })
            end
        end

        local nextRow = order[k + 1]
        if nextRow ~= nil then
            local nr = rows[nextRow]
            -- next row starts at the same end where we are now
            local nax, naz = nr.ax, nr.az
            local da = len2(nr.ax - ex, nr.az - ez)
            local db = len2(nr.bx - ex, nr.bz - ez)
            local nextFromA = da <= db
            if not nextFromA then nax, naz = nr.bx, nr.bz end

            local variant = self.TURN_VARIANTS[self.turnVariant[count] or 1]
            local radius = math.max(3, self.TURN_RADIUS + variant[1])
            local headland = math.max(1.5, self.HEADLAND + variant[2])
            local first = #path + 1
            addTurn(path, ex, ez, dx, dz, nax, naz, radius, headland, count, variant[3] == true)
            for i = first, #path do path[i].turn = count end
            self.turnStarts[count] = first
            fromA = nextFromA
        end
    end
    self.rowsTotal = count
    Logging.info("[OrchardAI] one-way path: candidate lines %s, %d points, spacing %.2f m",
        table.concat(order, ","), #path, plan.spacing)
    return path
end

-- ---------------------------------------------------------------- machine control

function OrchardAI:setWorking(work)
    if self.working == work then return end
    self.working = work
    for _, v in ipairs(allVehicles(self.vehicle)) do
        if work then
            if v.aiImplementStartLine ~= nil then v:aiImplementStartLine() end
            if v.setIsTurnedOn ~= nil and v.getCanBeTurnedOn ~= nil and v:getCanBeTurnedOn()
                and v.getIsTurnedOn ~= nil and not v:getIsTurnedOn() then
                v:setIsTurnedOn(true)
            end
        else
            if v.aiImplementEndLine ~= nil then v:aiImplementEndLine() end
        end
    end
end

function OrchardAI:setSpeed(kmh)
    -- speed is held by the AI throttle (see update)
end

function OrchardAI:refreshVehicleActionEvents(vehicle)
    for _, v in ipairs(allVehicles(vehicle)) do
        if v.requestActionEventUpdate ~= nil then v:requestActionEventUpdate() end
    end
end

function OrchardAI:getHarvestFillLevel()
    local fullestLevel = nil
    for _, v in ipairs(allVehicles(self.vehicle)) do
        local combine = v.spec_combine
        local spec = v.spec_fillUnit
        if combine ~= nil and combine.fillUnitIndex ~= nil and spec ~= nil and spec.fillUnits ~= nil
            and v.getFillUnitFillLevel ~= nil then
            local unit = spec.fillUnits[combine.fillUnitIndex]
            if unit ~= nil and unit.capacity ~= nil and unit.capacity > 0 then
                local level = v:getFillUnitFillLevel(combine.fillUnitIndex) / unit.capacity
                if fullestLevel == nil or level > fullestLevel then
                    fullestLevel = level
                end
            end
        end
    end
    return fullestLevel
end

-- only the harvest tank counts (not fuel, DEF or air)
function OrchardAI:isFull()
    local fillLevel = self:getHarvestFillLevel()
    return fillLevel ~= nil and fillLevel >= self.FULL_LEVEL
end

function OrchardAI:clearPlayerDriveInputs(vehicle)
    if vehicle.setAccelerationPedalInput ~= nil then vehicle:setAccelerationPedalInput(0) end
    if vehicle.setSteeringInput ~= nil then vehicle:setSteeringInput(0) end
    if vehicle.setCruiseControlState ~= nil and Drivable ~= nil
        and Drivable.CRUISECONTROL_STATE_OFF ~= nil then
        vehicle:setCruiseControlState(Drivable.CRUISECONTROL_STATE_OFF)
    end

    local spec = vehicle.spec_drivable
    if spec ~= nil then
        spec.axisForward, spec.axisForwardSend = 0, 0
        spec.axisSide, spec.axisSideSend, spec.axisSideLast = 0, 0, 0
        if spec.lastInputValues ~= nil then
            spec.lastInputValues.axisAccelerate = 0
            spec.lastInputValues.axisSteer = 0
        end
    end
end

function OrchardAI:extendUnloadingPipes()
    for _, v in ipairs(allVehicles(self.vehicle)) do
        local spec = v.spec_pipe
        if spec ~= nil and spec.numStates ~= nil and spec.targetState ~= nil
            and spec.targetState < spec.numStates
            and v.getIsPipeStateChangeAllowed ~= nil and v:getIsPipeStateChangeAllowed(spec.numStates)
            and v.setPipeState ~= nil then
            v:setPipeState(spec.numStates)
        end
    end
end

function OrchardAI:isUnloading()
    if Dischargeable == nil or Dischargeable.DISCHARGE_STATE_OFF == nil then return nil end
    local hasDischargeState = false
    for _, v in ipairs(allVehicles(self.vehicle)) do
        local spec = v.spec_dischargeable
        if spec ~= nil and spec.currentDischargeState ~= nil then
            hasDischargeState = true
            if spec.currentDischargeState ~= Dischargeable.DISCHARGE_STATE_OFF then
                return true
            end
        end
    end
    if hasDischargeState then return false end
    return nil
end

function OrchardAI:beginUnloadWait(fillLevel)
    self.waitingForUnload = true
    self.unloadStarted = false
    self.lastUnloadFillLevel = fillLevel
    self.unloadIdleTimer = 0
    self:setWorking(false)
    self:clearPlayerDriveInputs(self.vehicle)
    self:extendUnloadingPipes()
    notify(g_i18n:getText("oa_full"))
end

function OrchardAI:updateUnloadWait(dt)
    local fillLevel = self:getHarvestFillLevel()
    if fillLevel ~= nil and self.lastUnloadFillLevel ~= nil then
        local unloading = self:isUnloading()
        if fillLevel <= 0.001 then
            self.waitingForUnload = false
        elseif not self.unloadStarted then
            if unloading ~= false and fillLevel < self.lastUnloadFillLevel - 0.00001 then
                self.unloadStarted = true
                self.lastUnloadFillLevel = fillLevel
                self.unloadIdleTimer = 0
            end
        elseif unloading == true then
            self.lastUnloadFillLevel = fillLevel
            self.unloadIdleTimer = 0
        elseif unloading == false then
            self.waitingForUnload = false
        elseif fillLevel < self.lastUnloadFillLevel - 0.00001 then
            self.lastUnloadFillLevel = fillLevel
            self.unloadIdleTimer = 0
        elseif fillLevel > self.lastUnloadFillLevel + 0.00001 then
            self.lastUnloadFillLevel = fillLevel
            self.unloadIdleTimer = 0
        else
            self.unloadIdleTimer = self.unloadIdleTimer + dt
            if self.unloadIdleTimer >= self.UNLOAD_IDLE_TIME then
                self.waitingForUnload = false
            end
        end
    end

    if not self.waitingForUnload then
        self.unloadStarted = false
        self.lastUnloadFillLevel = nil
        self.unloadIdleTimer = 0
        notify(g_i18n:getText("oa_unloadDone"))
        return
    end

    self.axisForward = 0
    self.axisSide = 0
    self.handbrake = true
    self:clearPlayerDriveInputs(self.vehicle)
end

function OrchardAI:start(vehicleArg)
    local vehicle = vehicleArg or getControlledVehicle()
    if vehicle ~= nil then self.allowedCrops = self:machineCrops(vehicle) end
    if vehicle == nil then
        warn(g_i18n:getText("oa_needVehicle"))
        return
    end
    self.plan = nil
    local rows = self:rowsFromVineSystem(vehicle)
    if rows == nil or #rows == 0 then
        if self.allowedCrops ~= nil then
            local list = {}
            for n in pairs(self.allowedCrops) do table.insert(list, n) end
            warn(string.format(g_i18n:getText("oa_wrongCrop"), table.concat(list, ", ")))
        else
            warn(g_i18n:getText("oa_noRows"))
        end
        return
    end
    self.vehicle = vehicle
    self.path = self:buildPath(vehicle, rows)
    self.index = 1
    self.working = nil
    self.reverseTimer, self.stuckTimer, self.waitTimer, self.tries, self.waitNotified = nil, 0, 0, 0, false
    self.waitingForUnload, self.unloadStarted = false, false
    self.lastUnloadFillLevel, self.unloadIdleTimer = nil, 0
    self.helperShown = false
    self:refreshVehicleActionEvents(vehicle)

    if vehicle.getIsMotorStarted ~= nil and not vehicle:getIsMotorStarted() and vehicle.startMotor ~= nil then
        vehicle:startMotor()
    end
    self:setSpeed(self.TURN_SPEED)
    notify(string.format(g_i18n:getText("oa_started"), self.rowsTotal))
end

function OrchardAI:stop(textKey)
    local v = self.vehicle
    if v == nil then return end
    Logging.info("[OrchardAI] stopped: %s", tostring(textKey or "by player"))
    self:hideHelper()
    self:setWorking(false)
    for _, implement in ipairs(allVehicles(v)) do
        if implement.spec_combine ~= nil and implement.getIsTurnedOn ~= nil
            and implement.setIsTurnedOn ~= nil and implement:getIsTurnedOn() then
            implement:setIsTurnedOn(false)
        end
    end
    self:clearPlayerDriveInputs(v)
    self.axisForward, self.axisSide, self.handbrake = 0, 0, false
    self.waitingForUnload, self.unloadStarted = false, false
    self.lastUnloadFillLevel, self.unloadIdleTimer = nil, 0
    self.vehicle = nil
    self.path = nil
    self.plan = nil
    self:refreshVehicleActionEvents(v)
    notify(g_i18n:getText(textKey or "oa_stopped"))
end

-- ---------------------------------------------------------------- steering (virtual driver)

-- the machine is driven through the game's own vehicle physics call:
-- while Orchard AI is active, the driver's inputs are replaced by the AI's throttle and steering
local function speedKmh(vehicle)
    if vehicle.getLastSpeed ~= nil then return vehicle:getLastSpeed() end
    return (vehicle.lastSpeedReal or 0) * 3600
end

function OrchardAI.updateVehiclePhysics(vehicle, superFunc, axisForward, axisSide, doHandbrake, dt)
    local self = OrchardAI
    if vehicle == self.vehicle and self.path ~= nil then
        if not self.loggedInput then
            self.loggedInput = true
            Logging.info("[OrchardAI] driving through updateVehiclePhysics")
        end
        if self.waitingForUnload then
            return superFunc(vehicle, 0, 0, true, dt)
        end
        return superFunc(vehicle, self.axisForward or 0, self.axisSide or 0, self.handbrake == true, dt)
    end
    return superFunc(vehicle, axisForward, axisSide, doHandbrake, dt)
end

-- ---------------------------------------------------------------- obstacles

-- another vehicle in front of the machine? returns its name
function OrchardAI:obstacleAhead(v)
    local system = g_currentMission.vehicleSystem
    if system == nil or system.vehicles == nil then return nil end
    local own = {}
    for _, o in ipairs(allVehicles(v)) do own[o] = true end
    local size = v.size or {}
    local halfW = (size.width or 3) * 0.5
    local front = (size.length or 6) * 0.5 + (size.lengthOffset or 0)
    for _, other in ipairs(system.vehicles) do
        if not own[other] and other.rootNode ~= nil and entityExists(other.rootNode) then
            local ox, oy, oz = getWorldTranslation(other.rootNode)
            local lx, _, lz = worldToLocal(v.rootNode, ox, oy, oz)
            local os = other.size or {}
            local r = math.max(os.width or 2, os.length or 2) * 0.5
            if math.abs(lx) < halfW + r + 0.3 and lz > front - r and lz < front + self.OBSTACLE_DISTANCE + r then
                return other.getName ~= nil and other:getName() or "vehicle"
            end
        end
    end
    return nil
end

-- ---------------------------------------------------------------- driving to the plantation

-- nearest plantation of your farm: a point in it
function OrchardAI:findPlantation(vehicle)
    self.allowedCrops = self:machineCrops(vehicle)
    local system = g_currentMission.vineSystem
    if system == nil or system.nodes == nil then return nil end
    local farmId = g_currentMission.getFarmId ~= nil and g_currentMission:getFarmId() or 1
    local vx, _, vz = getWorldTranslation(vehicle.rootNode)
    local best, bestD = nil, math.huge
    local anyBest, anyD = nil, math.huge
    for node, placeable in pairs(system.nodes) do
        if type(node) == "number" and entityExists(node) and placeable ~= nil and placeable.getVineAreaByNode ~= nil
            and OrchardAI:plantationAllowed(placeable) then
            local owner = placeable.getOwnerFarmId ~= nil and placeable:getOwnerFarmId() or farmId
            local sx0, sz0, wx0, wz0, hx0, hz0 = placeable:getVineAreaByNode(node)
            if sx0 ~= nil and hx0 ~= nil then
                local cx0 = sx0 + (wx0 - sx0) * 0.5 + (hx0 - sx0) * 0.5
                local cz0 = sz0 + (wz0 - sz0) * 0.5 + (hz0 - sz0) * 0.5
                local d0 = len2(cx0 - vx, cz0 - vz)
                if d0 < anyD then anyBest, anyD = { x = cx0, z = cz0 }, d0 end
            end
            if owner == farmId then
                local sx, sz, wx, wz, hx, hz = placeable:getVineAreaByNode(node)
                if sx ~= nil and hx ~= nil then
                    local cx = sx + (wx - sx) * 0.5 + (hx - sx) * 0.5
                    local cz = sz + (wz - sz) * 0.5 + (hz - sz) * 0.5
                    local d = len2(cx - vx, cz - vz)
                    if d < bestD then best, bestD = { x = cx, z = cz }, d end
                end
            end
        end
    end
    if best == nil and anyBest ~= nil then
        -- plantation not registered to your farm (owner check failed): use the nearest one anyway
        if not self.loggedOwner then
            self.loggedOwner = true
            Logging.info("[OrchardAI] no plantation owned by farm %s found, using the nearest plantation", tostring(farmId))
        end
        return anyBest, anyD
    end
    return best, bestD
end

-- send the machine with the game's own helper (GoTo job) to the start of the nearest row
function OrchardAI:startTravel(vehicle)
    local target = self:findPlantation(vehicle)
    if target == nil then
        warn(g_i18n:getText("oa_noPlantation"))
        return
    end
    local rows = self:rowsFromVineSystem(vehicle, target.x, target.z)
    if rows == nil or #rows == 0 then
        warn(g_i18n:getText("oa_noRows"))
        return
    end
    -- the row end closest to the machine, and the direction into that row
    local vx, _, vz = getWorldTranslation(vehicle.rootNode)
    local bestD, ex, ez, ox, oz = math.huge, 0, 0, 0, 0
    for _, r in ipairs(rows) do
        for _, e in ipairs({ { r.ax, r.az, r.bx, r.bz }, { r.bx, r.bz, r.ax, r.az } }) do
            local d = len2(e[1] - vx, e[2] - vz)
            if d < bestD then bestD, ex, ez, ox, oz = d, e[1], e[2], e[3], e[4] end
        end
    end
    local dl = len2(ox - ex, oz - ez)
    if dl < 0.5 then return end
    local dx, dz = (ox - ex) / dl, (oz - ez) / dl
    local tx, tz = ex - dx * self.APPROACH, ez - dz * self.APPROACH

    if AIJobType == nil or AIJobStartRequestEvent == nil or g_currentMission.aiJobTypeManager == nil then
        warn(g_i18n:getText("oa_travelFail"))
        return
    end
    local job = g_currentMission.aiJobTypeManager:createJob(AIJobType.GOTO)
    if job == nil then
        warn(g_i18n:getText("oa_travelFail"))
        return
    end
    job.vehicleParameter:setVehicle(vehicle)
    job.positionAngleParameter:setPosition(tx, tz)
    job.positionAngleParameter:setAngle(atan2(dx, dz))
    if job.setValues ~= nil then job:setValues() end
    local farmId = g_currentMission:getFarmId()
    local ok = job:validate(farmId)
    if not ok then
        warn(g_i18n:getText("oa_travelFail"))
        Logging.info("[OrchardAI] GoTo job not valid")
        return
    end
    g_client:getServerConnection():sendEvent(AIJobStartRequestEvent.new(job, farmId))
    self.travel = { vehicle = vehicle, x = tx, z = tz, grace = 4000 }
    notify(string.format(g_i18n:getText("oa_travel"), math.floor(bestD)))
    Logging.info("[OrchardAI] driving to the plantation, %.0f m to the first row", bestD)
end

function OrchardAI:updateTravel(dt)
    local t = self.travel
    local v = t.vehicle
    if v == nil or v.rootNode == nil or not entityExists(v.rootNode) then
        self.travel = nil
        return
    end
    t.grace = t.grace - dt
    local active = v.getIsAIActive ~= nil and v:getIsAIActive()
    if active or t.grace > 0 then return end
    -- the helper has finished: arrived?
    local x, _, z = getWorldTranslation(v.rootNode)
    self.travel = nil
    if len2(x - t.x, z - t.z) < 25 then
        Logging.info("[OrchardAI] arrived at the plantation, starting the rows")
        self:start(v)
    else
        warn(g_i18n:getText("oa_travelFail"))
        Logging.info("[OrchardAI] helper stopped %.0f m before the plantation", len2(x - t.x, z - t.z))
    end
end

function OrchardAI:update(dt)
    if self.travel ~= nil then self:updateTravel(dt) end
    local v = self.vehicle
    if v == nil or self.path == nil then return end
    if v.rootNode == nil or not entityExists(v.rootNode) then
        self.vehicle, self.path, self.plan = nil, nil, nil
        return
    end

    if self.waitingForUnload then
        self:updateUnloadWait(dt)
        if self.waitingForUnload then
            self:driveWithoutDriver(v, dt)
            return
        end
    end

    if self:isFull() then
        self:beginUnloadWait(self:getHarvestFillLevel())
        self.axisForward, self.axisSide, self.handbrake = 0, 0, true
        self:driveWithoutDriver(v, dt)
        return
    end

    local node = steerNode(v)
    local x, _, z = getWorldTranslation(node)

    -- advance past points we reached
    while self.index < #self.path do
        local p = self.path[self.index]
        local lx, _, lz = worldToLocal(node, p.x, getTerrainHeightAtWorldPos(g_terrainNode, p.x, 0, p.z), p.z)
        -- Planned turn points only advance when close; a turn can loop behind the machine.
        local d = len2(p.x - x, p.z - z)
        if d < 1.5 or (p.turn == nil and lz < 0 and d < 4) then
            self.index = self.index + 1
        else
            break
        end
    end
    if self.index >= #self.path then
        self:stop("oa_done")
        return
    end

    -- Look ahead by distance along the route so close parts of a turn do not get shortcut.
    local target = self.path[self.index]
    local targetInTurn = false
    local remaining = self.LOOKAHEAD
    local previousX, previousZ = x, z
    for i = self.index, #self.path do
        local p = self.path[i]
        if p.turn ~= nil then targetInTurn = true end
        local distance = len2(p.x - previousX, p.z - previousZ)
        if distance >= remaining and distance > 0 then
            local f = remaining / distance
            target = {
                x = previousX + (p.x - previousX) * f,
                z = previousZ + (p.z - previousZ) * f,
            }
            break
        end
        remaining = remaining - distance
        previousX, previousZ = p.x, p.z
        target = p
    end
    local ty = getTerrainHeightAtWorldPos(g_terrainNode, target.x, 0, target.z)
    local lx, _, lz = worldToLocal(node, target.x, ty, target.z)
    local nextPoint = self.path[self.index + 1]
    local approachingTurn = targetInTurn or self.path[self.index].turn ~= nil
        or (nextPoint ~= nil and nextPoint.turn ~= nil)
    if lz < -1 and self.reverseTimer == nil and not approachingTurn then
        -- lost the route (target behind us): continue from the closest point in front
        local best, bestD = nil, math.huge
        for i = self.index, math.min(#self.path, self.index + 80) do
            local p = self.path[i]
            local py = getTerrainHeightAtWorldPos(g_terrainNode, p.x, 0, p.z)
            local _, _, pz = worldToLocal(node, p.x, py, p.z)
            local d = len2(p.x - x, p.z - z)
            if pz > 1 and d < bestD then best, bestD = i, d end
        end
        if best ~= nil and best ~= self.index then
            Logging.info("[OrchardAI] route point %d is behind, continuing from point %d", self.index, best)
            self.index = best
            target = self.path[math.min(#self.path, best + 1)]
            ty = getTerrainHeightAtWorldPos(g_terrainNode, target.x, 0, target.z)
            lx, _, lz = worldToLocal(node, target.x, ty, target.z)
        end
    end
    self.targetX, self.targetZ = target.x, target.z
    local angle = atan2(lx, math.max(lz, 0.1))
    self.axisSide = clamp(angle * self.STEER_GAIN * self.STEER_SIGN, -1, 1)

    -- throttle: hold the wanted speed, slower in sharp steering
    local wanted = (self.path[self.index].work and self.WORK_SPEED or self.TURN_SPEED)
    if self.path[self.index].entry then wanted = math.min(wanted, self.ENTRY_SPEED) end
    -- first metres of a row: still slow, until the machine sits straight in the row
    if self.path[self.index].work and self.index > 1 and self.path[self.index - 1].entry then
        wanted = math.min(wanted, self.ENTRY_SPEED)
    end
    self.wantedSpeed = wanted
    if math.abs(self.axisSide) > 0.7 then wanted = math.min(wanted, 4) end
    local speed = speedKmh(v)
    self.axisForward = clamp((wanted - speed) * 0.25 + 0.15, -1, 1)
    self.handbrake = false

    -- 1) freeing itself: drive back with the steering turned the other way, then try again
    if self.reverseTimer ~= nil then
        self.reverseTimer = self.reverseTimer - dt
        self.axisForward = -0.6
        self.axisSide = -(self.stuckSteer or 0)
        if self.reverseTimer <= 0 then
            self.reverseTimer = nil
            self.stuckTimer = 0
        end
        self:driveWithoutDriver(v, dt)
        return
    end

    -- 2) vehicle in front: stop and wait, give up after a while
    local blocker = self:obstacleAhead(v)
    if blocker ~= nil then
        self.axisForward = 0
        self.handbrake = true
        self.waitTimer = (self.waitTimer or 0) + dt
        if not self.waitNotified then
            self.waitNotified = true
            warn(string.format(g_i18n:getText("oa_obstacle"), blocker))
            Logging.info("[OrchardAI] obstacle ahead: %s, waiting", blocker)
        end
        local t = self.path[self.index].turn
        if t ~= nil and self.waitTimer > 4000 and (self.turnVariant[t] or 1) < #self.TURN_VARIANTS then
            -- on the headland: do not wait, go round it with another turn shape
            self.turnVariant[t] = (self.turnVariant[t] or 1) + 1
            self.path = self:generatePath()
            self.index = self.turnStarts[t] or self.index
            self.reverseTimer = self.REVERSE_TIME
            self.stuckSteer = self.axisSide
            self.waitTimer = 0
            notify(string.format(g_i18n:getText("oa_newRoute"), self.turnVariant[t], #self.TURN_VARIANTS))
            return
        end
        if self.waitTimer > self.OBSTACLE_TIMEOUT then
            self:stop("oa_blocked")
            return
        end
        self:driveWithoutDriver(v, dt)
        return
    end
    self.waitTimer, self.waitNotified = 0, false

    -- 3) stuck (vine post, slope, ditch...): throttle on but not moving
    if self.axisForward > 0.5 and speed < 0.5 then
        self.stuckTimer = (self.stuckTimer or 0) + dt
    else
        self.stuckTimer = 0
        if speed > 2 then self.tries = 0 end
    end
    if self.stuckTimer > self.STUCK_TIME and self.path[self.index].turn ~= nil then
        -- blocked on the headland: back up and try the next turn shape
        local t = self.path[self.index].turn
        local nextVariant = (self.turnVariant[t] or 1) + 1
        self.stuckSteer = self.axisSide
        self.stuckTimer = 0
        if nextVariant > #self.TURN_VARIANTS then
            Logging.info("[OrchardAI] turn %d blocked, all %d turn shapes tried", t, #self.TURN_VARIANTS)
            self:stop("oa_blocked")
            return
        end
        self.turnVariant[t] = nextVariant
        self.path = self:generatePath()
        self.index = self.turnStarts[t] or self.index
        self.reverseTimer = self.REVERSE_TIME
        Logging.info("[OrchardAI] turn %d blocked, backing up and trying turn shape %d", t, nextVariant)
        notify(string.format(g_i18n:getText("oa_newRoute"), nextVariant, #self.TURN_VARIANTS))
        return
    end
    if self.stuckTimer > self.STUCK_TIME then
        self.tries = (self.tries or 0) + 1
        self.stuckSteer = self.axisSide
        Logging.info("[OrchardAI] stuck at point %d, attempt %d", self.index, self.tries)
        if self.tries > self.MAX_TRIES * 2 then
            self:stop("oa_blocked")
            return
        elseif self.tries > self.MAX_TRIES then
            -- several attempts failed: skip a few points of the route
            self.index = math.min(#self.path - 1, self.index + 3)
            notify(g_i18n:getText("oa_skip"))
        else
            notify(g_i18n:getText("oa_stuck"))
        end
        self.reverseTimer = self.REVERSE_TIME
        self.stuckTimer = 0
        return
    end

    self.logTimer = (self.logTimer or 0) - dt
    if self.logTimer <= 0 then
        self.logTimer = 3000
        Logging.info("[OrchardAI] point %d/%d steer %.2f throttle %.2f speed %.1f km/h",
            self.index, #self.path, self.axisSide, self.axisForward, speed)
    end

    -- work on / off and speed
    local current = self.path[self.index]
    if current.work ~= self.working then
        self:setWorking(current.work)
        self:setSpeed(current.work and self.WORK_SPEED or self.TURN_SPEED)
        if current.work then
            notify(string.format(g_i18n:getText("oa_row"), current.row, self.rowsTotal))
        end
    end

    self:driveWithoutDriver(v, dt)
end

-- a farmer sitting in the cab while the AI drives (only for the looks)
function OrchardAI:showHelper(v)
    if self.helperShown then return end
    self.helperShown = true
    if v.setRandomVehicleCharacter ~= nil then
        local helper = nil
        if g_helperManager ~= nil and g_helperManager.getRandomHelper ~= nil then
            helper = g_helperManager:getRandomHelper()
        end
        v:setRandomVehicleCharacter(helper)
        self.helperVehicle = v
        Logging.info("[OrchardAI] helper character shown in the cab")
    else
        Logging.info("[OrchardAI] setRandomVehicleCharacter not found, no character in the cab")
    end
end

function OrchardAI:hideHelper()
    local v = self.helperVehicle
    self.helperVehicle = nil
    self.helperShown = false
    if v == nil or v.rootNode == nil or not entityExists(v.rootNode) then return end
    if v.getIsEntered ~= nil and v:getIsEntered() then return end
    if v.restoreVehicleCharacter ~= nil then
        v:restoreVehicleCharacter()
    elseif v.deleteVehicleCharacter ~= nil then
        v:deleteVehicleCharacter()
    end
end

-- leaving the cab switches the machine off (key B): while the AI works in a row, switch it on again
function OrchardAI:keepWorking(dt)
    if not self.working then return end
    self.keepTimer = (self.keepTimer or 0) - dt
    if self.keepTimer > 0 then return end
    self.keepTimer = 500
    for _, v in ipairs(allVehicles(self.vehicle)) do
        if v.getIsTurnedOn ~= nil and v.setIsTurnedOn ~= nil and not v:getIsTurnedOn()
            and v.getCanBeTurnedOn ~= nil and v:getCanBeTurnedOn() then
            v:setIsTurnedOn(true)
            if not self.loggedKeepOn then
                self.loggedKeepOn = true
                Logging.info("[OrchardAI] %s was switched off (driver left), switched on again", v:getName())
            end
        end
    end
end

-- with nobody in the cab the game does not drive the vehicle, so the AI does it itself
function OrchardAI:driveWithoutDriver(v, dt)
    local entered = v.getIsEntered ~= nil and v:getIsEntered()
    if v.raiseActive ~= nil then v:raiseActive() end
    self:keepWorking(dt)
    if entered then
        self.helperShown = false          -- the player sits in the cab, the game shows the player
        if not self.waitingForUnload then return end
    else
        self:showHelper(v)
    end
    if v.getIsMotorStarted ~= nil and not v:getIsMotorStarted() and v.startMotor ~= nil then
        v:startMotor()
    end
    local axisForward, axisSide = self.axisForward or 0, self.axisSide or 0

    -- best: the function the game's own helpers drive with (steers to a point and holds the speed)
    if AIVehicleUtil ~= nil and AIVehicleUtil.driveToPoint ~= nil and self.targetX ~= nil then
        local allowed = not self.handbrake
        local forwards = axisForward >= 0
        local tx, tz = self.targetX, self.targetZ
        local speed = self.wantedSpeed or self.WORK_SPEED
        if math.abs(axisSide) > 0.7 then speed = math.min(speed, 4) end
        if not forwards then
            -- backing up to get free: aim behind the machine
            local x, _, z = getWorldTranslation(v.rootNode)
            local fx, _, fz = localDirectionToWorld(v.rootNode, 0, 0, 1)
            tx, tz = x - fx * 6, z - fz * 6
            speed = 3
        end
        -- driveToPoint wants the target in the vehicle's own coordinates (like the game's helpers)
        local dirNode = (v.getAIDirectionNode ~= nil and v:getAIDirectionNode()) or v.steeringCenterNode or v.rootNode
        local ty = getTerrainHeightAtWorldPos(g_terrainNode, tx, 0, tz)
        local lx, _, lz = worldToLocal(dirNode, tx, ty, tz)

        self.signTimer = (self.signTimer or 0) + dt
        if self.signTimer > 1500 then
            self.signTimer = 0
            Logging.info("[OrchardAI] no driver: target local x %.1f z %.1f, steering angle %.2f, speed %.1f",
                lx, lz, v.rotatedTime or 0, speedKmh(v))
        end
        AIVehicleUtil.driveToPoint(v, dt, 1, allowed, forwards, lx, lz, speed)
        if not self.loggedNoDriver then
            self.loggedNoDriver = true
            Logging.info("[OrchardAI] driving without a driver in the cab (game helper steering)")
        end
        return
    end

    -- fallback: set the steering angle, then update the wheels
    if WheelsUtil ~= nil and WheelsUtil.updateWheelsPhysics ~= nil and v.maxRotTime ~= nil and v.minRotTime ~= nil then
        -- same mapping as the driver's steering input (negative = left)
        local target
        if axisSide < 0 then
            target = math.min(-v.maxRotTime * axisSide, v.maxRotTime)
        else
            target = math.max(v.minRotTime * axisSide, v.minRotTime)
        end
        local current = v.rotatedTime or 0
        local step = (v.maxRotTime - v.minRotTime) * dt / 1500       -- full lock to lock in 1.5 s
        if target > current then
            current = math.min(target, current + step)
        else
            current = math.max(target, current - step)
        end
        v.rotatedTime = current
        local speed = (v.lastSpeedReal or 0) * (v.movingDirection or 1)
        WheelsUtil.updateWheelsPhysics(v, dt, speed, axisForward, self.handbrake == true, true)
        if not self.loggedNoDriver then
            self.loggedNoDriver = true
            Logging.info("[OrchardAI] driving without a driver in the cab (helper steering)")
        end
    elseif v.updateVehiclePhysics ~= nil then
        v:updateVehiclePhysics(axisForward, axisSide, self.handbrake == true, dt)
        if not self.loggedNoDriver then
            self.loggedNoDriver = true
            Logging.info("[OrchardAI] driving without a driver in the cab (vehicle physics)")
        end
    end
end

function OrchardAI:draw()
    if drawDebugLine == nil then return end
    if self.path ~= nil then
        for i = 1, #self.path - 1 do
            local a, b = self.path[i], self.path[i + 1]
            local ay = getTerrainHeightAtWorldPos(g_terrainNode, a.x, 0, a.z) + 0.3
            local by = getTerrainHeightAtWorldPos(g_terrainNode, b.x, 0, b.z) + 0.3
            local r, g = 1, 0.6
            if a.work then r, g = 0.2, 1 end
            drawDebugLine(a.x, ay, a.z, r, g, 0.1, b.x, by, b.z, r, g, 0.1)
        end
    end
end

-- ---------------------------------------------------------------- keys

function OrchardAI:onToggle()
    if g_currentMission == nil then return end
    local v = getControlledVehicle()
    if self.vehicle == nil and v ~= nil then
        local _, dist = self:findPlantation(v)
        if dist ~= nil and dist > self.SEARCH_RADIUS and self.travel == nil then
            self:startTravel(v)
            return
        end
    end
    local now = g_time or 0
    if self.lastKeyTime ~= nil and now - self.lastKeyTime < 600 then return end
    self.lastKeyTime = now
    if self.vehicle ~= nil then self:stop() else self:start() end
end

local function teachPoint(name, textKey)
    local v = getControlledVehicle()
    if v == nil then
        warn(g_i18n:getText("oa_needVehicle"))
        return
    end
    local x, _, z = getWorldTranslation(steerNode(v))
    OrchardAI.teach[name] = { x = x, z = z }
    notify(g_i18n:getText(textKey))
end

function OrchardAI:onTeachA() OrchardAI.teach = {}; teachPoint("A", "oa_teachA") end
function OrchardAI:onTeachB() teachPoint("B", "oa_teachB") end
function OrchardAI:onTeachC() teachPoint("C", "oa_teachC") end

-- ---------------------------------------------------------------- console

function OrchardAI:consoleSpacing(v)
    local n = tonumber(v)
    if n == nil then return "usage: vaSpacing 2.8" end
    OrchardAI.DEFAULT_SPACING = n
    return "row spacing " .. n .. " m"
end
addConsoleCommand("vaSpacing", "Row spacing for taught rows", "consoleSpacing", OrchardAI)

function OrchardAI:consoleSpeed(w, t)
    OrchardAI.WORK_SPEED = tonumber(w) or OrchardAI.WORK_SPEED
    OrchardAI.TURN_SPEED = tonumber(t) or OrchardAI.TURN_SPEED
    return string.format("work %s km/h, turn %s km/h", OrchardAI.WORK_SPEED, OrchardAI.TURN_SPEED)
end
addConsoleCommand("vaSpeed", "Work and turn speed", "consoleSpeed", OrchardAI)

function OrchardAI:consoleRadius(r)
    OrchardAI.TURN_RADIUS = tonumber(r) or OrchardAI.TURN_RADIUS
    return "turn radius " .. OrchardAI.TURN_RADIUS .. " m"
end
addConsoleCommand("vaRadius", "Turning radius", "consoleRadius", OrchardAI)

function OrchardAI:consoleSteerSign()
    OrchardAI.STEER_SIGN = -OrchardAI.STEER_SIGN
    return "steer sign " .. OrchardAI.STEER_SIGN
end
addConsoleCommand("vaSteerSign", "Flip steering direction", "consoleSteerSign", OrchardAI)

-- ---------------------------------------------------------------- hooks and input

local function aiControlsVehicle(vehicle)
    local ai = OrchardAI.vehicle
    if ai == nil or OrchardAI.path == nil then return false end
    if vehicle == ai then return true end
    local root = vehicle.rootVehicle or (vehicle.getRootVehicle ~= nil and vehicle:getRootVehicle()) or nil
    return root == ai
end
OrchardAI.aiControlsVehicle = aiControlsVehicle

local function aiDrivesAlone(vehicle)
    local ai = OrchardAI.vehicle
    return aiControlsVehicle(vehicle)
        and not (ai.getIsEntered ~= nil and ai:getIsEntered())
end
OrchardAI.aiDrivesAlone = aiDrivesAlone

for _, className in ipairs({ "Vehicle", "Drivable", "AIJobVehicle", "AIVehicle", "AIDrivable" }) do
    local class = _G[className]
    if type(class) == "table" and class.getIsAIActive ~= nil then
        class.getIsAIActive = Utils.overwrittenFunction(class.getIsAIActive, function(vehicle, superFunc, ...)
            if aiControlsVehicle(vehicle) then return true end
            return superFunc(vehicle, ...)
        end)
        Logging.info("[OrchardAI] %s.getIsAIActive hooked", className)
    end
end

-- the game switches machines off when the driver leaves: not while Orchard AI works
local function isOrchardWorking(vehicle)
    return aiControlsVehicle(vehicle)
end

if TurnOnVehicle ~= nil and TurnOnVehicle.getCanToggleTurnedOn ~= nil then
    TurnOnVehicle.getCanToggleTurnedOn = Utils.overwrittenFunction(TurnOnVehicle.getCanToggleTurnedOn,
        function(vehicle, superFunc, ...)
            if isOrchardWorking(vehicle) then return false end
            return superFunc(vehicle, ...)
        end)
end

if TurnOnVehicle ~= nil then
    for _, name in ipairs({ "onLeaveRootVehicle", "onLeave" }) do
        if TurnOnVehicle[name] ~= nil then
            TurnOnVehicle[name] = Utils.overwrittenFunction(TurnOnVehicle[name], function(vehicle, superFunc, ...)
                if isOrchardWorking(vehicle) then return end
                return superFunc(vehicle, ...)
            end)
        end
    end
end

if Motorized ~= nil and Motorized.getStopMotorOnLeave ~= nil then
    Motorized.getStopMotorOnLeave = Utils.overwrittenFunction(Motorized.getStopMotorOnLeave, function(vehicle, superFunc, ...)
        if vehicle == OrchardAI.vehicle then return false end
        return superFunc(vehicle, ...)
    end)
end

if Drivable ~= nil and Drivable.updateVehiclePhysics ~= nil then
    Drivable.updateVehiclePhysics = Utils.overwrittenFunction(Drivable.updateVehiclePhysics, OrchardAI.updateVehiclePhysics)
else
    Logging.warning("[OrchardAI] Drivable.updateVehiclePhysics not found")
end

-- H (start helper): on an orchard machine start Orchard AI instead of the normal helper
local function isOrchardMachine(root)
    for _, v in ipairs(allVehicles(root)) do
        for key, _ in pairs(v) do
            if type(key) == "string" and string.sub(key, 1, 5) == "spec_" then
                local k = string.lower(key)
                if string.find(k, "vine", 1, true) or string.find(k, "olive", 1, true)
                    or string.find(k, "coffee", 1, true) or string.find(k, "grape", 1, true) then
                    return true
                end
            end
        end
    end
    return false
end
OrchardAI.isOrchardMachine = isOrchardMachine

OrchardAI.allowedActionCallbacks = {}

local function hookHelperKey(class, className, name)
    local wrapped = Utils.overwrittenFunction(class[name], function(vehicle, superFunc, ...)
        -- one key press can reach this handler several times: react only once
        local now = g_time or 0
        if OrchardAI.lastKeyTime ~= nil and now - OrchardAI.lastKeyTime < 600
            and type(vehicle) == "table" and (OrchardAI.vehicle == vehicle or isOrchardMachine(vehicle)) then
            return
        end
        if type(vehicle) == "table" and (OrchardAI.vehicle == vehicle or isOrchardMachine(vehicle)) then
            OrchardAI.lastKeyTime = now
        end
        if OrchardAI.vehicle ~= nil and OrchardAI.vehicle == vehicle then
            OrchardAI:stop()
            return
        end
        if type(vehicle) == "table" and vehicle.rootNode ~= nil and isOrchardMachine(vehicle) then
            -- driving to the plantation: H stops the drive
            if OrchardAI.travel ~= nil and OrchardAI.travel.vehicle == vehicle then
                OrchardAI.travel = nil
                return superFunc(vehicle, ...)
            end
            -- in the plantation: work the rows; far away: drive there first
            local _, dist = OrchardAI:findPlantation(vehicle)
            if dist ~= nil and dist > OrchardAI.SEARCH_RADIUS then
                OrchardAI:startTravel(vehicle)
            else
                OrchardAI:start(vehicle)
            end
            return
        end
        return superFunc(vehicle, ...)
    end)
    class[name] = wrapped
    OrchardAI.allowedActionCallbacks[wrapped] = true
    Logging.info("[OrchardAI] helper key hooked: %s.%s", className, name)
end

-- hook every action handler that toggles / starts the helper (names differ between game versions)
local hookedCount = 0
for _, className in ipairs({ "AIJobVehicle", "AIVehicle", "AIFieldWorker", "AIDrivable", "AIModeSelection" }) do
    local class = _G[className]
    if type(class) == "table" then
        local names = {}
        for name, fn in pairs(class) do
            if type(fn) == "function" and type(name) == "string" and string.sub(name, 1, 11) == "actionEvent" then
                table.insert(names, name)
                local l = string.lower(name)
                if string.find(l, "toggleai", 1, true) or string.find(l, "startai", 1, true)
                    or string.find(l, "helper", 1, true) or string.find(l, "aistate", 1, true) then
                    hookHelperKey(class, className, name)
                    hookedCount = hookedCount + 1
                end
            end
        end
        if #names > 0 then
            table.sort(names)
            Logging.info("[OrchardAI] %s action handlers: %s", className, table.concat(names, ", "))
        end
    end
end
if hookedCount == 0 then
    Logging.warning("[OrchardAI] helper key (H) could not be hooked, use Alt + V")
end

if Vehicle ~= nil and Vehicle.addActionEvent ~= nil then
    Vehicle.addActionEvent = Utils.overwrittenFunction(Vehicle.addActionEvent,
        function(vehicle, superFunc, actionEvents, inputAction, target, callback, ...)
            local keepAction = inputAction == InputAction.ENTER
                or inputAction == InputAction.ORCHARD_AI
                or target == OrchardAI
                or OrchardAI.allowedActionCallbacks[callback] == true
            if not aiControlsVehicle(vehicle) or keepAction then
                return superFunc(vehicle, actionEvents, inputAction, target, callback, ...)
            end

            local guardedCallback = function(actionTarget, ...)
                if aiControlsVehicle(vehicle) then return end
                return callback(actionTarget, ...)
            end
            return superFunc(vehicle, actionEvents, inputAction, target, guardedCallback, ...)
        end)
else
    Logging.warning("[OrchardAI] Vehicle.addActionEvent not found, player action lockout unavailable")
end

local function registerAll(register)
    local ids = {}
    for _, e in ipairs({
        { InputAction.ORCHARD_AI, OrchardAI.onToggle },
    }) do
        if e[1] ~= nil then
            local _, id = register(e[1], OrchardAI, e[2])
            if id ~= nil then
                g_inputBinding:setActionEventTextPriority(id, GS_PRIO_VERY_LOW)
                g_inputBinding:setActionEventTextVisibility(id, e[2] == OrchardAI.onToggle)
            end
        end
    end
end

if Enterable ~= nil and Enterable.onRegisterActionEvents ~= nil then
    Enterable.onRegisterActionEvents = Utils.appendedFunction(Enterable.onRegisterActionEvents,
        function(vehicle, isActiveForInput, isActiveForInputIgnoreSelection)
            if vehicle.isClient and isActiveForInputIgnoreSelection then
                local spec = vehicle.spec_enterable
                -- only on vine / olive / coffee machines: in a normal tractor Alt + V does not exist
                if spec ~= nil and spec.actionEvents ~= nil and isOrchardMachine(vehicle) then
                    registerAll(function(action, target, func)
                        return vehicle:addActionEvent(spec.actionEvents, action, target, func, false, true, false, true, nil)
                    end)
                end
            end
        end)
end

addModEventListener(OrchardAI)
