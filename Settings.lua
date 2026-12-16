--[[
Settings panel
--------------
Blizzard Options > AddOns > Disenchant Value (also /dv options or /dv config).

	* Toggle disenchanting Rare (blue) items, AH value check, bag button, and AH panel.
	* Quick-ignore items currently in your bags with one click.
	* Drag and drop an item, Shift-click a link, or enter an item ID to ignore it.
	* View and remove items from your ignore list.
]]

local _, ns = ...

local ROW_HEIGHT = 24
local ITEMCLASS_WEAPON = (Enum and Enum.ItemClass and Enum.ItemClass.Weapon) or 2
local ITEMCLASS_ARMOR = (Enum and Enum.ItemClass and Enum.ItemClass.Armor) or 4
local QUALITY_UNCOMMON = (Enum and Enum.ItemQuality and Enum.ItemQuality.Good) or 2
local QUALITY_RARE = (Enum and Enum.ItemQuality and Enum.ItemQuality.Rare) or 3
local LAST_BAG = NUM_BAG_SLOTS or 4

local function DB() return _G.DisenchantValueDB end

local function Print(msg)
	print("|cff33ff99DisenchantValue|r: " .. msg)
end

local function ItemIDFrom(text)
	if not text then return nil end
	return tonumber(text:match("item:(%d+)")) or tonumber(text:match("^%s*(%d+)%s*$"))
end

local panel
local categoryID
local RefreshLists -- forward declaration

local function AddIgnored(itemID)
	local d = DB()
	if not (d and itemID and itemID > 0) then return false end
	d.ignore = d.ignore or {}
	d.ignore[itemID] = true
	if ns.RefreshButton then ns.RefreshButton() end
	if RefreshLists then RefreshLists() end
	return true
end

local function RemoveIgnored(itemID)
	local d = DB()
	if not (d and d.ignore and itemID) then return false end
	d.ignore[itemID] = nil
	if ns.RefreshButton then ns.RefreshButton() end
	if RefreshLists then RefreshLists() end
	return true
end

-- Collects unique non-ignored green (and blue if enabled) weapons/armor in bags.
local function GetBagCandidates()
	local d = DB()
	local maxQuality = (d and d.disenchantRare) and QUALITY_RARE or QUALITY_UNCOMMON
	local ignore = (d and d.ignore) or {}
	local list, seen = {}, {}
	for bag = 0, LAST_BAG do
		for slot = 1, C_Container.GetContainerNumSlots(bag) do
			local info = C_Container.GetContainerItemInfo(bag, slot)
			if info and info.itemID and not seen[info.itemID] and not ignore[info.itemID]
				and info.quality and info.quality >= QUALITY_UNCOMMON and info.quality <= maxQuality
				and info.hyperlink then
				local _, _, _, equipLoc, _, classID = C_Item.GetItemInfoInstant(info.hyperlink)
				if (classID == ITEMCLASS_WEAPON or classID == ITEMCLASS_ARMOR)
					and equipLoc ~= "INVTYPE_TRINKET"
					and not (ns.CannotDisenchant and ns.CannotDisenchant(info.itemID)) then
					seen[info.itemID] = true
					list[#list + 1] = {
						itemID = info.itemID,
						link = info.hyperlink,
						quality = info.quality,
					}
				end
			end
		end
	end
	table.sort(list, function(a, b)
		if a.quality ~= b.quality then return a.quality > b.quality end
		local na = C_Item.GetItemInfo(a.link) or ""
		local nb = C_Item.GetItemInfo(b.link) or ""
		return na < nb
	end)
	return list
end

local function GetIgnoredItems()
	local d = DB()
	local list = {}
	for itemID in pairs((d and d.ignore) or {}) do
		local name, link, quality = C_Item.GetItemInfo(itemID)
		if not name and C_Item.RequestLoadItemDataByID then
			C_Item.RequestLoadItemDataByID(itemID)
		end
		list[#list + 1] = {
			itemID = itemID,
			name = name,
			link = link,
			quality = quality,
		}
	end
	table.sort(list, function(a, b)
		local na = a.name or ("~" .. tostring(a.itemID))
		local nb = b.name or ("~" .. tostring(b.itemID))
		return na < nb
	end)
	return list
end

---------------------------------------------------------------------------
-- UI helpers
---------------------------------------------------------------------------

local function MakeCheckbox(parent, label, tooltip, anchor, offsetY, onClick)
	local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
	cb:SetSize(26, 26)
	cb:SetPoint("TOPLEFT", anchor, "BOTTOMLEFT", 0, offsetY)
	cb:SetScript("OnClick", function(self)
		onClick(self:GetChecked() and true or false)
	end)
	local fs = parent:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
	fs:SetPoint("LEFT", cb, "RIGHT", 4, 0)
	fs:SetText(label)
	if tooltip then
		cb:SetScript("OnEnter", function(self)
			GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
			GameTooltip:AddLine(label)
			GameTooltip:AddLine(tooltip, 1, 1, 1, true)
			GameTooltip:Show()
		end)
		cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
	end
	return cb
end

local function CreateListBox(parent, titleText, width, height)
	local container = CreateFrame("Frame", nil, parent)
	container:SetSize(width, height)

	local title = container:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	title:SetPoint("TOPLEFT", 2, 0)
	title:SetText(titleText)
	container.title = title

	local box = CreateFrame("Frame", nil, container)
	box:SetPoint("TOPLEFT", 0, -18)
	box:SetPoint("BOTTOMRIGHT", 0, 0)

	local bg = box:CreateTexture(nil, "BACKGROUND")
	bg:SetAllPoints()
	bg:SetColorTexture(0, 0, 0, 0.35)

	local border = CreateFrame("Frame", nil, box, "NineSlicePanelTemplate")
	border:SetAllPoints()
	if NineSliceUtil and NineSliceUtil.ApplyLayoutByName then
		NineSliceUtil.ApplyLayoutByName(border, "InsetFrameTemplate")
	end

	local scroll = CreateFrame("ScrollFrame", nil, box, "UIPanelScrollFrameTemplate")
	scroll:SetPoint("TOPLEFT", 6, -6)
	scroll:SetPoint("BOTTOMRIGHT", -26, 6)

	local content = CreateFrame("Frame", nil, scroll)
	content:SetSize(width - 34, 1)
	scroll:SetScrollChild(content)

	local emptyText = box:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
	emptyText:SetPoint("CENTER", -10, 0)
	emptyText:SetWidth(width - 44)
	emptyText:SetJustifyH("CENTER")

	container.scroll = scroll
	container.content = content
	container.emptyText = emptyText
	container.rows = {}
	return container
end

local function PopulateList(listBox, items, buttonLabel, emptyMsg, onAction)
	local rows = listBox.rows
	local content = listBox.content
	local rowWidth = content:GetWidth()

	for i, item in ipairs(items) do
		local row = rows[i]
		if not row then
			row = CreateFrame("Frame", nil, content)
			row:SetSize(rowWidth, ROW_HEIGHT)
			row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_HEIGHT)
			row:EnableMouse(true)

			local hl = row:CreateTexture(nil, "HIGHLIGHT")
			hl:SetAllPoints()
			hl:SetColorTexture(1, 1, 1, 0.08)

			local icon = row:CreateTexture(nil, "ARTWORK")
			icon:SetSize(18, 18)
			icon:SetPoint("LEFT", 2, 0)
			row.icon = icon

			local btn = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
			btn:SetSize(64, 20)
			btn:SetPoint("RIGHT", -2, 0)
			btn:SetText(buttonLabel)
			row.btn = btn

			local name = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
			name:SetPoint("LEFT", icon, "RIGHT", 6, 0)
			name:SetPoint("RIGHT", btn, "LEFT", -6, 0)
			name:SetJustifyH("LEFT")
			name:SetWordWrap(false)
			row.name = name

			row:SetScript("OnEnter", function(self)
				if not self.itemID then return end
				GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
				if self.link then
					GameTooltip:SetHyperlink(self.link)
				else
					GameTooltip:SetItemByID(self.itemID)
				end
				GameTooltip:Show()
			end)
			row:SetScript("OnLeave", function() GameTooltip:Hide() end)

			rows[i] = row
		end

		row.itemID = item.itemID
		row.link = item.link
		local iconTex = (C_Item.GetItemIconByID and C_Item.GetItemIconByID(item.itemID))
			or select(5, C_Item.GetItemInfoInstant(item.itemID))
		row.icon:SetTexture(iconTex)

		local displayName = item.name or (item.link and C_Item.GetItemInfo(item.link)) or ("Item " .. item.itemID)
		local color = item.quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[item.quality]
		row.name:SetText(displayName)
		if color then
			row.name:SetTextColor(color.r, color.g, color.b)
		else
			row.name:SetTextColor(1, 1, 1)
		end

		local id = item.itemID
		row.btn:SetScript("OnClick", function() onAction(id) end)
		row:Show()
	end

	for i = #items + 1, #rows do
		rows[i]:Hide()
	end

	content:SetHeight(math.max(1, #items * ROW_HEIGHT))
	listBox.emptyText:SetText(emptyMsg)
	listBox.emptyText:SetShown(#items == 0)
end

---------------------------------------------------------------------------
-- Panel creation
---------------------------------------------------------------------------

local function CreateSettingsPanel()
	panel = CreateFrame("Frame", "DisenchantValueSettingsPanel", UIParent)
	panel.name = "Disenchant Value"

	local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
	title:SetPoint("TOPLEFT", 16, -16)
	title:SetText("Disenchant Value")

	local subtitle = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	subtitle:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -6)
	subtitle:SetText("Configure disenchanting rules and items to ignore.")

	local rareCB = MakeCheckbox(
		panel,
		"Allow disenchanting Rare (blue) items",
		"Include blue weapons and armor in the DV Disenchant macro and bag button. Trinkets are always skipped.",
		subtitle,
		-14,
		function(checked)
			local d = DB()
			if d then d.disenchantRare = checked end
			if ns.RefreshButton then ns.RefreshButton() end
			if RefreshLists then RefreshLists() end
		end
	)

	local ahCheckCB = MakeCheckbox(
		panel,
		"Skip items worth more on the auction house",
		"Skip disenchanting items whose Auctionator price is higher than their expected disenchant value.",
		rareCB,
		-2,
		function(checked)
			local d = DB()
			if d then d.ahCheck = checked end
			if ns.RefreshButton then ns.RefreshButton() end
		end
	)

	local bagButtonCB = MakeCheckbox(
		panel,
		"Show disenchant button under bags",
		"Show the floating Disenchant button under your bags. The DV Disenchant macro works even when this is hidden.",
		ahCheckCB,
		-2,
		function(checked)
			local d = DB()
			if d then d.showButton = checked end
			if ns.RefreshButton then ns.RefreshButton() end
		end
	)

	local tooltipCB = MakeCheckbox(
		panel,
		"Show Disenchant value in item tooltips",
		'Adds the "Disenchant value:" line to weapon and armor tooltips.',
		bagButtonCB,
		-2,
		function(checked)
			local d = DB()
			if d then d.showTooltip = checked end
		end
	)

	local procLabel = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
	procLabel:SetPoint("TOPLEFT", tooltipCB, "BOTTOMLEFT", 4, -8)
	procLabel:SetText("Ignore procs under (%):")

	local procBox = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
	procBox:SetSize(44, 20)
	procBox:SetPoint("LEFT", procLabel, "RIGHT", 10, 0)
	procBox:SetAutoFocus(false)
	procBox:SetMaxLetters(4)

	local procHint = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
	procHint:SetPoint("LEFT", procBox, "RIGHT", 8, 0)
	procHint:SetText("0 = all  |  1 = skip 0.5% Nexus Crystal  |  6 = also skip 5% green shards")

	local function ApplyMinProc()
		local d = DB()
		if not d then return end
		local n = tonumber((procBox:GetText() or ""):match("^%s*(.-)%s*$"))
		d.minProcChance = (n and n > 0) and math.min(n, 50) or 0
		if ns.ClearMaterialCache then ns.ClearMaterialCache() end
		if ns.RefreshAuctionValues then ns.RefreshAuctionValues() end
		if ns.RefreshButton then ns.RefreshButton() end
	end
	procBox:SetScript("OnEnterPressed", function(self) self:ClearFocus() ApplyMinProc() end)
	procBox:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	procBox:SetScript("OnEditFocusLost", ApplyMinProc)
	procBox:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:AddLine("Ignore low-chance disenchant procs")
		GameTooltip:AddLine("Drops any outcome below this % chance and renormalizes the rest to 100%.", 1, 1, 1, true)
		GameTooltip:AddLine("Small procs in Classic: 0.5% Nexus Crystal (blue 56+), 5% shards (green 16-20 & 26+), 10% shards (green 21-25).", 0.7, 0.7, 0.7, true)
		GameTooltip:Show()
	end)
	procBox:SetScript("OnLeave", function() GameTooltip:Hide() end)

	local macroBtn = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
	macroBtn:SetPoint("TOPLEFT", procLabel, "BOTTOMLEFT", -2, -12)
	macroBtn:SetText('Create / Pick Up "DV Disenchant" Macro')
	macroBtn:SetSize(math.max(220, (macroBtn:GetTextWidth() or 220) + 32), 24)
	macroBtn:SetScript("OnClick", function()
		if ns.EnsureMacro then ns.EnsureMacro(true, true) end
	end)

	-- Ignore list header + drag/paste input
	local ignoreHeader = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
	ignoreHeader:SetPoint("TOPLEFT", macroBtn, "BOTTOMLEFT", 0, -18)
	ignoreHeader:SetText("Ignore List")

	local ignoreHelp = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	ignoreHelp:SetPoint("TOPLEFT", ignoreHeader, "BOTTOMLEFT", 0, -4)
	ignoreHelp:SetText("Drop an item onto the box below, Shift-click a link, enter an item ID, or click Ignore on a bag item.")

	local input = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
	input:SetSize(260, 22)
	input:SetPoint("TOPLEFT", ignoreHelp, "BOTTOMLEFT", 6, -8)
	input:SetAutoFocus(false)

	local function SubmitInput()
		local id = ItemIDFrom(input:GetText())
		if id then
			AddIgnored(id)
			input:SetText("")
			input:ClearFocus()
		else
			Print("drop an item, shift-click a link, or enter a numeric item ID")
		end
	end

	local function AcceptCursorItem()
		local infoType, itemID = GetCursorInfo()
		if infoType == "item" and itemID then
			ClearCursor()
			AddIgnored(itemID)
			input:SetText("")
			return true
		end
		return false
	end

	input:SetScript("OnEnterPressed", SubmitInput)
	input:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
	input:SetScript("OnReceiveDrag", AcceptCursorItem)
	input:HookScript("OnMouseDown", function() AcceptCursorItem() end)

	if hooksecurefunc and _G.ChatEdit_InsertLink then
		hooksecurefunc("ChatEdit_InsertLink", function(text)
			if input:HasFocus() and text then
				input:Insert(text)
			end
		end)
	end

	local addBtn = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
	addBtn:SetSize(74, 22)
	addBtn:SetPoint("LEFT", input, "RIGHT", 8, 0)
	addBtn:SetText("Ignore")
	addBtn:SetScript("OnClick", SubmitInput)

	-- Side-by-side lists: eligible items in bags vs ignored items
	local bagList = CreateListBox(panel, "Eligible Items in Your Bags", 285, 220)
	bagList:SetPoint("TOPLEFT", input, "BOTTOMLEFT", -6, -14)

	local ignoredList = CreateListBox(panel, "Ignored Items", 285, 220)
	ignoredList:SetPoint("LEFT", bagList, "RIGHT", 14, 0)

	local function SyncControls()
		local d = DB()
		if not d then return end
		rareCB:SetChecked(d.disenchantRare == true)
		ahCheckCB:SetChecked(d.ahCheck ~= false)
		bagButtonCB:SetChecked(d.showButton == true)
		tooltipCB:SetChecked(d.showTooltip ~= false)
		if not procBox:HasFocus() then
			procBox:SetText(tostring(d.minProcChance or 0))
		end
	end

	RefreshLists = function()
		if not (panel and panel:IsShown()) then return end
		SyncControls()
		local bags = GetBagCandidates()
		local ignored = GetIgnoredItems()
		bagList.title:SetText(("Eligible Items in Your Bags (%d)"):format(#bags))
		ignoredList.title:SetText(("Ignored Items (%d)"):format(#ignored))
		PopulateList(bagList, bags, "Ignore", "No eligible items in your bags.", AddIgnored)
		PopulateList(ignoredList, ignored, "Remove", "No ignored items.", RemoveIgnored)
	end

	panel:SetScript("OnShow", RefreshLists)

	local watcher = CreateFrame("Frame", nil, panel)
	watcher:RegisterEvent("BAG_UPDATE_DELAYED")
	watcher:RegisterEvent("GET_ITEM_INFO_RECEIVED")
	watcher:SetScript("OnEvent", function()
		if panel:IsShown() then RefreshLists() end
	end)

	if Settings and Settings.RegisterCanvasLayoutCategory then
		local category = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
		Settings.RegisterAddOnCategory(category)
		categoryID = category:GetID()
	elseif InterfaceOptions_AddCategory then
		InterfaceOptions_AddCategory(panel)
	end
end

function ns.OpenSettings()
	if not panel then CreateSettingsPanel() end
	if Settings and Settings.OpenToCategory and categoryID then
		Settings.OpenToCategory(categoryID)
	elseif InterfaceOptionsFrame_OpenToCategory and panel then
		InterfaceOptionsFrame_OpenToCategory(panel)
		InterfaceOptionsFrame_OpenToCategory(panel)
	end
end

local init = CreateFrame("Frame")
init:RegisterEvent("PLAYER_LOGIN")
init:SetScript("OnEvent", function(self)
	self:UnregisterEvent("PLAYER_LOGIN")
	CreateSettingsPanel()
end)
