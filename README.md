# Mint

Puts what a Roblox game sells onto Roblox, and writes back the ids it gets.

You describe your developer products and game passes in two small Luau files. Mint creates whatever
Roblox does not have yet, updates whatever has drifted (name, description, price, icon), takes
retired items off sale, records every Roblox id in a lock file, and generates a Luau module the game
reads ids from by name. The Creator Hub stops being the place prices live.

## Install

Mint is one [Lune](https://github.com/lune-org/lune) script. Copy `mint.luau` into the game repo as
`scripts/mint.luau`, and make sure Lune is available (this repo pins `lune-org/lune@0.10.4` in
`rokit.toml`).

## Set up

1. Copy the three files from `examples/` to the root of the game repo and edit them:
   - `mint.toml`: the universe id, where the inputs live, and where to write the generated module.
   - `mint-products.luau`: the developer products.
   - `mint-passes.luau`: the game passes.
2. Create an API key at [create.roblox.com/credentials](https://create.roblox.com/credentials) with
   read and write for developer products and game passes, scoped to that universe. Put it in `.env`
   at the repo root as `ROBLOX_API_KEY=...` (or export it). Keep `.env` out of git.

## Run

```
lune run scripts/mint --dry-run   # show what would change, touch nothing
lune run scripts/mint             # create and update for real
lune run scripts/mint --force     # re-send every field on everything, ignoring the lock
```

`lune run scripts/mint serve` serves the manifests on `127.0.0.1:34890` to a Studio plugin that
edits them, dry-runs and mints from Studio. The plugin is not published. Serve mode rewrites a
manifest it saves in one fixed layout, keeping the header comment.

Always dry-run first. **Minting cannot be undone:** Roblox has no delete for a product or a pass.
The most you can do is take one off sale by listing its Roblox id under `[graveyard]` in `mint.toml`.

## Manifests

Each entry has:

| Field | |
|---|---|
| `id` | Stable key. The lock and the generated module are keyed by it. Changing it mints a new item and orphans the old one; it is not a rename. |
| `name`, `description`, `price` | What Roblox is told. Editing them updates the live item on the next run. |
| `icon` | Optional path to an image, uploaded when the file changes. |
| `gift_product_id` | Passes only, optional. The product `id` somebody buys to gift this pass. |
| `managed_pricing` | Optional `true`/`false`. Turns Roblox Managed pricing (regional pricing) on or off for the item. Left out, Mint leaves the live setting alone. Roblox refuses it until Managed pricing has been accepted once for the experience in the Creator Hub. |
| `roblox_id` | Optional. The Roblox id of an item that already exists, so Mint registers it instead of minting a new one. See below. |

## Registering items made by hand

Something created in the Creator Hub, or by any tool other than Mint, has no lock row. Mint adopts it
on its own only when its live name matches the manifest `name` exactly. When it does not, give the
entry its Roblox id:

```luau
{
	id = "LUCK_BOOST",
	name = "Luck Boost",
	description = "+15% Luck for 3 minutes.",
	price = 100,
	roblox_id = 3714999999,
},
```

On the next run Mint checks that id exists in the universe, records it in the lock, and mints
nothing. From then on the manifest owns the item: that same run reads the item's live name,
description and price, and patches only the ones that differ from the manifest. `--dry-run` cannot
read Roblox, so it shows `WOULD REGISTER` followed by a patch of every field. `roblox_id` can stay in the manifest afterwards; if the lock ever holds a different id
for that entry, Mint stops with an error instead of repointing it.

## What it writes

- **`mint.lock.toml`**: the Roblox id for every manifest id, plus what was last sent, so a later run
  only updates what actually changed. The lock belongs to one universe; pointed at another, its ids
  are dropped rather than trusted. Commit it, never hand-edit it, and never delete entries (the next
  run would mint duplicates).
- **The generated module** (default `src/shared/Modules/Data/Minted.luau`): `Minted.Products[id]`,
  `Minted.Passes[id]` and `Minted.GiftProducts[passId]`, as Roblox ids. An item not minted yet reads
  as `nil`, so the game can treat it as not for sale.

Items that already exist on Roblox with the same name are adopted rather than duplicated, so an
existing store can be brought under Mint without re-creating it.

## Not in scope

What a product or pass *does* when bought is the game's own code. Mint owns the ids and the shop
listing; the game owns the payout.

## Licence

MIT. See [LICENSE](LICENSE).
