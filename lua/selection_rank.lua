-- Remember explicit native, quick-table and correction choices. Keep raw spellings
-- separate from the script translator's syllable-based userdb.
local M = {}
local LIMIT = 90

local function active_segment(ctx)
  if ctx.composition:empty() or not ctx.input:match("^[a-z]+$") or
      ctx:get_option("ascii_mode") or ctx:get_option("incognito_mode") or
      ctx:get_option("disable_user_dict") or ctx:get_option("durable_learning_disabled") or
      ctx:get_option("letter_selection_disabled") or ctx:get_option("search_single_char") or
      ctx:get_property("_letter_selection_phase") == "literal" then return end
  local seg = ctx.composition:back()
  if seg.start == 0 and seg._end == #ctx.input and seg:has_tag("abc") and
      not seg:has_tag("raw") then return seg end
end

local function lookup(memory, code)
  local scores, highest, count = {}, 0, 0
  if memory:user_lookup(code, false) then
    for entry in memory:iter_user() do
      if entry.custom_code == code .. " " and entry.commit_count > 0 then
        scores[entry.text] = entry.commit_count
        highest = math.max(highest, entry.commit_count)
        count = count + 1
      end
    end
  end
  return scores, highest, count
end

local function remember(env, ctx)
  local seg = active_segment(ctx)
  if not seg or seg.selected_index == 0 then return end
  local cand = seg:get_selected_candidate()
  local genuine = cand and cand:get_genuine()
  if not genuine or genuine.start ~= 0 or genuine._end ~= #ctx.input or cand.text ~= genuine.text or
      not cand.text:find("[\128-\255]") or ctx:get_commit_text() ~= cand.text or
      (env.pins[ctx.input] and env.pins[ctx.input][cand.text]) then return end
  local phrase = genuine:to_phrase()
  local quick = phrase and env.quick[phrase.lang_name] and
    (genuine.type == "table" or genuine.type == "completion")
  -- The typo filter suppresses same-text quick candidates. A correction
  -- may be a synthetic Candidate without a canonical dictionary entry.
  local correction = genuine.type == "typo_correction"
  local native = phrase and phrase.lang_name == env.main and
    (genuine.type == "phrase" or genuine.type == "user_phrase") and
    not genuine:to_sentence() and phrase.entry.remaining_code_length == 0
  if not quick and not correction and not native then return end

  local memory = env.memory
  local scores, highest = lookup(memory, ctx.input)
  -- Rime's recency weight can beat a higher cumulative count. Record even
  -- the first explicit native override, independently of the native counts.
  if scores[cand.text] == highest then return end
  local entry = DictEntry()
  entry.text, entry.custom_code = cand.text, ctx.input .. " "
  local delta = highest + 1 - (scores[entry.text] or 0)
  memory:start_session()
  if not memory:update_userdict(entry, delta, "") then
    error("selection rank update failed")
  end
  memory:finish_session()
end

function M.init(env)
  local schema = env.engine.schema
  local config = schema.config
  local name = schema.schema_id .. "_selection_rank"
  if not Memory or config:get_string("selection_rank/user_dict") ~= name or
      config:get_bool("selection_rank/enable_user_dict") ~= true or
      config:get_bool("translator/enable_user_dict") == false or
      config:get_bool("letter_selection/enabled") == false or
      config:get_bool("letter_selection/durable_learning") == false then return end
  env.main = config:get_string("translator/user_dict") or config:get_string("translator/dictionary")
  if env.main == name then return end
  env.quick, env.pins = {}, {}
  for _, section in ipairs({"quick_single_char", "quick_words"}) do
    local dict = config:get_string(section .. "/dictionary")
    if dict and dict ~= env.main then env.quick[dict] = true end
  end
  local pins = config:get_list("pin_cand_filter")
  if pins then
    for i = 0, pins.size - 1 do
      local value = pins:get_value_at(i)
      if value then
        local code, words = value.value:match("^([^\t]+)\t(.+)")
        if code then
          code = code:gsub(" ", "")
          env.pins[code] = env.pins[code] or {}
          for word in words:gmatch("%S+") do env.pins[code][word] = true end
        end
      end
    end
  end
  local ok, memory = pcall(Memory, env.engine, schema, "selection_rank")
  if not ok or not memory then return end
  if not memory.user_dict or not memory.user_dict.loaded or memory.lang_name ~= name then
    memory:disconnect()
    return
  end
  env.memory = memory
  env.connection = env.engine.context.commit_notifier:connect(function(ctx)
    if not pcall(remember, env, ctx) then
      pcall(function() memory:discard_session() end)
      ctx:set_property("_selection_rank_error", "write")
    end
  end)
end

function M.func(input, env)
  local ctx = env.engine.context
  if env.memory and active_segment(ctx) then
    local code = ctx.input
    local ok, scores, _, left = pcall(lookup, env.memory, code)
    if not ok then
      ctx:set_property("_selection_rank_error", "read")
    elseif left > 0 then
      -- Only buffer a bounded prefix, stopping as soon as every known text
      -- is found. Return the original objects so selection still commits via Rime.
      local pins = env.pins[code] or {}
      local ranked, rest = {}, {}
      for cand in input:iter() do
        local score = scores[cand.text]
        if #rest == 0 and #ranked == 0 and (pins[cand.text] or cand.type == "user_table") then
          yield(cand)
        elseif score and cand.start == 0 and cand._end == #code then
          ranked[#ranked + 1] = {candidate = cand, score = score, order = #ranked}
          scores[cand.text], left = nil, left - 1
        else
          rest[#rest + 1] = cand
        end
        if left == 0 or #ranked + #rest >= LIMIT then break end
      end
      table.sort(ranked, function(a, b)
        if a.score == b.score then return a.order < b.order end
        return a.score > b.score
      end)
      for _, item in ipairs(ranked) do yield(item.candidate) end
      for _, cand in ipairs(rest) do yield(cand) end
    end
  end
  for cand in input:iter() do yield(cand) end
end

function M.fini(env)
  if env.connection then env.connection:disconnect() end
  if env.memory then env.memory:disconnect() end
end

return M
