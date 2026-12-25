--!strict
--!optimize 2

--[=[
	@class Struktura
	Struktura is a lightweight **Services / Controllers** framework for Roblox, with a small networking surface.

	## How networking works (VoidSentry)
	- **VoidSentry.Dynamic** packs Lua values into a `buffer`.
	- **VoidSentry.Wire** sends all messages of a frame together.
	- Struktura builds a friendly API on top: services expose a `Client` surface (methods + signals), and controllers consume it.

	## Server: Services, client surface, and signals
	A **Service** is any module that does **not** set `Type = "Controller"`.

	If a service defines a `Client` table:
	- **Functions** inside `Client` become server RPC handlers callable from the client via [Struktura.GetService].
	- Fields set to [Struktura.CreateSignal] become signals that work both ways, see there.
	- Fields set to [Struktura.CreateUnreliableSignal] do too, for what may get lost.

	For an example of a Service, you can use this:

	```lua
	local Struktura = require(ReplicatedStorage.Packages.Struktura)

	local MyService = {
		Name = "MyService"
		Client = {
			DataChanged = Struktura.CreateSignal()
		}
	}

	function MyService.Client:GetData(player: Player...)
		local DataService = Struktura.GetService("DataService")
		return DataService:GetPlayerData(player)
	end

	return MyService
	```

	On the client, use [Struktura.GetService] to access these methods and signals.

	In this example, [MyService:GetData()] would be accessible on the client, as well as [MyService.DataChanged].

	## Client: Controllers
	A **Controller** is any module table with `Type = "Controller"`.

	Controllers usually:
	- call [Struktura.GetService] to talk to services
	- optionally call [Struktura.GetController] to talk to other controllers

	Example Controller:

	```lua
	local Struktura = require(ReplicatedStorage.Packages.Struktura)

	local DataController = {
		Name = "DataController",
		Type = "Controller",
	}

	function DataController:Init()
		self.MyService = Struktura.GetService("MyService")
	end

	function DataController:Start()
		self.MyService.DataChanged:Connect(function(...)
			print("DataChanged:", ...)
		end)

		self.MyService:GetData():andThen(function(data)
			print("GetData result:", data)
		end)
	end

	return DataController
	```

	## Boot
	1. Call [Struktura.Initialize] to load/register modules.
	2. Call [Struktura.Start] to run `Init`, surface service `Client` APIs, then run `Start`.
]=]

local RunService = game:GetService("RunService")
local Players = game:GetService("Players")

export type PlayerName = string
export type Target = Player | PlayerName | { Player | PlayerName } | "All" | { Except: Player | PlayerName } | nil

export type ClientMeta = {
	Signals: { string },
	Unreliable: { string },
	Methods: { string },
}

export type Connection = {
	Disconnect: (self: Connection) -> (),
}

export type ClientSignal<Args...> = {
	Connect: (self: ClientSignal<Args...>, callback: (Args...) -> ()) -> Connection,
	Fire: (self: ClientSignal<Args...>, ...any) -> (),
}

export type ServerSignal<Args...> = {
	Fire: (self: ServerSignal<Args...>, target: Target, Args...) -> (),
	FireAll: (self: ServerSignal<Args...>, Args...) -> (),
	FireList: (self: ServerSignal<Args...>, list: { Player | PlayerName }, Args...) -> (),
	FireExcept: (self: ServerSignal<Args...>, except: Player | PlayerName, Args...) -> (),
	Connect: (self: ServerSignal<Args...>, callback: (player: Player, ...any) -> ()) -> Connection,
}

export type Settings = {
	ServicePromises: boolean?,
	RequestTimeout: number?,
}

type PromiseLike = {
	andThen: (self: PromiseLike, onResolve: ((...any) -> ...any)?, onReject: ((...any) -> ...any)?) -> PromiseLike,
	catch: (self: PromiseLike, onReject: (...any) -> ...any) -> PromiseLike,
	await: (self: PromiseLike) -> (boolean, ...any),
}

type PromiseStatic = {
	new: (executor: (resolve: (...any) -> (), reject: (...any) -> ()) -> ()) -> PromiseLike,
	resolve: (...any) -> PromiseLike,
	reject: (...any) -> PromiseLike,
	try: (fn: (...any) -> ...any, ...any) -> PromiseLike,
	all: ({ PromiseLike }) -> PromiseLike,
}

type LemonSignalLike = {
	Connect: (self: LemonSignalLike, callback: (...any) -> ()) -> Connection,
	Fire: (self: LemonSignalLike, ...any) -> (),
}

type LemonSignalStatic = {
	new: () -> LemonSignalLike,
}

type TroveLike = {
	Add: (self: TroveLike, item: any) -> any,
	Connect: (self: TroveLike, signal: RBXScriptSignal, callback: (...any) -> ()) -> RBXScriptConnection,
	Destroy: (self: TroveLike) -> (),
}

type TroveStatic = {
	new: () -> TroveLike,
}

type EventSignal = {
	Connect: (self: EventSignal, callback: (...any) -> ()) -> Connection,
}

type FrameworkModule = {
	Name: string?,
	Type: string?,
	Init: ((self: any) -> any)?,
	Start: ((self: any) -> any)?,
	[string]: any,
}

local Packages = script.Parent :: Folder
local Promise = require(Packages:WaitForChild("Promise")) :: PromiseStatic
local LemonSignal = require(Packages:WaitForChild("LemonSignal")) :: LemonSignalStatic
local Trove = require(Packages:WaitForChild("Trove")) :: TroveStatic
local Net = require(script:WaitForChild("Net"))

local Struktura = {}

--[=[
	@prop Net any
	@within Struktura
	Low-level networking implementation.

	Most projects should not interact with this directly. Prefer:
	- [Struktura.GetService] (client) / [Struktura.GetService] (server)
	- service `Client` methods
	- service `Client` signals created via [Struktura.CreateSignal]
]=]
Struktura.Net = Net

local isServer = RunService:IsServer()
local isStudio = RunService:IsStudio()

local cleaner = Trove.new()
local started = false
local starting = false
local netStarted = false

local signalFlag = newproxy(false)
local unreliableFlag = newproxy(false)

local controllers: { [string]: FrameworkModule } = {}
local controllerCache: { [string]: any } = {}
local modules: { [string]: FrameworkModule } = {}
local serviceCache: { [string]: any } = {}
local boundLifecycles: { [string]: boolean } = {}

local bindToCloseSignal = if isServer then LemonSignal.new() else nil
local playerAddedSignal = LemonSignal.new()
local playerRemovingSignal = LemonSignal.new()
local characterAddedSignal = LemonSignal.new()

local customEvents: { [string]: EventSignal? } = {
	BindToClose = bindToCloseSignal,
	PlayerAdded = playerAddedSignal,
	PlayerRemoving = playerRemovingSignal,
	CharacterAdded = characterAddedSignal,
}

local initSettings: Settings = {
	ServicePromises = true,
}

local startWaiters: { () -> () } = {}
local metaRequest: PromiseLike? = nil

local META = "__struktura" -- where the server tells what its services have for the client

local playerCharConn: { [string]: RBXScriptConnection } = {}

local function ensureNetStarted()
	if netStarted then
		return
	end
	netStarted = true
	Net:_Start()
end

-- Waits until the services of the server are there.
local function awaitServer()
	while not script:GetAttribute("ServerReady") do
		script:GetAttributeChangedSignal("ServerReady"):Wait()
	end
end

local function isPromiseLike(value: any): boolean
	return type(value) == "table"
		and type(value.andThen) == "function"
		and type(value.catch) == "function"
		and type(value.await) == "function"
end

local function runLifecycleAsync(fn: (self: any) -> any, module: any): PromiseLike
	return Promise.new(function(resolve, reject)
		task.spawn(function()
			local ok, result = pcall(fn, module)
			if not ok then
				reject(result)
				return
			end

			if result == nil then
				resolve()
				return
			end

			if isPromiseLike(result) then
				result:andThen(resolve, reject)
				return
			end

			resolve(result)
		end)
	end)
end

local function feed(moduleScript: ModuleScript): boolean
	if started then
		if isStudio then
			warn("[Struktura] Cannot feed Modules when already Started.")
		end
		return false
	end

	local ok, loaded = pcall(require, moduleScript)
	if not ok then
		error(`[Struktura] Found error while feeding {moduleScript.Name} Module: {tostring(loaded)}`)
	end

	if typeof(loaded) ~= "table" then
		if isStudio then
			warn(`[Struktura] {moduleScript.Name} Module does not return a table.\nThis has not been fed.`)
		end
		return true
	end

	local tbl = loaded :: FrameworkModule
	local key = tbl.Name or moduleScript.Name

	if tbl.Type == "Controller" then
		controllers[key] = tbl
	else
		modules[key] = tbl
	end

	return true
end

local function bindLifecycle(name: string, signal: EventSignal?)
	if not signal or boundLifecycles[name] then
		return
	end

	boundLifecycles[name] = true
	local methodName = "On" .. name
	local targetSet = if isServer then modules else controllers

	local ok, conn = pcall(function()
		return signal:Connect(function(...)
			for _, module in pairs(targetSet) do
				local method = module[methodName]
				if type(method) == "function" then
					task.spawn(method, module, ...)
				end
			end
		end)
	end)

	if ok and conn then
		cleaner:Add(conn)
	elseif isStudio then
		warn(`[Struktura] Failed to bind lifecycle "{name}".`)
	end
end

local function createServerSignal(netName: string, eventName: string, unreliable: boolean): ServerSignal<...any>
	local obj: any = {}
	local send = if unreliable then Net.Hurry else Net.Fire

	function obj:Fire(target: Target, ...)
		send(Net, target, netName, eventName, ...)
	end

	function obj:FireAll(...)
		send(Net, "All", netName, eventName, ...)
	end

	function obj:FireList(list: { Player | PlayerName }, ...)
		send(Net, list, netName, eventName, ...)
	end

	function obj:FireExcept(except: Player | PlayerName, ...)
		send(Net, { Except = except }, netName, eventName, ...)
	end

	function obj:Connect(callback: (player: Player, ...any) -> ())
		return Net:On(netName, eventName, callback)
	end

	return obj
end

local function setupClientSurface()
	local metas: { [string]: ClientMeta } = {}

	for serviceKey, service in pairs(modules) do
		local clientTable = rawget(service, "Client")
		if typeof(clientTable) ~= "table" then
			continue
		end

		local meta: ClientMeta = { Signals = {}, Unreliable = {}, Methods = {} }
		metas[serviceKey] = meta

		for name, value in pairs(clientTable) do
			if value == signalFlag or value == unreliableFlag then
				table.insert(if value == signalFlag then meta.Signals else meta.Unreliable, name)
				clientTable[name] = createServerSignal(serviceKey, name, value == unreliableFlag)
			elseif typeof(value) == "function" then
				table.insert(meta.Methods, name)
				Net:Handle(serviceKey, name, function(player: Player, ...)
					return value(clientTable, player, ...)
				end)
			end
		end
	end

	Net:Handle(META, "meta", function(_player: Player)
		return metas
	end)
	Net:_Ready()
end

-- What all services have for the client. It is asked for once, however many ask for a service meanwhile.
local function fetchMetas(): (boolean, any)
	local request = metaRequest or Net:Request(META, "meta")
	metaRequest = request
	local ok, metas = request:await()
	if not ok and metaRequest == request then
		metaRequest = nil
	end
	return ok, metas
end

local function createClientSignal(netName: string, eventName: string, unreliable: boolean): ClientSignal<...any>
	local obj: any = {}
	local send = if unreliable then Net.Hurry else Net.Fire

	function obj:Connect(callback: (...any) -> ())
		return Net:On(netName, eventName, callback)
	end

	function obj:Fire(...)
		send(Net, nil, netName, eventName, ...)
	end

	return obj
end

--[=[
	@within Struktura
	Configure Struktura runtime options (call before [Struktura.Start]).

	Currently supported:
	- `ServicePromises` (default `true`): when `true`, client service method calls return a Promise-like object.
	  When `false`, client service method calls synchronously `:await()` and return the result (this yields).
	- `RequestTimeout` (default `60`): seconds until a call from the client that gets no answer fails. Make it longer than
	  the slowest method of your services takes, or `math.huge` to wait forever.
]=]
function Struktura.Configure(options: Settings?)
	if not options then
		return
	end

	if options.ServicePromises ~= nil then
		initSettings.ServicePromises = options.ServicePromises
	end

	if options.RequestTimeout ~= nil then
		Net.RequestTimeout = options.RequestTimeout
	end
end

--[=[
	@within Struktura
	Create and (optionally) bind a custom lifecycle event.

	Modules can receive this lifecycle by defining `On<LifecycleName>(...)`.
	If Struktura has already started (or is starting), the lifecycle is bound immediately.

	@return PromiseLike -- Rejects if the lifecycle name already exists.
]=]
function Struktura.CreateLifecycle(name: string, signal: EventSignal)
	if customEvents[name] ~= nil then
		return Promise.reject("Lifecycle already exists.")
	end

	customEvents[name] = signal

	if started or starting then
		bindLifecycle(name, signal)
	end

	return Promise.resolve()
end

--[=[
	@within Struktura
	@server
	Create a **signal marker** for use inside a service's `Client` table.

	At startup, Struktura converts these markers into server signal objects with:
	- `:Fire(target, ...)`
	- `:FireAll(...)`
	- `:FireList(list, ...)`
	- `:FireExcept(except, ...)`
	- `:Connect(callback)`, which hears what players send, with the player first: `callback(player, ...)`

	Players can be given as Players or by their names.

	On the **client**, the same field appears as a signal with `:Connect(callback)` and `:Fire(...)` on the proxy returned by [Struktura.GetService].
]=]
function Struktura.CreateSignal()
	if isServer then
		return signalFlag
	end
	warn("[Struktura] CreateSignal can only be called on Server.")
	return nil
end

--[=[
	@within Struktura
	@server
	The same as [Struktura.CreateSignal], but what is sent may get lost or arrive after something newer. It is meant for what
	is replaced many times a second, such as where a player aims. A message over 900 bytes is sent reliably.
]=]
function Struktura.CreateUnreliableSignal()
	if isServer then
		return unreliableFlag
	end
	warn("[Struktura] CreateUnreliableSignal can only be called on Server.")
	return nil
end

--[=[
	@within Struktura
	@yields
	Returns a Promise that resolves once Struktura has finished starting.
]=]
function Struktura.OnStart()
	if started then
		return Promise.resolve()
	end

	return Promise.new(function(resolve)
		table.insert(startWaiters, resolve)
	end)
end

--[=[
	@within Struktura
	Load/register modules from a container folder.

	- If `deep` is truthy, Struktura scans all descendants; otherwise only direct children.
	- Modules returning a table are registered as either:
	  - **Controller** (client): table has `Type == "Controller"`
	  - **Service** (server): everything else

	@return PromiseLike -- Resolves with a timing string.
]=]
function Struktura.Initialize(container: Folder, deep: boolean?)
	if started then
		if isStudio then
			warn("[Struktura] Cannot Initialize when already Started.")
		end
		return Promise.reject("[Struktura] Cannot Initialize when already Started.")
	end

	local startClock = os.clock()
	local list = if deep then container:GetDescendants() else container:GetChildren()

	for _, child in ipairs(list) do
		if child:IsA("ModuleScript") then
			feed(child)
		end
	end

	return Promise.resolve(`[Struktura] Initialization Completed in: {os.clock() - startClock} s`)
end

--[=[
	@within Struktura
	@client
	Get a previously-initialized controller by name.

	Controllers are registered during [Struktura.Initialize]. Names come from the table's `Name` field, or fall back to the ModuleScript name.
]=]
function Struktura.GetController<T>(name: string): T?
	if isServer then
		if isStudio then
			warn("[Struktura] GetController can only be called on the client.")
		end
		return nil
	end

	local cached = controllerCache[name]
	if cached ~= nil then
		return cached :: T
	end

	local controller = controllers[name]
	if not controller then
		if isStudio then
			warn(("[Struktura] Controller '%s' not found.\nDid you Initialize() controllers?"):format(name))
		end
		return nil
	end

	controllerCache[name] = controller
	return controller :: any
end

--[=[
	@within Struktura
	@server
	@client
	@yields
	Get a service by name.

	- **Server:** returns the raw service table loaded during [Struktura.Initialize].
	- **Client:** returns a cached **proxy** built from server metadata.

	Client proxy behavior:
	- Signals become objects with `:Connect(callback)` and `:Fire(...)`.
	- Any method call `Service:MethodName(...)` performs a request to the server.

	Use [Struktura.Configure] to control whether client method calls return a Promise (`ServicePromises = true`) or yield and return directly (`ServicePromises = false`).
]=]
function Struktura.GetService<T>(name: string): T
	if isServer then
		return (modules[name] :: any) :: T
	end

	local cached = serviceCache[name]
	if cached ~= nil then
		return cached :: T
	end

	ensureNetStarted()

	awaitServer()
	local ok, metas = fetchMetas()
	if not ok then
		error(`[Struktura] Failed to fetch service meta for "{name}".`)
	elseif serviceCache[name] ~= nil then
		return serviceCache[name] :: T -- somebody else has asked for it too
	end

	local proxy: any = {}

	local meta: ClientMeta? = metas[name]
	if meta then
		for _, signalName in meta.Signals do
			proxy[signalName] = createClientSignal(name, signalName, false)
		end
		for _, signalName in meta.Unreliable do
			proxy[signalName] = createClientSignal(name, signalName, true)
		end
	end

	setmetatable(proxy, {
		__index = function(t, key)
			local methodName = tostring(key)

			local fn = function(_self, ...)
				local request = Net:Request(name, methodName, ...)
				if initSettings.ServicePromises then
					return request
				end

				local ok2, result = request:await()
				if not ok2 then
					error(result)
				end
				return result
			end

			rawset(t, methodName, fn)
			return fn
		end,
	})

	serviceCache[name] = proxy
	return proxy :: T
end

--[=[
	@within Struktura
	@server
	@client
	@yields
	Start Struktura.

	What this does:
	1. Ensures networking is started.
	2. Binds built-in and custom lifecycles.
	3. Runs `Init` on every loaded module (services on server / controllers on client).
	4. **Server only:** surfaces service `Client` APIs (signals + RPC handlers).
	5. Marks Struktura as started, then runs `Start` for each module.

	On the client, Struktura waits for the server to set the `ServerReady` attribute before continuing.
]=]
function Struktura.Start()
	if started then
		return Promise.resolve()
	end

	starting = true

	if not isServer then
		if workspace.StreamingEnabled and isStudio then
			warn("Some things may not function as expected due to StreamingEnabled.")
		end

		awaitServer()
	end

	ensureNetStarted()

	for name, signal in pairs(customEvents) do
		bindLifecycle(name, signal)
	end

	local function join(player: Player)
		playerAddedSignal:Fire(player)

		local existing = playerCharConn[player.Name]
		if existing then
			existing:Disconnect()
		end

		playerCharConn[player.Name] = player.CharacterAdded:Connect(function(character)
			characterAddedSignal:Fire(player, character)
		end)

		if player.Character then
			characterAddedSignal:Fire(player, player.Character)
		end
	end

	cleaner:Connect(Players.PlayerAdded, join)
	for _, player in Players:GetPlayers() do
		task.spawn(join, player)
	end

	cleaner:Connect(Players.PlayerRemoving, function(player)
		playerRemovingSignal:Fire(player)

		local conn = playerCharConn[player.Name]
		if conn then
			conn:Disconnect()
			playerCharConn[player.Name] = nil
		end
	end)

	if isServer then
		game:BindToClose(function(reason)
			if bindToCloseSignal then
				bindToCloseSignal:Fire(reason)
			end
			cleaner:Destroy()
		end)
	end

	local set = if isServer then modules else controllers
	local initPromises: { PromiseLike } = {}

	for _, module in pairs(set) do
		local initFn = module.Init
		if type(initFn) == "function" then
			table.insert(initPromises, runLifecycleAsync(initFn, module))
		end
	end

	local startClock = os.clock()

	return Promise.all(initPromises):andThen(function()
		if isServer then
			setupClientSurface()
		end

		started = true
		starting = false
		local waiters = startWaiters
		startWaiters = {}
		for _, resolve in waiters do
			task.spawn(resolve)
		end

		if isServer then
			script:SetAttribute("ServerReady", true)
		end

		task.spawn(function()
			local startPromises: { PromiseLike } = {}

			for _, module in pairs(set) do
				local startFn = module.Start
				if type(startFn) == "function" then
					table.insert(startPromises, runLifecycleAsync(startFn, module))
				end
			end

			Promise.all(startPromises):catch(function(err)
				warn("[Struktura] Module Start error:", err)
			end)
		end)

		return `[Struktura] Started in: {os.clock() - startClock} s`
	end)
end

return Struktura
