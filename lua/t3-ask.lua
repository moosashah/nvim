-- Ask T3 Code about the selected lines and follow the answer in a split.
-- Settings live in lua/config/t3-ask.lua.
local M = {}

M.config = {
	provider = 'opencode',
	model = 'opencode-go/deepseek-v4.1-flash',
	options = {}, -- model options, e.g. { 'variant=high' }
	default_question = 'Explain this code.',
	instructions = 'Read related files in the repo for context. Do not edit anything.',
	position = 'right', -- right | left | top | bottom
	size = 0.5, -- fraction of the editor
	focus = false, -- move the cursor into the split when it opens
	reply_height = 8, -- lines in the reply box
	settle_on_close = true,
	poll_ms = 1000,
	keys = { explain = '<leader>ae', ask = '<leader>aq', close = 'q', reply = 'i' },
}

-- Any other status means the run is over or needs the user.
local working = { idle = true, queued = true, preparing = true, starting = true, running = true, waiting = true }

-- T3 refuses to settle a running thread, so retry for up to 10 minutes.
-- Detached, so it still finishes if Neovim exits.
local settle_script = [[
i=0
until t3 thread settle "$1" || [ "$i" -ge 120 ]; do i=$((i + 1)); sleep 5; done
]]

local function t3(args, stdin, on_done)
	local cmd = vim.list_extend({ 't3', 'thread' }, args)
	local ok, err = pcall(vim.system, cmd, { stdin = stdin, text = true }, vim.schedule_wrap(function(r)
		local parsed, data = pcall(vim.json.decode, r.stdout, { luanil = { object = true, array = true } })
		if r.code == 0 and parsed then
			on_done(data)
		else
			on_done(nil, vim.trim(r.stderr .. '\n' .. r.stdout))
		end
	end))
	if not ok then
		on_done(nil, tostring(err))
	end
end

local function settle(id)
	vim.system({ 'sh', '-c', settle_script, 'sh', id }, { detach = true, stdout = false, stderr = false })
end

local function open_split()
	local cfg, source = M.config, vim.api.nvim_get_current_win()
	local vertical = cfg.position == 'right' or cfg.position == 'left'
	local size = math.floor((vertical and vim.o.columns or vim.o.lines) * cfg.size)
	local side = (cfg.position == 'right' or cfg.position == 'bottom') and 'botright' or 'topleft'
	vim.cmd(('%s %d%s'):format(side, size, vertical and 'vnew' or 'new'))

	local buf = vim.api.nvim_get_current_buf()
	vim.bo[buf].buftype = 'nofile'
	vim.bo[buf].bufhidden = 'wipe'
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = 'markdown'
	vim.bo[buf].modifiable = false
	-- [0][0] keeps these on this buffer only.
	vim.wo[0][0].wrap = true
	vim.wo[0][0].linebreak = true
	vim.wo[0][0].colorcolumn = ''
	if not cfg.focus then
		vim.api.nvim_set_current_win(source)
	end
	return buf
end

-- A small box under the answer. Writing it (:w) sends, q in normal mode discards.
local function open_reply(answer_buf, text, on_send)
	local win = vim.fn.bufwinid(answer_buf)
	if win == -1 then
		return
	end
	vim.api.nvim_set_current_win(win)
	vim.cmd(('belowright %dnew'):format(M.config.reply_height))
	local buf = vim.api.nvim_get_current_buf()
	vim.api.nvim_buf_set_name(buf, 't3-reply://' .. buf)
	vim.bo[buf].buftype = 'acwrite'
	vim.bo[buf].bufhidden = 'wipe'
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = 'markdown'
	vim.wo[0][0].winfixheight = true
	vim.wo[0][0].wrap = true
	vim.wo[0][0].linebreak = true
	vim.wo[0][0].colorcolumn = ''
	vim.wo[0][0].winbar = (' Reply   :w send   %s discard'):format(M.config.keys.close)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, '\n'))
	vim.bo[buf].modified = text ~= ''

	vim.keymap.set('n', M.config.keys.close, '<cmd>bwipeout!<CR>', { buffer = buf, desc = 'Discard T3 reply' })
	-- :wa from another window must not send a draft. It does not trigger BufEnter.
	local sent, focused = false, true
	vim.api.nvim_create_autocmd({ 'BufEnter', 'BufLeave' }, {
		buffer = buf,
		callback = function(event) focused = event.event == 'BufEnter' end,
	})
	vim.api.nvim_create_autocmd('BufWriteCmd', {
		buffer = buf,
		callback = function()
			if not focused then
				return
			end
			local message = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'))
			vim.bo[buf].modified = false
			if sent or message == '' then
				return
			end
			sent = true
			on_send(message)
			-- Scheduled so that :wq closes this window itself and not the next one.
			vim.schedule(function()
				if vim.api.nvim_buf_is_valid(buf) then
					vim.api.nvim_buf_delete(buf, { force = true })
				end
			end)
		end,
	})
	return buf
end

local function ask(o)
	local cfg = M.config
	local file = vim.api.nvim_buf_get_name(0)
	local where = ('%s:%d-%d'):format(file ~= '' and file or '[unsaved buffer]', o.line1, o.line2)
	local code = table.concat(vim.api.nvim_buf_get_lines(0, o.line1 - 1, o.line2, false), '\n')
	local question = o.args ~= '' and o.args or cfg.default_question
	local prompt = ('%s\n\nFrom %s\n\n`````%s\n%s\n`````\n\n%s'):format(
		question, where, vim.bo.filetype, code, cfg.instructions)
	local dir = file ~= '' and vim.fs.dirname(file) or vim.fn.getcwd()

	local buf = open_split()
	local started, id, closed, failures = vim.uv.now(), nil, false, 0
	local requests = 0 -- starts and sends that have not returned yet
	local polling, idle_polls = false, 0
	local messages, link, status = {}, nil, 'starting'
	local unseen = {} -- replies T3 does not list yet, such as queued ones
	local reply_buf, unsent, jump = nil, nil, false

	local function render(err)
		if closed then
			return
		end
		local lines = { '# ' .. question, '', vim.fn.fnamemodify(where, ':~:.') }
		if link then
			vim.list_extend(lines, { '', link })
		end
		vim.list_extend(lines, { '', '---', '' })
		local last_reply
		local function add_reply(text)
			-- One entry per buffer line, so last_reply stays a line number.
			table.insert(lines, '## You')
			last_reply = #lines
			vim.list_extend(lines, { '' })
			vim.list_extend(lines, vim.split(text, '\n'))
			table.insert(lines, '')
		end
		-- The question may contain newlines.
		lines = vim.split(table.concat(lines, '\n'), '\n')
		for _, message in ipairs(messages) do
			local text = vim.trim(message.text or '')
			if message.role == 'user' and text ~= vim.trim(prompt) then
				add_reply(text)
			elseif message.role == 'assistant' and text ~= '' then
				vim.list_extend(lines, vim.split(text, '\n'))
				table.insert(lines, '')
			end
		end
		for _, reply in ipairs(unseen) do
			add_reply(reply.text)
		end
		table.insert(lines, '_' .. status .. '_')
		if err then
			table.insert(lines, '')
			vim.list_extend(lines, vim.split(err, '\n'))
		end

		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
		vim.bo[buf].modifiable = false
		local win = vim.fn.bufwinid(buf)
		if jump and last_reply and win ~= -1 then
			jump = false
			vim.api.nvim_win_set_cursor(win, { last_reply, 0 })
			vim.api.nvim_win_call(win, function() vim.cmd 'normal! zt' end)
		end
	end

	local function poll()
		if closed then
			return
		end
		t3({ 'show', id, '--json', '--messages', '50' }, nil, function(data, err)
			if not data then
				failures = failures + 1
				if failures < 5 then
					return vim.defer_fn(poll, cfg.poll_ms)
				end
				polling, status = false, 'Lost contact with T3 Code'
				return render(err)
			end
			failures = 0
			local thread, seen = data.thread, {}
			messages, link = data.messages or {}, thread.link
			for _, message in ipairs(messages) do
				if message.role == 'user' and message.runId then
					seen[message.runId] = true
				end
			end
			unseen = vim.tbl_filter(function(reply) return not (reply.run and seen[reply.run]) end, unseen)

			local seconds = math.floor((vim.uv.now() - started) / 1000)
			status = ('%s, %ds, %d steps'):format(thread.status, seconds, thread.itemCount or 0)
			if (thread.pendingRequestCount or 0) > 0 then
				status = status .. ', needs your input in T3 Code'
			end
			if #unseen > 0 then
				status = status .. ', reply queued'
			end
			render(data.error and (type(data.error) == 'string' and data.error or vim.inspect(data.error)))

			-- Wait a little for an unseen reply, but not forever: it may have been removed in T3.
			idle_polls = working[thread.status] and 0 or idle_polls + 1
			if working[thread.status] or (#unseen > 0 and idle_polls < 10) then
				vim.defer_fn(poll, cfg.poll_ms)
			else
				polling = false
			end
		end)
	end

	local function watch()
		idle_polls, failures = 0, 0
		if not polling then
			polling = true
			poll()
		end
	end

	local function reply()
		if closed then
			return
		end
		if not id then
			return vim.notify('T3: the thread has not started yet', vim.log.levels.WARN)
		end
		if reply_buf and vim.fn.bufwinid(reply_buf) ~= -1 then
			return vim.api.nvim_set_current_win(vim.fn.bufwinid(reply_buf))
		end
		reply_buf = open_reply(buf, unsent or '', function(text)
			local entry = { text = text }
			table.insert(unseen, entry)
			if not polling then
				started = vim.uv.now()
			end
			status, jump = 'sending', true
			render()
			requests = requests + 1
			t3({ 'send', id, '-', '--json' }, text, function(data, err)
				requests = requests - 1
				if data then
					entry.run = data.runId
				end
				if not data then
					-- Kept for the next time the reply box opens.
					unsent = unsent and (unsent .. '\n\n' .. text) or text
					local hint = closed and ('Your reply was:\n' .. text) or ('Press ' .. cfg.keys.reply .. ' in the answer to retry')
					vim.notify(('T3: could not send the reply. %s\n%s'):format(hint, err), vim.log.levels.ERROR)
				end
				if closed then
					-- A new message reopens a settled thread.
					return data and cfg.settle_on_close and settle(id)
				end
				if not data then
					unseen = vim.tbl_filter(function(other) return other ~= entry end, unseen)
					status = 'Could not send the reply'
					return render(err)
				end
				watch()
			end)
		end)
		unsent = nil
		vim.cmd 'startinsert'
	end
	vim.keymap.set('n', cfg.keys.reply, reply, { buffer = buf, desc = 'Reply to T3 thread' })
	vim.keymap.set('n', cfg.keys.close, function()
		if reply_buf and vim.api.nvim_buf_is_valid(reply_buf) and vim.bo[reply_buf].modified then
			vim.notify('T3: send or discard your reply first', vim.log.levels.WARN)
			return reply()
		end
		vim.api.nvim_buf_delete(buf, { force = true })
	end, { buffer = buf, desc = 'Close T3 answer' })

	local group = vim.api.nvim_create_augroup('t3-ask-' .. buf, {})
	local function close()
		if closed then
			return
		end
		closed = true
		vim.schedule(function()
			if reply_buf and vim.api.nvim_buf_is_valid(reply_buf) then
				vim.api.nvim_buf_delete(reply_buf, { force = true })
			end
		end)
		if id and cfg.settle_on_close then
			settle(id)
		end
	end
	vim.api.nvim_create_autocmd('BufWipeout', { group = group, buffer = buf, callback = close })
	-- Quitting Neovim does not wipe buffers.
	vim.api.nvim_create_autocmd('VimLeavePre', {
		group = group,
		callback = function()
			close()
			-- Let a start or send finish, so its callback can settle the thread.
			if cfg.settle_on_close then
				vim.wait(10000, function() return requests == 0 end, 20)
			end
		end,
	})

	render()
	requests = requests + 1
	local args = { 'start', dir, '-', '--local', '--json', '--generate-title',
		'--provider', cfg.provider, '--model', cfg.model }
	for _, option in ipairs(cfg.options) do
		vim.list_extend(args, { '--option', option })
	end
	t3(args, prompt, function(data, err)
		requests = requests - 1
		if not data then
			status = 'Could not start a thread'
			return render(err)
		end
		id = data.threadId
		if closed and cfg.settle_on_close then
			return settle(id)
		end
		watch()
	end)
end

function M.setup(opts)
	M.config = vim.tbl_deep_extend('force', M.config, opts or {})
	local keys = M.config.keys
	vim.api.nvim_create_user_command('T3Ask', ask, { range = true, nargs = '*', desc = 'Ask T3 Code about lines' })
	vim.keymap.set('x', keys.explain, ':T3Ask<CR>', { silent = true, desc = 'T3: explain selection' })
	vim.keymap.set('x', keys.ask, ':T3Ask ', { desc = 'T3: ask about selection' })
end

return M
