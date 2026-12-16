--[[
Auction house scanner
---------------------
A "Disenchant Deals" tab inside the auction house window (via LibAHTab-1-0,
with a movable detached-window fallback if LibAHTab-1-0 is not loaded). Lists
uncommon, rare and epic weapons/armor and Lesser <-> Greater essence
conversions, priced by expected disenchant/conversion value in a sortable list.

	* Auctionator full-scan cache: captures Auctionator Summary (browse) and
		Replicate full scans via Auctionator.EventBus (plus our own unfiltered
		scans) and reuses them for 15 minutes across AH reopens and /reload.
		Loads in per-frame chunks with lazy name resolution and O(1) itemID lookup.
	* Filter sidebar: filter by Category (All, Weapons, Armor, Essence
		Conversions), Min profit / Max price (WoW money notation like "1g 25s 30c"
		or bare gold), Quality (Green/Blue/Epic), and Material Produced.
	* Scan: sends a server-side browse query scoped to the active Category,
		Quality and Material filters (or a fast "Essence" query in Essence mode).
	* Quick buy: click a gear row to buy the cheapest auction after live price
		verification (price rises turn the row orange and require confirmation).
		"No auto buy" turns this off so clicks search in Auctionator instead.
	* Right-click a gear row (or click an essence conversion row) to search in
		Auctionator's Shopping tab: gear rows search the item plus all of its
		possible disenchant materials; essence rows search both Lesser & Greater.
	* Shift-click a row to link the item in chat.

Uses the modern auction house API (C_AuctionHouse).

Slash commands: /dv ah (select the Disenchant tab, or toggle fallback window)
]]

local _, ns = ...

local ITEMCLASS_WEAPON = (Enum and Enum.ItemClass and Enum.ItemClass.Weapon) or 2
local ITEMCLASS_ARMOR = (Enum and Enum.ItemClass and Enum.ItemClass.Armor) or 4
local ROW_HEIGHT = 20
local CACHE_MAX_AGE = 15 * 60 -- reuse Auctionator / previous full scans for 15 minutes

local function DB() return _G.DisenchantValueDB end

local function RealmKey()
	local realm = (GetNormalizedRealmName and GetNormalizedRealmName()) or (GetRealmName and GetRealmName()) or ""
	local faction = (UnitFactionGroup and UnitFactionGroup("player")) or ""
	return realm .. "-" .. faction
end

local function FormatAge(seconds)
	if not seconds or seconds < 60 then return "just now" end
	local mins = math.floor(seconds / 60)
	if mins == 1 then return "1 min ago" end
	return mins .. " min ago"
end

local function Print(msg)
	print("|cff33ff99DisenchantValue|r: " .. msg)
end

-- Index into ns.DISENCHANT_BRACKETS for an item level.
local function BracketIndex(ilvl)
	for i, b in ipairs(ns.DISENCHANT_BRACKETS) do
		if ilvl >= b.min and ilvl <= b.max then return i end
	end
end

---------------------------------------------------------------------------
-- Results
---------------------------------------------------------------------------

-- One entry per browse result:
-- { browse, itemKey, itemID, link, name, displayName, quality, ilvl, bracket, quantity, buyout, value, profit }
local results = {}
local seen = {}       -- browse result key -> entry, so repeated events do not add duplicates
local byItemID = {}   -- itemID -> list of entries, for O(1) event lookups
local sortKey, sortDesc = "profit", true
local onlyProfitable = false
local noAutoBuy = false -- clicks open the buy view instead of buying at once
local filterCategory = "all" -- "all", "weapon", "armor", "essence"
local filterMinProfit, filterMaxPrice = nil, nil -- in copper
local filterQualities = { [2] = true, [3] = true, [4] = true }
local filterMaterials = {} -- materialItemID -> true; empty shows all
local view = {}       -- results after filtering, in display order

local function ResultKey(itemKey)
	return ("%d:%d:%d"):format(itemKey.itemID or 0, itemKey.itemLevel or 0, itemKey.itemSuffix or 0)
end

local function IndexResult(r)
	local bucket = byItemID[r.itemID]
	if not bucket then
		bucket = {}
		byItemID[r.itemID] = bucket
	end
	bucket[#bucket + 1] = r
end

-- The name as the auction house shows it, with the random suffix ("of the
-- Eagle"): each suffix is its own browse result, so without it rows look like
-- duplicates. False while the item key data is not loaded yet
-- (ITEM_KEY_ITEM_INFO_RECEIVED arrives later).
local function ResolveName(r)
	if r.displayName then return true end
	r.nameRequested = true
	local info = C_AuctionHouse.GetItemKeyInfo(r.itemKey)
	if not info then return false end
	r.name = info.itemName or r.name
	if AuctionHouseUtil and AuctionHouseUtil.GetItemDisplayTextFromItemKey then
		-- true: leave out the "(item level)" the browse list adds; we have a column for it.
		r.displayName = AuctionHouseUtil.GetItemDisplayTextFromItemKey(r.itemKey, info, true)
	else
		r.displayName = info.itemName
	end
	return true
end

-- Fills in link and value; false while the item data is not cached yet.
local function Evaluate(r)
	if not r.link then
		local name, link, quality = C_Item.GetItemInfo(r.itemID)
		if not link then
			if C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(r.itemID) end
			return false
		end
		r.name, r.link, r.quality = r.name or name, link, quality
	end
	r.value = ns.GetExpectedValue and ns.GetExpectedValue(r.link) or nil
	r.profit = r.value and r.buyout and (r.value - r.buyout) or nil
	return true
end

local function Compare(a, b)
	local x, y = a[sortKey], b[sortKey]
	if x == y then return (a.buyout or 0) < (b.buyout or 0) end
	-- Missing values (unpriced items) always go last.
	if x == nil then return false end
	if y == nil then return true end
	if sortDesc then return x > y end
	return x < y
end

local Update -- forward declaration, defined with the panel
local SetStatus -- forward declaration, defined with scanning
local scanning = false -- our search is running; browse results belong to it
local pending          -- "send" or "more": the request waiting for the throttle
local loadedScanTime   -- timestamp of the scan currently shown in results
local auctionatorScanning = false -- an Auctionator full scan is currently running
local pendingCacheStatus -- { source=, time= } while cached items finish loading info

local function CacheStatusText(priced, total, source, scanTime)
	local label = source == "auctionator" and "Auctionator scan" or "last scan"
	local age = FormatAge(time() - (scanTime or time()))
	if priced == 0 and total > 0 then
		return ("Loading %d items from %s (%s)..."):format(total, label, age)
	end
	return ("Loaded %d disenchantable items from %s (%s)."):format(priced, label, age)
end

local function MakeItemKey(itemID, itemLevel, itemSuffix)
	if C_AuctionHouse and C_AuctionHouse.MakeItemKey then
		return C_AuctionHouse.MakeItemKey(itemID, itemLevel or 0, itemSuffix or 0)
	end
	return {
		itemID = itemID,
		itemLevel = itemLevel or 0,
		itemSuffix = itemSuffix or 0,
		battlePetSpeciesID = 0,
	}
end

local function EssenceAvailable(itemID)
	local adb = Auctionator and Auctionator.Database and Auctionator.Database.db
	local entry = adb and adb[tostring(itemID)]
	if type(entry) ~= "table" or type(entry.a) ~= "table" then return 0 end
	local bestDay, qty = nil, 0
	for day, count in pairs(entry.a) do
		local d = tonumber(day)
		if d and (not bestDay or d > bestDay) then
			bestDay, qty = d, count or 0
		end
	end
	return qty
end

local function MatchesMaterialFilter(matSet)
	if not matSet then return false end
	for id in pairs(filterMaterials) do
		if matSet[id] then return true end
	end
	return false
end

local function AddEssenceConversions(anyMaterial)
	if not (ns.ESSENCE_PAIRS and ns.GetMaterialPrice) then return end
	if filterCategory ~= "all" and filterCategory ~= "essence" then return end
	local minProfitCopper = filterMinProfit
	local maxPriceCopper = filterMaxPrice
	for _, pair in ipairs(ns.ESSENCE_PAIRS) do
		local matMatch = not anyMaterial or filterMaterials[pair.lesser] or filterMaterials[pair.greater]
		if matMatch then
			local lesserPrice = ns.GetMaterialPrice(pair.lesser)
			local greaterPrice = ns.GetMaterialPrice(pair.greater)
			if lesserPrice and greaterPrice then
				local lName, lLink, lQual = C_Item.GetItemInfo(pair.lesser)
				local gName, gLink, gQual = C_Item.GetItemInfo(pair.greater)
				if not lName and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(pair.lesser) end
				if not gName and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(pair.greater) end
				lName = lName or ("Item " .. pair.lesser)
				gName = gName or ("Item " .. pair.greater)

				local lCost3 = lesserPrice * 3
				local lToGProfit = greaterPrice - lCost3
				if (not onlyProfitable or lToGProfit > 0)
					and (not minProfitCopper or lToGProfit >= minProfitCopper)
					and (not maxPriceCopper or lCost3 <= maxPriceCopper)
					and (not anyMaterial or filterMaterials[pair.greater] or filterMaterials[pair.lesser]) then
					local lKey = MakeItemKey(pair.lesser, 0, 0)
					local lQty = EssenceAvailable(pair.lesser)
					view[#view + 1] = {
						isEssence = true,
						essenceDir = "L2G",
						itemID = pair.lesser,
						targetItemID = pair.greater,
						itemKey = lKey,
						browse = { itemKey = lKey, minPrice = lesserPrice, totalQuantity = lQty > 0 and lQty or 1 },
						link = lLink,
						name = "3x " .. lName .. " -> Greater",
						displayName = "3x " .. lName .. " -> Greater",
						quality = lQual or 2,
						ilvl = 0,
						quantity = lQty,
						unitPrice = lesserPrice,
						targetPrice = greaterPrice,
						sourceName = lName,
						targetName = gName,
						buyout = lCost3,
						value = greaterPrice,
						profit = lToGProfit,
					}
				end

				local gToLProfit = lCost3 - greaterPrice
				if (not onlyProfitable or gToLProfit > 0)
					and (not minProfitCopper or gToLProfit >= minProfitCopper)
					and (not maxPriceCopper or greaterPrice <= maxPriceCopper)
					and (not anyMaterial or filterMaterials[pair.lesser] or filterMaterials[pair.greater]) then
					local gKey = MakeItemKey(pair.greater, 0, 0)
					local gQty = EssenceAvailable(pair.greater)
					view[#view + 1] = {
						isEssence = true,
						essenceDir = "G2L",
						itemID = pair.greater,
						targetItemID = pair.lesser,
						itemKey = gKey,
						browse = { itemKey = gKey, minPrice = greaterPrice, totalQuantity = gQty > 0 and gQty or 1 },
						link = gLink,
						name = gName .. " -> 3x Lesser",
						displayName = gName .. " -> 3x Lesser",
						quality = gQual or 2,
						ilvl = 0,
						quantity = gQty,
						unitPrice = greaterPrice,
						targetPrice = lesserPrice,
						sourceName = gName,
						targetName = lName,
						buyout = greaterPrice,
						value = lCost3,
						profit = gToLProfit,
					}
				end
			end
		end
	end
end

local function MatchesGearFilters(r, anyMaterial, minProfitCopper, maxPriceCopper)
	if filterCategory == "essence" then return false end
	if filterCategory == "weapon" and r.classID ~= ITEMCLASS_WEAPON then return false end
	if filterCategory == "armor" and r.classID ~= ITEMCLASS_ARMOR then return false end
	if r.quality and not filterQualities[r.quality] then return false end
	if minProfitCopper and not r.priceUp and (not r.profit or r.profit < minProfitCopper) then return false end
	if maxPriceCopper and not r.priceUp and (not r.buyout or r.buyout > maxPriceCopper) then return false end
	if anyMaterial then
		local mats = ns.GetDisenchantMaterials and ns.GetDisenchantMaterials(r.classID, r.quality, r.ilvl or 0)
		if not MatchesMaterialFilter(mats) then return false end
	end
	return true
end

local function Rebuild()
	wipe(view)
	local anyMaterial = next(filterMaterials) ~= nil
	local minProfitCopper = filterMinProfit
	local maxPriceCopper = filterMaxPrice
	local priced = 0
	for _, r in ipairs(results) do
		if r.value then
			priced = priced + 1
			if (not onlyProfitable or r.priceUp or (r.profit and r.profit > 0))
				and MatchesGearFilters(r, anyMaterial, minProfitCopper, maxPriceCopper) then
				view[#view + 1] = r
			end
		end
	end
	AddEssenceConversions(anyMaterial)
	table.sort(view, Compare)
	if pendingCacheStatus and not scanning then
		SetStatus(CacheStatusText(priced, #results, pendingCacheStatus.source, pendingCacheStatus.time), true)
		if priced == #results then pendingCacheStatus = nil end
	end
	if Update then Update() end
end

local rebuildQueued = false
local function QueueRebuild()
	if rebuildQueued then return end
	rebuildQueued = true
	C_Timer.After(0.2, function()
		rebuildQueued = false
		Rebuild()
	end)
end

local function AddResults(list)
	for _, b in ipairs(list or {}) do
		local itemKey = b.itemKey
		local k = itemKey and ResultKey(itemKey)
		if k and not seen[k] then
			local r = {
				browse = b,
				itemKey = itemKey,
				itemID = itemKey.itemID,
				classID = select(6, C_Item.GetItemInfoInstant(itemKey.itemID)),
				ilvl = itemKey.itemLevel or 0,
				bracket = BracketIndex(itemKey.itemLevel or 0),
				quantity = b.totalQuantity or 0,
				buyout = (b.minPrice and b.minPrice > 0) and b.minPrice or nil,
			}
			seen[k] = r
			results[#results + 1] = r
			IndexResult(r)
			Evaluate(r)
		end
	end
end

---------------------------------------------------------------------------
-- Auctionator full scan cache
-- Captures Auctionator full scans (summary/browse or replicate) and our own
-- completed scans so opening the Disenchant panel within 15 minutes shows
-- prices right away. Every row is still live-checked before buying.
---------------------------------------------------------------------------

local function IsDisenchantableCandidate(itemID, quality)
	if not itemID then return false end
	if ns.CannotDisenchant and ns.CannotDisenchant(itemID) then return false end
	local _, _, _, _, _, classID = C_Item.GetItemInfoInstant(itemID)
	if classID ~= ITEMCLASS_WEAPON and classID ~= ITEMCLASS_ARMOR then return false end
	if quality ~= nil and (quality < 2 or quality > 4) then return false end
	return true
end

local function SaveScanCache(items, source, scanTime)
	local d = DB()
	if not d or not items or #items == 0 then return end
	d.ahScanCache = {
		time = scanTime or time(),
		realm = RealmKey(),
		source = source or "auctionator",
		items = items,
	}
end

local function SaveCurrentResultsToCache(source)
	local items = {}
	for _, r in ipairs(results) do
		if r.buyout and r.buyout > 0 and r.itemKey and IsDisenchantableCandidate(r.itemID, r.quality) then
			items[#items + 1] = {
				id = r.itemID,
				ilvl = r.itemKey.itemLevel or r.ilvl or 0,
				suf = r.itemKey.itemSuffix or 0,
				p = r.buyout,
				q = r.quantity or 0,
			}
		end
	end
	local now = time()
	loadedScanTime = now
	SaveScanCache(items, source, now)
end

local CACHE_BUILD_STEP = 500
local CACHE_LOAD_STEP = 250
local cacheBuildTicker
local cacheLoadTicker

local function CancelCacheLoad()
	if cacheLoadTicker then
		cacheLoadTicker:Cancel()
		cacheLoadTicker = nil
	end
end

local function CacheFromBrowseList(list, source, onDone)
	if type(list) ~= "table" then return end
	if cacheBuildTicker then
		cacheBuildTicker:Cancel()
		cacheBuildTicker = nil
	end
	local items = {}
	local byKey = {}
	local total = #list
	local index = 1
	local function Finish()
		if #items > 0 then
			SaveScanCache(items, source or "auctionator", time())
		end
		if onDone then onDone() end
	end
	if total == 0 then Finish() return end
	cacheBuildTicker = C_Timer.NewTicker(0, function()
		local stop = math.min(index + CACHE_BUILD_STEP - 1, total)
		for i = index, stop do
			local b = list[i]
			local itemKey = b and b.itemKey
			local itemID = itemKey and itemKey.itemID
			local minPrice = b and b.minPrice
			local qty = b and b.totalQuantity
			if itemID and minPrice and minPrice > 0 and qty and qty > 0 then
				local quality = select(3, C_Item.GetItemInfo(itemID))
				if quality and IsDisenchantableCandidate(itemID, quality) then
					local k = ResultKey(itemKey)
					local existing = byKey[k]
					if existing then
						if minPrice < existing.p then existing.p = minPrice end
						if qty > existing.q then existing.q = qty end
					else
						local entry = {
							id = itemID,
							ilvl = itemKey.itemLevel or 0,
							suf = itemKey.itemSuffix or 0,
							p = minPrice,
							q = qty,
						}
						byKey[k] = entry
						items[#items + 1] = entry
					end
				end
			end
		end
		index = stop + 1
		if index > total then
			if cacheBuildTicker then
				cacheBuildTicker:Cancel()
				cacheBuildTicker = nil
			end
			Finish()
		end
	end)
end

local function CacheFromReplicateList(scanData, onDone)
	if type(scanData) ~= "table" then return end
	if cacheBuildTicker then
		cacheBuildTicker:Cancel()
		cacheBuildTicker = nil
	end
	local items = {}
	local byKey = {}
	local getIlvl = (C_Item and C_Item.GetDetailedItemLevelInfo) or GetDetailedItemLevelInfo
	local total = #scanData
	local index = 1
	local function Finish()
		if #items > 0 then
			SaveScanCache(items, "auctionator", time())
		end
		if onDone then onDone() end
	end
	if total == 0 then Finish() return end
	cacheBuildTicker = C_Timer.NewTicker(0, function()
		local stop = math.min(index + CACHE_BUILD_STEP - 1, total)
		for i = index, stop do
			local entry = scanData[i]
			local info = entry and entry.replicateInfo
			local itemID = info and info[17]
			local quality = info and info[4]
			local buyout = info and info[10]
			local count = info and info[3]
			if itemID and buyout and buyout > 0 and count and count > 0
				and IsDisenchantableCandidate(itemID, quality) then
				local link = entry.itemLink
				local ilvl = (link and getIlvl and getIlvl(link)) or info[6] or 0
				local suffix = link and tonumber(link:match("item:%d+:[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:([^:]*)")) or 0
				local k = ("%d:%d:%d"):format(itemID, ilvl, suffix)
				local existing = byKey[k]
				if existing then
					if buyout < existing.p then existing.p = buyout end
					existing.q = existing.q + count
				else
					local rec = {
						id = itemID,
						ilvl = ilvl,
						suf = suffix,
						p = buyout,
						q = count,
					}
					byKey[k] = rec
					items[#items + 1] = rec
				end
			end
		end
		index = stop + 1
		if index > total then
			if cacheBuildTicker then
				cacheBuildTicker:Cancel()
				cacheBuildTicker = nil
			end
			Finish()
		end
	end)
end

local function GetFreshCache()
	local d = DB()
	local cache = d and d.ahScanCache
	if not cache or not cache.time or not cache.items or #cache.items == 0 then return nil end
	if cache.realm ~= RealmKey() then return nil end
	if time() - cache.time > CACHE_MAX_AGE then return nil end
	return cache
end

local function LoadFromCache(force)
	if scanning then return false end
	local cache = GetFreshCache()
	if not cache then return false end
	if not force and #results > 0 and loadedScanTime and loadedScanTime >= cache.time then
		return false
	end

	CancelCacheLoad()
	wipe(results)
	wipe(seen)
	wipe(byItemID)
	loadedScanTime = cache.time
	pendingCacheStatus = { source = cache.source, time = cache.time }
	MaterialPricesChanged()

	local list = cache.items
	local total = #list
	local index = 1

	local function Step()
		local stop = math.min(index + CACHE_LOAD_STEP - 1, total)
		for i = index, stop do
			local e = list[i]
			local itemKey = MakeItemKey(e.id, e.ilvl, e.suf)
			local k = ResultKey(itemKey)
			if not seen[k] then
				local r = {
					browse = { itemKey = itemKey, minPrice = e.p, totalQuantity = e.q },
					itemKey = itemKey,
					itemID = e.id,
					classID = select(6, C_Item.GetItemInfoInstant(e.id)),
					ilvl = e.ilvl or 0,
					bracket = BracketIndex(e.ilvl or 0),
					quantity = e.q or 0,
					buyout = (e.p and e.p > 0) and e.p or nil,
				}
				seen[k] = r
				results[#results + 1] = r
				IndexResult(r)
				Evaluate(r)
			end
		end
		index = stop + 1
		if index > total then
			CancelCacheLoad()
			Rebuild()
		else
			QueueRebuild()
		end
	end

	if total <= CACHE_LOAD_STEP then
		Step()
	else
		SetStatus(CacheStatusText(0, total, cache.source, cache.time), true)
		cacheLoadTicker = C_Timer.NewTicker(0, Step)
	end
	return true
end

local lastMaterialSig
local function MaterialPricesChanged()
	local adb = Auctionator and Auctionator.Database and Auctionator.Database.db
	local mats = ns.ERA_MATERIALS
	if not (adb and mats) then return false end
	local parts = {}
	for i, id in ipairs(mats) do
		local entry = adb[tostring(id)]
		parts[i] = (type(entry) == "table" and entry.m) or 0
	end
	local sig = table.concat(parts, ",")
	if sig == lastMaterialSig then return false end
	lastMaterialSig = sig
	return true
end

local auctionatorHooked = false
local function HookAuctionator()
	if auctionatorHooked then return end
	if not (Auctionator and Auctionator.EventBus and Auctionator.EventBus.Register) then return end

	local events = {}
	local inc = Auctionator.IncrementalScan and Auctionator.IncrementalScan.Events
	local full = Auctionator.FullScan and Auctionator.FullScan.Events
	if inc then
		if inc.ScanStart then events[#events + 1] = inc.ScanStart end
		if inc.ScanComplete then events[#events + 1] = inc.ScanComplete end
		if inc.ScanFailed then events[#events + 1] = inc.ScanFailed end
		if inc.PricesProcessed then events[#events + 1] = inc.PricesProcessed end
	end
	if full then
		if full.ScanStart then events[#events + 1] = full.ScanStart end
		if full.ScanComplete then events[#events + 1] = full.ScanComplete end
		if full.ScanFailed then events[#events + 1] = full.ScanFailed end
	end
	if #events == 0 then return end

	auctionatorHooked = true
	local listener = {
		ReceiveEvent = function(_, eventName, data)
			if (inc and eventName == inc.ScanStart) or (full and eventName == full.ScanStart) then
				auctionatorScanning = true
				if not scanning and #results == 0 and ns.auctionPanel and ns.auctionPanel:IsShown() then
					SetStatus("Auctionator full scan in progress; deals will appear when it finishes...")
				end
			elseif (inc and eventName == inc.ScanFailed) or (full and eventName == full.ScanFailed) then
				auctionatorScanning = false
			elseif inc and eventName == inc.ScanComplete then
				auctionatorScanning = false
				CacheFromBrowseList(data, "auctionator", function()
					if not scanning and ns.auctionPanel and ns.auctionPanel:IsShown() then
						LoadFromCache(true)
					end
				end)
			elseif full and eventName == full.ScanComplete then
				auctionatorScanning = false
				CacheFromReplicateList(data, function()
					if not scanning and ns.auctionPanel and ns.auctionPanel:IsShown() then
						LoadFromCache(true)
					end
				end)
			elseif inc and eventName == inc.PricesProcessed then
				if not scanning and #results > 0 and MaterialPricesChanged() then
					ns.RefreshAuctionValues()
				end
			end
		end,
	}
	Auctionator.EventBus:Register(listener, events)
end

---------------------------------------------------------------------------
-- Scanning
---------------------------------------------------------------------------

SetStatus = function(text, keepCacheStatus)
	if not keepCacheStatus then pendingCacheStatus = nil end
	if ns.auctionPanel then ns.auctionPanel.status:SetText(text or "") end
end

local function UpdateButtons()
	if ns.auctionPanel then ns.auctionPanel:UpdateButtons() end
end

local activeQuery
local activeScanFiltered = false
local activeScanEssence = false

-- Builds a C_AuctionHouse.SendBrowseQuery payload scoped to the current filters.
local function BuildScanQuery()
	if filterCategory == "essence" then
		return {
			searchString = "Essence",
			sorts = {},
			filters = {},
			itemClassFilters = {},
		}, true, true
	end

	local classFilters
	if filterCategory == "weapon" then
		classFilters = { { classID = ITEMCLASS_WEAPON } }
	elseif filterCategory == "armor" then
		classFilters = { { classID = ITEMCLASS_ARMOR } }
	else
		classFilters = { { classID = ITEMCLASS_WEAPON }, { classID = ITEMCLASS_ARMOR } }
	end

	local anyMaterial = next(filterMaterials) ~= nil
	local F = Enum.AuctionHouseFilter
	local qualityFilterMap = {
		[2] = F.UncommonQuality,
		[3] = F.RareQuality,
		[4] = F.EpicQuality,
	}

	local filters = {}
	for q = 2, 4 do
		if filterQualities[q] then
			local includeQ = true
			if anyMaterial and ns.GetDisenchantMaterials then
				includeQ = false
				for _, cf in ipairs(classFilters) do
					for ilvl = 1, 100, 5 do
						if MatchesMaterialFilter(ns.GetDisenchantMaterials(cf.classID, q, ilvl)) then
							includeQ = true
							break
						end
					end
					if includeQ then break end
				end
			end
			if includeQ and qualityFilterMap[q] then
				filters[#filters + 1] = qualityFilterMap[q]
			end
		end
	end

	if #filters == 0 then
		return nil, false, false, "No items match your current Quality and Material filters."
	end

	local isFiltered = (filterCategory ~= "all") or (#filters < 3)
	return {
		searchString = "",
		sorts = {},
		filters = filters,
		itemClassFilters = classFilters,
	}, isFiltered, false
end

local function StopScan(text)
	scanning, pending = false, nil
	activeQuery = nil
	SetStatus(text)
	UpdateButtons()
end

-- Sends the pending request once the auction house accepts one.
local function TrySend()
	if not pending then return end
	if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
		return -- AUCTION_HOUSE_THROTTLED_SYSTEM_READY calls again
	end
	local action = pending
	pending = nil
	if action == "more" then
		C_AuctionHouse.RequestMoreBrowseResults()
		return
	end
	if activeQuery then
		C_AuctionHouse.SendBrowseQuery(activeQuery)
	end
end

local function StartScan()
	if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
	local query, isFiltered, isEssence, err = BuildScanQuery()
	if not query then
		SetStatus(err or "Nothing to scan with the current filters.")
		return
	end
	CancelCacheLoad()
	if not isEssence then
		wipe(results)
		wipe(seen)
		wipe(byItemID)
		loadedScanTime = nil
	end
	pendingCacheStatus = nil
	activeQuery = query
	activeScanFiltered = isFiltered
	activeScanEssence = isEssence
	scanning, pending = true, "send"
	Rebuild()
	SetStatus(isEssence and "Scanning essence prices..." or (isFiltered and "Searching filtered items..." or "Searching..."))
	UpdateButtons()
	TrySend()
end

-- More results arrived: ask for the next batch until the list is complete.
local function OnResults(list)
	if activeScanEssence then
		local d = DB()
		if d and d.prices then
			for _, b in ipairs(list or {}) do
				local id = b and b.itemKey and b.itemKey.itemID
				if id and b.minPrice and b.minPrice > 0 then
					d.prices[tostring(id)] = { m = b.minPrice }
				end
			end
		end
		QueueRebuild()
		if C_AuctionHouse.HasFullBrowseResults() then
			Rebuild()
			StopScan("Essence prices updated.")
		else
			pending = "more"
			TrySend()
		end
		return
	end

	AddResults(list)
	QueueRebuild()
	if C_AuctionHouse.HasFullBrowseResults() then
		if not activeScanFiltered then
			SaveCurrentResultsToCache("scan")
		end
		local priced = 0
		for _, r in ipairs(results) do
			if r.value then priced = priced + 1 end
		end
		StopScan(("Scan done: %d disenchantable items listed."):format(priced))
	else
		SetStatus(("Searching... %d items so far"):format(#results))
		pending = "more"
		TrySend()
	end
end

---------------------------------------------------------------------------
-- Quick buy
-- Clicking a row buys the cheapest auction of that item at once, without a
-- prompt. Buying (C_AuctionHouse.PlaceBid) only works inside the click itself,
-- so the cheapest auction is looked up beforehand: when the mouse rests on a
-- row and on a click that finds no lookup yet. A click only ever buys at the
-- exact price the row shows; when a lookup finds a higher price than the list
-- had, the row is marked "price went up" and the next click only confirms the
-- new price, like Auctionator.
-- After a buy the next cheapest auction comes from the search results the
-- auction house already holds, so it is ready at once. A new search right
-- after a buy is often dropped by the server, which cost a long wait. The
-- server also sends updated results after a purchase, and those refresh the offer.
---------------------------------------------------------------------------

local OFFER_TTL = 60      -- seconds a looked-up auction is trusted for a buy
local LOOKUP_TIMEOUT = 2  -- seconds to wait for search results before asking again
local LOOKUP_TRIES = 3
local SORT_BY_BUYOUT = { { sortOrder = (Enum.AuctionHouseSortOrder and Enum.AuctionHouseSortOrder.Buyout) or 4, reverseSort = false } }

local lookup        -- result whose cheapest auction is being looked up
local lookupSent    -- its search query went out
local lookupTries = 0
local lookupToken = 0
local current       -- result whose item search results the auction house holds
local currentAt     -- when those results arrived
local bought = {}   -- auctionID -> true: never offered again after buying it
local hoveredRow    -- the list row under the mouse
local pendingOpen   -- result waiting to be opened in the auction house's buy view

local function Name(r)
	return r.displayName or r.name or "item"
end

local function RemoveResult(r)
	for i, x in ipairs(results) do
		if x == r then
			table.remove(results, i)
			break
		end
	end
	local k = r.itemKey and ResultKey(r.itemKey)
	if k then seen[k] = nil end
	local bucket = byItemID[r.itemID]
	if bucket then
		for i, x in ipairs(bucket) do
			if x == r then
				table.remove(bucket, i)
				break
			end
		end
	end
	local cache = GetFreshCache()
	if cache and loadedScanTime == cache.time and r.itemKey then
		local id, ilvl, suf = r.itemID, r.itemKey.itemLevel or 0, r.itemKey.itemSuffix or 0
		for i, e in ipairs(cache.items) do
			if e.id == id and (e.ilvl or 0) == ilvl and (e.suf or 0) == suf then
				table.remove(cache.items, i)
				break
			end
		end
	end
	if current == r then current = nil end
	Rebuild()
end

local function OfferReady(r)
	local offer = r.offer
	return offer and GetTime() - offer.at < OFFER_TTL and offer.price == r.buyout
end

local function RefreshTooltip(r)
	if hoveredRow and hoveredRow.result == r and hoveredRow:IsMouseOver() then
		hoveredRow:GetScript("OnEnter")(hoveredRow)
	end
end

-- Makes the cheapest auction in the held search results r's offer.
-- prefix goes before the status text. False when no auction is left in them.
local function TakeOffer(r, prefix)
	local itemKey = r.itemKey
	local num = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
	local best, count = nil, 0
	for i = 1, num do
		local info = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
		if info and info.buyoutAmount and info.buyoutAmount > 0
			and not info.containsOwnerItem and not bought[info.auctionID] then
			count = count + (info.quantity or 1)
			if not best or info.buyoutAmount < best.buyoutAmount then best = info end
		end
	end
	if not best then return false end

	local old = r.buyout
	r.buyout = best.buyoutAmount
	r.quantity = count
	r.offer = { auctionID = best.auctionID, price = best.buyoutAmount, at = currentAt }
	pendingCacheStatus = nil
	Evaluate(r)
	if old and best.buyoutAmount > old and not r.priceUp then
		r.priceUp, r.oldPrice = true, old
	end
	local text
	if r.priceUp then
		text = ("|cffff8000Price went up:|r %s now costs %s (was %s). Click it to confirm the new price.")
			:format(Name(r), ns.CoinString(r.buyout), ns.CoinString(r.oldPrice))
	else
		text = ("%s: click to buy for %s."):format(Name(r), ns.CoinString(r.buyout))
	end
	SetStatus(prefix and (prefix .. " " .. text) or text)
	Rebuild()
	RefreshTooltip(r)
	return true
end

-- The held search results for r are recent enough to buy from.
local function HeldFresh(r)
	return current == r and currentAt and GetTime() - currentAt < OFFER_TTL
end

local SendLookup

-- Ask again when a search goes unanswered (the API sometimes drops them).
local function WatchLookup()
	lookupToken = lookupToken + 1
	local token = lookupToken
	C_Timer.After(LOOKUP_TIMEOUT, function()
		if token ~= lookupToken or not (lookup and lookupSent) then return end
		lookupSent = false
		lookupTries = lookupTries + 1
		if lookupTries < LOOKUP_TRIES then
			SendLookup()
		else
			SetStatus("Could not get the current price of " .. Name(lookup) .. ". Click it to try again.")
			lookup = nil
		end
	end)
end

SendLookup = function()
	if not lookup or lookupSent or pendingOpen then return end
	if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then
		lookup = nil
		return
	end
	if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
		return -- AUCTION_HOUSE_THROTTLED_SYSTEM_READY calls again
	end
	-- Searches for an item whose key data is not cached are ignored;
	-- ITEM_KEY_ITEM_INFO_RECEIVED calls again.
	if not C_AuctionHouse.GetItemKeyInfo(lookup.itemKey) then return end
	lookupSent = true
	C_AuctionHouse.SendSearchQuery(lookup.itemKey, SORT_BY_BUYOUT, false)
	WatchLookup()
end

local function LookUp(r)
	if lookup == r then return end -- already on its way
	-- Results already held for this item need no new search.
	if HeldFresh(r) and TakeOffer(r) then return end
	lookup, lookupSent, lookupTries = r, false, 0
	SendLookup()
end

-- Search results arrived: for the looked-up item, or updated results for the
-- held one (the server sends those after a purchase).
local function OnItemResults(itemKey)
	if noAutoBuy or type(itemKey) ~= "table" then return end
	local key = ResultKey(itemKey)
	local r = lookup
	if r and lookupSent and key == ResultKey(r.itemKey) then
		local num = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
		-- An empty first answer can be wrong; ask again before calling the item gone.
		if num == 0 and not C_AuctionHouse.HasFullItemSearchResults(itemKey) and lookupTries + 1 < LOOKUP_TRIES then
			lookupSent = false
			lookupTries = lookupTries + 1
			SendLookup()
			return
		end
		lookup, lookupSent = nil, false
		lookupToken = lookupToken + 1
	elseif current and key == ResultKey(current.itemKey) then
		r = current
		-- A partial update without auctions says nothing yet.
		if (C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0) == 0
			and not C_AuctionHouse.HasFullItemSearchResults(itemKey) then return end
	else
		return
	end
	current, currentAt = r, GetTime()
	if not TakeOffer(r) then
		RemoveResult(r)
		SetStatus(Name(r) .. " is no longer listed.")
	end
end

local function QuickBuy(r)
	if r.priceUp then
		-- The first click after a price rise only confirms the new price.
		r.priceUp, r.oldPrice = nil, nil
		SetStatus(("Price confirmed: click %s again to buy for %s."):format(Name(r), ns.CoinString(r.buyout)))
		Rebuild()
		return
	end
	if not OfferReady(r) then
		-- Held results can give the offer inside this click; it buys only at the shown price.
		if not (HeldFresh(r) and TakeOffer(r) and OfferReady(r) and not r.priceUp) then
			if not r.priceUp then
				SetStatus("Checking the current price of " .. Name(r) .. "...")
				LookUp(r)
			end
			return
		end
	end
	local offer = r.offer
	if GetMoney() < offer.price then
		SetStatus("Not enough gold to buy " .. Name(r) .. ".")
		return
	end
	C_AuctionHouse.PlaceBid(offer.auctionID, offer.price)
	bought[offer.auctionID] = true
	r.offer = nil
	local done = ("Bought %s for %s."):format(Name(r), ns.CoinString(offer.price))
	-- Offer the next cheapest one from the held results. If it costs more, the
	-- row is marked and the next click only confirms the price.
	if HeldFresh(r) and TakeOffer(r, done) then return end
	if current == r and C_AuctionHouse.HasFullItemSearchResults(r.itemKey) then
		RemoveResult(r)
		SetStatus(done .. " That was the last one.")
		return
	end
	SetStatus(done)
	LookUp(r)
end

-- Look the item up while the mouse rests on its row, so a click can buy at once.
-- Not while the auction house's own buy view is open: our search would
-- replace the one it is showing.
local function BuyViewShown()
	local f = AuctionHouseFrame and AuctionHouseFrame.ItemBuyFrame
	return f and f:IsShown()
end

local function Prefetch(row)
	local r = row.result
	if noAutoBuy or not r or r.isEssence or OfferReady(r) or lookup == r or BuyViewShown() then return end
	C_Timer.After(0.1, function()
		if hoveredRow == row and row.result == r and row:IsMouseOver() then LookUp(r) end
	end)
end

---------------------------------------------------------------------------
-- Opening an item in the auction house's own buy view (right-click)
-- The buy view sends its item search straight away, and the server drops a
-- search that comes too soon after another one; the view then keeps showing
-- the previous item. So the open waits until the auction house accepts a
-- request, and our own price lookup is dropped so it cannot get in between.
---------------------------------------------------------------------------

local function TryOpen()
	local r = pendingOpen
	if not r then return end
	if not (AuctionHouseFrame and AuctionHouseFrame:IsShown() and AuctionHouseFrame.SelectBrowseResult) then
		pendingOpen = nil
		return
	end
	if C_AuctionHouse.IsThrottledMessageSystemReady and not C_AuctionHouse.IsThrottledMessageSystemReady() then
		return -- AUCTION_HOUSE_THROTTLED_SYSTEM_READY calls again
	end
	pendingOpen = nil
	-- The buy view only searches for its item when it is shown. Already open,
	-- it would just swap in the new item and keep the old item's auctions, so
	-- then the search is started here, the way the view itself does it.
	local alreadyOpen = r.isEssence
		and (AuctionHouseFrame.CommoditiesBuyFrame and AuctionHouseFrame.CommoditiesBuyFrame:IsShown())
		or BuyViewShown()
	AuctionHouseFrame:SelectBrowseResult(r.browse)
	if alreadyOpen and AuctionHouseFrame.RefreshSearchResults and AuctionHouseSearchContext then
		local ctx = r.isEssence and AuctionHouseSearchContext.BuyCommodities or AuctionHouseSearchContext.BuyItems
		if ctx then AuctionHouseFrame:RefreshSearchResults(ctx, r.itemKey) end
	end
end

local function CleanSearchTerm(text)
	if type(text) ~= "string" then return nil end
	text = text:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
	text = text:gsub('["%^;]', ""):match("^%s*(.-)%s*$")
	if text and text ~= "" then return text end
end

local function SearchInAuctionator(r)
	local api = Auctionator and Auctionator.API and Auctionator.API.v1
	if not (api and api.MultiSearchExact and _G.AuctionatorTabs_Shopping) then return false end

	local terms, added = {}, {}
	local function AddTerm(raw)
		local t = CleanSearchTerm(raw)
		if t and not added[t] then
			added[t] = true
			terms[#terms + 1] = t
		end
	end

	if r.isEssence then
		AddTerm(r.sourceName or (r.itemID and C_Item.GetItemInfo(r.itemID)))
		AddTerm(r.targetName or (r.targetItemID and C_Item.GetItemInfo(r.targetItemID)))
	else
		if not r.displayName then ResolveName(r) end
		AddTerm(r.name or r.displayName or (r.itemID and C_Item.GetItemInfo(r.itemID)))
		local breakdown = r.link and ns.GetEraBreakdown and ns.GetEraBreakdown(r.link)
		if breakdown then
			for _, e in ipairs(breakdown) do
				if e.itemID then
					AddTerm(C_Item.GetItemInfo(e.itemID))
				end
			end
		elseif ns.GetDisenchantMaterials then
			local mats = ns.GetDisenchantMaterials(r.classID, r.quality, r.ilvl or 0)
			if mats then
				for itemID in pairs(mats) do
					AddTerm(C_Item.GetItemInfo(itemID))
				end
			end
		end
	end
	if #terms == 0 then return false end

	local ok = pcall(api.MultiSearchExact, "DisenchantValue", terms)
	return ok
end

local function OpenInAuctionHouse(r)
	if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
	if scanning then StopScan("Scan stopped.") end
	lookup, lookupSent = nil, false
	lookupToken = lookupToken + 1
	if SearchInAuctionator(r) then return end
	if not AuctionHouseFrame.SelectBrowseResult then return end
	pendingOpen = r
	TryOpen()
end

local driver = CreateFrame("Frame")
driver:RegisterEvent("PLAYER_LOGIN")
driver:RegisterEvent("AUCTION_HOUSE_SHOW")
driver:RegisterEvent("AUCTION_HOUSE_CLOSED")
driver:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
driver:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED")
driver:RegisterEvent("AUCTION_HOUSE_BROWSE_FAILURE")
driver:RegisterEvent("GET_ITEM_INFO_RECEIVED")
driver:RegisterEvent("ITEM_KEY_ITEM_INFO_RECEIVED")
driver:RegisterEvent("ITEM_SEARCH_RESULTS_UPDATED")
pcall(driver.RegisterEvent, driver, "AUCTION_HOUSE_THROTTLED_SYSTEM_READY")
driver:SetScript("OnEvent", function(_, event, ...)
	if event == "PLAYER_LOGIN" then
		HookAuctionator()
	elseif event == "AUCTION_HOUSE_SHOW" then
		HookAuctionator()
		-- The auction house UI is load-on-demand; wait a frame so AuctionHouseFrame exists.
		C_Timer.After(0, ns.ShowAuctionPanel)
	elseif event == "AUCTION_HOUSE_CLOSED" then
		auctionatorScanning = false
		CancelCacheLoad()
		if scanning then StopScan() end
		lookup, lookupSent, pendingOpen = nil, false, nil
		current, currentAt = nil, nil
		if ns.auctionPanel then ns.auctionPanel:Hide() end
	elseif event == "AUCTION_HOUSE_THROTTLED_SYSTEM_READY" then
		TryOpen()
		TrySend()
		SendLookup()
	elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
		OnItemResults(...)
	elseif event == "GET_ITEM_INFO_RECEIVED" then
		local itemID = ...
		local bucket = byItemID[itemID]
		if bucket then
			for _, r in ipairs(bucket) do
				if not r.link and Evaluate(r) then QueueRebuild() end
			end
		end
		if panel and panel:IsShown() and panel.UpdateFilters and ns.ERA_MATERIALS then
			for _, id in ipairs(ns.ERA_MATERIALS) do
				if id == itemID then panel:UpdateFilters() break end
			end
		end
	elseif event == "ITEM_KEY_ITEM_INFO_RECEIVED" then
		local itemID = ...
		local bucket = byItemID[itemID]
		if bucket then
			for _, r in ipairs(bucket) do
				if r.nameRequested and not r.displayName and ResolveName(r) then QueueRebuild() end
			end
		end
		if lookup and lookup.itemID == itemID then SendLookup() end
	elseif not scanning or pending == "send" then
		-- Browse results from someone else's search (Blizzard UI, Auctionator) are not ours.
		return
	elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" then
		OnResults(C_AuctionHouse.GetBrowseResults())
	elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
		OnResults(...)
	elseif event == "AUCTION_HOUSE_BROWSE_FAILURE" then
		StopScan("The auction house search failed. Try again.")
	end
end)

---------------------------------------------------------------------------
-- The panel
-- Built from the same Blizzard templates and art as the auction house, so it
-- looks like part of it: a ButtonFrame window, the Browse list's background,
-- column headers with the sort arrow and scroll bar, and a
-- tab under the auction house to show or hide it.
---------------------------------------------------------------------------

local PANEL_WIDTH = 830
local SIDEBAR_WIDTH = 188
local AH_TAB_ID = "DisenchantValueTab"
local COLUMNS = {
	{ key = "name", label = "Item", width = 0, justify = "LEFT" }, -- takes the remaining width
	{ key = "ilvl", label = "iLvl", width = 36, justify = "RIGHT" },
	{ key = "quantity", label = "Qty", width = 38, justify = "RIGHT" },
	{ key = "buyout", label = "Lowest price", width = 118, justify = "RIGHT", money = true },
	{ key = "value", label = "DE value", width = 118, justify = "RIGHT", money = true },
	{ key = "profit", label = "Profit", width = 118, justify = "RIGHT", money = true },
}
local COLUMN_GAP = 0 -- headers touch, like the auction house's; cells have CELL_PADDING inside
-- Fonts of the auction house's list (Blizzard_AuctionHouseTableBuilder):
-- item names in Number14FontWhite, numbers and prices in PriceFontWhite.
local NAME_FONT = _G.Number14FontWhite and "Number14FontWhite" or "GameFontHighlight"
local NUMBER_FONT = _G.PriceFontWhite and "PriceFontWhite" or NAME_FONT
local CELL_PADDING = 6
-- Money cells are laid out like the auction house's MoneyDisplayFrame: one
-- slot per coin, 36 pixels apart, right-aligned, so the coins line up whatever
-- the numbers are. Each slot is the number with the coin icon right after it.
local COIN_SLOT = 36
local COIN_ICON_WIDTH = 13 -- the number ends this far left of the slot's right edge

local function CreateMoneyCell(row, right)
	local m = {}
	local x = right
	for _, coin in ipairs({ "Copper", "Silver", "Gold" }) do
		local icon = row:CreateTexture(nil, "ARTWORK")
		icon:SetAtlas("coin-" .. coin:lower())
		icon:SetSize(12, 14)
		icon:SetPoint("RIGHT", row, "LEFT", x, 0)
		local fs = row:CreateFontString(nil, "ARTWORK", NUMBER_FONT)
		fs:SetJustifyH("RIGHT")
		fs:SetWordWrap(false)
		fs:SetPoint("RIGHT", row, "LEFT", x - COIN_ICON_WIDTH, 0)
		m[coin] = { text = fs, icon = icon }
		x = x - COIN_SLOT
	end
	return m
end

-- Fills a money cell: every coin below the largest one is shown, even at 0;
-- a minus sign goes in front of the largest coin.
local function SetMoney(m, copper, r, g, b)
	for _, slot in pairs(m) do
		slot.text:SetText("")
		slot.text:SetTextColor(r or 1, g or 1, b or 1)
		slot.icon:Hide()
	end
	if not copper then
		m.Copper.text:SetText("-")
		return
	end
	local sign = copper < 0 and "-" or ""
	copper = math.floor(math.abs(copper))
	local gold = math.floor(copper / 10000)
	local silver = math.floor((copper % 10000) / 100)
	local function Show(slot, amount)
		slot.text:SetText(amount)
		slot.icon:Show()
	end
	Show(m.Copper, copper % 100)
	if gold > 0 or silver > 0 then Show(m.Silver, silver) end
	if gold > 0 then Show(m.Gold, BreakUpLargeNumbers and BreakUpLargeNumbers(gold) or gold) end
	local top = gold > 0 and m.Gold or silver > 0 and m.Silver or m.Copper
	top.text:SetText(sign .. top.text:GetText())
end

local panel, tab

local function IsPanelWanted()
	local d = DB()
	return not (d and d.ahPanel == false)
end

local function UpdateTab()
	if not tab then return end
	if panel and panel:IsShown() then
		-- SelectTab disables the tab; enable it again so a click can hide the panel.
		PanelTemplates_SelectTab(tab)
		tab:Enable()
	else
		PanelTemplates_DeselectTab(tab)
	end
end

local function SetPanelWanted(wanted)
	local d = DB()
	if d then d.ahPanel = wanted end
	if panel then panel:SetShown(wanted) end
	UpdateTab()
end

local function SetTitle(frame, text)
	if frame.SetTitle then
		frame:SetTitle(text)
	else
		local fs = frame.TitleText or (frame.TitleContainer and frame.TitleContainer.TitleText)
		if fs then fs:SetText(text) end
	end
end

local function InitRow(row, r)
	if not row.cells then
		-- No row stripes: the auction house's Browse list hides them too.
		local hl = row:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAtlas("auctionhouse-ui-row-highlight")
		hl:SetBlendMode("ADD")
		hl:SetAllPoints()

		-- Item icon in the auction house's small icon border, like its item cells.
		row.Icon = row:CreateTexture(nil, "BACKGROUND", nil, 1)
		row.Icon:SetSize(14, 14)
		row.IconBorder = row:CreateTexture(nil, "BACKGROUND", nil, 2)
		row.IconBorder:SetAtlas("auctionhouse-itemicon-small-border")
		row.IconBorder:SetSize(16, 16)

		row.cells = {}
		local x = 0
		for ci, c in ipairs(COLUMNS) do
			if c.money then
				row.cells[ci] = CreateMoneyCell(row, x + c.width - CELL_PADDING)
			else
				local fs = row:CreateFontString(nil, "ARTWORK", ci == 1 and NAME_FONT or NUMBER_FONT)
				fs:SetJustifyH(c.justify)
				fs:SetWordWrap(false)
				if ci == 1 then
					row.Icon:SetPoint("LEFT", CELL_PADDING, 0)
					row.IconBorder:SetPoint("CENTER", row.Icon)
					fs:SetPoint("LEFT", row.Icon, "RIGHT", 4, -1)
					fs:SetWidth(c.width - 14 - 4 - CELL_PADDING)
				else
					fs:SetPoint("LEFT", x, 0)
					fs:SetWidth(c.width - CELL_PADDING)
				end
				row.cells[ci] = fs
			end
			x = x + c.width + COLUMN_GAP
		end

		-- Orange tint for "price went up".
		row.Warn = row:CreateTexture(nil, "BACKGROUND")
		row.Warn:SetAllPoints()
		row.Warn:SetColorTexture(1, 0.5, 0, 0.18)

		row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
		row:SetScript("OnEnter", function(self)
			hoveredRow = self
			Prefetch(self)
			local res = self.result
			if not res then return end
			if res.isEssence then
				GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
				if res.link then
					GameTooltip:SetHyperlink(res.link)
				else
					GameTooltip:SetItemByID(res.itemID)
				end
				GameTooltip:AddLine(" ")
				if res.essenceDir == "L2G" then
					GameTooltip:AddLine(("Convert 3x %s -> 1x %s"):format(res.sourceName, res.targetName), 1, 1, 1)
					GameTooltip:AddDoubleLine("Each Lesser:", ns.CoinString(res.unitPrice), 0.7, 0.7, 0.7, 1, 1, 1)
					GameTooltip:AddDoubleLine("Cost (3x Lesser):", ns.CoinString(res.buyout), 0.7, 0.7, 0.7, 1, 1, 1)
					GameTooltip:AddDoubleLine("1x Greater value:", ns.CoinString(res.value), 0.7, 0.7, 0.7, 1, 1, 1)
				else
					GameTooltip:AddLine(("Split 1x %s -> 3x %s"):format(res.sourceName, res.targetName), 1, 1, 1)
					GameTooltip:AddDoubleLine("Cost (1x Greater):", ns.CoinString(res.buyout), 0.7, 0.7, 0.7, 1, 1, 1)
					GameTooltip:AddDoubleLine("Each Lesser:", ns.CoinString(res.targetPrice), 0.7, 0.7, 0.7, 1, 1, 1)
					GameTooltip:AddDoubleLine("3x Lesser value:", ns.CoinString(res.value), 0.7, 0.7, 0.7, 1, 1, 1)
				end
				local pr, pg, pb = 1, 0.3, 0.3
				local profitText = ns.CoinString(math.abs(res.profit or 0))
				if res.profit and res.profit > 0 then
					pr, pg, pb = 0.1, 1, 0.1
				elseif res.profit and res.profit < 0 then
					profitText = "-" .. profitText
				end
				GameTooltip:AddDoubleLine("Profit per conversion:", profitText, 0.7, 0.7, 0.7, pr, pg, pb)
				GameTooltip:AddLine("Click to search both essences in Auctionator Shopping.", 0.7, 0.7, 0.7)
				GameTooltip:Show()
				return
			end
			if not res.link then return end
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			local key = res.itemKey
			if GameTooltip.SetItemKey and key then
				-- Shows the item with its random suffix stats, like the auction house does.
				GameTooltip:SetItemKey(key.itemID, key.itemLevel, key.itemSuffix)
			else
				GameTooltip:SetHyperlink(res.link)
			end
			GameTooltip:AddLine(" ")
			if noAutoBuy then
				GameTooltip:AddLine("Click to search in Auctionator Shopping (auto buy is off).", 1, 1, 1)
			elseif res.priceUp then
				GameTooltip:AddLine(("Price went up from %s to %s."):format(ns.CoinString(res.oldPrice), ns.CoinString(res.buyout)), 1, 0.5, 0)
				GameTooltip:AddLine("Click to confirm the new price.", 1, 1, 1)
			elseif OfferReady(res) then
				GameTooltip:AddLine("Click to buy the cheapest one for " .. ns.CoinString(res.buyout) .. ".", 0.1, 1, 0.1)
			else
				GameTooltip:AddLine("Checking the current price...", 0.7, 0.7, 0.7)
			end
			if not noAutoBuy then
				GameTooltip:AddLine("Right-click to search in Auctionator Shopping.", 0.7, 0.7, 0.7)
			end
			GameTooltip:Show()
		end)
		row:SetScript("OnLeave", function(self)
			if hoveredRow == self then hoveredRow = nil end
			GameTooltip:Hide()
		end)
		row:SetScript("OnClick", function(self, button)
			local res = self.result
			if not res then return end
			if IsModifiedClick() and res.link and HandleModifiedItemClick(res.link) then return end
			if res.isEssence or button == "RightButton" or noAutoBuy then
				OpenInAuctionHouse(res)
			else
				QuickBuy(res)
			end
		end)
	end

	row.result = r
	if not r.displayName then ResolveName(r) end
	row.Icon:SetTexture(C_Item.GetItemIconByID and C_Item.GetItemIconByID(r.itemID) or select(5, C_Item.GetItemInfoInstant(r.itemID)))

	local c = row.cells
	local color = r.quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[r.quality]
	-- displayName carries its own quality color code; the color below is for the plain name.
	c[1]:SetText(r.displayName or r.name or "")
	if color then c[1]:SetTextColor(color.r, color.g, color.b) else c[1]:SetTextColor(1, 1, 1) end
	c[2]:SetText(r.isEssence and "-" or r.ilvl)
	c[3]:SetText((r.quantity and r.quantity > 0) and r.quantity or "-")
	row.Warn:SetShown(r.priceUp and true or false)
	if r.priceUp then
		SetMoney(c[4], r.buyout, 1, 0.5, 0)
	else
		SetMoney(c[4], r.buyout)
	end
	SetMoney(c[5], r.value)
	if r.profit and r.profit > 0 then
		SetMoney(c[6], r.profit, 0.1, 1, 0.1)
	elseif r.profit then
		SetMoney(c[6], r.profit, 1, 0.3, 0.3)
	else
		SetMoney(c[6], nil)
	end
end

local useLibAHTab = false

local function SaveFilters()
	local d = DB()
	if not d then return end
	local mats = {}
	for id in pairs(filterMaterials) do mats[id] = true end
	local quals = {}
	for q, on in pairs(filterQualities) do quals[q] = on and true or false end
	d.ahFilters = {
		category = filterCategory,
		minProfitCopper = filterMinProfit,
		maxPriceCopper = filterMaxPrice,
		qualities = quals,
		materials = mats,
	}
end

local function LoadFilters()
	local d = DB()
	local f = d and d.ahFilters
	filterCategory = (f and f.category) or "all"
	filterMinProfit = f and f.minProfitCopper or nil
	filterMaxPrice = f and f.maxPriceCopper or nil
	filterQualities = { [2] = true, [3] = true, [4] = true }
	if f and type(f.qualities) == "table" then
		for q = 2, 4 do
			if f.qualities[q] ~= nil then filterQualities[q] = f.qualities[q] and true or false end
		end
	end
	wipe(filterMaterials)
	if f and type(f.materials) == "table" then
		for id, on in pairs(f.materials) do
			if on then filterMaterials[tonumber(id) or id] = true end
		end
	end
end

local function CreateFilterSidebar(parent, topOffset)
	local sidebar = CreateFrame("Frame", nil, parent)
	sidebar:SetPoint("TOPLEFT", 8, topOffset)
	sidebar:SetPoint("BOTTOMLEFT", 8, 28)
	sidebar:SetWidth(SIDEBAR_WIDTH)

	local function MakeCatButton(parentFrame, label, width, height, justify)
		local b = CreateFrame("Button", nil, parentFrame, "AuctionCategoryButtonTemplate")
		b:SetSize(width, height or 20)
		b:SetText(label)
		b.NormalTexture:ClearAllPoints()
		b.NormalTexture:SetPoint("TOPLEFT")
		b.NormalTexture:SetPoint("BOTTOMRIGHT")
		b.SelectedTexture:ClearAllPoints()
		b.SelectedTexture:SetAllPoints(b.NormalTexture)
		b.HighlightTexture:ClearAllPoints()
		b.HighlightTexture:SetAllPoints(b.NormalTexture)
		if b.Lines then b.Lines:Hide() end
		b.Text:ClearAllPoints()
		b.Text:SetPoint("LEFT", justify == "LEFT" and 8 or 2, 0)
		b.Text:SetPoint("RIGHT", -2, 0)
		b.Text:SetJustifyH(justify or "CENTER")
		return b
	end

	local function Paint(b, on)
		b.SelectedTexture:SetShown(on and true or false)
		b:SetNormalFontObject(on and GameFontHighlightSmall or GameFontNormalSmall)
	end

	-- 1. Category buttons
	local catHeader = sidebar:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
	catHeader:SetPoint("TOPLEFT", 2, 0)
	catHeader:SetText("Category")

	local CATEGORIES = {
		{ key = "all",     label = "All" },
		{ key = "weapon",  label = "Weapons" },
		{ key = "armor",   label = "Armor" },
		{ key = "essence", label = "Essence Conversions" },
	}
	local catButtons = {}
	local prev = catHeader
	for i, cat in ipairs(CATEGORIES) do
		local b = MakeCatButton(sidebar, cat.label, SIDEBAR_WIDTH, 20, "LEFT")
		b:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", i == 1 and -2 or 0, i == 1 and -4 or -2)
		b:SetScript("OnClick", function()
			filterCategory = cat.key
			SaveFilters()
			panel:UpdateFilters()
			Rebuild()
		end)
		catButtons[cat.key] = b
		prev = b
	end

	-- 2. Min Profit & Max Price (e.g. "1g 25s 30c", "50s", or "5" for 5g)
	local priceHeader = sidebar:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
	priceHeader:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 2, -10)
	priceHeader:SetText("Price & Profit")

	local minProfitLabel = sidebar:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	minProfitLabel:SetPoint("TOPLEFT", priceHeader, "BOTTOMLEFT", 0, -6)
	minProfitLabel:SetText("Min profit:")

	local minProfitBox = CreateFrame("EditBox", nil, sidebar, "InputBoxTemplate")
	minProfitBox:SetSize(96, 20)
	minProfitBox:SetPoint("TOPRIGHT", sidebar, "TOPRIGHT", -4, 0)
	minProfitBox:SetPoint("TOP", minProfitLabel, "TOP", 0, 4)
	minProfitBox:SetAutoFocus(false)
	minProfitBox:SetMaxLetters(16)

	local maxPriceLabel = sidebar:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	maxPriceLabel:SetPoint("TOPLEFT", minProfitLabel, "BOTTOMLEFT", 0, -10)
	maxPriceLabel:SetText("Max price:")

	local maxPriceBox = CreateFrame("EditBox", nil, sidebar, "InputBoxTemplate")
	maxPriceBox:SetSize(96, 20)
	maxPriceBox:SetPoint("TOPRIGHT", sidebar, "TOPRIGHT", -4, 0)
	maxPriceBox:SetPoint("TOP", maxPriceLabel, "TOP", 0, 4)
	maxPriceBox:SetAutoFocus(false)
	maxPriceBox:SetMaxLetters(16)

	local function ParseMoneyToCopper(text)
		local s = (text or ""):lower():match("^%s*(.-)%s*$")
		if s == "" then return nil end
		if s:find("[gsc]") then
			local total, found = 0, false
			for numStr, unit in s:gmatch("(%d*%.?%d+)%s*([gsc])") do
				local n = tonumber(numStr)
				if n then
					found = true
					if unit == "g" then
						total = total + n * 10000
					elseif unit == "s" then
						total = total + n * 100
					else
						total = total + n
					end
				end
			end
			local copper = math.floor(total + 0.5)
			return (found and copper > 0) and copper or nil
		end
		local n = tonumber(s)
		local copper = n and math.floor(n * 10000 + 0.5) or nil
		return (copper and copper > 0) and copper or nil
	end

	local function FormatMoneyInput(copper)
		if not copper or copper <= 0 then return "" end
		local g = math.floor(copper / 10000)
		local s = math.floor((copper % 10000) / 100)
		local c = copper % 100
		local parts = {}
		if g > 0 then parts[#parts + 1] = g .. "g" end
		if s > 0 then parts[#parts + 1] = s .. "s" end
		if c > 0 then parts[#parts + 1] = c .. "c" end
		return table.concat(parts, " ")
	end

	local function ApplyPriceFilters()
		filterMinProfit = ParseMoneyToCopper(minProfitBox:GetText())
		filterMaxPrice = ParseMoneyToCopper(maxPriceBox:GetText())
		SaveFilters()
		Rebuild()
	end
	for _, box in ipairs({ minProfitBox, maxPriceBox }) do
		box:SetScript("OnEnterPressed", function(self) self:ClearFocus() ApplyPriceFilters() end)
		box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
		box:SetScript("OnEditFocusLost", ApplyPriceFilters)
		box:SetScript("OnTextChanged", function(_, userInput) if userInput then ApplyPriceFilters() end end)
		box:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:AddLine("Enter an amount (no unit = gold)")
			GameTooltip:AddLine("Examples: 5, 50s, 1g 25s, 1g 25s 30c", 1, 1, 1)
			GameTooltip:Show()
		end)
		box:SetScript("OnLeave", function() GameTooltip:Hide() end)
	end

	-- 3. Quality toggles
	local qualHeader = sidebar:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
	qualHeader:SetPoint("TOPLEFT", maxPriceLabel, "BOTTOMLEFT", 0, -12)
	qualHeader:SetText("Quality")

	local QUALITIES = {
		{ q = 2, label = "|cff1eff00Green|r" },
		{ q = 3, label = "|cff0070ddBlue|r" },
		{ q = 4, label = "|cffa335eeEpic|r" },
	}
	local qualButtons = {}
	local qWidth = math.floor((SIDEBAR_WIDTH - 4) / 3)
	local qPrev
	for i, info in ipairs(QUALITIES) do
		local b = MakeCatButton(sidebar, info.label, qWidth, 20, "CENTER")
		if i == 1 then
			b:SetPoint("TOPLEFT", qualHeader, "BOTTOMLEFT", -2, -4)
		else
			b:SetPoint("LEFT", qPrev, "RIGHT", 2, 0)
		end
		b:SetScript("OnClick", function()
			filterQualities[info.q] = not filterQualities[info.q]
			SaveFilters()
			panel:UpdateFilters()
			Rebuild()
		end)
		qualButtons[info.q] = b
		qPrev = b
	end

	-- 4. Material Produced (scrollable list)
	local matHeader = sidebar:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
	matHeader:SetPoint("TOPLEFT", qualButtons[2], "BOTTOMLEFT", 2, -10)
	matHeader:SetText("Material Produced")

	local matClear = CreateFrame("Button", nil, sidebar)
	matClear:SetSize(44, 14)
	matClear:SetPoint("TOPRIGHT", sidebar, "TOPRIGHT", -2, 0)
	matClear:SetPoint("TOP", matHeader, "TOP", 0, 0)
	local matClearText = matClear:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
	matClearText:SetPoint("RIGHT")
	matClearText:SetText("Clear")
	matClear:SetScript("OnClick", function()
		wipe(filterMaterials)
		SaveFilters()
		panel:UpdateFilters()
		Rebuild()
	end)

	local matBox = CreateFrame("Frame", nil, sidebar)
	matBox:SetPoint("TOPLEFT", matHeader, "BOTTOMLEFT", -2, -4)
	matBox:SetPoint("BOTTOMRIGHT", sidebar, "BOTTOMRIGHT", 0, 0)

	local matBg = matBox:CreateTexture(nil, "BACKGROUND")
	matBg:SetAllPoints()
	matBg:SetColorTexture(0, 0, 0, 0.35)

	local matBorder = CreateFrame("Frame", nil, matBox, "NineSlicePanelTemplate")
	matBorder:SetAllPoints()
	if NineSliceUtil and NineSliceUtil.ApplyLayoutByName then
		NineSliceUtil.ApplyLayoutByName(matBorder, "InsetFrameTemplate")
	end

	local matScroll = CreateFrame("ScrollFrame", nil, matBox, "UIPanelScrollFrameTemplate")
	matScroll:SetPoint("TOPLEFT", 4, -5)
	matScroll:SetPoint("BOTTOMRIGHT", -24, 5)

	local matContent = CreateFrame("Frame", nil, matScroll)
	local matRowWidth = SIDEBAR_WIDTH - 30
	matContent:SetSize(matRowWidth, 1)
	matScroll:SetScrollChild(matContent)

	local matRows = {}
	local mats = ns.ERA_MATERIALS or {}
	for i, itemID in ipairs(mats) do
		local row = CreateFrame("Button", nil, matContent)
		row:SetSize(matRowWidth, 20)
		row:SetPoint("TOPLEFT", 0, -(i - 1) * 20)

		local sel = row:CreateTexture(nil, "BACKGROUND")
		sel:SetAllPoints()
		sel:SetColorTexture(0.15, 0.45, 0.85, 0.45)
		sel:Hide()
		row.sel = sel

		local hl = row:CreateTexture(nil, "HIGHLIGHT")
		hl:SetAllPoints()
		hl:SetColorTexture(1, 1, 1, 0.12)

		local icon = row:CreateTexture(nil, "ARTWORK")
		icon:SetSize(14, 14)
		icon:SetPoint("LEFT", 2, 0)
		icon:SetTexture((C_Item.GetItemIconByID and C_Item.GetItemIconByID(itemID)) or select(5, C_Item.GetItemInfoInstant(itemID)))
		row.icon = icon

		local fs = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
		fs:SetPoint("LEFT", icon, "RIGHT", 4, 0)
		fs:SetPoint("RIGHT", -2, 0)
		fs:SetJustifyH("LEFT")
		fs:SetWordWrap(false)
		row.fs = fs
		row.itemID = itemID

		row:SetScript("OnClick", function()
			filterMaterials[itemID] = not filterMaterials[itemID] or nil
			SaveFilters()
			panel:UpdateFilters()
			Rebuild()
		end)
		row:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:SetItemByID(itemID)
			GameTooltip:Show()
		end)
		row:SetScript("OnLeave", function() GameTooltip:Hide() end)

		matRows[i] = row
	end
	matContent:SetHeight(math.max(1, #mats * 20))

	function panel:UpdateFilters()
		for k, b in pairs(catButtons) do Paint(b, filterCategory == k) end
		if not minProfitBox:HasFocus() then minProfitBox:SetText(FormatMoneyInput(filterMinProfit)) end
		if not maxPriceBox:HasFocus() then maxPriceBox:SetText(FormatMoneyInput(filterMaxPrice)) end
		for q, b in pairs(qualButtons) do Paint(b, filterQualities[q]) end
		matClear:SetShown(next(filterMaterials) ~= nil)
		for _, row in ipairs(matRows) do
			local name = C_Item.GetItemInfo(row.itemID)
			if not name and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(row.itemID) end
			row.fs:SetText(name or ("Item " .. row.itemID))
			local on = filterMaterials[row.itemID] and true or false
			row.sel:SetShown(on)
			row.fs:SetTextColor(on and 1 or 0.9, on and 1 or 0.9, on and 1 or 0.9)
		end
	end
end

local function CreateHeaders(parent)
	local x = 0
	for _, c in ipairs(COLUMNS) do
		local h = CreateFrame("Button", nil, parent, "ColumnDisplayButtonShortTemplate")
		h:SetSize(c.width, 19)
		h:SetPoint("TOPLEFT", x, 0)
		h:SetText(c.label)
		-- Like AuctionHouseTableHeaderStringTemplate: text where the template puts
		-- it (left), sort arrow right after it.
		h.Arrow = h:CreateTexture(nil, "OVERLAY")
		h.Arrow:SetAtlas("auctionhouse-ui-sortarrow", true)
		h.Arrow:SetPoint("LEFT", h:GetFontString() or h, "RIGHT", 3, 0)
		h:SetScript("OnClick", function()
			if sortKey == c.key then
				sortDesc = not sortDesc
			else
				sortKey = c.key
				sortDesc = c.key ~= "name" -- numbers start high, names start at A
			end
			Rebuild()
		end)
		c.header = h
		x = x + c.width + COLUMN_GAP
	end
end

local function CreatePanel()
	local LibAHTab = LibStub and LibStub("LibAHTab-1-0", true)
	useLibAHTab = LibAHTab ~= nil

	local panelWidth
	local toolbarX, toolbarY, contentTop
	if useLibAHTab then
		panel = CreateFrame("Frame", "DisenchantValueAuctionPanel", AuctionHouseFrame)
		panel:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPLEFT", 4, 0)
		panel:SetPoint("BOTTOMRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -4, 27)
		panelWidth = (AuctionHouseFrame:GetWidth() or (PANEL_WIDTH + 8)) - 8
		toolbarX, toolbarY, contentTop = 65, -34, -68
	else
		panel = CreateFrame("Frame", "DisenchantValueAuctionPanel", AuctionHouseFrame, "ButtonFrameTemplate")
		if ButtonFrameTemplate_HidePortrait then ButtonFrameTemplate_HidePortrait(panel) end
		panel:SetSize(PANEL_WIDTH, AuctionHouseFrame:GetHeight() or 538)
		panel:SetMovable(true)
		panel:SetClampedToScreen(true)
		panel:RegisterForDrag("LeftButton")
		panel:SetScript("OnDragStart", function(self) self:StartMoving() end)
		panel:SetScript("OnDragStop", function(self)
			self:StopMovingOrSizing()
			local d = DB()
			if d then
				local p, _, rp, x, y = self:GetPoint(1)
				d.ahWindowPos = { point = p, relPoint = rp, x = x, y = y }
			end
		end)
		local d = DB()
		local pos = d and d.ahWindowPos
		if pos and pos.point then
			panel:SetPoint(pos.point, UIParent, pos.relPoint or pos.point, pos.x or 0, pos.y or 0)
		else
			panel:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
		end
		SetTitle(panel, "Disenchant Deals")
		if panel.Inset then panel.Inset:Hide() end
		if panel.CloseButton then
			panel.CloseButton:SetScript("OnClick", function() SetPanelWanted(false) end)
		end
		panelWidth = PANEL_WIDTH
		toolbarX, toolbarY, contentTop = 12, -30, -64
	end

	ns.auctionPanel = panel
	panel:EnableMouse(true)
	panel:Hide()

	-- Item name column takes whatever width the sidebar + other columns leave.
	local listWidth = panelWidth - 16 - SIDEBAR_WIDTH - 6
	local inner = listWidth - 4 - 26
	local used = 0
	for i = 2, #COLUMNS do used = used + COLUMNS[i].width + COLUMN_GAP end
	COLUMNS[1].width = math.max(120, inner - used)

	local scan = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
	scan:SetSize(100, 22)
	scan:SetPoint("TOPLEFT", toolbarX, toolbarY)
	scan:SetScript("OnClick", function()
		if scanning then StopScan("Scan stopped.") else StartScan() end
	end)
	panel.scan = scan

	local profitable = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
	profitable:SetSize(26, 26)
	profitable:SetPoint("LEFT", scan, "RIGHT", 12, 0)
	profitable:SetScript("OnClick", function(self)
		onlyProfitable = self:GetChecked() and true or false
		local d = DB()
		if d then d.ahOnlyProfitable = onlyProfitable end
		Rebuild()
	end)
	local profitableLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	profitableLabel:SetPoint("LEFT", profitable, "RIGHT", 2, 0)
	profitableLabel:SetText("Only show profitable")
	panel.profitable = profitable

	local noBuy = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
	noBuy:SetSize(26, 26)
	noBuy:SetPoint("LEFT", profitableLabel, "RIGHT", 14, 0)
	noBuy:SetScript("OnClick", function(self)
		noAutoBuy = self:GetChecked() and true or false
		local d = DB()
		if d then d.ahNoAutoBuy = noAutoBuy end
		if noAutoBuy then
			lookup, lookupSent = nil, false
			lookupToken = lookupToken + 1
			for _, r in ipairs(results) do r.offer, r.priceUp, r.oldPrice = nil, nil, nil end
			SetStatus("Auto buy is off: click a row to open it in the auction house.")
		else
			SetStatus("Auto buy is on: click a row to buy the cheapest one at once.")
		end
		Rebuild()
	end)
	noBuy:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:AddLine("No auto buy")
		GameTooltip:AddLine("Clicking a row opens it in the auction house instead of buying it at once.", 1, 1, 1, true)
		GameTooltip:Show()
	end)
	noBuy:SetScript("OnLeave", function() GameTooltip:Hide() end)
	local noBuyLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	noBuyLabel:SetPoint("LEFT", noBuy, "RIGHT", 2, 0)
	noBuyLabel:SetText("No auto buy")
	panel.noAutoBuy = noBuy

	local priceAge = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	priceAge:SetPoint("LEFT", noBuyLabel, "RIGHT", 16, 0)
	priceAge:SetJustifyH("LEFT")
	panel.priceAge = priceAge

	local resetBtn = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
	resetBtn:SetSize(96, 22)
	resetBtn:SetPoint("TOPRIGHT", -10, toolbarY)
	resetBtn:SetText("Reset Filters")
	resetBtn:SetScript("OnClick", function()
		filterCategory = "all"
		filterMinProfit, filterMaxPrice = nil, nil
		filterQualities = { [2] = true, [3] = true, [4] = true }
		wipe(filterMaterials)
		SaveFilters()
		panel:UpdateFilters()
		Rebuild()
	end)

	CreateFilterSidebar(panel, contentTop)

	-- Right-hand results list
	local list = CreateFrame("Frame", nil, panel)
	list:SetPoint("TOPLEFT", 8 + SIDEBAR_WIDTH + 6, contentTop)
	list:SetPoint("BOTTOMRIGHT", -8, 28)
	list.layoutType = "InsetFrameTemplate"

	local bg = list:CreateTexture(nil, "BACKGROUND")
	bg:SetAtlas("auctionhouse-background-index")
	bg:SetPoint("TOPLEFT", 3, -22)
	bg:SetPoint("BOTTOMRIGHT", -22, 3)

	local border = CreateFrame("Frame", nil, list, "NineSlicePanelTemplate")
	border:SetPoint("TOPLEFT", 0, -19)
	border:SetPoint("BOTTOMRIGHT")
	if NineSliceUtil and NineSliceUtil.ApplyLayoutByName then
		NineSliceUtil.ApplyLayoutByName(border, "InsetFrameTemplate")
	end

	local headerRow = CreateFrame("Frame", nil, list)
	headerRow:SetPoint("TOPLEFT", 4, -1)
	headerRow:SetPoint("TOPRIGHT", -26, -1)
	headerRow:SetHeight(19)
	CreateHeaders(headerRow)

	local scrollBox = CreateFrame("Frame", nil, list, "WowScrollBoxList")
	scrollBox:SetPoint("TOPLEFT", headerRow, "BOTTOMLEFT", 0, -6)
	scrollBox:SetPoint("RIGHT", headerRow, "RIGHT")
	scrollBox:SetPoint("BOTTOM", 0, 3)
	local scrollBar = CreateFrame("EventFrame", nil, list, "MinimalScrollBar")
	scrollBar:SetPoint("TOPLEFT", scrollBox, "TOPRIGHT", 9, 0)
	scrollBar:SetPoint("BOTTOMLEFT", scrollBox, "BOTTOMRIGHT", 9, 4)
	local scrollView = CreateScrollBoxListLinearView()
	scrollView:SetElementExtent(ROW_HEIGHT)
	scrollView:SetElementInitializer("DisenchantValueDealRowTemplate", InitRow)
	ScrollUtil.InitScrollBoxListWithScrollBar(scrollBox, scrollBar, scrollView)
	panel.scrollBox = scrollBox

	local status = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	status:SetPoint("BOTTOMLEFT", 14, 8)
	status:SetPoint("BOTTOMRIGHT", -14, 8)
	status:SetJustifyH("LEFT")
	status:SetText("Press Scan to search the auction house for weapons and armor to disenchant.")
	panel.status = status

	function panel:UpdateButtons()
		self.scan:SetText(scanning and "Stop" or "Scan")
	end

	panel:SetScript("OnShow", function()
		panel:UpdateFilters()
		if not LoadFromCache(false) then
			if not scanning and #results == 0 and auctionatorScanning then
				SetStatus("Auctionator full scan in progress; deals will appear when it finishes...")
			end
			Rebuild()
		end
		UpdateTab()
		if ns.UpdateAuctionPriceAge then ns.UpdateAuctionPriceAge() end
	end)
	panel:SetScript("OnHide", function()
		if scanning then StopScan() end
		UpdateTab()
	end)

	panel:UpdateButtons()
	panel:UpdateFilters()
	if ns.UpdateAuctionPriceAge then ns.UpdateAuctionPriceAge() end

	local ageClock = CreateFrame("Frame", nil, panel)
	ageClock:SetScript("OnUpdate", function(self, elapsed)
		self._elapsed = (self._elapsed or 0) + (elapsed or 0)
		if self._elapsed < 15 then return end
		self._elapsed = 0
		if panel:IsShown() and ns.UpdateAuctionPriceAge then
			ns.UpdateAuctionPriceAge()
		end
	end)

	if useLibAHTab and not LibAHTab:DoesIDExist(AH_TAB_ID) then
		LibAHTab:CreateTab(AH_TAB_ID, panel, "Disenchant", "Disenchant Deals")
		local tabBtn = LibAHTab:GetButton(AH_TAB_ID)
		if tabBtn and Auctionator and Auctionator.Config and Auctionator.Config.Options
			and Auctionator.Config.Get(Auctionator.Config.Options.SMALL_TABS) then
			PanelTemplates_TabResize(tabBtn, 0, nil, 36)
		end
	end
end

-- Fallback tab when LibAHTab-1-0 is not loaded (toggles the movable detached window).
local function CreateTab()
	if useLibAHTab then return end
	tab = CreateFrame("Button", "DisenchantValueAuctionTab", AuctionHouseFrame, "PanelTabButtonTemplate")
	tab:SetText("Disenchant")
	if PanelTemplates_TabResize then PanelTemplates_TabResize(tab, 0) end
	tab:SetPoint("TOPRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -8, 2)
	tab:SetScript("OnClick", function()
		PlaySound(SOUNDKIT and SOUNDKIT.IG_CHARACTER_INFO_TAB or 841)
		SetPanelWanted(not (panel and panel:IsShown()))
	end)
	tab:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_TOP")
		GameTooltip:AddLine("Disenchant Deals")
		GameTooltip:AddLine("Show or hide the movable Disenchant Deals window.", 1, 1, 1)
		GameTooltip:Show()
	end)
	tab:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

Update = function()
	if not panel or not panel:IsShown() then return end

	for _, c in ipairs(COLUMNS) do
		local arrow = c.header.Arrow
		if c.key == sortKey then
			-- The atlas points down; flip it for ascending (up), like the auction house's own headers.
			if sortDesc then arrow:SetTexCoord(0, 1, 0, 1) else arrow:SetTexCoord(0, 1, 1, 0) end
			arrow:Show()
		else
			arrow:Hide()
		end
	end

	local data = {}
	for i, r in ipairs(view) do
		r.index = i
		data[i] = r
	end
	panel.scrollBox:SetDataProvider(CreateDataProvider(data), ScrollBoxConstants.RetainScrollPosition)
	panel:UpdateButtons()
end

function ns.ShowAuctionPanel()
	if not (AuctionHouseFrame and C_AuctionHouse and C_AuctionHouse.SendBrowseQuery) then return end
	if not panel then
		CreatePanel()
		CreateTab()
	end
	local d = DB()
	onlyProfitable = d and d.ahOnlyProfitable or false
	panel.profitable:SetChecked(onlyProfitable)
	noAutoBuy = d and d.ahNoAutoBuy or false
	panel.noAutoBuy:SetChecked(noAutoBuy)
	LoadFilters()
	panel:UpdateFilters()
	if not useLibAHTab then
		panel:SetShown(IsPanelWanted())
		UpdateTab()
	end
end

function ns.UpdateAuctionPriceAge()
	if not (panel and panel.priceAge and ns.FormatPriceAge) then return end
	local scanTime = ns.GetLastFullScanTime and ns.GetLastFullScanTime()
	panel.priceAge:SetText(ns.FormatPriceAge(scanTime))
	local age = scanTime and (time() - scanTime) or nil
	if not age or age >= 2 * 3600 then
		panel.priceAge:SetTextColor(0.7, 0.7, 0.7)
	else
		panel.priceAge:SetTextColor(1, 1, 1)
	end
end

-- Re-price everything (e.g. after new Auctionator prices).
function ns.RefreshAuctionValues()
	for _, r in ipairs(results) do Evaluate(r) end
	Rebuild()
	ns.UpdateAuctionPriceAge()
end

function ns.AuctionSlash(msg)
	local cmd = (msg or ""):lower():match("^(%S*)")
	if cmd ~= "ah" then return false end
	if useLibAHTab then
		local LibAHTab = LibStub and LibStub("LibAHTab-1-0", true)
		if LibAHTab and AuctionHouseFrame and AuctionHouseFrame:IsShown() and LibAHTab:DoesIDExist(AH_TAB_ID) then
			LibAHTab:SetSelected(AH_TAB_ID)
		else
			Print("open the auction house and click the Disenchant tab")
		end
		return true
	end
	local wanted = not IsPanelWanted()
	SetPanelWanted(wanted)
	Print("auction house panel " .. (wanted and "shown" or "hidden"))
	return true
end
