--# selene: allow(undefined_variable)

export type ClientRemoteSignal<T...> = {
	Connect: (self: any, fn: (T...) -> ()) -> RBXScriptConnection,
	Fire: (self: any, T...) -> (),
	Destroy: (self: any) -> (),
}

export type ClientPromise<T...> = {
	andThen: (self: any, onResolve: (T...) -> ...any, onReject: ((err: any) -> ...any)?) -> any,
	catch: (self: any, onReject: (err: any) -> ...any) -> any,
	finally: (self: any, onSettled: (status: any) -> ...any) -> any,
	await: (self: any) -> (boolean, T...),
	expect: (self: any) -> T...,
	cancel: (self: any) -> (),
}

export type ClientRemoteProperty<T> = {
	Get: (self: any) -> T,
	OnReady: (self: any) -> ClientPromise<T>,
	IsReady: (self: any) -> boolean,
	Observe: (self: any, observer: (value: T) -> ()) -> any,
	Destroy: (self: any) -> (),
}

type RemoteSignalMethods<T...> = {
	IsUnreliable: (self: any) -> boolean,
	Connect: (self: any, fn: (player: Player, T...) -> ()) -> RBXScriptConnection,
	Fire: (self: any, player: Player, T...) -> (),
	FireAll: (self: any, T...) -> (),
	FireExcept: (self: any, ignorePlayer: Player, T...) -> (),
	FireFilter: (self: any, predicate: (player: Player, T...) -> boolean, T...) -> (),
	FireFor: (self: any, players: { Player }, T...) -> (),
	Destroy: (self: any) -> (),
}

type RemotePropertyMethods<T> = {
	Set: (self: any, value: T) -> (),
	SetTop: (self: any, value: T) -> (),
	SetFilter: (self: any, predicate: (player: Player, value: T) -> boolean, value: T) -> (),
	SetFor: (self: any, player: Player, value: T) -> (),
	SetForList: (self: any, players: { Player }, value: T) -> (),
	ClearFor: (self: any, player: Player) -> (),
	ClearForList: (self: any, players: { Player }) -> (),
	ClearFilter: (self: any, predicate: (player: Player) -> boolean) -> (),
	Get: (self: any) -> T,
	GetFor: (self: any, player: Player) -> T,
	Destroy: (self: any) -> (),
}

-- Type-only metatable: ClientOf reads the client-side type from `__client`.
export type RemoteSignal<T...> = typeof(setmetatable(
	{} :: RemoteSignalMethods<T...>,
	{} :: { __client: ClientRemoteSignal<T...> }
))
export type RemoteProperty<T> = typeof(setmetatable(
	{} :: RemotePropertyMethods<T>,
	{} :: { __client: ClientRemoteProperty<T> }
))

--[=[
	@type ClientOf<Service> any
	@within KnitClient
	The type a client gets back from `GetService`, derived from the type of the
	server's service. Requires the new Luau type solver.

	```lua
	type MyService = Knit.ClientOf<typeof(require(ServerScriptService.Services.MyService))>
	local MyService: MyService = Knit.GetService("MyService")
	```
]=]
export type function ClientOf(service: type)
	local serverClient = if service:is("table") then service:readproperty(types.singleton("Client")) else nil
	if serverClient == nil or not serverClient:is("table") then
		error("ClientOf expects the type of a service that has a Client table")
	end

	local client = types.newtable()

	for key, property in serverClient:properties() do
		local value = property.read
		if value == nil or key:value() == "Server" then
			continue
		end

		if value:is("function") then
			local parameters, returns = value:parameters(), value:returns()
			-- Drop the server's `self` and `player`; the client only passes its own `self`.
			local clientArguments = { types.any, table.unpack(parameters.head or {}, 3) }

			local promise = ClientPromise(table.unpack(returns.head or {}))
			value = types.newfunction({ head = clientArguments, tail = parameters.tail }, { head = { promise } })
		elseif value:is("table") and value:metatable() then
			value = value:metatable():readproperty(types.singleton("__client")) or value
		end

		client:setproperty(key, value)
	end

	return client
end

return nil
