# Disenchant Value

See what your green, blue and purple gear is worth disenchanted, disenchant items with an auto-updating action bar macro (or bag button), and find profitable disenchant & essence-conversion deals at the auction house.

Made for World of Warcraft Forever. Forked from [Disenchant Value](https://www.curseforge.com/wow/addons/siz-disenchantvalue) (v1.2.0 by Siz).

## Changes in this fork

- **Auctionator full-scan reuse (15-minute cache)**: Captures Auctionator Summary (browse) and Replicate full scans via `Auctionator.EventBus` (as well as its own scans) and caches disenchantable items for 15 minutes across AH reopens and `/reload`. Loads chunked across frames with lazy name resolution so opening the AH and buying items stay smooth.
- **Native Auction House tab**: Integrates directly into the Auction House frame via `LibAHTab-1-0` (right after Auctionator's tabs) instead of a fixed side window that overlaps other addons. Falls back to a movable, draggable window if `LibAHTab-1-0` is not loaded.
- **Filter sidebar & filter-scoped scanning**: Replaced the item-level bracket strip with a full filter sidebar:
  - **Category**: All, Weapons, Armor, or Essence Conversions
  - **Price & Profit**: Min profit and Max price using WoW money notation (`1g 25s 30c`, `50s`, or bare numbers as gold)
  - **Quality**: Multi-select Green / Blue / Epic toggles
  - **Material Produced**: Scrollable multi-select list of all 24 Classic enchanting materials
  - **Scan** scopes its server-side AH browse query to your active Category, Quality, and Material filters (and runs a single fast `"Essence"` query when viewing Essence Conversions).
- **Lesser ↔ Greater Essence conversions**: Lists profitable 3× Lesser → 1× Greater and 1× Greater → 3× Lesser conversions for all 5 essence tiers right alongside gear deals.
- **Auctionator Shopping tab integration**: Right-clicking a gear row (or clicking with **No auto buy**) searches Auctionator's **Shopping** tab for the item plus all materials it can disenchant into (including ignored low-chance procs). Clicking an essence conversion row searches both the Lesser and Greater variants together.
- **Auto-updating `DV Disenchant` macro**: Automatically creates and maintains a **`DV Disenchant`** macro (`#showtooltip <bag> <slot>` + `/cast Disenchant` + `/use <bag> <slot>`) that displays the exact icon and full tooltip of the next item to be disenchanted. The floating bag button is hidden by default (`/dv button` or `/dv options` to toggle it back on).
- **Settings panel (`/dv options`)**: Native Blizzard Options → AddOns → Disenchant Value panel with:
  - Toggle for **Rare (blue)** disenchanting (`/dv rare`)
  - **Ignore procs under (%)** threshold (e.g. `1` ignores 0.5% Nexus Crystal procs on iLvl 56+ blues; `6` also ignores 5% green shard procs) with renormalization of remaining drop chances
  - Toggle for the tooltip line, AH price check, and floating bag button
  - One-click **Create / Pick Up "DV Disenchant" Macro** button
  - Interactive **Ignore List** with drag-and-drop / Shift-click / item ID input, a live list of eligible bag items with one-click **Ignore**, and your ignored items with one-click **Remove**
- **Branded tooltip with Shift breakdown**: Displays **`Disenchant Value (DV)`** with exact copper values. Holding **Shift** expands the full material breakdown with inline unit prices (`ea`) and shows any procs excluded by your threshold in muted gray as `(ignored)`.

## Get started

1. Install **Disenchant Value** and **Auctionator** (Disenchant Value reads material prices and full-scan results from Auctionator).
2. Visit an auction house and run an Auctionator full scan (Summary or Replicate mode).
3. Open the **Disenchant** tab at the bottom of the Auction House window, or hover over any green, blue or purple weapon or armor.

## See what an item is worth

Item tooltips show a **`Disenchant Value (DV)`** line with the expected gold value of the disenchant materials (exact to the copper). Hold **Shift** while hovering to expand the full material breakdown with each material's current unit price inline.

If you see a `*` or `?`, Auctionator doesn't have prices for some of the materials yet. A new Auctionator scan usually fixes it.

You can toggle the tooltip line or ignore low-chance procs (such as the `0.5%` Nexus Crystal proc on iLvl 56+ blues) in **`/dv options`**.

## Disenchant with a macro (or bag button)

You need the Enchanting profession for this.

On login, the addon creates a **`DV Disenchant`** macro (or run `/dv macro` to pick it up onto your cursor). Drop it onto an action bar:

- Hovering shows the **icon and full tooltip** of the next eligible item in your bags; clicking disenchants it and advances to the next item.
- By default it only disenchants **green** weapons and armor (enable **Allow disenchanting Rare (blue) items** in `/dv options` or `/dv rare` to include blues).
- It never disenchants trinkets or ignored items, and skips items worth more on the auction house when **Skip items worth more on the auction house** is enabled.
- The floating bag button is hidden by default; enable it in `/dv options` or with `/dv button` (Alt-drag to move, `/dv attach` to return it under your bags).
- To have the materials go straight to your bags, type `/console autoLootDefault 1` in chat once.

## Find deals at the auction house

Click the **Disenchant** tab at the bottom of the Auction House window. If you ran an Auctionator full scan (or Disenchant scan) within the last 15 minutes, deals appear immediately. Press **Scan** anytime to run a live search scoped to your current filters.

> **Careful: clicking a gear row buys it right away, with no "are you sure?" popup.** Tick **No auto buy** to turn this off: a click then searches the item and its disenchant materials in Auctionator's Shopping tab instead.

- Cached rows are always live-checked before buying; a click only ever buys at the price shown.
- After a buy, the next cheapest one of the same item is ready straight away.
- If the price went up, the row turns orange. Click once to accept the new price, then again to buy.
- It never buys your own auctions.
- **Right-click** a gear row to search the item and all of its possible disenchant materials in Auctionator's **Shopping** tab.
- **Click** an essence conversion row to search both the Lesser and Greater essences together in Auctionator's **Shopping** tab.

## Chat commands

| Type this | What it does |
|---|---|
| `/dv options` | Opens the Settings panel (also `/dv config` or `/dv settings`) |
| `/dv macro` | Creates/updates the `DV Disenchant` macro and puts it on your cursor |
| `/dv rare` | Toggles disenchanting Rare (blue) items on or off |
| `/dv list` | Shows what will be disenchanted, what will be skipped, and why |
| `/dv ignore` + item | Never disenchant that item (Shift-click an item link or pass an item ID) |
| `/dv unignore` + item | Removes an item from the ignore list |
| `/dv ahcheck on\|off` | Turns the auction house value check on or off |
| `/dv button` | Shows or hides the floating bag button |
| `/dv attach` | Puts the floating bag button back under your bags |
| `/dv status` | Prints bag-button diagnostic info |
| `/dv ah` | Selects the Disenchant tab at the auction house (or toggles the fallback window) |
| `/dv stats` / `/dv reset` | Shows or clears learned disenchant counts |
| `/dv debug` | Prints Auctionator database status and material prices |
