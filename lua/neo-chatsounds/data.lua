local data = chatsounds.Module("Data")

data.Repositories = data.Repositories or {}
data.Lookup = data.Lookup or {
	List = {
		["sh"] = {} -- needed for stopping sounds
	},
	Dynamic = {},
}

-- Ordered list of content providers for sound files, tried in this order. No single free
-- GitHub CDN is reliable, so we fall back to the next one on any non-200 response or
-- failure (see data.GetSoundUrls and the download loop in player.lua). Sound files are
-- immutable, which is why CDN caching is fine for them but not for list.msgpack.
-- raw.githubusercontent.com is LAST because it is the origin that actually rate-limits
-- (per-IP 429s) — we exhaust the caching CDNs first and only hit the origin as a last
-- resort. Reordering this list is safe: the on-disk cache key is derived from the
-- canonical URL below, NOT from this order.
data.ContentProviders = data.ContentProviders or {
	function(repo, branch, path) return ("https://cdn.jsdelivr.net/gh/%s@%s/%s"):format(repo, branch, path) end,
	function(repo, branch, path) return ("https://raw.githubusercontent.com/%s/%s/%s"):format(repo, branch, path) end,
}

-- Stable canonical URL for a piece of content, independent of provider order. Used ONLY
-- to derive the on-disk cache key (Url/Path) so changing ContentProviders never
-- invalidates already-downloaded files.
local function BUILD_CONTENT_URL(repo, branch, path)
	return ("https://raw.githubusercontent.com/%s/%s/%s"):format(repo, branch, path)
end

-- builds every provider URL for a given (repo, branch, path), used for fallback
local function build_content_urls(repo, branch, path)
	local urls = {}
	for _, provider in ipairs(data.ContentProviders) do
		urls[#urls + 1] = provider(repo, branch, path)
	end

	return urls
end

-- rebuilds the ordered provider URLs for a sound entry compiled by BuildFrom*
function data.GetSoundUrls(sound_data)
	-- legacy/special entries without canonical parts can only use their baked-in Url
	if not (sound_data.Repo and sound_data.Branch and sound_data.ContentPath) then
		return { sound_data.Url }
	end

	return build_content_urls(sound_data.Repo, sound_data.Branch, sound_data.ContentPath)
end

local CACHE_DIR = "chatsounds/repositories"

-- bump to invalidate cached repository lists when the stored sound_data schema changes
local LIST_SCHEMA_VERSION = "3"

local LIST_CACHE_HEADER = "#chatsounds-list\n"
local LIST_CACHE_FOOTER = "#end\n"

local LIST_TIMEOUT = 60
local REFS_TIMEOUT = 15
local MAX_RATE_LIMIT_RETRIES = 2
local MAX_RATE_LIMIT_WAIT = 120

local LIST_PROVIDERS = {
	function(repo, commit, path) return ("https://cdn.jsdelivr.net/gh/%s@%s/%s"):format(repo, commit, path) end,
	function(repo, commit, path) return ("https://raw.githubusercontent.com/%s/%s/%s"):format(repo, commit, path) end,
}

local function get_repo_key(repo, branch, path)
	return ("%s/%s/%s"):format(repo, branch, path)
end

local function get_cache_id(repo, branch, path)
	return util.SHA1(repo .. branch .. path)
end

local function get_list_cache_path(cache_id)
	return ("%s/%s.txt"):format(CACHE_DIR, cache_id)
end

local function get_meta_cache_path(cache_id)
	return ("%s/%s_meta.json"):format(CACHE_DIR, cache_id)
end

local function ensure_cache_dir()
	if not file.Exists(CACHE_DIR, "DATA") then
		file.CreateDir(CACHE_DIR)
	end
end

local function delete_legacy_list_caches()
	for _, file_name in ipairs(file.Find(CACHE_DIR .. "/*.json", "DATA")) do
		if file_name:match("^%x+%.json$") then
			file.Delete(CACHE_DIR .. "/" .. file_name)
		end
	end

	if SERVER and file.Exists("chatsounds/dyn_lookup.json", "DATA") then
		file.Delete("chatsounds/dyn_lookup.json")
	end
end

local sound_metatables = {}
local function get_sound_metatable(repo, branch, base_path)
	local repo_key = get_repo_key(repo, branch, base_path)
	local mt = sound_metatables[repo_key]
	if mt then return mt end

	local url_prefix = BUILD_CONTENT_URL(repo, branch, "")
	mt = {
		UrlPrefix = url_prefix,
		__index = function(sound_data, field)
			if field == "Url" then
				local url = url_prefix .. rawget(sound_data, "ContentPath")
				rawset(sound_data, "Url", url)
				return url
			elseif field == "Path" then
				local path = "chatsounds/cache/" .. rawget(sound_data, "Realm") .. "/" .. util.SHA1(sound_data.Url) .. ".ogg"
				rawset(sound_data, "Path", path)
				return path
			elseif field == "Repo" then
				return repo
			elseif field == "Branch" then
				return branch
			elseif field == "Repository" then
				return repo_key
			end
		end,
	}

	sound_metatables[repo_key] = mt
	return mt
end

local function register_sound(list, lines, sound_mt, realm, sound_key, content_path)
	if realm:find("[\t\n]") or content_path:find("[\t\n]") then return false end

	local sounds = list[sound_key]
	if not sounds then
		sounds = {}
		list[sound_key] = sounds
	end

	sounds[#sounds + 1] = setmetatable({ Realm = realm, ContentPath = content_path }, sound_mt)

	if lines then
		lines[#lines + 1] = sound_key .. "\t" .. realm .. "\t" .. content_path .. "\n"
	end

	return true
end

local function write_list_cache(cache_id, lines)
	ensure_cache_dir()
	file.Write(get_list_cache_path(cache_id), LIST_CACHE_HEADER .. table.concat(lines) .. LIST_CACHE_FOOTER)
end

local function read_meta(cache_id)
	local json = file.Read(get_meta_cache_path(cache_id), "DATA")
	if not json then return nil end

	local success, meta = pcall(chatsounds.Json.decode, json)
	if not success or not istable(meta) or meta.Version ~= LIST_SCHEMA_VERSION then
		return nil
	end

	return meta
end

local function write_meta(cache_id, meta)
	ensure_cache_dir()

	meta.Version = LIST_SCHEMA_VERSION
	file.Write(get_meta_cache_path(cache_id), chatsounds.Json.encode(meta))
end

local function guard(t, fn)
	return function(...)
		local success, err = pcall(fn, ...)
		if not success then
			t:reject(err)
		end
	end
end

local function fetch_branch_commit(repo, branch)
	local t = chatsounds.Tasks.new()
	local url = ("https://github.com/%s.git/info/refs?service=git-upload-pack"):format(repo)

	chatsounds.Http.Get(url, false, REFS_TIMEOUT):next(function(res)
		if res.Status ~= 200 or not isstring(res.Body) then
			chatsounds.Log(("Could not resolve the latest commit of %s@%s: HTTP %s"):format(repo, branch, tostring(res.Status)))
			t:resolve(nil)
			return
		end

		local success, sha = pcall(string.match, res.Body, "(%x+) refs/heads/" .. branch:PatternSafe() .. "[%z\n]")
		if not success or not sha or #sha < 40 then
			chatsounds.Log(("Could not resolve the latest commit of %s@%s: branch not found"):format(repo, branch))
			t:resolve(nil)
			return
		end

		t:resolve(sha:sub(-40):lower())
	end, function(err)
		chatsounds.Log(("Could not resolve the latest commit of %s@%s: %s"):format(repo, branch, tostring(err)))
		t:resolve(nil)
	end)

	return t
end

local function create_commit_resolver()
	local tasks = {}
	return function(repo, branch)
		local key = repo .. "@" .. branch
		if not tasks[key] then
			tasks[key] = fetch_branch_commit(repo, branch)
		end

		return tasks[key]
	end
end

local function get_first_success(urls, timeout, headers)
	local t = chatsounds.Tasks.new()

	local function try(idx, last_res, last_err)
		if idx > #urls then
			if last_res then
				t:resolve(last_res)
			else
				t:reject(last_err or "all content providers failed")
			end

			return
		end

		chatsounds.Http.Get(urls[idx], false, timeout, headers):next(function(res)
			if res.Status == 200 or res.Status == 304 then
				t:resolve(res)
				return
			end

			chatsounds.DebugLog(("%s returned %d, trying next provider"):format(urls[idx], res.Status))
			try(idx + 1, res, last_err)
		end, function(err)
			chatsounds.DebugLog(("%s failed (%s), trying next provider"):format(urls[idx], tostring(err)))
			try(idx + 1, last_res, err)
		end)
	end

	try(1)

	return t
end

local function describe_failed_response(res)
	if res.Status == 403 or res.Status == 429 then
		local reset = tonumber(chatsounds.Http.GetHeader(res.Headers, "x-ratelimit-reset"))
		if reset then
			return ("rate limited by GitHub (HTTP %d), resets in %d second(s)"):format(res.Status, math.max(0, reset - os.time()))
		end

		return ("rate limited by GitHub (HTTP %d)"):format(res.Status)
	end

	return ("HTTP %d"):format(res.Status)
end

local function update_loading_state()
	if data.Loading then
		data.Loading.Current = data.Loading.Current + 1

		local cur_perc = math.max(0, math.min(100, math.Round((data.Loading.Current / math.max(1, data.Loading.Target)) * 100)))
		if cur_perc % 10 == 0 and cur_perc ~= data.Loading.LastLoggedPercent and (CLIENT or (SERVER and game.IsDedicated())) then
			data.Loading.LastLoggedPercent = cur_perc
			chatsounds.Log((data.Loading.Text):format(cur_perc))
		end
	end
end

local function failed_task(err)
	local t = chatsounds.Tasks.new()
	t:reject(err)

	return t
end

local function read_list_cache(repo, branch, base_path, expected_count)
	local content = file.Read(get_list_cache_path(get_cache_id(repo, branch, base_path)), "DATA")
	if not content then
		return failed_task("no cached list")
	end

	if content:sub(1, #LIST_CACHE_HEADER) ~= LIST_CACHE_HEADER or content:sub(-#LIST_CACHE_FOOTER) ~= LIST_CACHE_FOOTER then
		return failed_task("cached list is corrupted")
	end

	local list = {}
	local sound_count = 0
	local sound_mt = get_sound_metatable(repo, branch, base_path)

	return chatsounds.Runners.Execute(function()
		if data.Loading and expected_count then
			data.Loading.Target = data.Loading.Target + expected_count
		end

		for sound_key, realm, content_path in content:gmatch("([^\t\n]+)\t([^\t\n]+)\t([^\n]+)\n") do
			chatsounds.Runners.Yield()

			update_loading_state()

			if register_sound(list, nil, sound_mt, realm, sound_key, content_path) then
				sound_count = sound_count + 1
			end
		end
	end):next(function()
		return { List = list, SoundCount = sound_count }
	end)
end

function data.LoadCachedRepository(repo, branch, path, expected_count)
	local t = chatsounds.Tasks.new()

	read_list_cache(repo, branch, path, expected_count):next(function(result)
		data.Repositories[get_repo_key(repo, branch, path)] = { List = result.List }
		t:resolve(true)
	end, function(err)
		chatsounds.DebugLog(("Could not load the cached list of %s: %s"):format(get_repo_key(repo, branch, path), tostring(err)))
		t:resolve(false)
	end)

	return t
end

local function compile_msgpack_list(body, repo, branch, base_path)
	local list = {}
	local lines = {}
	local sound_count = 0
	local sound_mt = get_sound_metatable(repo, branch, base_path)

	return chatsounds.Runners.Execute(function()
		local contents = chatsounds.MsgPack.unpack(body)
		if not istable(contents) then
			error("list.msgpack does not contain a list")
		end

		if data.Loading then
			data.Loading.Target = data.Loading.Target + #contents
		end

		for _, raw_sound_data in pairs(contents) do
			chatsounds.Runners.Yield()

			update_loading_state()

			local realm = raw_sound_data[1]:lower()
			local sound_key = raw_sound_data[2]:lower():gsub("%.ogg$", ""):gsub("[%_%-]", " "):gsub("[%s\t\n\r]+", " ")
			local content_path = ("%s/%s"):format(base_path, raw_sound_data[3])

			if #sound_key > 0 and register_sound(list, lines, sound_mt, realm, sound_key, content_path) then
				sound_count = sound_count + 1
			end
		end
	end):next(function()
		return { List = list, Lines = lines, SoundCount = sound_count }
	end)
end

local function collect_tree_paths(body)
	if not body:find("\"tree\"%s*:%s*%[") then
		error("invalid tree response from GitHub")
	end

	local paths = {}
	local pos = 1
	while true do
		chatsounds.Runners.Yield()

		local _, value_start = body:find("\"path\"%s*:%s*\"", pos)
		if not value_start then break end

		local scan_pos = value_start + 1
		local has_escape = false
		local value_end
		while not value_end do
			local special_pos = body:find("[\\\"]", scan_pos)
			if not special_pos then
				error("invalid tree response from GitHub")
			end

			if body:byte(special_pos) == 92 then
				has_escape = true
				scan_pos = special_pos + 2
			else
				value_end = special_pos
			end
		end

		local path = body:sub(value_start + 1, value_end - 1)
		if has_escape then
			path = chatsounds.Json.decode("\"" .. path .. "\"")
		end

		paths[#paths + 1] = path
		pos = value_end + 1
	end

	return paths
end

local function compile_tree_list(body, repo, branch, base_path)
	local list = {}
	local lines = {}
	local sound_count = 0
	local base_prefix = base_path .. "/"
	local sound_mt = get_sound_metatable(repo, branch, base_path)

	return chatsounds.Runners.Execute(function()
		local paths = collect_tree_paths(body)
		if body:find("\"truncated\":true", 1, true) or body:find("\"truncated\": true", 1, true) then
			chatsounds.Error(("GitHub truncated the file tree of %s, some sounds will be missing"):format(repo))
		end

		if data.Loading then
			data.Loading.Target = data.Loading.Target + #paths
		end

		for _, file_path in ipairs(paths) do
			chatsounds.Runners.Yield()

			update_loading_state()

			if file_path:GetExtensionFromFilename() == "ogg" and file_path:sub(1, #base_prefix) == base_prefix then
				local path = file_path:sub(#base_path + 1)
				local path_chunks = path:Split("/")
				if #path_chunks >= 3 then
					local realm = path_chunks[2]:lower()
					local sound_key = path_chunks[3]:lower():gsub("%.ogg$", ""):gsub("[%_%-]", " "):gsub("[%s\t\n\r]+", " "):Trim()

					-- for files deep inside the folder structure we use the parent folder name as sound key
					if #path_chunks > 4 then
						sound_key = path_chunks[#path_chunks - 1]:lower():gsub("%.ogg$", ""):gsub("[%_%-]", " "):gsub("[%s\t\n\r]+", " "):Trim()
					end

					-- priority operator to signal sound file name should be used instead of folder
					if path_chunks[#path_chunks][1] == "!" then -- if sound file name starts with "!" prefer using sound file name
						sound_key = path_chunks[#path_chunks]:lower():gsub("%.ogg$", ""):gsub("[%_%-]", " "):gsub("[%s\t\n\r]+", " "):Trim():sub(2)
					end

					if #sound_key > 0 and register_sound(list, lines, sound_mt, realm, sound_key, file_path) then
						sound_count = sound_count + 1
					end
				end
			end
		end
	end):next(function()
		return { List = list, Lines = lines, SoundCount = sound_count }
	end)
end

local function build_repository(repo, branch, base_path, use_msgpack, force_recompile, resolve_commit)
	branch = branch or "master"
	resolve_commit = resolve_commit or create_commit_resolver()

	local repo_key = get_repo_key(repo, branch, base_path)
	local cache_id = get_cache_id(repo, branch, base_path)
	local meta = read_meta(cache_id)
	local has_cache = meta ~= nil and file.Exists(get_list_cache_path(cache_id), "DATA")
	local commit
	local rate_limit_retries = 0
	local work = chatsounds.Tasks.new()

	local function refreshed_meta(etag)
		return {
			Commit = commit or meta.Commit,
			Hash = meta.Hash,
			ETag = not use_msgpack and (etag or meta.ETag) or nil,
			SoundCount = meta.SoundCount,
		}
	end

	local function use_cache(updated_meta, on_unusable)
		data.LoadCachedRepository(repo, branch, base_path, meta and meta.SoundCount):next(guard(work, function(loaded)
			if not loaded then
				has_cache = false
				meta = nil
				file.Delete(get_meta_cache_path(cache_id))
				on_unusable()

				return
			end

			if updated_meta then
				write_meta(cache_id, updated_meta)
			end

			chatsounds.Log(("%s is up to date, not re-compiling lists"):format(repo_key))
			work:resolve(false)
		end), function(err)
			work:reject(err)
		end)
	end

	local function compile(res, hash)
		chatsounds.Log(("%s changed, re-compiling..."):format(repo_key))

		local start_time = SysTime()
		local compiler = use_msgpack and compile_msgpack_list or compile_tree_list
		compiler(res.Body, repo, branch, base_path):next(guard(work, function(result)
			data.Repositories[repo_key] = { List = result.List }

			file.Delete(get_meta_cache_path(cache_id))
			write_list_cache(cache_id, result.Lines)
			write_meta(cache_id, {
				Commit = commit,
				Hash = hash,
				ETag = not use_msgpack and chatsounds.Http.GetHeader(res.Headers, "etag") or nil,
				SoundCount = result.SoundCount,
			})

			chatsounds.Log(("Compiled %d sounds from %s in %s second(s)"):format(result.SoundCount, repo_key, tostring(SysTime() - start_time)))
			work:resolve(true)
		end), function(err)
			work:reject(err)
		end)
	end

	local fetch
	local function handle_response(res)
		if res.Status == 304 then
			if not has_cache then
				fetch(false)
				return
			end

			use_cache(refreshed_meta(chatsounds.Http.GetHeader(res.Headers, "etag")), function()
				fetch(false)
			end)

			return
		end

		if res.Status ~= 200 then
			local retry_after = tonumber(chatsounds.Http.GetHeader(res.Headers, "retry-after"))
			if not has_cache and retry_after and retry_after <= MAX_RATE_LIMIT_WAIT and rate_limit_retries < MAX_RATE_LIMIT_RETRIES then
				rate_limit_retries = rate_limit_retries + 1
				chatsounds.Log(("%s: rate limited by GitHub, retrying in %d second(s)"):format(repo_key, retry_after))
				timer.Simple(retry_after + 1, guard(work, function()
					fetch(not force_recompile)
				end))

				return
			end

			work:reject(describe_failed_response(res))
			return
		end

		local hash = util.SHA1(res.Body .. ";v" .. LIST_SCHEMA_VERSION)
		if not force_recompile and has_cache and meta.Hash == hash then
			use_cache(refreshed_meta(chatsounds.Http.GetHeader(res.Headers, "etag")), function()
				compile(res, hash)
			end)

			return
		end

		compile(res, hash)
	end

	fetch = function(use_etag)
		local urls = {}
		local headers
		if use_msgpack then
			local list_path = ("%s/list.msgpack"):format(base_path)
			if commit then
				for _, provider in ipairs(LIST_PROVIDERS) do
					table.insert(urls, provider(repo, commit, list_path))
				end
			else
				table.insert(urls, BUILD_CONTENT_URL(repo, branch, list_path))
			end
		else
			table.insert(urls, ("https://api.github.com/repos/%s/git/trees/%s?recursive=1"):format(repo, commit or branch))
			if use_etag and has_cache and meta and meta.ETag then
				headers = { ["If-None-Match"] = meta.ETag }
			end
		end

		get_first_success(urls, LIST_TIMEOUT, headers):next(guard(work, handle_response), function(err)
			work:reject(err)
		end)
	end

	resolve_commit(repo, branch):next(guard(work, function(resolved_commit)
		commit = resolved_commit

		if commit and not force_recompile and has_cache and meta.Commit == commit then
			use_cache(nil, function()
				fetch(not force_recompile)
			end)

			return
		end

		fetch(not force_recompile)
	end), function(err)
		work:reject(err)
	end)

	local t = chatsounds.Tasks.new()
	local function keep_loaded_list(err)
		if data.Repositories[repo_key] then
			chatsounds.Log(("Could not update %s (%s), keeping the list already loaded"):format(repo_key, err))
			t:resolve(false)
		else
			t:reject(("Failed to load %s: %s"):format(repo_key, err))
		end
	end

	work:next(function(recompiled)
		t:resolve(recompiled)
	end, function(err)
		err = tostring(err)

		if not has_cache then
			keep_loaded_list(err)
			return
		end

		data.LoadCachedRepository(repo, branch, base_path, meta and meta.SoundCount):next(function(loaded)
			if loaded then
				chatsounds.Log(("Could not update %s (%s), using the cached list"):format(repo_key, err))
				t:resolve(false)
			else
				keep_loaded_list(err)
			end
		end)
	end)

	return t
end

function data.BuildFromGitHubMsgPack(repo, branch, base_path, force_recompile, resolve_commit)
	return build_repository(repo, branch, base_path, true, force_recompile, resolve_commit)
end

--chatsounds.Data.BuildFromGithub("blockmanbuster/neptune-chatsounds", "main", "sound/chatsounds", true)
function data.BuildFromGithub(repo, branch, base_path, force_recompile, resolve_commit)
	return build_repository(repo, branch, base_path, false, force_recompile, resolve_commit)
end

-- Dynamically expanding table, this took me a while to figure out so I'll try to explain it.
-- Because the lookup for the sound key of chatsounds is that large, its not appropriate to iterate over it for suggestions.
-- The time complexity would be O(n) and essentially the game would freeze for 5/10 seconds each time you type a character.
-- The idea here is to subdivide the sound keys into a trie: each word of a sound key is indexed character by character,
-- so lookup.Dynamic['g'] holds sounds that have a word starting with 'g', and once that node holds too many sounds they
-- get pushed down into lookup.Dynamic['g'].Keys['a'] (words starting with "ga") and so on.
-- Words that ARE the node prefix (e.g the word "a" in the node for 'a') cannot go deeper and stay in that node.
-- Accessing a table with a hash key being O(1), building a suggestion list only costs the descent (bounded by the length
-- of the typed word) plus the amount of sounds stored in the reached subtree.
-- Building this kind of lookup however is very expensive, which is why it should only be done ONCE, and then CACHED if possible.
local MAX_DYN_CHUNK_SIZE = 1000

local function add_sound_to_node(node, sound_key, existing_node_sounds)
	local node_sounds = existing_node_sounds[node]
	if not node_sounds then
		node_sounds = {}
		existing_node_sounds[node] = node_sounds
	end

	if not node_sounds[sound_key] then
		node_sounds[sound_key] = true
		table.insert(node.Sounds, sound_key)
	end
end

-- pushes the sounds of an oversized node down into child nodes keyed by the character of each
-- matching word that follows the node prefix, sounds whose matching words cannot go deeper stay
local function split_dynamic_node(node, depth, prefix, existing_node_sounds)
	local remaining = {}
	local remaining_set = {}
	local moved_count = 0

	for _, chunked_sound_key in ipairs(node.Sounds) do
		chatsounds.Runners.Yield()

		local kept = false
		local moved = false
		for _, word in ipairs(chunked_sound_key:Split(" ")) do
			if word:sub(1, depth) == prefix then
				if #word > depth then
					local char = word[depth + 1]
					if not node.Keys[char] then
						node.Keys[char] = {
							Sounds = {},
							Keys = {},
						}
					end

					add_sound_to_node(node.Keys[char], chunked_sound_key, existing_node_sounds)
					moved = true
				else
					kept = true
				end
			end
		end

		if (kept or not moved) and not remaining_set[chunked_sound_key] then
			remaining_set[chunked_sound_key] = true
			table.insert(remaining, chunked_sound_key)
		end

		if moved then
			moved_count = moved_count + 1
		end
	end

	node.Sounds = remaining
	existing_node_sounds[node] = remaining_set

	return moved_count
end

local function build_dynamic_lookup(dyn_lookup, sound_key, existing_node_sounds)
	local words = sound_key:Split(" ")

	if data.Loading then
		data.Loading.Target = data.Loading.Target + #words
	end

	for _, word_key in ipairs(words) do
		chatsounds.Runners.Yield()

		local first_char = word_key[1]
		if not dyn_lookup[first_char] then
			dyn_lookup[first_char] = {
				Sounds = {},
				Keys = {},
			}
		end

		local root_node = dyn_lookup[first_char]
		local cur_node = root_node
		local depth = 1
		while depth < #word_key do
			local next_node = cur_node.Keys[word_key[depth + 1]]
			if not next_node then break end

			cur_node = next_node
			depth = depth + 1
		end

		add_sound_to_node(cur_node, sound_key, existing_node_sounds)

		-- NextSplit amortizes re-splitting nodes full of sounds that cannot go deeper
		-- (e.g thousands of sound keys containing the standalone word "a")
		if #cur_node.Sounds >= MAX_DYN_CHUNK_SIZE and #cur_node.Sounds >= (cur_node.NextSplit or 0) then
			local moved_count = split_dynamic_node(cur_node, depth, word_key:sub(1, depth), existing_node_sounds)
			cur_node.NextSplit = #cur_node.Sounds + MAX_DYN_CHUNK_SIZE

			if moved_count > 0 then
				root_node.__depth = math.max(root_node.__depth or 1, depth + 1)
			end
		end

		update_loading_state()
	end
end

local DYN_LOOKUP_VERSION = "2" -- bump to invalidate cached dynamic lookups when the structure changes

local function compute_dynamic_lookup_hash()
	return util.SHA1(table.concat(table.GetKeys(data.Repositories), ";") .. ";v" .. DYN_LOOKUP_VERSION)
end

local function sound_url_less(a, b)
	local mt_a, mt_b = getmetatable(a), getmetatable(b)
	local prefix_a, prefix_b = mt_a and mt_a.UrlPrefix, mt_b and mt_b.UrlPrefix
	if not prefix_a or not prefix_b then
		return a.Url < b.Url
	end

	local path_a, path_b = rawget(a, "ContentPath"), rawget(b, "ContentPath")
	if prefix_a == prefix_b then
		return path_a < path_b
	end

	if prefix_a:find(prefix_b, 1, true) ~= 1 and prefix_b:find(prefix_a, 1, true) ~= 1 then
		return prefix_a < prefix_b
	end

	return prefix_a .. path_a < prefix_b .. path_b
end

local function merge_repos(rebuild_dynamic_lookup)
	local should_build_dynamic = false
	if CLIENT then
		if rebuild_dynamic_lookup or not file.Exists("chatsounds/dyn_lookup.json", "DATA") then
			should_build_dynamic = true
		end

		if
			not rebuild_dynamic_lookup
			and file.Exists("chatsounds/dyn_lookup.json", "DATA")
			and compute_dynamic_lookup_hash() ~= cookie.GetString("chatsounds_dyn_lookup")
		then
			should_build_dynamic = true
		end
	end

	return chatsounds.Runners.Execute(function()
		local lookup = {
			List = {
				["sh"] = {} -- needed for stopping sounds
			},
			Dynamic = {},
		}

		if CLIENT and not should_build_dynamic then
			local json = file.Read("chatsounds/dyn_lookup.json", "DATA")
			if not json then
				should_build_dynamic = true
			else
				lookup.Dynamic = chatsounds.Json.decode(json)
			end
		end

		local max_key_length = 0
		local existing_node_sounds = {}
		for repo_name, repo in pairs(data.Repositories) do
			for sound_key, sound_list in pairs(repo.List) do
				if not lookup.List[sound_key] then
					lookup.List[sound_key] = {}
				end

				if #sound_key > max_key_length then
					max_key_length = #sound_key
				end

				local seen = {}
				for _, sound_data in pairs(sound_list) do
					chatsounds.Runners.Yield()

					local identity = rawget(sound_data, "ContentPath") or sound_data.Url
					if not seen[identity] then
						if not getmetatable(sound_data) then
							sound_data.Repository = repo_name
						end

						table.insert(lookup.List[sound_key], sound_data)
						seen[identity] = true

						update_loading_state()
					end
				end

				table.sort(lookup.List[sound_key], sound_url_less) -- preserve indexes unless a new sound is added

				if should_build_dynamic then
					build_dynamic_lookup(lookup.Dynamic, sound_key, existing_node_sounds)
				end
			end
		end

		if should_build_dynamic then
			local json = chatsounds.Json.encode(lookup.Dynamic)
			file.Write("chatsounds/dyn_lookup.json", json)
			cookie.Set("chatsounds_dyn_lookup", compute_dynamic_lookup_hash())
		end

		lookup.MaxKeyLength = max_key_length -- used by the parser to bail out of matching chunks that cannot be sound keys
		data.Lookup = lookup
	end)
end

local function prepare_default_config()
	local default_config = {}
	local valve_folders = { "csgo", "css", "ep1", "ep2", "hl1", "hl2", "l4d", "l4d2", "portal", "portal2", "tf2" }
	for _, valve_folder in ipairs(valve_folders) do
		table.insert(default_config, {
			Repo = "PAC3-Server/chatsounds-valve-games",
			Branch = "master",
			BasePath = valve_folder,
			UseMsgPack = true,
		})
	end

	return default_config, SERVER and chatsounds.Json.encode(default_config) or nil
end

if SERVER then
	util.AddNetworkString("chatsounds_repos")

	local STR_NETWORKING_LIMIT = 60000
	local function load_custom_config()
		if not file.Exists("chatsounds/repo_config.json", "DATA") then
			file.CreateDir("chatsounds")

			local default_config, default_json = prepare_default_config()
			file.Write("chatsounds/repo_config.json", default_json)

			return default_config, default_json
		end

		local custom_json = file.Read("chatsounds/repo_config.json", "DATA") or ""
		if #custom_json > STR_NETWORKING_LIMIT then
			chatsounds.Error("Failed to load repo_config.json: Your config file is too big!")
			return prepare_default_config()
		end

		local success, err = pcall(chatsounds.Json.decode, custom_json)
		if not success then
			chatsounds.Error("Failed to load repo_config.json: " .. err)
			return prepare_default_config()
		end

		return err, custom_json
	end

	local custom_config, custom_json = load_custom_config()
	data.RepoConfig = custom_config
	data.RepoConfigJson = custom_json

	hook.Add("Initialize", "chatsounds.Data", function()
		data.CompileLists()
	end)

	-- hack to know when we are able to broadcast the config to clients
	local ply_to_network = {}
	hook.Add("PlayerInitialSpawn", "chatsounds.Data.RepoNetworking", function(ply)
		ply_to_network[ply] = true
	end)

	local function send_config(ply)
		if not IsValid(ply) then return end

		local success, started = pcall(function()
			local started = net.Start("chatsounds_repos")
			if not started then return false end

			net.WriteString(data.RepoConfigJson)
			net.Send(ply)

			return started
		end)

		if not success or not started then
			timer.Simple(5, function()
				send_config(ply)
			end)
		end
	end

	hook.Add("SetupMove", "chatsounds.Data.RepoNetworking", function(ply, _, cmd)
		if ply_to_network[ply] and not cmd:IsForced() then
			-- wait a bit before networking the config to mitigate config not being received by clients
			send_config(ply)
			ply_to_network[ply] = nil
		end
	end)
end

if CLIENT then
	data.RepoConfig = data.RepoConfig or prepare_default_config()

	net.Receive("chatsounds_repos", function()
		chatsounds.Log("Received server repo config!")

		local json = net.ReadString()
		local success, config = pcall(chatsounds.Json.decode, json)
		if success and istable(config) then
			data.RepoConfig = config
		else
			chatsounds.Error("Received an invalid repo config from the server, using the default one")
			data.RepoConfig = prepare_default_config()
		end

		data.CompileLists()
	end)
end

function data.CompileLists(force_recompile)
	local t = chatsounds.Tasks.new()
	data.CompileTask = t

	data.Loading = {
		Current = 0,
		Target = 0,
		Text = "Loading chatsounds... %d%%",
		DisplayPerc = true,
	}

	delete_legacy_list_caches()

	local resolve_commit = create_commit_resolver()
	local repo_tasks = {}
	for _, repo_data in ipairs(data.RepoConfig) do
		if repo_data.UseMsgPack then
			table.insert(repo_tasks, data.BuildFromGitHubMsgPack(
				repo_data.Repo,
				repo_data.Branch,
				repo_data.BasePath,
				force_recompile,
				resolve_commit
			))
		else
			table.insert(repo_tasks, data.BuildFromGithub(
				repo_data.Repo,
				repo_data.Branch,
				repo_data.BasePath,
				force_recompile,
				resolve_commit
			))
		end
	end

	--[[
		data.BuildFromGithub("Metastruct/garrysmod-chatsounds", "master", "sound/chatsounds/autoadd", force_recompile),
		data.BuildFromGithub("PAC3-Server/chatsounds", "master", "sounds/chatsounds", force_recompile),

		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "csgo", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "css", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "ep1", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "ep2", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "hl1", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "hl2", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "l4d", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "l4d2", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "portal", force_recompile),
		data.BuildFromGitHubMsgPack("PAC3-Server/chatsounds-valve-games", "master", "tf2", force_recompile),
	]]--

	local repo_processing = false
	local function process_repos(results, parent_task)
		if repo_processing then return end

		repo_processing = true

		if data.CompileTask ~= parent_task then
			data.CompileTask:next(function()
				parent_task:resolve()
			end, function(err)
				parent_task:reject(err)
			end)

			return
		end

		local rebuild_dynamic_lookup = force_recompile and true or false
		for _, recompiled in pairs(results or {}) do
			if recompiled == true then
				rebuild_dynamic_lookup = true
				break
			end
		end

		data.Loading.Current = 0
		data.Loading.Text = "Merging chatsounds repositories... %d%%"

		merge_repos(rebuild_dynamic_lookup):next(function()
			data.Loading = nil
			chatsounds.Log("Done compiling all lists")
			hook.Run("ChatsoundsInitialized")
			parent_task:resolve()
		end, function(err)
			data.Loading = nil
			chatsounds.Error(tostring(err))
			hook.Run("ChatsoundsInitialized")
			parent_task:reject(err)
		end)
	end

	local time_in_secs = 0
	timer.Create("chatsounds_repos", 1, 0, function()
		if not data.Loading then
			timer.Remove("chatsounds_repos")
			return
		end

		time_in_secs = time_in_secs + 1
		if time_in_secs >= 60 * 5 then
			chatsounds.Error("Timed out waiting for repositories, continuing with the ones that loaded")
			process_repos(nil, t)
			timer.Remove("chatsounds_repos")
		end
	end)

	chatsounds.Tasks.all(repo_tasks):next(function(results)
		process_repos(results, t)
	end, function(results)
		for _, result in pairs(results) do
			if isstring(result) then
				chatsounds.Error(result)
			end
		end

		process_repos(results, t)
	end)

	return t
end

if not concommand.GetTable().chatsounds_recompile_lists then
	data.Loading = {
		Current = -1,
		Target = -1,
		Text = "Initializing chatsounds...",
		DisplayPerc = false,
	}
end

local function delete_folder_recursive(path)
	local files, folders = file.Find(path .. "/*", "DATA")

	for _, f in ipairs(files) do
		file.Delete(path .. "/" .. f)
	end

	for _, folder in ipairs(folders) do
		delete_folder_recursive(path .. "/" .. folder, "DATA")
	end

	file.Delete(path)
end

concommand.Add("chatsounds_recompile_lists", function()
	delete_folder_recursive("chatsounds/cache")
	data.CompileLists()
end, nil, "Recompiles chatsounds lists lazily")

concommand.Add("chatsounds_recompile_lists_full", function()
	delete_folder_recursive("chatsounds/cache")
	delete_folder_recursive("chatsounds/repositories")
	data.CompileLists(true)
end, nil, "Fully recompile all chatsounds lists")

concommand.Add("chatsounds_clear_cache", function()
	delete_folder_recursive("chatsounds/cache")
	chatsounds.Log("Cleared cache!")
end, nil, "Clears the chatsounds sounds cache")
