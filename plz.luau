--[=[
	## plz

	my super-focused ui library, plz.
]=]
local plz = {}

const RunService = game:GetService("RunService")
const STEP_SIGNAL = RunService:IsServer() and RunService.Heartbeat or RunService.RenderStepped

-- plz.changed keys: "changed:Text" <-> "Text". ':' can't appear in a property name
local changed_keys: { [string]: string } = {}
local changed_properties: { [string]: string } = {}

local latest_allocation = 0

type Allocation<T = any> = { read _T: T }
type Unpack<T> = index<T, "_T">

type EventKey<T...> = { _is_event_key: true, _listener: (T...) -> () }

-- a prefab, and the values its clones start with, learnt as properties are first written
type Template = { instance: Instance, defaults: { [string]: any } }

-- one signal of a slot's instance, connected for as long as the slot's drawn with a listener on it
type Listening = {
	connection: RBXScriptConnection,
	-- this frame's listener, and which frame that is
	callback: (...any) -> (),
	frame: number,
}

-- a slot's children made from one allocation, in the order they're queued
type Group = { slots: { Slot }, count: number, frame: number }

--[[
	An instance, and the place in the tree it's kept for: the nth node of its
	allocation under its parent. Nodes find the same slot every frame however
	many others come and go elsewhere.
]]
type Slot = {
	instance: Instance & {},
	template: Template,
	parent: Slot?, -- nil for the pen's root
	groups: { [any]: Group },
	-- what's written to the instance; a node reference as the instance it was
	last: { [string]: any },
	size: number, -- how many keys last has
	frame: number, -- when it was last drawn
	listening: { [string]: Listening }?,
	-- last value plz wrote or reported, for properties with plz.changed listeners
	known: { [string]: any }?,
}

export type Pen = {
	render: (self: Pen) -> number,
	destroy: (self: Pen) -> (),
	pending: (self: Pen) -> boolean,
	node: <T>(self: Pen, allocation: Allocation<T>) -> Node<T>,
	instance: <T>(self: Pen, node: { read _allocation: Allocation<T> }) -> T,
}

export type Node<T=Instance, A...=...unknown> = T & {
	read _allocation: Allocation<T>,
} & {
	[EventKey<A...>]: (A...) -> ()
}

export type PenCtx = {
	root: Slot,
	frame: number,
	queue: { Node },
	queued: { [Node]: true },
	-- the slots found so far for this frame's nodes, and for how many of the queue
	slots: { [Node]: Slot },
	resolved: number,
	-- the slots drawn as of the last frame
	live: { Slot },
	-- signals that fired since the last render, oldest first
	fired: { { listening: Listening, arguments: { [number]: any, n: number } } },
	free_elements: { Node },
}

local templates: { [any]: Template } = {}

local pen = {}
pen.__index = pen

-- stands for nil in a template's defaults
local NULL = newproxy(true)
getmetatable(NULL).__tostring = function()
	return "NULL"
end

local function new_slot(allocation: Allocation<any>, parent: Slot): Slot
	local template = templates[allocation]

	return {
		instance = Instance.fromExisting(template.instance) :: any,
		template = template,
		parent = parent,
		groups = {},
		last = {},
		size = 0,
		frame = 0,
		listening = nil,
		known = nil,
	}
end

local function new_root(): Slot
	return { groups = {} } :: any
end

-- finds the slots of the queue's nodes, in order, as far as `node`
local function resolve(ctx: PenCtx, node: Node): Slot
	local slots, queue, frame = ctx.slots, ctx.queue, ctx.frame

	local function place(element: Node): Slot
		local parent_node = (element :: any).Parent
		local parent = ctx.root

		if type(parent_node) == "table" and ctx.queued[parent_node] then
			parent = slots[parent_node]

			if not parent then
				-- its parent was queued after it, or it's its own ancestor, which Roblox will complain about
				slots[element] = ctx.root
				parent = place(parent_node)
				slots[element] = nil :: any
			end
		end

		local allocation = element._allocation
		local group = parent.groups[allocation]

		if not group then
			group = { slots = {}, count = 0, frame = frame }
			parent.groups[allocation] = group
		elseif group.frame ~= frame then
			group.frame = frame
			group.count = 0
		end

		local count = group.count + 1
		group.count = count
		local slot = group.slots[count]

		if not slot then
			slot = new_slot(allocation, parent)
			group.slots[count] = slot
		end

		slots[element] = slot
		return slot
	end

	while not slots[node] do
		ctx.resolved += 1
		local element = queue[ctx.resolved]

		if not slots[element] then
			place(element)
		end
	end

	return slots[node]
end

function pen.node<T>(ctx: PenCtx, allocation: Allocation<T>, hook): Node<T>
	local element = table.remove(ctx.free_elements) or {} :: Node<T>
	element._allocation = allocation
	table.insert(ctx.queue, element)
	ctx.queued[element] = true
	return element
end

--[=[
	Returns the instance a node renders to this frame, as of the last render.
	Use it to read properties or call methods. Avoid writing properties plz
	doesn't manage, since the instance is reused by other nodes later. Set the
	node's Parent first: that's part of what picks its instance.
]=]
function pen.instance<T>(ctx: PenCtx, node: Node<T>): T
	assert(ctx.queued[node], "node isn't queued in this pen this frame")
	return resolve(ctx, node).instance :: any
end

--[=[
	Whether anything a node listened for has happened since the last render,
	which delivers it. A UI that's otherwise unchanged can go undrawn till then.
]=]
function pen.pending(ctx: PenCtx): boolean
	return #ctx.fired > 0
end

local function listen(ctx: PenCtx, slot: Slot, event: string, callback: (...any) -> ())
	local all = slot.listening

	if not all then
		all = {}
		slot.listening = all
	end

	local listening = (all :: { [string]: Listening })[event]

	if listening then
		listening.callback = callback
		listening.frame = ctx.frame
		return
	end

	local instance = slot.instance :: any
	local fired = ctx.fired
	local property = changed_properties[event]
	listening = { callback = callback, frame = ctx.frame } :: any

	if property then
		-- throws for a bad property name before anything is recorded
		local signal = instance:GetPropertyChangedSignal(property)
		local known = slot.known or {}
		slot.known = known
		known[property] = instance[property]

		listening.connection = signal:Connect(function()
			local value = instance[property]

			-- plz's own writes echoing back, or a value already reported
			if value == known[property] then
				return
			end

			known[property] = value
			table.insert(fired, { listening = listening, arguments = table.pack(value) })
		end)
	else
		local signal = instance[event]
		assert(typeof(signal) == "RBXScriptSignal")

		listening.connection = signal:Connect(function(...)
			table.insert(fired, { listening = listening, arguments = table.pack(...) })
		end)
	end

	-- recorded last, so a bad event name throws again next frame instead of going quiet
	(all :: { [string]: Listening })[event] = listening
end

local function unlisten(slot: Slot)
	for _, listening in slot.listening :: { [string]: Listening } do
		listening.connection:Disconnect()
	end

	slot.listening = nil
	slot.known = nil
end

-- delivers what fired to this frame's listeners, in the order it happened
local function flush(ctx: PenCtx, frame: number, complete: boolean)
	local fired = ctx.fired

	if #fired == 0 then
		return
	end

	local delivering = table.clone(fired)
	table.clear(fired)

	if not complete then
		-- the frame failed before reaching these; keep them for the next one
		for _, event in delivering do
			if event.listening.frame ~= frame then
				table.insert(fired, event)
			end
		end
	end

	for _, event in delivering do
		if event.listening.frame == frame then
			event.listening.callback(table.unpack(event.arguments, 1, event.arguments.n))
		end
	end
end

-- puts a property back to the prefab's
local function restore(slot: Slot, key: string)
	local value = slot.template.defaults[key]

	if value == NULL then
		value = nil
	end

	if slot.known then
		slot.known[key] = value
	end

	(slot.instance :: any)[key] = value
	slot.last[key] = nil
	slot.size -= 1
end

--[[
	Takes a slot that isn't drawn out of the tree. The rest of what's written
	to it stays, for it to come back cheaply; with no parent to lose, it's all
	put back instead.
]]
local function detach(slot: Slot)
	if slot.last.Parent ~= nil and slot.template.defaults.Parent == NULL then
		restore(slot, "Parent")
		return
	end

	for key in slot.last do
		restore(slot, key)
	end
end

local function apply(ctx: PenCtx): number
	local updates = 0
	local frame = ctx.frame
	local slots = ctx.slots
	local queued = ctx.queued
	local live = ctx.live

	for _, element in ctx.queue do
		if not slots[element] then
			resolve(ctx, element)
		end
	end

	local drawn = table.create(#ctx.queue)
	local returning: { Slot } = {}

	for index, element in ctx.queue do
		local slot = slots[element]
		local instance = slot.instance :: any
		local last = slot.last
		local defaults = slot.template.defaults
		-- only set for slots with plz.changed listeners
		local known = slot.known
		local listens = false
		local properties = 0

		if slot.frame ~= frame - 1 then
			table.insert(returning, slot)
			-- tracked before writing, so a write that throws can't leave it behind undrawn
			table.insert(live, slot)
		end

		slot.frame = frame
		drawn[index] = slot

		for key, value in element :: Node<any> do
			if key == "_allocation" then
				continue
			end

			local written = last[key]

			if value == written then
				-- save the roblox api c boundary trip
				properties += 1
				continue
			end

			local kind = type(value)

			if kind == "function" then
				listen(ctx, slot, key, value)
				known = slot.known
				listens = true
				continue
			elseif kind == "table" then
				-- this means that all tables are treated as references.
				-- that's OK, because the user should never be adding a table to
				-- a node otherwise
				assert(queued[value], "a node was given a table that isn't one of this frame's nodes")
				value = slots[value].instance

				if value == written then
					properties += 1
					continue
				end
			end

			if defaults[key] == nil then
				local default = instance[key]
				defaults[key] = if default == nil then NULL else default
				--print(`learnt a new default for {key}`, defaults[key])
			end

			if known then
				known[key] = value
			end

			instance[key] = value

			if written == nil then
				slot.size += 1
			end

			last[key] = value
			properties += 1
			updates += 1
		end

		if slot.size > properties then
			for key in last do
				if (element :: Node<unknown> & {})[key] == nil then
					restore(slot, key)
				end
			end
		end

		if slot.listening and not listens then
			unlisten(slot)
		end
	end

	-- what isn't drawn any more: only the topmost of it comes out of the tree
	for _, slot in if #live > #drawn then live else {} do
		if slot.frame == frame then
			continue
		end

		if slot.listening then
			unlisten(slot)
		end

		local parent = slot.parent :: Slot

		if parent == ctx.root or parent.frame == frame then
			detach(slot)
		end
	end

	-- a slot that's back may still hold children that aren't
	for _, slot in returning do
		for _, group in slot.groups do
			for index = (if group.frame == frame then group.count else 0) + 1, #group.slots do
				local child = group.slots[index]

				if child.last.Parent ~= nil then
					detach(child)
				end
			end
		end
	end

	ctx.live = drawn
	return updates
end

function pen.render(ctx: PenCtx)
	local ok, updates = xpcall(apply, debug.traceback, ctx)

	-- recycle the frame even if a write threw, otherwise its nodes stay queued
	-- and every later frame repeats the failing write
	for _, element in ctx.queue do
		table.clear(element)
		table.insert(ctx.free_elements, element)
	end

	table.clear(ctx.queue)
	table.clear(ctx.queued)
	table.clear(ctx.slots)
	ctx.resolved = 0

	local frame = ctx.frame
	ctx.frame += 1
	local delivered, message = xpcall(flush, debug.traceback, ctx, frame, ok)

	if not ok then
		error(updates, 0)
	elseif not delivered then
		error(message, 0)
	end

	return updates
end

local function destroy_slots(slot: Slot)
	for _, group in slot.groups do
		for _, child in group.slots do
			if child.listening then
				unlisten(child)
			end

			destroy_slots(child)
			child.instance:Destroy()
		end
	end
end

--[=[
	Destroys the pen's instances and disconnects its events. Drawing with the pen
	afterwards starts from scratch.
]=]
function pen.destroy(ctx: PenCtx)
	destroy_slots(ctx.root)
	ctx.root = new_root()
	ctx.live = {}
	table.clear(ctx.slots)
	table.clear(ctx.fired)
	ctx.resolved = 0
end

function plz.pen()
	local ctx: PenCtx = {
		root = new_root(),
		frame = 1,
		queue = {},
		queued = {},
		slots = {},
		resolved = 0,
		live = {},
		fired = {},
		free_elements = {},
	}

	return setmetatable(ctx, pen) :: Pen
end

--[=[
	Lets nodes be made from the provided Instance.
]=]
function plz.allocate<T>(instance: T & Instance)
	latest_allocation += 1
	local allocation = (latest_allocation :: any) :: Allocation<T>
	templates[allocation] = { instance = instance, defaults = {} }
	return allocation
end

function plz.event<T...>(node: Node, key: RBXScriptSignal<T...>, fn: (T...) -> ())
	local s = if typeof(key) == "string" then key else tostring(key):sub(8)
	node[s] = fn
end

--[=[
	Listens for changes to a property of the node's instance made by anything
	other than plz: typing into a TextBox, scrolling, layout changing
	AbsoluteSize. Changes are buffered like events and delivered during the next
	render, one call per new value.
]=]
function plz.changed(node: Node, property: string, fn: (value: any) -> ())
	local key = changed_keys[property]

	if not key then
		key = `changed:{property}`
		changed_keys[property] = key
		changed_properties[key] = property
	end

	node[key] = fn
end

function plz.loop(pen: Pen, renderer: (delta_time: number, updates: number) -> (), loop)
	local last_updates = 0

	local connection = STEP_SIGNAL:Connect(function(delta_time)
		renderer(delta_time, last_updates)
		last_updates = pen:render()
	end)
	
	return function()
		connection:Disconnect()
	end
end

return plz
