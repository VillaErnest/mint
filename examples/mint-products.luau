--[[
	The developer products the game sells, and what each one costs.

	`id` is the stable key: the game looks the Roblox id up by it, and mint.lock.toml is keyed by
	it, so changing one is not a rename. It mints a second product and orphans the first.

	`name`, `description` and `price` are what Roblox is told. Editing them here and running Mint
	again patches the live product. `icon` is optional: a path to an image file, uploaded when it
	changes.
]]

return {
	{
		id = "COINS_SMALL",
		name = "Pouch of Coins",
		description = "Adds 1,000 coins to your balance.",
		price = 49,
	},

	{
		id = "COINS_LARGE",
		name = "Chest of Coins",
		description = "Adds 12,000 coins to your balance.",
		price = 399,
		icon = "assets/Images/Store/CoinChest.png",
	},

	{
		id = "GIFT_VIP",
		name = "Gift VIP",
		description = "Gives the VIP pass to another player.",
		price = 299,
	},
}
