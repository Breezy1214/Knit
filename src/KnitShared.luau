local Types = require(script.Parent.Types)

type DeepPredicateFn = Types.DeepPredicateFn
type DeepSearchOptions = Types.DeepSearchOptions
type OnStartErrorFn = (name: string, err: any) -> ()
type LifecycleOptions = { DeterministicStart: boolean?, OnStartError: OnStartErrorFn? }

local Util = (script.Parent :: Instance).Parent
local Promise = require(Util.Promise)

local KnitShared = {}

function KnitShared.resolveStartOptions(options: any, defaults: { [string]: any }): any
	assert(options == nil or type(options) == "table", `KnitOptions should be a table or nil; got {typeof(options)}`)

	local resolved = table.clone(defaults)
	for key, value in options or {} do
		resolved[key] = value
	end

	assert(
		type(resolved.DeterministicStart) == "boolean",
		`KnitOptions.DeterministicStart must be a boolean if provided; got {type(resolved.DeterministicStart)}`
	)
	assert(
		resolved.OnStartError == nil or type(resolved.OnStartError) == "function",
		`KnitOptions.OnStartError must be a function if provided; got {type(resolved.OnStartError)}`
	)
	KnitShared.validateMiddleware(resolved.Middleware, "KnitOptions.Middleware")

	return resolved
end

function KnitShared.validateMiddleware(middleware: any, context: string)
	if middleware == nil then
		return
	end

	assert(type(middleware) == "table", `{context} must be a table if provided; got {type(middleware)}`)

	for _, direction in { "Inbound", "Outbound" } do
		local fns = middleware[direction]
		if fns == nil then
			continue
		end

		assert(type(fns) == "table", `{context}.{direction} must be an array if provided; got {type(fns)}`)
		for i, fn in fns do
			assert(type(fn) == "function", `{context}.{direction}[{i}] must be a function; got {type(fn)}`)
		end
	end
end

local function validateDeepSearchOptions(options: DeepSearchOptions?)
	if options == nil then
		return
	end

	assert(type(options) == "table", `Deep search options must be a table if provided; got {type(options)}`)

	local maxDepth = options.MaxDepth
	if maxDepth ~= nil then
		assert(type(maxDepth) == "number", `Deep search option MaxDepth must be a number; got {type(maxDepth)}`)
		assert(maxDepth >= 1, "Deep search option MaxDepth must be >= 1")
	end

	local patterns = options.IgnoreFolderPatterns
	if patterns ~= nil then
		assert(
			type(patterns) == "table",
			`Deep search option IgnoreFolderPatterns must be an array; got {type(patterns)}`
		)
		for i, pattern in patterns do
			assert(type(pattern) == "string", `IgnoreFolderPatterns[{i}] must be a string; got {type(pattern)}`)
		end
	end
end

function KnitShared.parseDeepSearchArgs(
	predicateOrOptions: (DeepPredicateFn | DeepSearchOptions)?,
	options: DeepSearchOptions?,
	contextName: string
): (DeepPredicateFn?, DeepSearchOptions?)
	local predicate: DeepPredicateFn? = nil
	local resolvedOptions = options

	if type(predicateOrOptions) == "function" then
		predicate = predicateOrOptions
	elseif type(predicateOrOptions) == "table" then
		if options ~= nil then
			error(`{contextName} received two options tables; pass options as the second argument only`, 3)
		end
		resolvedOptions = predicateOrOptions
	elseif predicateOrOptions ~= nil then
		error(
			`Expected predicate function or options table for {contextName} second argument; got {type(
				predicateOrOptions
			)}`,
			3
		)
	end

	validateDeepSearchOptions(resolvedOptions)

	return predicate, resolvedOptions
end

local function matchesAny(name: string, patterns: { string }): boolean
	for _, pattern in patterns do
		if string.find(name, pattern) then
			return true
		end
	end

	return false
end

function KnitShared.loadModules(
	parent: Instance,
	register: (definition: any) -> any,
	predicate: DeepPredicateFn?,
	options: DeepSearchOptions?
): { any }
	local maxDepth = options and options.MaxDepth or math.huge
	local ignoreFolderPatterns = options and options.IgnoreFolderPatterns or {}
	local loaded = {}

	local function walk(node: Instance, depth: number, path: string)
		if depth > maxDepth then
			return
		end

		for _, child in node:GetChildren() do
			local childPath = if path == "" then child.Name else `{path}/{child.Name}`

			if child:IsA("ModuleScript") then
				if predicate == nil or predicate(child, node, depth, childPath) then
					table.insert(loaded, register(require(child)))
				end
			elseif not matchesAny(child.Name, ignoreFolderPatterns) then
				walk(child, depth + 1, childPath)
			end
		end
	end

	walk(parent, 1, "")

	return loaded
end

function KnitShared.resolveDependencyOrder(items: { any }, lookup: { [string]: any }, itemKind: string): { any }
	local resolved = {}
	local state: { [string]: "visiting" | "visited" } = {}
	local path: { string } = {}

	local function visit(item: any)
		local itemName = item.Name
		if state[itemName] == "visited" then
			return
		end

		table.insert(path, itemName)
		if state[itemName] == "visiting" then
			error(`Circular {itemKind} dependency detected: {table.concat(path, " -> ")}`, 0)
		end
		state[itemName] = "visiting"

		if item.DependsOn ~= nil then
			assert(
				type(item.DependsOn) == "table",
				`{itemKind} "{itemName}" DependsOn must be an array of {itemKind} names`
			)

			for i, dependencyName in item.DependsOn do
				assert(type(dependencyName) == "string", `{itemKind} "{itemName}" DependsOn[{i}] must be a string`)
				local dependency = lookup[dependencyName]
				assert(dependency ~= nil, `{itemKind} "{itemName}" depends on unknown {itemKind} "{dependencyName}"`)
				visit(dependency)
			end
		end

		state[itemName] = "visited"
		table.remove(path)
		table.insert(resolved, item)
	end

	for _, item in items do
		visit(item)
	end

	return resolved
end

-- debug.traceback errors on non-strings.
local function addTraceback(err: any): any
	return if type(err) == "string" then debug.traceback(err) else err
end

-- A cancelled promise counts as finished, not failed.
local function callLifecycleMethod(item: any, methodName: string): (boolean, any?)
	local method = item[methodName]
	if type(method) ~= "function" then
		return true
	end

	debug.setmemorycategory(item.Name)
	local ok, result = xpcall(method, addTraceback, item)
	debug.resetmemorycategory()

	if ok and Promise.is(result) then
		local status, err = result:awaitStatus()
		return status ~= Promise.Status.Rejected, err
	end

	return ok, result
end

local function reportStartError(onStartErrorFn: OnStartErrorFn?, itemName: string, err: any, fallbackWarning: string?)
	if onStartErrorFn then
		local ok, callbackErr = pcall(onStartErrorFn, itemName, err)
		if not ok then
			warn(`Knit OnStartError callback failed for "{itemName}": {callbackErr}`)
		end
	elseif fallbackWarning then
		warn(fallbackWarning)
	end
end

local function runKnitInit(orderedItems: { any }, itemKind: string, onStartErrorFn: OnStartErrorFn?)
	return Promise.new(function(resolve, reject)
		for _, item in orderedItems do
			local ok, err = callLifecycleMethod(item, "KnitInit")
			if not ok then
				reportStartError(
					onStartErrorFn,
					item.Name,
					err,
					`[Knit]: KnitInit errored for {itemKind} "{item.Name}"; Knit will not finish starting:\n{err}`
				)
				reject(err)
				return
			end
		end

		resolve()
	end)
end

local StartFailureMeta = {}
StartFailureMeta.__tostring = function(self): string
	local lines = { self.Message }
	for _, failure in self.Errors do
		table.insert(lines, `- {failure.Name}: {failure.Error}`)
	end
	return table.concat(lines, "\n")
end

local function runKnitStart(orderedItems: { any }, itemKind: string, options: LifecycleOptions)
	local failures = {}
	local promises = {}

	for _, item in orderedItems do
		local promise = Promise.try(function()
			local ok, err = callLifecycleMethod(item, "KnitStart")
			if ok then
				return
			end

			table.insert(failures, { Name = item.Name, Error = err })
			reportStartError(
				options.OnStartError,
				item.Name,
				err,
				if options.DeterministicStart
					then nil
					else `[Knit]: KnitStart errored for {itemKind} "{item.Name}":\n{err}`
			)
		end)
		table.insert(promises, promise)
	end

	if not options.DeterministicStart then
		return nil
	end

	return Promise.all(promises):andThen(function()
		if #failures == 0 then
			return nil
		end

		return Promise.reject(setmetatable({
			Message = `KnitStart failed for {#failures} {itemKind}(s)`,
			Errors = failures,
		}, StartFailureMeta))
	end)
end

function KnitShared.runLifecycle(orderedItems: { any }, itemKind: string, options: LifecycleOptions)
	return runKnitInit(orderedItems, itemKind, options.OnStartError):andThen(function()
		return runKnitStart(orderedItems, itemKind, options)
	end)
end

return KnitShared
