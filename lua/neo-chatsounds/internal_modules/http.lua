local _http = chatsounds.Module("Http")

local function encode_sound_path(path)
	local path_chunks = path:Split("/")
	path_chunks[#path_chunks] = path_chunks[#path_chunks]:gsub("%d", function(n)
		return "%3" .. n
	end)

	return table.concat(path_chunks, "/")
end

-- Cap how many requests are in flight at once. Firing the whole on-join msgpack burst
-- (plus rapid new-sound downloads) from a single IP is what trips GitHub's per-IP rate
-- limit; queueing anything past the cap smooths that out.
local MAX_CONCURRENT = 4
local DEFAULT_TIMEOUT = 60
local WATCHDOG_GRACE = 5
local in_flight = 0
local queue = {}

local function dispatch(req)
	in_flight = in_flight + 1

	local t = req.Task
	local timeout = req.Timeout or DEFAULT_TIMEOUT
	local finished = false
	local function done()
		if finished then return false end
		finished = true

		in_flight = in_flight - 1

		local nxt = table.remove(queue, 1)
		if nxt then
			dispatch(nxt)
		end

		return true
	end

	timer.Simple(timeout + WATCHDOG_GRACE, function()
		if done() then
			t:reject(("HTTP request timed out: %s"):format(req.Url))
		end
	end)

	local success = HTTP({
		method = "GET",
		url = req.Url,
		timeout = timeout,
		headers = req.Headers,
		failed = function(err)
			if done() then
				t:reject(err)
			end
		end,
		success = function(http_code, body, headers)
			if done() then
				t:resolve({
					Body = body,
					Headers = headers or {},
					Status = http_code,
				})
			end
		end,
	})

	if not success and done() then
		t:reject("HTTP request failed")
	end
end

function _http.GetHeader(headers, name)
	if not headers then return nil end

	name = name:lower()
	for key, value in pairs(headers) do
		if key:lower() == name then
			return value
		end
	end

	return nil
end

function _http.Get(url, should_encode, timeout, headers)
	if should_encode then
		url = encode_sound_path(url):gsub(" ", "%%20")
	end

	local t = chatsounds.Tasks.new()
	local req = { Url = url, Task = t, Timeout = timeout, Headers = headers }

	if in_flight >= MAX_CONCURRENT then
		table.insert(queue, req)
	else
		dispatch(req)
	end

	return t
end
