# Codebase map

A reading guide to Mint. The README says how to use it; this file says how the script is laid out and how one run
moves through it.

Mint is a single Lune script, `mint.luau`, plus three example input files. There are no modules to follow: the script
runs from top to bottom, and its functions appear in the order the run needs them.

## Files

- `mint.luau`: the whole tool. A game copies it in as `scripts/mint.luau`.
- `examples/mint.toml`: the config a game copies to its root (universe id, input paths, output path, graveyard).
- `examples/mint-products.luau` and `examples/mint-passes.luau`: example manifests, each a Luau file that returns a
  list of entries.
- `rokit.toml`: the pinned Lune, StyLua and selene versions.

Mint reads and writes files in the game it is run from, not here: the two manifests, `mint.toml`, the lock file
`mint.lock.toml` and the generated module.

## Entry point and order of a run

`lune run scripts/mint` executes `mint.luau` from its first line. In order:

1. Flags. The loop over `process.args` near the top sets `FORCE`, `DRY_RUN`, `SERVE`, `SERVE_PORT` (`--port=`) and
   `SCRIPT_PATH` (`--script=`).
2. Helpers. `ParseToml` and `ValidateEntries` are used by both serve mode and a normal run. `ReadEntries`,
   `ReadLockSnapshot` and `PendingFields` are used by serve mode only.
3. Serve mode. When `serve` is among the arguments, the script starts the local HTTP server and returns. Nothing
   below this point runs in that process.
4. Config and credentials: `mint.toml` is parsed, `GetEnv` reads `ROBLOX_API_KEY` from the environment or `.env`
   (a dry run needs no key), and the universe id is checked.
5. Manifests. `LoadManifest` loads each file with Lune's Luau loader and stops the run with the first problem
   `ValidateEntries` finds, the same check serve mode runs before it saves a manifest: an `id` that is missing, used
   twice or not made of letters, digits and underscores, an empty or missing name, a missing description, a price
   that is not a whole number of 0 or more, a `roblox_id` that is not a Roblox id, a `managed_pricing` that is not
   true or false, a `gift_product_id` that is not a string, an icon that is not a file, or a field that is not in
   `MANIFEST_FIELDS`.
6. `KINDS`: one row for developer products and one for game passes, holding the endpoints and field names that differ
   between the two. Every later step takes a `Kind`, so both are handled by the same code.
7. The lock. `ParseLock` reads `mint.lock.toml` into `ids` (manifest id to Roblox id) and `metas` (what was last
   sent). A lock stamped with another universe is ignored.
8. `Mint` for products, then for passes.
9. Gift links: each pass's `gift_product_id` is resolved to the product's Roblox id, after both kinds are minted.
10. `Patch` for products, then for passes.
11. `Delist` for the ids in the graveyard.
12. Output. `BuildLock` and `BuildModule` produce the lock file and the generated module. A dry run exits before
    writing either. A dry run also sends nothing to Roblox at any earlier step: each of `Mint`, `Patch` and `Delist`
    prints what it would do instead.

## Areas

### Minting (`Mint`)

For each manifest entry without a lock row, in this order of preference:

- Register: the entry has a `roblox_id`. `ReadLive` confirms that id exists in the universe and records what is live.
- Adopt: `FetchExistingByName` lists what the universe already sells, and an item whose name matches exactly is taken
  over instead of duplicated.
- Create: `Create` makes the item with its name and description, then a second request sets the price (and managed
  pricing when the entry has it) and puts it on sale. `WarnIfModerated` then compares the live name with the one sent.

An entry that already has a lock row is skipped here. If its `roblox_id` disagrees with the lock, the run stops.

### Updating (`Patch`)

Compares each entry with its `metas` row and sends only the fields that differ: name, description, price, managed
pricing, and the icon when the file's hash changed (`HashIcon`, `IconField`). With `--force` the lock's record is
ignored, so every field the entry has is sent. A patch that Roblox refuses is reported and the run carries on.

### Retiring (`Delist`)

Takes each graveyard id off sale. Roblox has no delete for a product or a pass.

### HTTP

`Send` sends multipart form bodies built by `BuildMultipart` (a POST to create, a PATCH for everything else), with the
API key in a header. `FetchExistingByName` and `ReadLive` make their own GET requests. All Roblox URLs are defined
once, in `KINDS`.

### Output (`BuildLock`, `BuildModule`)

`BuildLock` writes the universe id, the Roblox id for every manifest id, and the last-sent fields. `BuildModule` writes
the Luau module the game requires, with `Products`, `Passes` and `GiftProducts` tables of Roblox ids. The lock file
is written only when the run changed something. The module is rewritten on every real run, even when nothing changed,
so it always matches the lock.

### Serve mode

For a Studio plugin that edits the manifests. `HandleRequest` has three routes on `127.0.0.1`:

- `GET /state`: `BuildState` returns the manifests, each entry's minted id and the fields waiting to be sent
  (`PendingFields`), the graveyard, any errors, and the last run.
- `PUT /manifest/products` and `PUT /manifest/passes`: `SaveManifest` validates the entries and rewrites the manifest
  in a fixed layout through `BuildManifest`, keeping the file's leading comment (`LeadingComment`).
- `POST /run`: `RunMint` starts a second Lune process running the script named by `SCRIPT_PATH`, as a dry run, a real
  run or a forced run. A real or forced run must be confirmed with the universe id.

## How one entry flows

A new product `COINS_SMALL` is added to the products manifest:

1. `LoadManifest` checks it with `ValidateEntries`.
2. `Mint` finds no lock row, no `roblox_id` and no live product with that name, so `Create` makes it. Its Roblox id
   goes into `ids` and what was sent goes into `metas`.
3. `Patch` finds nothing left to send, unless the entry has an icon, which is uploaded here.
4. `BuildLock` writes the new row, and `BuildModule` adds `COINS_SMALL` to `Minted.Products`.
5. Later the price changes in the manifest. On the next run `Mint` skips the entry, and `Patch` sends only the price.

## Where data lives

- What the game sells: the two manifest files, in the game repository.
- Settings: `mint.toml` (`[upload]`, `[inputs]`, `[codegen]`, `[graveyard]`).
- Memory between runs: `mint.lock.toml`. It is the only record of which Roblox id belongs to which manifest id.
- What the game reads: the generated module, at the path in `[codegen] output`.
- Credentials: `ROBLOX_API_KEY`, from the environment or `.env`. Never written anywhere.
- Constants: at the top of `mint.luau` (`TOML_PATH`, `SERVE_PORT`, `SCRIPT_PATH`), with `MANIFEST_FIELDS` (the
  fields a manifest entry may have) beside the serve mode helpers.

## Suggested reading order

1. The comment at the top of `mint.luau`.
2. The `Entry`, `LockMeta` and `Kind` types.
3. The run itself: the `Mint(KINDS.products, products)` call and the calls that follow it, then the last lines of
   the file, where the lock and the module are written.
4. `Mint`, `Patch` and `Delist`.
5. `ParseLock` and `BuildLock`, to see the lock format.
6. `HandleRequest` and the serve mode helpers above it, last.
