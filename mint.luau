--[[
	Mint -- puts what the game sells onto Roblox, and writes back the ids it gets.

	The manifests (mint-products.luau, mint-passes.luau) say what exists and what it costs. Mint
	creates whatever Roblox does not have yet, patches whatever has drifted, records every id in
	mint.lock.toml, and regenerates Data/Minted.luau so the game can look an id up by name.

	Run:
	  lune run scripts/mint --dry-run   see exactly what would happen, touching nothing
	  lune run scripts/mint             create and patch for real
	  lune run scripts/mint --force     re-patch every field on everything, ignoring the lock
	  lune run scripts/mint serve       serve the manifests to the Mint Studio plugin on 127.0.0.1:34890

	MINTING CANNOT BE UNDONE. Roblox has no delete for a developer product or a game pass: the most
	that can be done to one is take it off sale, which is what the graveyard in mint.toml is for. So
	--dry-run is worth running first, every time, and is the only mode that is safe to be wrong in.

	The lock is the memory. It maps each manifest id to the Roblox id it was given, and records the
	name, description and price last sent, so a later run can tell what actually changed and patch
	only that. Delete a lock entry and Mint mints a second copy of that thing; there is no undo for
	that either.

	The manifest id is the stable key, not the name. Renaming in the manifest renames on Roblox;
	changing an `id` mints something new and orphans the old one.

	What a product or pass DOES is not here and is never generated. That belongs to the game's own
	purchase handling, hand-written, because a payout is behaviour. Mint owns the ids and the shop
	sign; the game owns what happens when somebody buys one.

	Needs ROBLOX_API_KEY in .env (or the environment), from create.roblox.com/credentials, with
	developer-products and game-passes write scopes for the universe named in mint.toml.
]]

-- #selene: allow(incorrect_standard_library_use)
local fs = require("@lune/fs")
local net = require("@lune/net")
local serde = require("@lune/serde")
local process = require("@lune/process")
local stdio = require("@lune/stdio")
local luau = require("@lune/luau")

local TOML_PATH = "mint.toml"
local BOUNDARY = "----FormBoundaryMint"

local FORCE = false
local DRY_RUN = false
local SERVE = false
local SERVE_PORT = 34890
local SCRIPT_PATH = "scripts/mint"

for _, arg in process.args do
	if arg == "--force" then
		FORCE = true
	elseif arg == "--dry-run" or arg == "--dry" then
		DRY_RUN = true
	elseif arg == "serve" then
		SERVE = true
	elseif arg:match("^%-%-port=%d+$") then
		SERVE_PORT = tonumber(arg:match("%d+")) :: number
	elseif arg:match("^%-%-script=.+$") then
		SCRIPT_PATH = arg:match("^%-%-script=(.+)$") :: string
	end
end

type Entry = {
	id: string,
	name: string,
	description: string,
	price: number,
	icon: string?,
	gift_product_id: string?,
	roblox_id: number?,
	managed_pricing: boolean?,
}

type LockMeta = {
	name: string?,
	description: string?,
	price: number?,
	icon: string?,
	gift_product_id: number?,
	managed_pricing: boolean?,
}

-- One of the two things Mint can put on Roblox. They differ in the endpoint, in what the create
-- response calls the new id, and in what the listing calls its array; everything else about minting
-- one is identical, so they are two rows of a table rather than two scripts that drift apart.
type Kind = {
	Section: string,
	Noun: string,
	Plural: string,
	LockField: string,
	Collection: string,
	IdFields: { string },
	ListUrl: (string) -> string,
	CreateUrl: () -> string,
	ItemUrl: (number) -> string,
	ReadUrl: (number) -> string,
}

local function ParseToml(source: string)
	local config = {
		upload = {} :: { universe_id: number? },
		inputs = {} :: { products: string?, passes: string?, lock: string? },
		codegen = {} :: { output: string? },
		graveyard = { product_ids = {}, pass_ids = {} } :: { product_ids: { number }, pass_ids: { number } },
	}

	local section = ""

	for line in source:gmatch("[^\n]+") do
		local heading = line:match("^%[([%w_.]+)%]$")
		if heading then
			section = heading
			continue
		end

		local key, value = line:match("^([%w_]+)%s*=%s*(.+)$")
		if not key then
			continue
		end

		value = value:match('^"(.*)"$') or value:match("^'(.*)'$") or value

		if section == "upload" and key == "universe_id" then
			config.upload.universe_id = tonumber(value)
		elseif section == "inputs" then
			if key == "products" then
				config.inputs.products = value
			elseif key == "passes" then
				config.inputs.passes = value
			elseif key == "lock" then
				config.inputs.lock = value
			end
		elseif section == "codegen" and key == "output" then
			config.codegen.output = value
		elseif section == "graveyard" then
			local into = if key == "product_ids" then config.graveyard.product_ids else config.graveyard.pass_ids
			if key == "product_ids" or key == "pass_ids" then
				for digits in value:gmatch("%d+") do
					table.insert(into, tonumber(digits) :: number)
				end
			end
		end
	end

	return config
end

local MANIFEST_FIELDS =
	{ "id", "name", "description", "price", "icon", "gift_product_id", "managed_pricing", "roblox_id" }
local DEFAULT_HEADER = {
	products = "--[[\n\tThe developer products the game sells. Written by the Mint Studio plugin; `id` is the stable key.\n]]",
	passes = "--[[\n\tThe game passes the game sells. Written by the Mint Studio plugin; `id` is the stable key.\n]]",
}

local function JsonResponse(status: number, value: any)
	return {
		status = status,
		headers = { ["Content-Type"] = "application/json" },
		body = serde.encode("json", value),
	}
end

local function ServeConfig()
	if not fs.isFile(TOML_PATH) then
		return nil, `{TOML_PATH} not found. Run Mint serve from the repository root.`
	end
	return ParseToml(fs.readFile(TOML_PATH)), nil
end

local function ServePaths(serveConfig: any): { [string]: string }
	return {
		products = serveConfig.inputs.products or "mint-products.luau",
		passes = serveConfig.inputs.passes or "mint-passes.luau",
		lock = serveConfig.inputs.lock or "mint.lock.toml",
		output = serveConfig.codegen.output or "src/shared/Modules/Data/Minted.luau",
	}
end

local function ReadEntries(path: string): ({ any }?, string?)
	if not fs.isFile(path) then
		return {}, nil
	end
	local chunkOk, chunk = pcall(luau.load, fs.readFile(path))
	if not chunkOk then
		return nil, `could not parse {path}: {chunk}`
	end
	local ok, entries = pcall(chunk)
	if not ok or type(entries) ~= "table" then
		return nil, `could not load {path}`
	end
	return entries, nil
end

local function ReadLockSnapshot(path: string)
	local snapshot = {
		universe = "",
		ids = { products = {}, passes = {} } :: { [string]: { [string]: number } },
		metas = { products = {}, passes = {} } :: { [string]: { [string]: { [string]: any } } },
	}
	if not fs.isFile(path) then
		return snapshot
	end

	local section: string? = nil
	local current: string? = nil
	for line in fs.readFile(path):gmatch("[^\n]+") do
		local heading, key = line:match("^%[(%w+)%.([%w_]+)%]$")
		if heading and key then
			section = if heading == "products" or heading == "passes" then heading else nil
			current = key
			if section then
				snapshot.metas[section][key] = {}
			end
			continue
		end

		local field, value = line:match("^([%w_]+)%s*=%s*(.+)$")
		if not field then
			continue
		end
		value = value:match('^"(.*)"$') or value

		if not section or not current then
			if field == "universe_id" then
				snapshot.universe = value
			end
			continue
		end

		if field == "product_id" or field == "game_pass_id" then
			snapshot.ids[section][current] = tonumber(value) :: number
		elseif field == "price" or field == "gift_product_id" then
			snapshot.metas[section][current][field] = tonumber(value)
		elseif field == "managed_pricing" then
			snapshot.metas[section][current][field] = value == "true"
		else
			snapshot.metas[section][current][field] = value
		end
	end
	return snapshot
end

local function PendingFields(entry: any, meta: { [string]: any }?): { string }
	local pending = {}
	local known = meta or {}
	if known.name ~= entry.name then
		table.insert(pending, "name")
	end
	if known.description ~= entry.description then
		table.insert(pending, "description")
	end
	if known.price ~= entry.price then
		table.insert(pending, "price")
	end
	if entry.managed_pricing ~= nil and known.managed_pricing ~= entry.managed_pricing then
		table.insert(pending, "managed_pricing")
	end
	if type(entry.icon) == "string" and fs.isFile(entry.icon) then
		if known.icon ~= serde.hash("sha256", fs.readFile(entry.icon)) then
			table.insert(pending, "icon")
		end
	end
	return pending
end

local function ValidateEntries(entries: any): string?
	if type(entries) ~= "table" then
		return "entries must be a list"
	end
	local seen: { [string]: boolean } = {}
	for index, entry in entries do
		if type(entry) ~= "table" then
			return `entry {index} is not an object`
		end
		local id = entry.id
		if type(id) ~= "string" or not id:match("^[%a_][%w_]*$") then
			return `entry {index} needs an id made of letters, digits and underscores, not starting with a digit`
		end
		if seen[id] then
			return `'{id}' appears twice`
		end
		seen[id] = true
		if type(entry.name) ~= "string" or entry.name == "" then
			return `'{id}' needs a name`
		end
		if type(entry.description) ~= "string" then
			return `'{id}' needs a description`
		end
		if type(entry.price) ~= "number" or entry.price < 0 or entry.price % 1 ~= 0 then
			return `'{id}' needs a whole price of 0 or more`
		end
		if entry.icon ~= nil and (type(entry.icon) ~= "string" or not fs.isFile(entry.icon)) then
			return `'{id}' names icon '{tostring(entry.icon)}', which is not a file`
		end
		if entry.gift_product_id ~= nil and type(entry.gift_product_id) ~= "string" then
			return `'{id}' has a gift_product_id that is not a product id`
		end
		if entry.managed_pricing ~= nil and type(entry.managed_pricing) ~= "boolean" then
			return `'{id}' has a managed_pricing that is not true or false`
		end
		if
			entry.roblox_id ~= nil
			and (type(entry.roblox_id) ~= "number" or entry.roblox_id <= 0 or entry.roblox_id % 1 ~= 0)
		then
			return `'{id}' has a roblox_id that is not a Roblox id`
		end
		for field in entry do
			if not table.find(MANIFEST_FIELDS, field) then
				return `'{id}' has an unknown field '{field}'`
			end
		end
	end
	return nil
end

local function QuoteString(value: string): string
	local escaped = value:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
	return `"{escaped}"`
end

local function FormatValue(value: any): string
	if type(value) == "string" then
		return QuoteString(value)
	elseif type(value) == "boolean" then
		return tostring(value)
	end
	return string.format("%d", value)
end

local function LeadingComment(source: string): string?
	local trimmed = source:match("^%s*(.-)$") or ""
	local level = trimmed:match("^%-%-%[(=*)%[")
	if level then
		local closing = `]{level}]`
		local finish = trimmed:find(closing, 1, true)
		if finish then
			return trimmed:sub(1, finish + #closing - 1)
		end
	end

	local lines = {}
	for line in (trimmed .. "\n"):gmatch("(.-)\n") do
		if line:match("^%-%-") then
			table.insert(lines, line)
		else
			break
		end
	end
	return if #lines > 0 then table.concat(lines, "\n") else nil
end

local function BuildManifest(section: string, path: string, entries: { any }): string
	local existing = if fs.isFile(path) then fs.readFile(path) else ""
	local header = LeadingComment(existing) or DEFAULT_HEADER[section]
	local lines = { header, "", "return {" }

	for index, entry in entries do
		table.insert(lines, "\t{")
		for _, field in MANIFEST_FIELDS do
			if entry[field] ~= nil then
				table.insert(lines, `\t\t{field} = {FormatValue(entry[field])},`)
			end
		end
		table.insert(lines, "\t},")
		if index < #entries then
			table.insert(lines, "")
		end
	end

	table.insert(lines, "}")
	table.insert(lines, "")
	return table.concat(lines, "\n")
end

local running = false
local lastRun: { [string]: any }? = nil

local function BuildState()
	local serveConfig, configError = ServeConfig()
	if not serveConfig then
		return { errors = { configError } }
	end

	local paths = ServePaths(serveConfig)
	local lock = ReadLockSnapshot(paths.lock)
	local universe = tostring(serveConfig.upload.universe_id or "")
	local lockMatches = lock.universe == universe
	local errors = {}
	if universe == "" or universe == "0" then
		table.insert(errors, `set [upload] universe_id in {TOML_PATH}`)
	end

	local function Section(section: string)
		local entries, readError = ReadEntries(paths[section])
		if not entries then
			table.insert(errors, readError)
			return {}
		end
		local validation = ValidateEntries(entries)
		if validation then
			table.insert(errors, `{paths[section]}: {validation}`)
		end

		local rows = {}
		for _, entry in entries do
			local row = table.clone(entry)
			local minted = if lockMatches then lock.ids[section][entry.id] else nil
			row.minted_id = minted
			row.pending = if minted then PendingFields(entry, lock.metas[section][entry.id]) else {}
			table.insert(rows, row)
		end
		return rows
	end

	return {
		universe_id = universe,
		lock_universe = lock.universe,
		paths = paths,
		products = Section("products"),
		passes = Section("passes"),
		graveyard = serveConfig.graveyard,
		errors = errors,
		running = running,
		last_run = lastRun,
	}
end

local function SaveManifest(section: string, body: string)
	local serveConfig, configError = ServeConfig()
	if not serveConfig then
		return JsonResponse(400, { error = configError })
	end

	local decodeOk, entries = pcall(serde.decode, "json", body)
	if not decodeOk then
		return JsonResponse(400, { error = "body is not JSON" })
	end
	if type(entries) == "table" and entries.entries then
		entries = entries.entries
	end

	local validation = ValidateEntries(entries)
	if validation then
		return JsonResponse(400, { error = validation })
	end

	local paths = ServePaths(serveConfig)
	fs.writeFile(paths[section], BuildManifest(section, paths[section], entries))
	return JsonResponse(200, BuildState())
end

local function RunMint(body: string)
	if running then
		return JsonResponse(409, { error = "Mint is already running" })
	end

	local decodeOk, request = pcall(serde.decode, "json", body)
	if not decodeOk or type(request) ~= "table" then
		return JsonResponse(400, { error = "body is not JSON" })
	end

	local mode = request.mode
	local flags: { string }
	if mode == "dry" then
		flags = { "--dry-run" }
	elseif mode == "mint" or mode == "force" then
		local serveConfig = ServeConfig()
		local universe = serveConfig and tostring(serveConfig.upload.universe_id or "") or ""
		if tostring(request.confirm or "") ~= universe or universe == "" then
			return JsonResponse(400, { error = "confirm with the universe id to mint for real" })
		end
		flags = if mode == "force" then { "--force" } else {}
	else
		return JsonResponse(400, { error = "mode must be dry, mint or force" })
	end

	running = true
	local args = { "run", SCRIPT_PATH }
	for _, flag in flags do
		table.insert(args, flag)
	end
	local execOk, result = pcall(process.exec, "lune", args)
	running = false

	lastRun = {
		mode = mode,
		ok = execOk and result.ok,
		output = if execOk then result.stdout .. result.stderr else tostring(result),
		at = os.time(),
	}
	return JsonResponse(200, { run = lastRun, state = BuildState() })
end

local function HandleRequest(request: any)
	local path = request.path
	local method = request.method

	if method == "GET" and path == "/state" then
		return JsonResponse(200, BuildState())
	elseif method == "PUT" and (path == "/manifest/products" or path == "/manifest/passes") then
		return SaveManifest(path:match("[^/]+$") :: string, request.body)
	elseif method == "POST" and path == "/run" then
		return RunMint(request.body)
	end
	return JsonResponse(404, { error = `no route for {method} {path}` })
end

if SERVE then
	net.serve(SERVE_PORT, {
		address = "http://127.0.0.1",
		handleRequest = function(request)
			local ok, response = pcall(HandleRequest, request)
			if ok then
				return response
			end
			return JsonResponse(500, { error = tostring(response) })
		end,
	})
	print(`Mint serving {TOML_PATH} to the Studio plugin on http://127.0.0.1:{SERVE_PORT} (Ctrl+C to stop)`)
	return
end

if not fs.isFile(TOML_PATH) then
	stdio.ewrite(`Error: {TOML_PATH} not found. Run Mint from the repository root.\n`)
	process.exit(1)
end

local config = ParseToml(fs.readFile(TOML_PATH))

local function ReadDotEnv(): { [string]: string }
	local vars: { [string]: string } = {}

	if not fs.isFile(".env") then
		return vars
	end

	for line in fs.readFile(".env"):gmatch("[^\n]+") do
		if line:match("^%s*#") or not line:match("=") then
			continue
		end

		local key, value = line:match("^([%w_]+)%s*=%s*(.*)$")
		if key and value and value ~= "" then
			vars[key] = value
		end
	end

	return vars
end

local dotenv = ReadDotEnv()

local function GetEnv(key: string): string
	local value = process.env[key]
	if value and value ~= "" then
		return value
	end

	return dotenv[key] or ""
end

local API_KEY = GetEnv("ROBLOX_API_KEY")

-- A dry run reads nothing from Roblox and so needs no key. That is deliberate: the mode somebody
-- runs to find out what Mint would do should not also be the mode that needs a credential.
if API_KEY == "" and not DRY_RUN then
	stdio.ewrite("Error: ROBLOX_API_KEY is not set, in the environment or in .env.\n")
	stdio.ewrite("  Generate one at create.roblox.com/credentials with developer-products and\n")
	stdio.ewrite("  game-passes write scopes for this universe, or run with --dry-run.\n")
	process.exit(1)
end

local UNIVERSE_ID = tostring(config.upload.universe_id or "")
if UNIVERSE_ID == "" or UNIVERSE_ID == "0" then
	stdio.ewrite(`Error: set [upload] universe_id in {TOML_PATH}\n`)
	process.exit(1)
end

local PRODUCTS_PATH = config.inputs.products or "mint-products.luau"
local PASSES_PATH = config.inputs.passes or "mint-passes.luau"
local LOCK_PATH = config.inputs.lock or "mint.lock.toml"
local OUTPUT_PATH = config.codegen.output or "src/shared/Modules/Data/Minted.luau"

local function LoadManifest(path: string): { Entry }
	if not fs.isFile(path) then
		stdio.ewrite(`Error: {path} not found\n`)
		process.exit(1)
	end

	local ok, entries = pcall(luau.load(fs.readFile(path)))
	if not ok or type(entries) ~= "table" then
		stdio.ewrite(`Error: could not load {path}\n`)
		process.exit(1)
	end

	local seen: { [string]: boolean } = {}
	for _, entry in entries :: { Entry } do
		if type(entry.id) ~= "string" or entry.id == "" then
			stdio.ewrite(`Error: an entry in {path} has no id\n`)
			process.exit(1)
		end

		-- Two entries sharing an id would share a lock row, so the second would silently adopt the
		-- first one's Roblox id and the two would be the same thing sold twice.
		if seen[entry.id] then
			stdio.ewrite(`Error: {path} declares '{entry.id}' twice\n`)
			process.exit(1)
		end

		seen[entry.id] = true

		if type(entry.price) ~= "number" or entry.price < 0 then
			stdio.ewrite(`Error: '{entry.id}' in {path} has no usable price\n`)
			process.exit(1)
		end

		if
			entry.roblox_id ~= nil
			and (type(entry.roblox_id) ~= "number" or entry.roblox_id <= 0 or entry.roblox_id % 1 ~= 0)
		then
			stdio.ewrite(`Error: '{entry.id}' in {path} has a roblox_id that is not a Roblox id\n`)
			process.exit(1)
		end

		if entry.managed_pricing ~= nil and type(entry.managed_pricing) ~= "boolean" then
			stdio.ewrite(`Error: '{entry.id}' in {path} has a managed_pricing that is not true or false\n`)
			process.exit(1)
		end

		if entry.icon ~= nil and (type(entry.icon) ~= "string" or not fs.isFile(entry.icon)) then
			stdio.ewrite(`Error: '{entry.id}' in {path} names icon '{tostring(entry.icon)}', which is not a file\n`)
			process.exit(1)
		end
	end

	return entries :: { Entry }
end

local products = LoadManifest(PRODUCTS_PATH)
local passes = LoadManifest(PASSES_PATH)

local KINDS: { [string]: Kind } = {
	products = {
		Section = "products",
		Noun = "product",
		Plural = "products",
		LockField = "product_id",
		Collection = "developerProducts",
		IdFields = { "productId", "ProductId" },
		ListUrl = function(pageToken: string): string
			local url =
				`https://apis.roblox.com/developer-products/v2/universes/{UNIVERSE_ID}/developer-products/creator?pageSize=100`
			return if pageToken ~= "" then `{url}&pageToken={pageToken}` else url
		end,
		CreateUrl = function(): string
			return `https://apis.roblox.com/developer-products/v2/universes/{UNIVERSE_ID}/developer-products`
		end,
		ItemUrl = function(id: number): string
			return `https://apis.roblox.com/developer-products/v2/universes/{UNIVERSE_ID}/developer-products/{id}`
		end,
		ReadUrl = function(id: number): string
			return `https://apis.roblox.com/developer-products/v2/universes/{UNIVERSE_ID}/developer-products/{id}/creator`
		end,
	},

	passes = {
		Section = "passes",
		Noun = "pass",
		Plural = "passes",
		LockField = "game_pass_id",
		Collection = "gamePasses",
		IdFields = { "id", "gamePassId", "GamePassId" },
		ListUrl = function(pageToken: string): string
			local url = `https://apis.roblox.com/game-passes/v1/universes/{UNIVERSE_ID}/game-passes?pageSize=100`
			return if pageToken ~= "" then `{url}&pageToken={pageToken}` else url
		end,
		CreateUrl = function(): string
			return `https://apis.roblox.com/game-passes/v1/universes/{UNIVERSE_ID}/game-passes`
		end,
		ItemUrl = function(id: number): string
			return `https://apis.roblox.com/game-passes/v1/universes/{UNIVERSE_ID}/game-passes/{id}`
		end,
		ReadUrl = function(id: number): string
			return `https://apis.roblox.com/game-passes/v1/universes/{UNIVERSE_ID}/game-passes/{id}/creator`
		end,
	},
}

-- The lock, read as two id maps and two meta maps: what Roblox gave us, and what we last told it.
local ids: { [string]: { [string]: number } } = { products = {}, passes = {} }
local metas: { [string]: { [string]: LockMeta } } = { products = {}, passes = {} }
local lockUniverse = ""

local function ParseLock(source: string)
	local section: string? = nil
	local current: string? = nil

	for line in source:gmatch("[^\n]+") do
		local heading, key = line:match("^%[(%w+)%.([%w_]+)%]$")
		if heading and key then
			section = if heading == "products" then "products" elseif heading == "passes" then "passes" else nil
			current = key

			if section then
				metas[section][key] = {}
			end

			continue
		end

		local field, value = line:match("^([%w_]+)%s*=%s*(.+)$")
		if not field then
			continue
		end

		value = value:match('^"(.*)"$') or value

		if not section or not current then
			if field == "universe_id" then
				lockUniverse = value
			end
			continue
		end

		local meta = metas[section][current]

		if field == "product_id" or field == "game_pass_id" then
			ids[section][current] = tonumber(value) :: number
		elseif field == "name" then
			meta.name = value
		elseif field == "description" then
			meta.description = value
		elseif field == "price" then
			meta.price = tonumber(value)
		elseif field == "icon" then
			meta.icon = value
		elseif field == "gift_product_id" then
			meta.gift_product_id = tonumber(value)
		elseif field == "managed_pricing" then
			meta.managed_pricing = value == "true"
		end
	end
end

if fs.isFile(LOCK_PATH) then
	ParseLock(fs.readFile(LOCK_PATH))
end

-- Lock ids belong to one universe. Carried into another they name things that are not there, so
-- they are dropped rather than trusted: better to re-mint into the new universe than to patch a
-- stranger's product because the numbers happened to line up.
if next(ids.products) ~= nil or next(ids.passes) ~= nil then
	if lockUniverse ~= UNIVERSE_ID then
		local from = if lockUniverse == "" then "an unstamped lock" else lockUniverse
		print(`Lock belongs to {from}, not {UNIVERSE_ID}. Ignoring its ids and starting fresh.`)
		ids = { products = {}, passes = {} }
		metas = { products = {}, passes = {} }
	end
end

type MultipartField = { name: string, value: string, filename: string?, contentType: string? }

local function BuildMultipart(fields: { MultipartField }): string
	local parts = {}

	for _, field in fields do
		if field.filename then
			table.insert(
				parts,
				`--{BOUNDARY}\r\nContent-Disposition: form-data; name="{field.name}"; filename="{field.filename}"\r\n`
					.. `Content-Type: {field.contentType or "application/octet-stream"}\r\n\r\n{field.value}`
			)
		else
			table.insert(
				parts,
				`--{BOUNDARY}\r\nContent-Disposition: form-data; name="{field.name}"\r\n\r\n{field.value}`
			)
		end
	end

	return table.concat(parts, "\r\n") .. `\r\n--{BOUNDARY}--`
end

local function Send(url: string, method: string, fields: { MultipartField })
	return net.request({
		url = url,
		method = method :: any,
		headers = {
			["Content-Type"] = `multipart/form-data; boundary={BOUNDARY}`,
			["x-api-key"] = API_KEY,
		},
		body = BuildMultipart(fields),
	})
end

-- Everything the universe already sells, by name. A thing made by hand in the Creator Hub has no
-- lock row, and without this Mint would make a second one beside it under the same name.
local function FetchExistingByName(kind: Kind): { [string]: number }
	local byName: { [string]: number } = {}
	local pageToken = ""

	repeat
		local response = net.request({
			url = kind.ListUrl(pageToken),
			method = "GET",
			headers = { ["x-api-key"] = API_KEY },
		})

		if not response.ok then
			if response.statusCode == 401 or response.statusCode == 403 then
				stdio.ewrite(
					`Error: this API key is not authorized for {kind.Plural} on universe {UNIVERSE_ID} ({response.statusCode}).\n`
						.. `  The key needs read and write for {kind.Plural}, scoped to THIS universe.\n`
				)
			else
				stdio.ewrite(`Error: could not list existing {kind.Plural} ({response.statusCode}): {response.body}\n`)
			end

			process.exit(1)
		end

		local data = serde.decode("json", response.body)

		for _, item in (data[kind.Collection] or {}) do
			local name: string = item.name or item.Name or ""
			local id: number? = nil

			for _, field in kind.IdFields do
				id = id or tonumber(item[field])
			end

			if name ~= "" and id then
				byName[name] = id
			end
		end

		pageToken = data.nextPageToken or data.pageToken or ""
	until pageToken == ""

	return byName
end

-- Roblox silently replaces a name it does not like, so what is live is checked against what was
-- sent. A moderated product still sells; it just sells under a name nobody chose.
local function WarnIfModerated(kind: Kind, entry: Entry, id: number)
	local response = net.request({
		url = kind.ReadUrl(id),
		method = "GET",
		headers = { ["x-api-key"] = API_KEY },
	})

	if not response.ok then
		return
	end

	local live = serde.decode("json", response.body)
	local liveName: string = live.name or live.Name or ""

	if liveName ~= "" and liveName:lower() ~= entry.name:lower() then
		stdio.ewrite(`  WARNING  {entry.id} may have been moderated by Roblox\n`)
		stdio.ewrite(`             sent "{entry.name}"\n`)
		stdio.ewrite(`             live "{liveName}"\n`)
	end
end

local function Create(kind: Kind, entry: Entry): number?
	local created = Send(kind.CreateUrl(), "POST", {
		{ name = "Name", value = entry.name },
		{ name = "Description", value = entry.description },
	})

	if not created.ok then
		stdio.ewrite(`  create failed {created.statusCode}: {created.body}\n`)
		return nil
	end

	local data = serde.decode("json", created.body)
	local id: number? = nil

	for _, field in kind.IdFields do
		id = id or tonumber(data[field])
	end

	if not id then
		stdio.ewrite(`  create returned no id: {created.body}\n`)
		return nil
	end

	-- Created off sale and priced afterwards, which is Roblox's own two-step: the POST takes a name
	-- and a description and nothing else.
	local pricing: { MultipartField } = {
		{ name = "price", value = tostring(entry.price) },
		{ name = "isForSale", value = "true" },
	}
	if entry.managed_pricing ~= nil then
		table.insert(pricing, { name = "isManagedPricingEnabled", value = tostring(entry.managed_pricing) })
	end
	local priced = Send(kind.ItemUrl(id), "PATCH", pricing)

	if not priced.ok then
		stdio.ewrite(`  priced failed {priced.statusCode}: {priced.body}\n`)
		return nil
	end

	return id
end

local IMAGE_TYPES: { [string]: string } = {
	png = "image/png",
	jpg = "image/jpeg",
	jpeg = "image/jpeg",
	bmp = "image/bmp",
	tga = "image/tga",
}

local function HashIcon(path: string): string
	return serde.hash("sha256", fs.readFile(path))
end

local function IconField(path: string): MultipartField
	local filename = path:match("([^/\\]+)$") or path
	local extension = (filename:match("%.(%w+)$") or ""):lower()

	return {
		name = "imageFile",
		value = fs.readFile(path),
		filename = filename,
		contentType = IMAGE_TYPES[extension] or "application/octet-stream",
	}
end

local changed = false
local counts = { created = 0, adopted = 0, registered = 0, patched = 0, delisted = 0, planned = 0 }

local function ReadLive(kind: Kind, id: number): LockMeta?
	local response = net.request({
		url = kind.ReadUrl(id),
		method = "GET",
		headers = { ["x-api-key"] = API_KEY },
	})
	if not response.ok then
		return nil
	end

	local live = serde.decode("json", response.body)
	local priceInformation = live.priceInformation or live.PriceInformation or {}
	local managed = live.isManagedPricingEnabled
	if managed == nil then
		managed = live.IsManagedPricingEnabled
	end
	return {
		managed_pricing = managed == true,
		name = live.name or live.Name,
		description = live.description or live.Description,
		price = tonumber(
			priceInformation.defaultPriceInRobux or live.price or live.Price or live.priceInRobux or live.PriceInRobux
		),
	}
end

local function Mint(kind: Kind, entries: { Entry })
	local existingByName: { [string]: number } = {}

	if not DRY_RUN then
		print(`Reading the {kind.Plural} this universe already has...`)
		existingByName = FetchExistingByName(kind)
	end

	local lockIds = ids[kind.Section]
	local lockMetas = metas[kind.Section]

	for _, entry in entries do
		local known = lockIds[entry.id]

		if known and entry.roblox_id and entry.roblox_id ~= known then
			stdio.ewrite(
				`Error: {entry.id} is locked to {kind.Noun} {known}, but its roblox_id says {entry.roblox_id}.\n`
					.. `  Remove roblox_id, or fix the lock by hand if the lock is the one that is wrong.\n`
			)
			process.exit(1)
		end

		if known then
			if FORCE and not DRY_RUN then
				WarnIfModerated(kind, entry, known)
			end
			continue
		end

		local manual = entry.roblox_id

		if manual then
			local live: LockMeta? = {}
			if DRY_RUN then
				print(`  WOULD REGISTER  {kind.Noun} {entry.id} -> {manual} (roblox_id in the manifest)`)
				counts.planned += 1
			else
				live = ReadLive(kind, manual)
				if not live then
					stdio.ewrite(
						`Error: {entry.id} names roblox_id {manual}, which is not a {kind.Noun} in universe {UNIVERSE_ID}.\n`
					)
					process.exit(1)
				end
				print(`  register {entry.id} -> {manual} (roblox_id in the manifest)`)
				counts.registered += 1
				changed = true
			end
			lockIds[entry.id] = manual
			lockMetas[entry.id] = live or {}
			continue
		end

		local existing = existingByName[entry.name]

		if existing then
			print(`  adopt   {entry.id} -> {existing} (already on Roblox under that name)`)
			lockIds[entry.id] = existing
			lockMetas[entry.id] = lockMetas[entry.id] or { name = entry.name }
			counts.adopted += 1
			changed = true
			continue
		end

		if DRY_RUN then
			print(`  WOULD MINT  {kind.Noun} {entry.id}  "{entry.name}"  {entry.price} R$`)
			counts.planned += 1
			continue
		end

		print(`  minting {entry.id} ...`)

		local id = Create(kind, entry)
		if not id then
			stdio.ewrite(`Error: could not mint {entry.id}. Stopping so the lock stays true.\n`)
			process.exit(1)
		end

		lockIds[entry.id] = id
		lockMetas[entry.id] = {
			name = entry.name,
			description = entry.description,
			price = entry.price,
			managed_pricing = entry.managed_pricing,
		}
		counts.created += 1
		changed = true

		print(`  minted  {entry.id} -> {id}`)
		WarnIfModerated(kind, entry, id)
	end
end

-- Everything the manifest says that the last run did not. Only fields that actually differ are
-- sent, so a run with nothing to say is a run that makes no requests.
local function Patch(kind: Kind, entries: { Entry })
	local lockIds = ids[kind.Section]
	local lockMetas = metas[kind.Section]

	for _, entry in entries do
		local id = lockIds[entry.id]
		if not id then
			continue
		end

		local meta = if FORCE then {} :: LockMeta else (lockMetas[entry.id] or {})
		local fields: { MultipartField } = {}

		if meta.name ~= entry.name then
			table.insert(fields, { name = "Name", value = entry.name })
		end

		if meta.description ~= entry.description then
			table.insert(fields, { name = "Description", value = entry.description })
		end

		if meta.price ~= entry.price then
			table.insert(fields, { name = "price", value = tostring(entry.price) })
		end

		if entry.managed_pricing ~= nil and meta.managed_pricing ~= entry.managed_pricing then
			table.insert(fields, { name = "isManagedPricingEnabled", value = tostring(entry.managed_pricing) })
		end

		local iconHash = if entry.icon then HashIcon(entry.icon) else nil

		if iconHash and meta.icon ~= iconHash then
			table.insert(fields, IconField(entry.icon :: string))
		end

		if #fields == 0 then
			continue
		end

		if DRY_RUN then
			local names = {}
			for _, field in fields do
				table.insert(names, field.name:lower())
			end

			print(`  WOULD PATCH {kind.Noun} {entry.id}: {table.concat(names, ", ")}`)
			counts.planned += 1
			continue
		end

		local response = Send(kind.ItemUrl(id), "PATCH", fields)

		if not response.ok then
			stdio.ewrite(`  patch failed for {entry.id}: {response.statusCode} {response.body}\n`)
			continue
		end

		lockMetas[entry.id] = lockMetas[entry.id] or {}

		for _, field in fields do
			if field.name == "Name" then
				lockMetas[entry.id].name = entry.name
				print(`  name    {entry.id} -> "{entry.name}"`)
				WarnIfModerated(kind, entry, id)
			elseif field.name == "Description" then
				lockMetas[entry.id].description = entry.description
				print(`  words   {entry.id}`)
			elseif field.name == "price" then
				lockMetas[entry.id].price = entry.price
				print(`  price   {entry.id} -> {entry.price} R$`)
			elseif field.name == "isManagedPricingEnabled" then
				lockMetas[entry.id].managed_pricing = entry.managed_pricing
				print(`  managed {entry.id} -> managed pricing {if entry.managed_pricing then "on" else "off"}`)
			elseif field.name == "imageFile" then
				lockMetas[entry.id].icon = iconHash
				print(`  icon    {entry.id} <- {entry.icon}`)
			end
		end

		counts.patched += 1
		changed = true
	end
end

-- Taken off sale rather than deleted, because Roblox offers no deletion. A thing dropped from the
-- manifest and not listed here stays on the shelf forever with nothing left to answer its receipt.
local function Delist(kind: Kind, graveyard: { number })
	for _, id in graveyard do
		if DRY_RUN then
			print(`  WOULD DELIST {kind.Noun} {id}`)
			counts.planned += 1
			continue
		end

		local response = Send(kind.ItemUrl(id), "PATCH", { { name = "isForSale", value = "false" } })

		if response.ok then
			print(`  delist  {id}`)
			counts.delisted += 1
		else
			stdio.ewrite(`  delist failed for {id}: {response.statusCode}\n`)
		end
	end
end

print(`Mint: {#products} products, {#passes} passes, universe {UNIVERSE_ID}`)

if DRY_RUN then
	print("Dry run. Roblox is not contacted and nothing is written.")
	print("Anything already in the lock is treated as already minted.")
end

Mint(KINDS.products, products)
Mint(KINDS.passes, passes)

-- Resolved after both have been minted, because a pass's gift twin is a product and may have been
-- created in the same run.
for _, pass in passes do
	local giftId = pass.gift_product_id
	if not giftId then
		continue
	end

	local resolved = ids.products[giftId]

	if not resolved then
		if not DRY_RUN then
			stdio.ewrite(`  WARNING  {pass.id} names gift product '{giftId}', which has no id yet\n`)
		end
		continue
	end

	local meta = metas.passes[pass.id]

	if meta and meta.gift_product_id ~= resolved then
		meta.gift_product_id = resolved
		changed = true
	end
end

Patch(KINDS.products, products)
Patch(KINDS.passes, passes)

Delist(KINDS.products, config.graveyard.product_ids)
Delist(KINDS.passes, config.graveyard.pass_ids)

local function BuildLock(): string
	local lines = {
		"# mint.lock.toml",
		"#",
		"# Written by scripts/mint.luau. Never hand-edited.",
		"#",
		"# What Roblox called each thing in the manifests, and what Mint last told it. An entry here",
		"# means the thing exists; deleting one does not delete anything on Roblox, it only makes the",
		"# next run mint a second copy.",
		"",
		`universe_id = {UNIVERSE_ID}`,
		"",
	}

	local function Section(kind: Kind, entries: { Entry })
		for _, entry in entries do
			local id = ids[kind.Section][entry.id]
			if not id then
				continue
			end

			local meta = metas[kind.Section][entry.id] or {}

			table.insert(lines, `[{kind.Section}.{entry.id}]`)
			table.insert(lines, `{kind.LockField} = {id}`)

			if meta.name then
				table.insert(lines, `name = "{meta.name}"`)
			end

			if meta.description then
				table.insert(lines, `description = "{meta.description}"`)
			end

			if meta.price then
				table.insert(lines, `price = {meta.price}`)
			end

			if meta.icon then
				table.insert(lines, `icon = "{meta.icon}"`)
			end

			if meta.gift_product_id then
				table.insert(lines, `gift_product_id = {meta.gift_product_id}`)
			end

			if meta.managed_pricing ~= nil then
				table.insert(lines, `managed_pricing = {meta.managed_pricing}`)
			end

			table.insert(lines, "")
		end
	end

	Section(KINDS.products, products)
	Section(KINDS.passes, passes)

	return table.concat(lines, "\n")
end

local function BuildModule(): string
	local lines = {
		"--[=[",
		"\tWritten by Mint. Do not edit: run `lune run scripts/mint` instead.",
		"",
		"\tEvery Roblox id the game sells under, by the name the manifests give it. An id missing from",
		"\there is a thing that has not been minted yet, which reads as nil and is treated everywhere as",
		"\tunpurchasable, so a half-minted store sells what it has and offers nothing it does not.",
		"]=]",
		"",
		"--/ SERVICES \\--",
		"",
		"--/ CONFIG \\--",
		"",
		"--/ CONTAINERS \\--",
		"",
		"--/ MODULES \\--",
		"",
		"--/ TYPES \\--",
		"",
		"--/ CONSTANTS \\--",
		"",
		"--/ VARIABLES \\--",
		"local Minted = {",
		"\tProducts = {} :: { [string]: number },",
		"\tPasses = {} :: { [string]: number },",
		"\tGiftProducts = {} :: { [string]: number },",
		"}",
		"",
	}

	local function Assign(field: string, section: string, entries: { Entry })
		local wrote = false

		for _, entry in entries do
			local id = ids[section][entry.id]
			if id then
				table.insert(lines, `Minted.{field}.{entry.id} = {id}`)
				wrote = true
			end
		end

		if wrote then
			table.insert(lines, "")
		end
	end

	Assign("Products", "products", products)
	Assign("Passes", "passes", passes)

	local wroteGifts = false
	for _, pass in passes do
		local meta = metas.passes[pass.id]
		if meta and meta.gift_product_id then
			table.insert(lines, `Minted.GiftProducts.{pass.id} = {meta.gift_product_id}`)
			wroteGifts = true
		end
	end

	if wroteGifts then
		table.insert(lines, "")
	end

	table.insert(lines, "--/ FUNCTIONS \\--")
	table.insert(lines, "")
	table.insert(lines, "--/ RUNTIME \\--")
	table.insert(lines, "return Minted")
	table.insert(lines, "")

	return table.concat(lines, "\n")
end

if DRY_RUN then
	print("")
	print(`Dry run: {counts.planned} thing(s) would change. Nothing was written.`)
	print("Run without --dry-run to mint for real. It cannot be undone.")
	process.exit(0)
end

if changed then
	fs.writeFile(LOCK_PATH, BuildLock())
	print(`Wrote {LOCK_PATH}`)
end

-- Always, even when nothing changed: the generated module is how the game reads the lock, and a
-- lock edited or restored behind Mint's back should not survive the next run.
fs.writeFile(OUTPUT_PATH, BuildModule())
print(`Wrote {OUTPUT_PATH}`)

print("")
print(
	`Minted {counts.created}, adopted {counts.adopted}, registered {counts.registered}, patched {counts.patched}, delisted {counts.delisted}.`
)
