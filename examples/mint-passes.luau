--[[
	The game passes, and what each one costs.

	`id` is the stable key, as in mint-products.luau. Changing one mints a second pass and leaves
	everybody who bought the first holding something nothing reads.

	`gift_product_id` optionally names the product somebody buys to give this pass away. It is a
	product `id` from mint-products.luau rather than a Roblox number; Mint resolves it after both
	files are minted.
]]

return {
	{
		id = "VIP",
		name = "VIP",
		description = "A VIP tag in chat and double daily rewards.",
		price = 299,
		gift_product_id = "GIFT_VIP",
	},
}
