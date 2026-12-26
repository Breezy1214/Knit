local Types = require(script.Parent.Types)

export type MiddlewareServer = Types.MiddlewareServer
export type ServerMiddlewareFn = Types.ServerMiddlewareFn
export type ServerMiddleware = Types.ServerMiddleware
export type ServiceDef = Types.ServiceDef
export type Service = Types.Service
export type ServiceClient = Types.ServiceClient
export type KnitServerOptions = Types.KnitServerOptions
export type DeepPredicateFn = Types.DeepPredicateFn
export type DeepSearchOptions = Types.DeepSearchOptions

local defaultOptions: KnitServerOptions = {
	DeterministicStart = false,
}

--[=[
	@class KnitServer
	@server
	Knit server-side lets developers create services and expose methods and signals
	to the clients.

	```lua
	local Knit = require(somewhere.Knit)

	-- Load service modules within some folder:
	Knit.AddServices(somewhere.Services)

	-- Start Knit:
	Knit.Start():andThen(function()
		print("Knit started")
	end):catch(warn)
	```
]=]
local KnitServer = {}

--[=[
	@prop Util Folder
	@within KnitServer
	@readonly
	References the Util folder. Should only be accessed when using Knit as
	a standalone module. If using Knit from Wally, modules should just be
	pulled in via Wally instead of relying on Knit's Util folder, as this
	folder only contains what is necessary for Knit to run in Wally mode.
]=]
KnitServer.Util = (script.Parent :: Instance).Parent

local function createMarker(name: string)
	local marker = newproxy(true)
	getmetatable(marker).__tostring = function(): string
		return name
	end

	return marker
end

local SIGNAL_MARKER = createMarker("SIGNAL_MARKER")
local UNRELIABLE_SIGNAL_MARKER = createMarker("UNRELIABLE_SIGNAL_MARKER")
local PROPERTY_MARKER = createMarker("PROPERTY_MARKER")

local knitRepServiceFolder: Folder = Instance.new("Folder")
knitRepServiceFolder.Name = "Services"

local Promise = require(KnitServer.Util.Promise)
local Comm = require(KnitServer.Util.Comm)
local ServerComm = Comm.ServerComm
local KnitShared = require(script.Parent.KnitShared)

local services: { [string]: Service } = {}
local serviceOrder: { Service } = {}
local started: boolean = false
local startedComplete: boolean = false
local onStartedComplete: BindableEvent = Instance.new("BindableEvent")

local function createService(serviceDef: ServiceDef): Service
	assert(type(serviceDef) == "table", `Service must be a table; got {type(serviceDef)}`)
	assert(type(serviceDef.Name) == "string", `Service.Name must be a string; got {type(serviceDef.Name)}`)
	assert(#serviceDef.Name > 0, "Service.Name must be a non-empty string")
	assert(services[serviceDef.Name] == nil, `Service "{serviceDef.Name}" already exists`)
	assert(not started, `Services cannot be created after calling "Knit.Start()"`)

	local service = serviceDef
	service.KnitComm = ServerComm.new(knitRepServiceFolder, serviceDef.Name)

	if type(service.Client) ~= "table" then
		service.Client = {}
	end
	service.Client.Server = service

	services[service.Name] = service
	table.insert(serviceOrder, service)

	return service
end

local function bindRemotes(service: Service, knitMiddleware: MiddlewareServer)
	KnitShared.validateMiddleware(service.Middleware, `Service "{service.Name}" middleware`)

	local middleware = service.Middleware or {}
	local inbound = middleware.Inbound or knitMiddleware.Inbound
	local outbound = middleware.Outbound or knitMiddleware.Outbound
	service.Middleware = nil

	local client, comm = service.Client, service.KnitComm
	for k, v in client do
		if type(v) == "function" then
			comm:WrapMethod(client, k, inbound, outbound)
		elseif v == SIGNAL_MARKER then
			client[k] = comm:CreateSignal(k, false, inbound, outbound)
		elseif v == UNRELIABLE_SIGNAL_MARKER then
			client[k] = comm:CreateSignal(k, true, inbound, outbound)
		elseif type(v) == "table" and v[1] == PROPERTY_MARKER then
			client[k] = comm:CreateProperty(k, v[2], inbound, outbound)
		end
	end
end

--[=[
	Requires all the modules that are children of the given parent. This is an easy
	way to quickly load all services that might be in a folder.
	```lua
	Knit.AddServices(somewhere.Services)
	```
]=]
function KnitServer.AddServices(parent: Instance, predicate: ((ModuleScript) -> boolean)?): { Service }
	assert(not started, `Services cannot be added after calling "Knit.Start()"`)

	return KnitShared.loadModules(parent, createService, predicate, { MaxDepth = 1 })
end

--[=[
	Requires all the modules that are descendants of the given parent.
	Modules nested inside of another ModuleScript are not loaded.
	Optionally, a predicate function can be passed in order to filter
	which services are added.

	The predicate receives `(moduleScript, parent, depth, path)` and
	should return a boolean. Existing predicate functions that only
	accept `moduleScript` continue to work.

	You can also pass options to control scanning behavior:
	- `MaxDepth` limits recursion depth (starting at `1` for children)
	- `IgnoreFolderPatterns` skips traversing folders that match any
	  Lua string pattern in the array

	```lua
	Knit.AddServicesDeep(somewhere.Services, function(service)
		return string.find(service.Name, "Service") ~= nil
	end)

	Knit.AddServicesDeep(somewhere.Services, {
		MaxDepth = 3,
		IgnoreFolderPatterns = {"^Tests$", "^Dev"},
	})
	```
]=]
function KnitServer.AddServicesDeep(
	parent: Instance,
	predicateOrOptions: (DeepPredicateFn | DeepSearchOptions)?,
	options: DeepSearchOptions?
): { Service }
	assert(not started, `Services cannot be added after calling "Knit.Start()"`)

	local predicate, searchOptions = KnitShared.parseDeepSearchArgs(predicateOrOptions, options, "AddServicesDeep")

	return KnitShared.loadModules(parent, createService, predicate, searchOptions)
end

--[=[
	Gets the service by name. Throws an error if the service is not found.
]=]
function KnitServer.GetService(serviceName: string): Service
	assert(started, "Cannot call GetService until Knit has been started")

	local service = services[serviceName]
	if service then
		return service
	end

	assert(type(serviceName) == "string", `ServiceName must be a string; got {type(serviceName)}`)
	error(`Could not find service "{serviceName}"`, 2)
end

--[=[
	Gets a table of all services.
]=]
function KnitServer.GetServices(): { [string]: Service }
	assert(started, "Cannot call GetServices until Knit has been started")

	return services
end

--[=[
	@return SIGNAL_MARKER
	Returns a marker that will transform the current key into
	a RemoteSignal once the service is created. Should only
	be called within the Client table of a service.

	See [RemoteSignal](https://sleitnick.github.io/RbxUtil/api/RemoteSignal)
	documentation for more info.
	```lua
	local MyService = {
		Name = "MyService",
		Client = {
			-- Create the signal marker, which will turn into a
			-- RemoteSignal when Knit.Start() is called:
			MySignal = Knit.CreateSignal(),
		},
	}

	function MyService:KnitInit()
		-- Connect to the signal:
		self.Client.MySignal:Connect(function(player, ...) end)
	end
	```
]=]
function KnitServer.CreateSignal(): any
	return SIGNAL_MARKER
end

--[=[
	@return UNRELIABLE_SIGNAL_MARKER

	Returns a marker that will transform the current key into
	an unreliable RemoteSignal once the service is created. Should
	only be called within the Client table of a service.

	See [RemoteSignal](https://sleitnick.github.io/RbxUtil/api/RemoteSignal)
	documentation for more info.

	:::info Unreliable Events
	Internally, this uses UnreliableRemoteEvents, which allows for
	network communication that is unreliable and unordered. This is
	useful for events that are not crucial for gameplay, since the
	delivery of the events may occur out of order or not at all.

	See the documentation for [UnreliableRemoteEvents](https://create.roblox.com/docs/reference/engine/classes/UnreliableRemoteEvent)
	for more info.
	:::
]=]
function KnitServer.CreateUnreliableSignal(): any
	return UNRELIABLE_SIGNAL_MARKER
end

--[=[
	@return PROPERTY_MARKER
	Returns a marker that will transform the current key into
	a RemoteProperty once the service is created. Should only
	be called within the Client table of a service. An initial
	value can be passed along as well.

	RemoteProperties are great for replicating data to all of
	the clients. Different data can also be set per client.

	See [RemoteProperty](https://sleitnick.github.io/RbxUtil/api/RemoteProperty)
	documentation for more info.

	```lua
	local MyService = {
		Name = "MyService",
		Client = {
			-- Create the property marker, which will turn into a
			-- RemoteProperty when Knit.Start() is called:
			MyProperty = Knit.CreateProperty("HelloWorld"),
		},
	}

	function MyService:KnitInit()
		-- Change the value of the property:
		self.Client.MyProperty:Set("HelloWorldAgain")
	end
	```
]=]
function KnitServer.CreateProperty(initialValue: any): any
	return { PROPERTY_MARKER, initialValue }
end

--[=[
	@return Promise
	Starts Knit. Should only be called once.

	Optionally, `KnitOptions` can be passed in order to set
	Knit's custom configurations.

	:::caution
	Be sure that all services have been created _before_
	calling `Start`. Services cannot be added later.
	:::

	```lua
	Knit.Start():andThen(function()
		print("Knit started!")
	end):catch(warn)
	```

	Example of Knit started with options:
	```lua
	Knit.Start({
		Middleware = {
			Inbound = {
				function(player, args)
					print("Player is giving following args to server:", args)
					return true
				end
			},
		},
	}):andThen(function()
		print("Knit started!")
	end):catch(warn)
	```
]=]
function KnitServer.Start(options: KnitServerOptions?)
	if started then
		return Promise.reject("Knit already started")
	end

	local selectedOptions = KnitShared.resolveStartOptions(options, defaultOptions)
	local orderedServices = KnitShared.resolveDependencyOrder(serviceOrder, services, "service")

	started = true

	table.freeze(services)
	table.freeze(serviceOrder)

	return Promise.try(function()
		local knitMiddleware = selectedOptions.Middleware or {}

		for _, service in orderedServices do
			bindRemotes(service, knitMiddleware)
		end

		return KnitShared.runLifecycle(orderedServices, "service", selectedOptions)
	end):andThen(function()
		startedComplete = true
		onStartedComplete:Fire()

		task.defer(function()
			onStartedComplete:Destroy()
		end)

		knitRepServiceFolder.Parent = script.Parent
	end)
end

--[=[
	@return Promise
	Returns a promise that is resolved once Knit has started. This is useful
	for any code that needs to tie into Knit services but is not the script
	that called `Start`.
	```lua
	Knit.OnStart():andThen(function()
		local MyService = Knit.GetService("MyService")
		MyService:DoSomething()
	end):catch(warn)
	```
]=]
function KnitServer.OnStart()
	if startedComplete then
		return Promise.resolve()
	else
		return Promise.fromEvent(onStartedComplete.Event)
	end
end

return KnitServer
