local runners = chatsounds.Module("Runners")

local is_sync = false
function runners.SetSynchronous(should_run_sync)
	is_sync = should_run_sync
end

local CS_RUNNER_BUDGET = CreateConVar(
	"chatsounds_runner_budget", "4", FCVAR_ARCHIVE,
	"Milliseconds per frame chatsounds can spend on background work like loading lists, higher is faster but laggier",
	1, 100
)

local frame_budget = CS_RUNNER_BUDGET:GetFloat() / 1000
cvars.AddChangeCallback("chatsounds_runner_budget", function()
	frame_budget = CS_RUNNER_BUDGET:GetFloat() / 1000
end, "chatsounds.Runners")

local function get_frame_id()
	return CLIENT and FrameNumber() or engine.TickCount()
end

local current_frame_id = -1
local frame_start = 0
local function start_slice()
	local frame_id = get_frame_id()
	if frame_id ~= current_frame_id then
		current_frame_id = frame_id
		frame_start = SysTime()
	end
end

local active_co
local runner_id = 0
function runners.Execute(fn, ...)
	local args = { ... }

	local co = coroutine.create(function() fn(unpack(args)) end)
	local t = chatsounds.Tasks.new()

	if is_sync then
		while coroutine.status(co) ~= "dead" do
			local status, result = coroutine.resume(co)
			if not status then
				t:reject(result)
				break
			end

			if result or coroutine.status(co) == "dead" then
				t:resolve(result)
				break
			end
		end
	else
		local runner_name = ("chatsounds.Runner[%d]"):format(runner_id)
		runner_id = runner_id + 1

		hook.Add("Think", runner_name, function()
			start_slice()

			local previous_co = active_co
			active_co = co
			local status, result = coroutine.resume(co)
			active_co = previous_co
			if not status then
				hook.Remove("Think", runner_name)
				t:reject(result)
			end

			if result or coroutine.status(co) == "dead" then
				hook.Remove("Think", runner_name)
				t:resolve(result)
			end
		end)
	end

	return t
end

function runners.Yield()
	if is_sync then return end
	if not active_co or coroutine.running() ~= active_co then return end

	if SysTime() - frame_start >= frame_budget then
		coroutine.yield()
	end
end

function runners.PushValue(value)
	if is_sync then return value end
	if not active_co or coroutine.running() ~= active_co then return value end

	return coroutine.yield(value)
end