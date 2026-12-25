--!strict
--!optimize 2
--[[
	The messages between services and controllers. A signal or a method is known by the names of its service and its own.
	On the wire (VoidSentry.Wire) a number stands for both names, which each side works out by itself.

	A request to the server stays open until its answer is there. If none comes within RequestTimeout seconds its promise is
	rejected, and an answer that comes later is ignored. Whatever happens to one request, the others go on.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

export type PlayerName = string
export type Target = Player | PlayerName | { Player | PlayerName } | "All" | { Except: Player | PlayerName } | nil
export type NetName = string
export type EventName = string

export type Connection = {
	Disconnect: (self: Connection) -> (),
}

type PromiseLike = {
	andThen: (self: PromiseLike, onResolve: ((...any) -> ...any)?, onReject: ((...any) -> ...any)?) -> PromiseLike,
	catch: (self: PromiseLike, onReject: (...any) -> ...any) -> PromiseLike,
	await: (self: PromiseLike) -> (boolean, ...any),
}

type Executor = (resolve: (...any) -> (), reject: (...any) -> (), onCancel: (() -> ()) -> boolean) -> ()

type Call = { Resolve: (...any) -> (), Reject: (...any) -> (), Till: number, Name: string }

type Listener = (...any) -> ()

local Packages = script.Parent.Parent
local Promise = require(Packages:WaitForChild("Promise")) :: { new: (Executor) -> PromiseLike }
local VoidSentry = require(Packages:WaitForChild("VoidSentry")) :: any

local serialize = VoidSentry.Dynamic.serialize :: (level: number?, offset: number?, ...any) -> buffer
local deserialize =
	VoidSentry.Dynamic.deserialize :: (level: number?, cursor: number?, b: buffer, finish: number?) -> ...any

local WIRE = "Struktura"
local FIRE, REQUEST, ANSWER, FAILED = 1, 2, 3, 4 -- kinds of messages
local IDS = 65536 -- requests of one player that can be open at once
local ID = 2 -- bytes of a request before its arguments: which one it is

local isServer = RunService:IsServer()

local Net = {}

-- Seconds until a request without an answer is given up. math.huge is never.
Net.RequestTimeout = 60

local numbers: { [NetName]: { [EventName]: number } } = {}
local names: { [number]: string } = {}

local listeners: { [number]: { Listener } } = {} -- a list is never changed, only replaced
local handlers: { [number]: (Player, ...any) -> ...any } = {}

local calls: { [number]: Call } = {}
local lastId = -1
local watching = false

local ready = not isServer
local held: { () -> () } = {} -- requests for something that is not there yet, until the services are

-- The number of a name: FNV-1a of both. Two names with the same number are found when the second one is first used.
local function numberOf(netName: NetName, eventName: EventName): number
	local byNet = numbers[netName]
	if not byNet then
		byNet = {}
		numbers[netName] = byNet
	end
	local known = byNet[eventName]
	if known then
		return known
	end
	local full = `{netName}.{eventName}`
	local hash = 2166136261
	for i = 1, #full do
		hash = bit32.bxor(hash, string.byte(full, i))
		hash = (bit32.lshift(hash, 24) + hash * 403) % 4294967296
	end
	if names[hash] then
		error(`[Struktura.Net] {full} and {names[hash]} cannot be told apart. Please rename one of them.`)
	end
	names[hash], byNet[eventName] = full, hash
	return hash
end

local function dispatch(number: number, ...)
	local list = listeners[number]
	if not list then
		return
	end
	-- this is already a thread of its own, so the last one needs no other
	local count = #list
	for i = 1, count - 1 do
		task.spawn(list[i], ...)
	end
	list[count](...)
end

local wire: any

local function answer(player: Player, number: number, id: number, content: buffer, from: number, to: number)
	local handler = handlers[number]
	if not handler then
		if ready then
			wire.Send(player, ANSWER, id)
		else
			table.insert(held, function()
				answer(player, number, id, content, from, to)
			end)
		end
		return
	end
	local result = table.pack(pcall(function()
		return handler(player, deserialize(nil, from, content, to))
	end))
	if not result[1] then
		warn(`[Struktura.Net] Handler error for {names[number]}: {tostring(result[2])}`)
		wire.Send(player, ANSWER, id)
		return
	end
	local ok, packed = pcall(serialize, nil, nil, table.unpack(result, 2, result.n))
	if ok then
		wire.Send(player, ANSWER, id, packed)
	else
		warn(`[Struktura.Net] The answer of {names[number]} cannot be sent: {packed}`)
		wire.Send(player, FAILED, id)
	end
end

local function settle(id: number, kind: number, content: buffer, from: number, to: number)
	local call = calls[id]
	if not call then
		return -- given up
	end
	calls[id] = nil
	if kind == FAILED then
		call.Reject(`[Struktura.Net] The server could not send the answer of {call.Name}`)
		return
	end
	local result = table.pack(pcall(deserialize, nil, from, content, to))
	if result[1] then
		call.Resolve(table.unpack(result, 2, result.n))
	else
		call.Reject(result[2])
	end
end

local function receive(player: Player?, kind: number, number: number, content: buffer, from: number, to: number)
	if isServer then
		if kind == FIRE then
			if listeners[number] then
				dispatch(number, player, deserialize(nil, from, content, to))
			end
		elseif kind == REQUEST and to - from >= ID then
			answer(player :: Player, number, buffer.readu16(content, from), content, from + ID, to)
		end
	elseif kind == FIRE then
		if listeners[number] then
			dispatch(number, deserialize(nil, from, content, to))
		end
	elseif kind == ANSWER or kind == FAILED then
		settle(number, kind, content, from, to)
	end
end

wire = VoidSentry.Wire(WIRE, receive)

-- Gives up the requests that have waited too long, for as long as there are any.
local function watch()
	if watching then
		return
	end
	watching = true
	while next(calls) do
		task.wait(1)
		local now = os.clock()
		local late = {}
		for id, call in calls do
			if now >= call.Till then
				table.insert(late, id)
			end
		end
		for _, id in late do
			local call = calls[id]
			if call then
				calls[id] = nil
				task.spawn(call.Reject, `[Struktura.Net] No answer to {call.Name}`)
			end
		end
	end
	watching = false
end

local function playerOf(who: any): Player?
	if typeof(who) == "Instance" then
		return who :: Player
	end
	local found = Players:FindFirstChild(who)
	return if found and found:IsA("Player") then found else nil
end

local function sendTo(send: any, target: Target, number: number, ...)
	if target == nil or target == "All" then
		local content = serialize(nil, nil, ...)
		for _, player in Players:GetPlayers() do
			send(player, FIRE, number, content)
		end
	elseif type(target) ~= "table" then
		if typeof(target) ~= "Instance" and type(target) ~= "string" then
			error("[Struktura.Net] Invalid target")
		end
		local player = playerOf(target)
		if player then
			send(player, FIRE, number, serialize(nil, nil, ...))
		end
	elseif (target :: any).Except ~= nil then
		local except = playerOf((target :: any).Except)
		if except then
			local content = serialize(nil, nil, ...)
			for _, player in Players:GetPlayers() do
				if player ~= except then
					send(player, FIRE, number, content)
				end
			end
		end
	else
		local content: buffer?
		for _, who in target :: { any } do
			local player = playerOf(who)
			if player then
				content = content or serialize(nil, nil, ...)
				send(player, FIRE, number, content)
			end
		end
	end
end

-- Calls back with what is sent under these names. On the server the player who sent it comes first.
function Net:On(netName: NetName, eventName: EventName, callback: Listener): Connection
	local number = numberOf(netName, eventName)
	local list = table.clone(listeners[number] or {})
	table.insert(list, callback)
	listeners[number] = list

	local conn: Connection = {} :: any
	local connected = true

	function conn:Disconnect()
		if not connected then
			return
		end
		connected = false
		local rest = table.clone(listeners[number])
		table.remove(rest, table.find(rest, callback))
		listeners[number] = if #rest > 0 then rest else nil :: any
	end

	return conn
end

-- Sends something one way: from the server to the target, or from a player's game to the server (the target is ignored).
function Net:Fire(target: Target, netName: NetName, eventName: EventName, ...)
	local number = numberOf(netName, eventName)
	if isServer then
		sendTo(wire.Send, target, number, ...)
	else
		wire.Send(nil, FIRE, number, serialize(nil, nil, ...))
	end
end

-- The same, but quick: it may get lost or arrive after something newer.
function Net:Hurry(target: Target, netName: NetName, eventName: EventName, ...)
	local number = numberOf(netName, eventName)
	if isServer then
		sendTo(wire.Hurry, target, number, ...)
	else
		wire.Hurry(nil, FIRE, number, serialize(nil, nil, ...))
	end
end

function Net:Handle(netName: NetName, eventName: EventName, handler: (Player, ...any) -> ...any)
	handlers[numberOf(netName, eventName)] = handler
end

function Net:Request(netName: NetName, eventName: EventName, ...): PromiseLike
	if isServer then
		error("[Struktura.Net] Request can only be called on the client")
	end

	local number = numberOf(netName, eventName)
	local content = serialize(nil, ID, ...)
	return Promise.new(function(resolve, reject, onCancel)
		local id = lastId
		repeat
			id = (id + 1) % IDS
		until not calls[id] or id == lastId
		if calls[id] then
			reject(`[Struktura.Net] {IDS} requests wait for an answer, {names[number]} was not sent`)
			return
		end
		lastId = id
		local call = {
			Resolve = resolve,
			Reject = reject,
			Till = os.clock() + Net.RequestTimeout,
			Name = names[number],
		}
		calls[id] = call
		onCancel(function()
			if calls[id] == call then
				calls[id] = nil
			end
		end)
		buffer.writeu16(content, 0, id)
		wire.Send(nil, REQUEST, number, content)
		task.spawn(watch)
	end)
end

function Net:_Start()
	wire.Open()
end

-- The services are there: whoever asked for one earlier gets their answer now.
function Net:_Ready()
	ready = true
	local list = held
	held = {}
	for _, call in list do
		task.spawn(call)
	end
end

return Net
