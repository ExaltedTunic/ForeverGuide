-- PartySync: Phase 4 pure Lua duo synchronization protocol (plan Section 1.7).
-- Pure Lua, no WoW API calls. Transport-agnostic via sendFn callbacks.
-- Wire format, fields in spec order: protocolVersion, messageType,
-- senderName, sequenceNumber, sessionId, payload. A sessionId is generated
-- when the party forms; a new sessionId from the partner invalidates their
-- old sequence numbers and snapshots. Per-sender sequence numbers start at
-- 1; receivers ignore any sequence at or below the last seen. SNAPSHOT
-- carries a snapshotVersion that is monotonic within a session and is
-- applied only when newer than the last applied. Supports: HELLO, chunked
-- SNAPSHOT, typed single-change DELTA (LEVEL, QUEST_COMPLETE, QUEST_ACCEPT,
-- QUEST_ABANDON, PIN, UNPIN, SKIP, UNSKIP, DUNGEON_MODE, POSITION, FACTS,
-- FLIGHTS), leader-only
-- PLAN_COMMIT, 30s CHECKSUM over completedQuests plus questLog plus
-- dungeonModes, RESYNC_REQUEST carrying the last received sequence, BYE,
-- version gate on SNAPSHOT and on becoming leader, named-partner pairing,
-- 60s stale status with solo fallback after one more horizon change,
-- leader failover issuing a fresh PLAN_COMMIT, and the scoped
-- missing-pickup warning (partner leaves the giver by 25+ yards).

local _, FG = ...
local PartySync = {}

PartySync.PROTO_VERSION = 1
-- Sync protocol level (fix pass 16), distinct from PROTO_VERSION above.
-- PROTO_VERSION is the frame envelope version in the FG prefix: a
-- mismatch makes frames unparseable at ReceiveFrame, so it can never
-- carry a user-facing warning or a graceful pause. SYNC_PROTOCOL is
-- the plan-sync protocol level announced in the HELLO payload, bumped
-- only when sync message semantics change, so a mismatch can pause
-- sync gracefully while presence continues. A partner whose HELLO
-- carries no sp field predates this announcement and reads as
-- protocol 0. Protocol 2 (fix pass 24, F07): the quest-log wire
-- format now carries isFailed per entry and finished per
-- objective; a protocol 1 peer encodes neither, so mixed builds
-- must pause instead of silently diverging on failed quests.
-- Protocol 3 canonicalizes Off and batches dungeon preset updates.
-- Protocol 4 (fix pass 29): pin order travels on the wire (a PINS
-- delta carries the full ordered pin list) and HashState encodes
-- pins in list order, because the Planner consumes pinnedStops in
-- list order. A protocol 3 peer diffs and hashes pins as a set,
-- so two mixed seats could hold different pin orders while both
-- reported Synced; mixed builds must pause instead.
-- Protocol 5 (fix pass 50, V4): the SNAPSHOT payload carries the
-- sender's gate facts (professions, professionsComplete,
-- reputations, knownSpells, knownSpellsComplete), so the
-- receiving seat evaluates per-seat eligibility from the same
-- facts the sender used. A protocol 4 peer's snapshots carry none
-- of the five, so its records silently plan gated quests as
-- unresolved on the receiving seat; mixed builds must pause
-- instead of planning the canonical seat from different facts.
-- Fix pass 57: protocol 6 adds player xp, xpMax, and restedXp to
-- SNAPSHOT and adds an XP delta so both Duo seats compute identical
-- ding-aware turn-in and Rested XP plans.
PartySync.SYNC_PROTOCOL = 6
PartySync.CHUNK_LIMIT = 190
PartySync.HEARTBEAT_INTERVAL = 30
PartySync.STALE_TIMEOUT = 60
PartySync.POSITION_MIN_INTERVAL = 5
PartySync.POSITION_MIN_YARDS = 10
PartySync.YARDS_PER_UNIT = 10
PartySync.RESYNC_COOLDOWN = 15

local sessionCounter = 0

local function stripRealm(name)
  if name == nil then return nil end
  local dash = string.find(name, "-", 1, true)
  if dash then
    return string.sub(name, 1, dash - 1)
  end
  return name
end
PartySync.StripRealm = stripRealm

local function generateSessionId(name)
  sessionCounter = sessionCounter + 1
  local h = 0
  -- Reload uniqueness (fix pass 50, V3): the counter restarts at
  -- every load, so name plus counter alone reproduced the
  -- identical id after a /reload, and the partner dropped the
  -- fresh session's frames as STALE_SEQ forever. The seed also
  -- mixes the wall clock and the UI clock, which differ across
  -- loads even within the same second, so a regenerated id never
  -- collides with the pre-reload one.
  -- Live fix (Nov 25 playtest): the seed originally read os.time
  -- and os.clock, but the client's Lua environment restricts the
  -- os library and indexing it crashed every recompute in the
  -- real client; the desktop harness has a full os library, so
  -- no suite saw it. time() and GetTime() are client globals.
  -- Both are guarded, in the codebase's existing style, so a
  -- missing source degrades the seed instead of raising.
  local epoch = (type(time) == "function" and time()) or 0
  local uiSeconds = (type(GetTime) == "function" and GetTime()) or 0
  local seed = tostring(name or "party") .. ":" .. tostring(sessionCounter)
    .. ":" .. tostring(epoch) .. ":" .. tostring(uiSeconds)
  for i = 1, #seed do
    h = (h * 33 + string.byte(seed, i)) % 4294967296
  end
  return string.format("s%x-%d", h % 65536, sessionCounter)
end
PartySync.GenerateSessionId = generateSessionId

-- ---------------------------------------------------------------------------
-- Compact deterministic codec + 255-byte addon-message chunker
-- ---------------------------------------------------------------------------

local function escapeField(s)
  return tostring(s)
    :gsub("%%", "%%25")
    :gsub("|", "%%7C")
    :gsub(";", "%%3B")
    :gsub(",", "%%2C")
    :gsub("=", "%%3D")
    :gsub(":", "%%3A")
end

local function unescapeField(s)
  return tostring(s)
    :gsub("%%3A", ":")
    :gsub("%%3D", "=")
    :gsub("%%2C", ",")
    :gsub("%%3B", ";")
    :gsub("%%7C", "|")
    :gsub("%%25", "%%")
end

local function splitBy(str, sep)
  local out = {}
  local start = 1
  while true do
    local pos = string.find(str, sep, start, true)
    if not pos then
      out[#out + 1] = string.sub(str, start)
      break
    end
    out[#out + 1] = string.sub(str, start, pos - 1)
    start = pos + #sep
  end
  return out
end

local function sortedNumKeys(set)
  local keys = {}
  if set then
    for k, v in pairs(set) do
      if v then
        local n = tonumber(k)
        if n then keys[#keys + 1] = n end
      end
    end
  end
  table.sort(keys)
  return keys
end

--- Compact range encoding for completed quest IDs: {1,2,3,7,9,10} -> "1-3,7,9-10".
function PartySync.EncodeIdRanges(set)
  local keys = sortedNumKeys(set)
  if #keys == 0 then return "" end
  local ranges = {}
  local rStart = keys[1]
  local rEnd = keys[1]
  for i = 2, #keys do
    if keys[i] == rEnd + 1 then
      rEnd = keys[i]
    else
      if rStart == rEnd then
        ranges[#ranges + 1] = tostring(rStart)
      else
        ranges[#ranges + 1] = tostring(rStart) .. "-" .. tostring(rEnd)
      end
      rStart = keys[i]
      rEnd = keys[i]
    end
  end
  if rStart == rEnd then
    ranges[#ranges + 1] = tostring(rStart)
  else
    ranges[#ranges + 1] = tostring(rStart) .. "-" .. tostring(rEnd)
  end
  return table.concat(ranges, ",")
end

function PartySync.DecodeIdRanges(str)
  local out = {}
  if str == nil or str == "" then return out end
  local parts = splitBy(str, ",")
  for i = 1, #parts do
    local part = parts[i]
    local a, b = string.match(part, "^(%d+)%-(%d+)$")
    if a and b then
      local na, nb = tonumber(a), tonumber(b)
      if na and nb and nb >= na and (nb - na) <= 10000 then
        for id = na, nb do out[id] = true end
      end
    else
      local n = tonumber(part)
      if n then out[n] = true end
    end
  end
  return out
end

-- Generic string-key set codec (flight path node IDs and similar).
-- Keys are deduplicated by their string form: a decoded set carries
-- both the string and numeric form of a numeric key (decodeKeySet),
-- and encoding it must produce the same string as the sender's
-- single-form set or hashes over the set could never agree.
local function encodeKeySet(set)
  if set == nil then return "" end
  local keys = {}
  local seen = {}
  for k, v in pairs(set) do
    if v then
      local s = tostring(k)
      if not seen[s] then
        seen[s] = true
        keys[#keys + 1] = s
      end
    end
  end
  table.sort(keys)
  local out = {}
  for i = 1, #keys do out[#out + 1] = escapeField(keys[i]) end
  return table.concat(out, ",")
end

local function decodeKeySet(str)
  local out = {}
  if str == nil or str == "" then return out end
  local parts = splitBy(str, ",")
  for i = 1, #parts do
    local k = unescapeField(parts[i])
    if k ~= "" then
      out[k] = true
      local n = tonumber(k)
      if n then out[n] = true end
    end
  end
  return out
end

local function encodeIdList(list)
  if list == nil or #list == 0 then return "" end
  local out = {}
  for i = 1, #list do out[#out + 1] = tostring(list[i]) end
  return table.concat(out, ",")
end

local function decodeIdList(str)
  local out = {}
  if str == nil or str == "" then return out end
  local parts = splitBy(str, ",")
  for i = 1, #parts do
    local n = tonumber(parts[i])
    if n then out[#out + 1] = n end
  end
  return out
end

local function encodeQuestLog(log)
  if log == nil or #log == 0 then return "" end
  local entries = {}
  for i = 1, #log do
    local q = log[i]
    local objs = q.objectives or {}
    local oParts = {}
    for j = 1, #objs do
      local o = objs[j]
      oParts[#oParts + 1] = tostring(o.have or 0) .. ":" .. tostring(o.need or 0)
        .. ":" .. (o.finished and "1" or "0")
    end
    entries[#entries + 1] = table.concat({
      tostring(q.questId or 0),
      q.readyToTurnIn and "1" or "0",
      table.concat(oParts, "/"),
      q.isFailed and "1" or "0",
    }, "~")
  end
  return table.concat(entries, ",")
end

-- The wire carries quest IDs, objective counts, and the failed /
-- finished flags (protocol 2, fix pass 24 F07). Decoded entries
-- deliberately carry no title or objective text: nothing may fabricate
-- partner quest titles the partner never shared (plan 1.7 party display).
local function decodeQuestLog(str)
  local out = {}
  if str == nil or str == "" then return out end
  local entries = splitBy(str, ",")
  for i = 1, #entries do
    local fields = splitBy(entries[i], "~")
    local qid = tonumber(fields[1])
    if qid then
      local ready = fields[2] == "1"
      local objs = {}
      if fields[3] and fields[3] ~= "" then
        local oParts = splitBy(fields[3], "/")
        for j = 1, #oParts do
          local h, n, f = string.match(oParts[j], "^(%d+):(%d+):?(%d*)$")
          objs[#objs + 1] = {
            have = tonumber(h) or 0,
            need = tonumber(n) or 0,
            finished = f == "1",
          }
        end
      end
      out[#out + 1] = {
        questId = qid,
        readyToTurnIn = ready,
        isFailed = fields[4] == "1",
        objectives = objs,
      }
    end
  end
  return out
end

local function encodeModes(modes)
  if modes == nil then return "" end
  local keys = {}
  for k, mode in pairs(modes) do
    if mode ~= "Off" then keys[#keys + 1] = k end
  end
  table.sort(keys)
  local out = {}
  for i = 1, #keys do
    local k = keys[i]
    out[#out + 1] = escapeField(k) .. ":" .. escapeField(modes[k])
  end
  return table.concat(out, ",")
end

local function decodeModes(str)
  local out = {}
  if str == nil or str == "" then return out end
  local parts = splitBy(str, ",")
  for i = 1, #parts do
    local k, v = string.match(parts[i], "^([^:]+):(.+)$")
    if k and v and v ~= "Off" then out[unescapeField(k)] = unescapeField(v) end
  end
  return out
end

-- Numeric map codec (fix pass 50, V4): professions (skill id to
-- rank) and reputations (faction id to standing) travel in the
-- SNAPSHOT payload as sorted "id:value" entries. Keys and values
-- are plain numbers, so no escaping is needed; a malformed entry
-- decodes to nothing rather than a fabricated rank.
local function encodeNumMap(map)
  if map == nil then return "" end
  local entries = {}
  for k, v in pairs(map) do
    local nk, nv = tonumber(k), tonumber(v)
    if nk ~= nil and nv ~= nil then
      entries[#entries + 1] = { key = nk, value = nv }
    end
  end
  table.sort(entries, function(a, b) return a.key < b.key end)
  local out = {}
  for i = 1, #entries do
    out[#out + 1] = tostring(entries[i].key) .. ":" .. tostring(entries[i].value)
  end
  return table.concat(out, ",")
end

local function decodeNumMap(str)
  local out = {}
  if str == nil or str == "" then return out end
  local parts = splitBy(str, ",")
  for i = 1, #parts do
    local k, v = string.match(parts[i], "^([^:]+):([^:]+)$")
    local nk, nv = tonumber(k), tonumber(v)
    if nk ~= nil and nv ~= nil then out[nk] = nv end
  end
  return out
end

-- Boolean map codec (Gemini pass B round 2): the spell
-- usability map travels as a numeric 1/0 map through the
-- codec above. Unlike the numeric codec, the nil shape is
-- load-bearing: an ABSENT payload key means the sender
-- never captured the usability dimension, and the receiver
-- keeps nil (dimension not captured), while a present key,
-- even an empty one, decodes to a captured map. Callers
-- therefore guard on the payload key's presence rather than
-- routing nil through decodeBoolMap.
local function encodeBoolMap(map)
  if map == nil then return "" end
  local numeric = {}
  for k, v in pairs(map) do
    if type(v) == "boolean" then
      numeric[k] = v and 1 or 0
    end
  end
  return encodeNumMap(numeric)
end

local function decodeBoolMap(str)
  if str == nil then return nil end
  local numeric = decodeNumMap(str)
  local out = {}
  for k, v in pairs(numeric) do
    out[k] = v ~= 0
  end
  return out
end

-- runIntent codec: a dungeonId -> true map, carried as sorted
-- "key:1" entries (only true intents cross the wire).
local function encodeIntent(intent)
  if intent == nil then return "" end
  local keys, seen = {}, {}
  for k, v in pairs(intent) do
    if v then
      local ks = tostring(k)
      if not seen[ks] then
        seen[ks] = true
        keys[#keys + 1] = ks
      end
    end
  end
  table.sort(keys)
  local out = {}
  for i = 1, #keys do out[#out + 1] = escapeField(keys[i]) .. ":1" end
  return table.concat(out, ",")
end

local function decodeIntent(str)
  local out = {}
  if str == nil or str == "" then return out end
  local parts = splitBy(str, ",")
  for i = 1, #parts do
    local k, v = string.match(parts[i], "^([^:]+):(.+)$")
    if k and v == "1" then
      local key = unescapeField(k)
      out[key] = true
      local n = tonumber(key)
      if n then out[n] = true end
    end
  end
  return out
end

-- Hearthstone location codec: "zoneId:x:y" with two-decimal coords,
-- or the empty string when no location is bound.
local function encodeHearthLoc(loc)
  if loc == nil or loc.zoneId == nil then return "" end
  return tostring(loc.zoneId) .. ":" .. string.format("%.2f", loc.x or 0)
    .. ":" .. string.format("%.2f", loc.y or 0)
end

local function decodeHearthLoc(str)
  if str == nil or str == "" then return nil end
  local z, x, y = string.match(str, "^([^:]+):([^:]+):([^:]+)$")
  if z == nil then return nil end
  return { zoneId = tonumber(z), x = tonumber(x), y = tonumber(y) }
end

-- Tri-state wire decode for hearthAvailable (fix pass 9 Wave C,
-- F10): "1" is true, "0" is false, anything else or absent is nil
-- (unknown). Written as an explicit three-way decode because the
-- and/or idiom cannot produce false: `cond and false or nil`
-- evaluates the false middle term and falls through to nil, which
-- collapsed "hearth unavailable" into "hearth unknown" on the
-- receiving seat.
local function decodeTriState(s)
  if s == "1" then return true end
  if s == "0" then return false end
  return nil
end

--- CHECKSUM composition per plan 1.7: completedQuests plus questLog plus
--- dungeonModes, extended in fix pass 8 (party M4) with the canonical
--- planning facts both seats must share: hearthAvailable,
--- hearthCooldownSeconds, hearthstoneLocation, and runIntent, and in
--- fix pass 9 Wave C (F09) with pinnedStops, skippedStops, and
--- flightPaths: a checksum blind to those three inputs reported a
--- match while the seats held different route inputs indefinitely.
--- Level and current zone are deliberately excluded so position or
--- level churn cannot manufacture a mismatch on identical quest state.
--- Pins are encoded as an ordered list, not a set (fix pass 29):
--- the Planner's pin-first loop consumes pinnedStops in list
--- order, so a checksum blind to pin order reported a match while
--- the seats committed different step sequences.
function PartySync.HashState(snapshot)
  if snapshot == nil then return "00000000" end
  local comp = PartySync.EncodeIdRanges(snapshot.completedQuests)
  local log = encodeQuestLog(snapshot.questLog)
  local modes = encodeModes(snapshot.dungeonModes)
  local hearth = table.concat({
    tostring(snapshot.hearthAvailable),
    tostring(snapshot.hearthCooldownSeconds),
    encodeHearthLoc(snapshot.hearthstoneLocation),
  }, ",")
  local intent = encodeIntent(snapshot.runIntent)
  local pins = encodeIdList(snapshot.pinnedStops)
  local skips = PartySync.EncodeIdRanges(snapshot.skippedStops)
  local flights = encodeKeySet(snapshot.flightPaths)
  local str = table.concat(
    { comp, log, modes, hearth, intent, pins, skips, flights }, "|")
  local h = 0
  for i = 1, #str do
    h = (h * 33 + string.byte(str, i)) % 4294967296
  end
  return string.format("%08x", h)
end

-- Spell readiness digest (publication contract DR4-06):
-- the two-character-per-spell availability alphabet the
-- FACTS trigger compares (cooldown state, then usability
-- state, over the seat's known spells). One definition,
-- shared by the SendDelta FACTS trigger and the
-- ProjectionHash below, so the digest the trigger
-- publishes on is the digest the projection attests.
local function readinessDigestOf(rec)
  local spells = rec ~= nil and rec.knownSpells or nil
  if type(spells) ~= "table" then return "" end
  local cds = rec.spellCooldownSeconds
  local usable = rec.spellUsable
  local ids = {}
  for id, known in pairs(spells) do
    if known == true then ids[#ids + 1] = id end
  end
  table.sort(ids, function(x, y)
    return tostring(x) < tostring(y)
  end)
  local parts = {}
  for i = 1, #ids do
    local id = ids[i]
    local cd = "K"
    if cds ~= nil then
      if cds[id] == 0 then
        cd = "R"
      elseif type(cds[id]) == "number" and cds[id] > 0 then
        cd = "C"
      else
        cd = "U"
      end
    end
    local use = "K"
    if usable ~= nil then
      if usable[id] == true then
        use = "R"
      elseif usable[id] == false then
        use = "D"
      else
        use = "U"
      end
    end
    parts[#parts + 1] = tostring(id) .. cd .. use
  end
  return table.concat(parts, ",")
end

--- Projection hash (publication contract D4): a NEW hash
--- over exactly the planning projection (design D3), the
--- record of one seat that planning consumes. HashState
--- above is untouched and keeps its legacy meaning (the
--- DELTA verify hash and the CHECKSUM resync trigger);
--- this hash is the revision and integrity instrument:
--- CHECKSUM carries it beside the legacy hash, PLAN_COMMIT
--- provenance quotes it, and the sender's revision
--- bookkeeping compares it against the last published
--- projection. Components, in fixed order: identity
--- (name, class, faction, race), level, zoneId, the raw
--- XP triple, the completed set, the quest log entries,
--- the hearth trio, flight paths, dungeon modes, run
--- intent, pinned stops in list order, skipped stops, and
--- the gate facts (professions with its completeness
--- flag, reputations, known spells with its completeness
--- flag), then spell readiness in digest form (DR4-06)
--- and the completion-history confidence flag.
--- Canonicalization rules, named once: set and map
--- components encode through the sorted wire encoders, so
--- insertion order never matters; an absent component and
--- an empty one are the same projection (every encoder
--- maps both to the empty string); a nil scalar encodes
--- as the empty field, distinct from every present value.
--- Raw coordinates are NOT components (D5: zone is
--- projection, coordinates are sampling), and neither are
--- stateVersion or any source-observation metadata: those
--- name observations, not the projected contents.
function PartySync.ProjectionHash(record)
  if type(record) ~= "table" then return nil end
  local function scalar(v)
    if v == nil then return "" end
    return tostring(v)
  end
  local function tri(v)
    if v == true then return "1" end
    if v == false then return "0" end
    return ""
  end
  local parts = {
    "fgproj1",
    scalar(record.name), scalar(record.class),
    scalar(record.faction), scalar(record.race),
    scalar(record.level), scalar(record.zoneId),
    scalar(record.xp), scalar(record.xpMax),
    scalar(record.restedXp),
    PartySync.EncodeIdRanges(record.completedQuests),
    encodeQuestLog(record.questLog),
    tri(record.hearthAvailable),
    scalar(record.hearthCooldownSeconds),
    encodeHearthLoc(record.hearthstoneLocation),
    encodeKeySet(record.flightPaths),
    encodeModes(record.dungeonModes),
    encodeIntent(record.runIntent),
    encodeIdList(record.pinnedStops),
    PartySync.EncodeIdRanges(record.skippedStops),
    encodeNumMap(record.professions),
    tri(record.professionsComplete),
    encodeNumMap(record.reputations),
    PartySync.EncodeIdRanges(record.knownSpells),
    tri(record.knownSpellsComplete),
    readinessDigestOf(record),
    tri(record.completedHistoryPartial),
  }
  local canonical = table.concat(parts, "\n")
  local h = 5381
  for i = 1, #canonical do
    h = (h * 33 + string.byte(canonical, i)) % 4294967296
  end
  return string.format("%08x", h)
end

local function serializeKV(tbl)
  local keys = {}
  for k in pairs(tbl) do keys[#keys + 1] = k end
  table.sort(keys)
  local parts = {}
  for i = 1, #keys do
    local k = keys[i]
    if tbl[k] ~= nil then
      parts[#parts + 1] = k .. "=" .. escapeField(tbl[k])
    end
  end
  return table.concat(parts, ";")
end

local function deserializeKV(body)
  local out = {}
  if body == nil or body == "" then return out end
  local parts = splitBy(body, ";")
  for i = 1, #parts do
    local eq = string.find(parts[i], "=", 1, true)
    if eq then
      local k = string.sub(parts[i], 1, eq - 1)
      local v = unescapeField(string.sub(parts[i], eq + 1))
      out[k] = v
    end
  end
  return out
end

--- Frame layout, fields in spec order: protocolVersion, messageType,
--- senderName, sequenceNumber, sessionId, part/total, payload chunk.
function PartySync.ChunkMessage(msgType, seq, payloadStr, sessionId, senderName)
  local data = payloadStr or ""
  local totalLen = #data
  local limit = PartySync.CHUNK_LIMIT
  local totalParts = math.max(1, math.ceil(totalLen / limit))
  local frames = {}
  for p = 1, totalParts do
    local sIdx = (p - 1) * limit + 1
    local eIdx = math.min(totalLen, p * limit)
    local slice = string.sub(data, sIdx, eIdx)
    frames[#frames + 1] = string.format("FG%d|%s|%s|%d|%s|%d/%d|%s",
      PartySync.PROTO_VERSION, msgType, tostring(senderName or ""),
      seq, tostring(sessionId or ""), p, totalParts, slice)
  end
  return frames
end

-- ---------------------------------------------------------------------------
-- Session State & Protocol Handler
-- ---------------------------------------------------------------------------

local function clearSyncState(session)
  session.partnerState = nil
  session.partnerHello = nil
  session.partnerPlanHash = nil
  session.partnerDataVersion = nil
  session.partnerTuningVersion = nil
  session.partnerSyncProto = nil
  session.helloKickSent = nil
  session.helloSent = nil
  session.snapshotReplyOwed = nil
  session.partnerBuildVersion = nil
  session.partnerPresence = nil
  session.lastBroadcastPlanHash = nil
  session.lastSentSnapshot = nil
  session.lastSentRecord = nil
  session.shadowState = nil
  session.shadowHash = nil
  session.reassembly = {}
  session.pendingDelta = nil
  session.pendingPosition = nil
  session.lastPositionSent = nil
  session.lastPositionDeltaAt = -999
  session.lastResyncAt = -999
  session.resyncCount = 0
  session.lastSeenPartnerAt = nil
  session.connectingSince = nil
  session.lastSeenSeq = 0
  -- The cleared identity retires (DR-R4-06): its delayed
  -- frames stay refused for the life of this session.
  if session.remoteSessionId ~= nil then
    session.retiredSessionIds = session.retiredSessionIds or {}
    session.retiredSessionIds[session.remoteSessionId] = true
  end
  session.remoteSessionId = nil
  session.lastAppliedSnapshotVersion = 0
  session.snapshotCounter = 0
  session.needsPlanCommit = false
  session.staleHorizonChanges = 0
  session.missingPickupWarned = {}
  session.partnerPositionHistory = {}
  session.partnerTimedOut = false
  session.lastReconciliation = nil
  -- Generation staging (round 3, W3) belongs to the old
  -- session's publication stream; a cleared session stages
  -- nothing for its successor.
  session.srcStageLog = nil
  session.srcStageCompleted = nil
  -- The revision stage (Stage S3) likewise dies with the
  -- cleared session: it shadows a record that no longer
  -- exists.
  session.projectionStage = nil
  -- Source awareness (round 5) is likewise a property of
  -- this session's publication stream, recorded per source
  -- from verified publications only; a cleared session
  -- remembers no peer as source-aware.
  session.srcAwareLog = nil
  session.srcAwareCompleted = nil
  -- Publication contract bookkeeping (corrective pass 5):
  -- the receiver-side capability and revision records
  -- describe the cleared partner session and die with it,
  -- and the sender-side published-projection hash names a
  -- diff baseline this clear just discarded. The revision
  -- counters themselves are this session's own, keyed to
  -- its own session identity, which a clear does not
  -- change: they stay monotonic (D16). The
  -- retired-identity set deliberately survives (above).
  session.partnerPlanRevCap = nil
  session.partnerPhashCap = nil
  session.announcedPartnerRev = nil
  session.incorporatedPartnerRev = nil
  session.lastCommitProvenance = nil
  session.lastPublishedProjectionHash = nil
  session.revCarrierTotal = nil
  session.projectionDiverged = false
  session.publicationCycle = nil
end

-- Generation completion staging (round 3, W3 and C3;
-- round 4, X1, X2, D1, D3).
-- A source generation whose update spans several row
-- deltas is incorporated on the receiver only when its
-- explicit completion boundary is reached: the sender
-- annotates every carrier with the number of carriers the
-- generation has in its publication cycle (logN and compN
-- payload keys), and this helper counts applied carriers
-- of the staged generation. Until the count reaches the
-- total, the record keeps the PREVIOUS published
-- generation and trust status, and the record carries a
-- staged marker (logSrcStaged or completedSrcStaged) that
-- State reads to keep serving the previous complete
-- observation. Completion is never inferred from an empty
-- receive queue, queue drainage, frame timing, or the
-- coalescing window: only the carrier count against the
-- carried total publishes. Returns true when the
-- generation is published (or was already the published
-- one, unchanged), false while it is still staging.
--
-- Preservation (round 4, X1 and D1): when staging begins,
-- the stage captures the source's pre-generation
-- contents: the preContents the caller passes, taken
-- from the pre-application record backup before this
-- carrier's change was applied (the DELTA is applied
-- before this helper runs, so the live record no longer
-- holds them), or the preserved contents of the stage it
-- supersedes, which are the same last complete
-- observation. The staged marker carries those contents
-- (its prev field), and State serves them for as long as
-- the generation is staged, so a partially applied
-- generation has no planning presence at all, including
-- on the first build of a session, where no previous
-- snapshot exists to restore from.
--
-- Validation and consistency (round 4, X2 and D3): the
-- caller judges the carrier's metadata (valid): a
-- nonempty session identity, an integral non-negative
-- generation, a recognized trust status, a positive
-- integer carrier total, and a hash on the frame that
-- verified. An invalid carrier poisons the staged
-- generation: it degrades (the marker's degraded field)
-- and never publishes. Within one staged publication the
-- established values are the generation's own: a carrier
-- whose session or trust status disagrees neither
-- mutates the stage nor counts toward publication (a
-- status change publishes in a separate cycle), and a
-- carrier whose total contradicts the established total
-- is malformed metadata and poisons the stage.
local function stageSourceGeneration(session, record, source,
    gen, status, total, sid, preContents, valid)
  local genField = source == "log" and "logSrcGen" or "completedSrcGen"
  local statusField = source == "log" and "logSrcStatus"
    or "completedSrcStatus"
  local sessionField = source == "log" and "logSrcSession"
    or "completedSrcSession"
  local stagedField = source == "log" and "logSrcStaged"
    or "completedSrcStaged"
  local stageKey = source == "log" and "srcStageLog"
    or "srcStageCompleted"
  local awareKey = source == "log" and "srcAwareLog"
    or "srcAwareCompleted"
  if valid and gen ~= nil and record[genField] == gen
      and record[statusField] == status
      and record[sessionField] == sid
      and record[stagedField] == nil then
    -- The published generation, republished unchanged:
    -- not a new observation, and nothing to stage. The
    -- verified republication still records the peer as
    -- source-aware for this source in this session
    -- (round 5): awareness is tracked from verified
    -- publications only.
    session[stageKey] = nil
    session[awareKey] = sid
    return true
  end
  local stage = session[stageKey]
  if stage == nil or stage.gen ~= gen then
    local preserved = preContents
    if stage ~= nil and stage.preserved ~= nil then
      preserved = stage.preserved
    end
    stage = { gen = gen, session = sid, status = status,
      total = total, count = 0, preserved = preserved,
      poisoned = false }
    session[stageKey] = stage
  else
    if sid ~= stage.session or status ~= stage.status then
      return false
    end
    if total ~= stage.total then
      stage.poisoned = true
      record[stagedField] = {
        gen = stage.gen, status = stage.status,
        prev = stage.preserved, degraded = true,
      }
      return false
    end
  end
  if not valid or stage.poisoned then
    stage.poisoned = true
    record[stagedField] = {
      gen = stage.gen, status = stage.status,
      prev = stage.preserved, degraded = true,
    }
    return false
  end
  stage.count = stage.count + 1
  if stage.count >= (stage.total or 1) then
    record[sessionField] = sid
    record[genField] = gen
    record[statusField] = status
    record[stagedField] = nil
    session[stageKey] = nil
    -- Publication at the completion boundary is a
    -- verified incorporation: the peer is source-aware
    -- for this source in this session from here on
    -- (round 5).
    session[awareKey] = sid
    return true
  end
  record[stagedField] = {
    gen = stage.gen, status = stage.status,
    prev = stage.preserved,
  }
  return false
end

-- Source identity resolution on the SNAPSHOT path
-- (round 5). Round 4 gave the DELTA path verified
-- publication: a generation-bearing delta whose metadata
-- is unverified or malformed degrades the source and
-- never publishes. The SNAPSHOT path verified its carried
-- hash only when one was present and then stamped the
-- payload's generations and statuses directly, so atomic
-- publication was not verified publication. This helper
-- applies the same classification the DELTA path uses:
--
-- A frame is source-bearing for a source when it carries
-- that source's generation key; a trust status without a
-- generation is the legacy surface (round 4, X2). A
-- source-bearing frame's metadata is verified when the
-- frame's hash is present and verified (the caller
-- passes hashVerified: on this path a present hash has
-- already matched the record above, and a mismatch has
-- already returned), the session identity is nonempty,
-- the generation is an integral non-negative number, and
-- the trust status is recognized. Verified metadata
-- incorporates exactly as before and records the peer as
-- source-aware for the source, scoped to the session
-- identity. Unverified or malformed metadata
-- incorporates no identity: the contents still plan, but
-- the source stamps degraded, so no destructive verdict
-- can use it.
--
-- A frame that is not source-bearing for a source is
-- judged against the peer's session awareness: a
-- snapshot restates both sources whole, so omission by a
-- peer that already established source-generation
-- support in this session degrades the source rather
-- than silently reading as legacy. A peer that never
-- supplied source generations keeps the legacy treatment
-- exactly: the carried trust status (often nil) stands
-- as it always has. Returns the generation and status to
-- stamp on the new record.
local function resolveSnapshotSource(session, source,
    genRaw, trustRaw, hashVerified, sid)
  local awareKey = source == "log" and "srcAwareLog"
    or "srcAwareCompleted"
  if genRaw == nil then
    if sid ~= nil and sid ~= ""
        and session[awareKey] == sid then
      return nil, "degraded"
    end
    return nil, trustRaw
  end
  local gen = tonumber(genRaw)
  local verified = hashVerified
    and sid ~= nil and sid ~= ""
    and gen ~= nil and gen >= 0
    and gen == math.floor(gen)
    and (trustRaw == "trusted" or trustRaw == "degraded"
      or trustRaw == "unavailable")
  if not verified then
    return nil, "degraded"
  end
  session[awareKey] = sid
  return gen, trustRaw
end

-- Append a partner position to the session history (A11 movement
-- condition, fix pass 8 party L1). Consecutive duplicates collapse;
-- the history is capped so a long session cannot grow it without
-- bound. Entries are { zoneId, x, y, at }.
local function recordPartnerPosition(session, zoneId, x, y, now)
  if session == nil or zoneId == nil or x == nil or y == nil then return end
  session.partnerPositionHistory = session.partnerPositionHistory or {}
  local hist = session.partnerPositionHistory
  local last = hist[#hist]
  if last ~= nil and last.zoneId == zoneId and last.x == x and last.y == y then
    last.at = now or last.at
    return
  end
  hist[#hist + 1] = { zoneId = zoneId, x = x, y = y, at = now }
  while #hist > 32 do table.remove(hist, 1) end
end
PartySync.RecordPartnerPosition = recordPartnerPosition

-- Engagement gate (fix pass 9 Wave C refinement, owner ruling:
-- no default or fallback partner). A session may engage in duo
-- sync ONLY when a partner the player explicitly picked is
-- configured on it: a name supplied at construction from the
-- persisted ForeverGuideCharDB.partnerName, or set later through
-- SetPartner (the pairing offer click or /fg sync <name>). An
-- unset partner, an empty partner, or the local player's own name
-- never engages, and every send, handshake, and receive path below
-- consults this gate before it can move the session out of solo.
local function hasPickedPartner(session)
  if session == nil then return false end
  local p = session.configuredPartnerName or session.partnerName
  if p == nil or p == "" then return false end
  if p == stripRealm(session.myName) then return false end
  return true
end
PartySync.HasPickedPartner = hasPickedPartner

function PartySync.NewSession(opts)
  opts = opts or {}
  -- No default local name either: an unset opts.myName stays nil
  -- rather than resolving to a fixed player name.
  local cleanMe = stripRealm(opts.myName)
  -- No default partner (fix pass 9 Wave C, F08): an unset
  -- opts.partnerName means the session has NO configured partner
  -- (nil), never a hardcoded name. A hardcoded default resolved to
  -- the local player herself on the partner character's own client,
  -- which made pairing with anyone else impossible there.
  local cleanPartner = stripRealm(opts.partnerName)
  local cleanLeader = stripRealm(opts.partyLeaderName)
  local session = {
    myName = cleanMe,
    partnerName = cleanPartner,
    configuredPartnerName = cleanPartner,
    dataVersion = opts.dataVersion or "unknown",
    buildVersion = opts.buildVersion or "unknown",
    tuningVersion = opts.tuningVersion or "unknown",
    -- No default faction either (fix pass 30, deep review 4
    -- lens 5 L5-01): an unset opts.faction stays nil rather than
    -- resolving to "Alliance". The session faction comes from
    -- ApiCompat.GetPlayerState through Init, and a failed faction
    -- read there is an unknown, not an Alliance player; inventing
    -- one here would re-fabricate exactly what the adapter now
    -- refuses to invent. The HELLO faction gate below only fires
    -- when both sides actually know their faction.
    faction = opts.faction,
    isPartyLeader = opts.isPartyLeader == true,
    partyLeaderName = cleanLeader,
    seq = 0,
    sessionId = opts.sessionId or generateSessionId(cleanMe),
    remoteSessionId = nil,
    lastSeenSeq = 0,
    lastAppliedSnapshotVersion = 0,
    snapshotCounter = 0,
    -- solo | connecting | synced | stale | version_mismatch |
    -- faction_mismatch | stale_fallback | protocol_mismatch
    status = "solo",
    statusMessage = "Solo mode",
    lastSeenPartnerAt = nil,
    connectingSince = nil,
    lastHeartbeatSentAt = -999,
    lastDeltaSentAt = -999,
    lastPositionDeltaAt = -999,
    lastPositionSent = nil,
    lastResyncAt = -999,
    lastBroadcastPlanHash = nil,
    lastSentSnapshot = nil,
    shadowState = nil,
    shadowHash = nil,
    partnerHello = nil,
    partnerState = nil,
    partnerPlanHash = nil,
    partnerDataVersion = nil,
    partnerTuningVersion = nil,
    partnerSyncProto = nil,
    partnerBuildVersion = nil,
    partnerPresence = nil,
    localPlanHash = nil,
    leader = cleanMe,
    lastLeader = nil,
    needsPlanCommit = false,
    staleHorizonChanges = 0,
    missingPickupWarned = {},
    partnerPositionHistory = {},
    partnerTimedOut = false,
    lastReconciliation = nil,
    reassembly = {},
    unpairedAnnouncements = {},
    partyRoster = nil,
    pendingDelta = nil,
    pendingPosition = nil,
    resyncCount = 0,
    -- Publication contract bookkeeping (design D2, D9,
    -- D16): the sender side counts its own planning
    -- revisions (currentRevision is the latest published
    -- one; lastPublishedProjectionHash is the projection
    -- it names; revCarrierTotal preserves an incompletely
    -- published revision's carrier total for its retry;
    -- projectionDiverged marks a partial publication the
    -- next SendDelta heals with a full snapshot). The
    -- receiver side records the partner's announced
    -- capabilities, the highest revision the partner has
    -- announced (announcedPartnerRev), the highest it has
    -- incorporated whole (incorporatedPartnerRev), and
    -- the last PLAN_COMMIT provenance (audit data, D18).
    currentRevision = 0,
    lastPublishedRevision = 0,
    lastPublishedProjectionHash = nil,
    revCarrierTotal = nil,
    projectionDiverged = false,
    publicationCycle = nil,
    partnerPlanRevCap = nil,
    partnerPhashCap = nil,
    announcedPartnerRev = nil,
    incorporatedPartnerRev = nil,
    lastCommitProvenance = nil,
    -- Revision stage (contract D15, Stage S3): the shadow
    -- record a not-yet-complete revision is staging on,
    -- with its revision, carrier total, and carrier count.
    -- Nil whenever no revision is mid-incorporation; the
    -- live partner record is never the stage.
    projectionStage = nil,
    -- Retired partner session identities (DR-R4-06): ids
    -- this session has rotated away from or cleared. A
    -- frame carrying one is a delayed frame from a dead
    -- session and is refused before any state moves.
    retiredSessionIds = {},
    -- function(frame, whisperTargetOrNil); returning false means
    -- the transport refused the frame (the ApiCompat contract
    -- Init forwards). Any other return, including nil, means the
    -- transport accepted it.
    sendFn = opts.sendFn,
  }
  return session
end

--- Configure the named partner for the duo overlay. Only messages whose
--- transport sender matches this name are ever applied to the session.
--- Returns true on success. An empty name is refused (false, "empty")
--- and selecting the local player's own name is refused (false,
--- "self"), both with no state change: a session whose partner is
--- itself can never pair (fix pass 9 Wave C, F08). Callers that face
--- the player (Init.ManualSync) turn the "self" refusal into a
--- visible message.
function PartySync.SetPartner(session, name)
  if session == nil then return false end
  local clean = stripRealm(name)
  if clean == nil or clean == "" then return false, "empty" end
  if clean == stripRealm(session.myName) then return false, "self" end
  if session.partnerName ~= clean then PartySync.Disconnect(session, false) end
  session.partnerName = clean
  session.configuredPartnerName = clean
  return true
end

-- Emit one message as its chunk frames. Returns the frames, or
-- nil when the transport refused a frame (sendFn returned
-- false): a partially delivered message is worse than none,
-- because callers advance their sent baselines on a non-nil
-- return, and an absorbed-but-unsent change diverges silently
-- until the next full snapshot (fix pass 29). The seq still
-- advances on a refused message; the partner reads the gap as a
-- lost frame and asks for a resync, which is the designed heal.
local function emitFrames(session, msgType, payloadTbl, target)
  session.seq = session.seq + 1
  local raw = serializeKV(payloadTbl)
  local frames = PartySync.ChunkMessage(msgType, session.seq, raw,
    session.sessionId, session.myName)
  if type(session.sendFn) == "function" then
    for i = 1, #frames do
      if session.sendFn(frames[i], target) == false then
        return nil
      end
    end
  end
  return frames
end

local function versionGateFails(session, payload)
  if payload == nil then return false end
  if payload.dataVersion ~= nil and payload.dataVersion ~= session.dataVersion then
    return true
  end
  if payload.tuningVersion ~= nil and payload.tuningVersion ~= session.tuningVersion then
    return true
  end
  return false
end

local function protocolGateFails(session)
  if session == nil then return false end
  local theirs = session.partnerSyncProto
  if theirs == nil then return false end
  return theirs ~= PartySync.SYNC_PROTOCOL
end

local function applyProtocolMismatch(session, pName)
  session.status = "protocol_mismatch"
  session.partnerState = nil
  local theirs = session.partnerSyncProto or 0
  if theirs < PartySync.SYNC_PROTOCOL then
    session.statusMessage = string.format(
      "%s is on an older ForeverGuide build. Duo sync is paused: ask %s to update ForeverGuide, and sync will resume on its own once both builds match.",
      pName or "Partner", pName or "Partner")
  else
    session.statusMessage = string.format(
      "Your ForeverGuide build is the older one. Update to ForeverGuide %s, and duo sync will resume on its own once both builds match.",
      tostring(session.partnerBuildVersion or "the latest build"))
  end
  return "PROTOCOL_MISMATCH"
end

local function applyVersionMismatch(session, pName, payload)
  session.status = "version_mismatch"
  session.partnerState = nil
  -- Tuning-only mismatch (fix pass 18, sync F12): when the data
  -- versions agree and only tuning differs, the message names
  -- tuning and its two values, instead of reporting identical
  -- data versions with no differing value in sight.
  -- Superseded in part by fix pass 32: the tuning/data
  -- distinction stays in the status, but the player message is
  -- unified across both branches, because the old message leaked
  -- raw version strings and named no fix.
  local dataDiffers = payload ~= nil and payload.dataVersion ~= nil
    and payload.dataVersion ~= session.dataVersion
  local tuningDiffers = payload ~= nil and payload.tuningVersion ~= nil
    and payload.tuningVersion ~= session.tuningVersion
  if tuningDiffers and not dataDiffers then
    session.statusMessage = string.format(
      "You and %s are running different ForeverGuide data, so duo sync is off. You are planning solo for now. Install the same ForeverGuide release on both computers to sync again.",
      pName or "Partner")
  else
    session.statusMessage = string.format(
      "You and %s are running different ForeverGuide data, so duo sync is off. You are planning solo for now. Install the same ForeverGuide release on both computers to sync again.",
      pName or "Partner")
  end
  return "VERSION_MISMATCH"
end

--- Record the party roster as Init last reported it (fix pass 18,
--- sync F3): a set of realm-stripped member names. The receive
--- path consults this set for state-bearing messages when it is
--- known (non-nil); a session whose roster was never reported
--- keeps the pre-fix-pass-18 behaviour, since a headless harness
--- has no roster to report. The local player is not a member of
--- their own roster list, and is not added here.
function PartySync.SetPartyRoster(session, names)
  if session == nil then return end
  local set = {}
  if names ~= nil then
    for i = 1, #names do
      local entry = names[i]
      local name = type(entry) == "table" and entry.name or entry
      local clean = stripRealm(name)
      if clean ~= nil and clean ~= "" then set[clean] = true end
    end
  end
  session.partyRoster = set
end

-- State-bearing message types for the HELLO-first and roster
-- gates (fix pass 18, sync F2/F3): everything that can move the
-- partner record or the plan, plus the RESYNC_REQUEST reply path.
-- A POSITION delta is display-only presence and is not state.
local function isStateBearing(msgType, payload)
  if msgType == "SNAPSHOT" or msgType == "PLAN_COMMIT"
      or msgType == "CHECKSUM" or msgType == "RESYNC_REQUEST" then
    return true
  end
  if msgType == "DELTA" then
    return payload == nil or payload.dtype ~= "POSITION"
  end
  return false
end

-- Reassembly hygiene (fix pass 18, sync F7): buffers older than
-- 30 s expire, and at most 32 buffers may be open at once (the
-- oldest are dropped first). Called from ReceiveFrame after a
-- buffer opens and from Tick, so a buffer whose remaining chunks
-- never arrive cannot outlive the session.
local REASSEMBLY_MAX_AGE = 30
local REASSEMBLY_MAX_BUFFERS = 32
local function pruneReassembly(session, now)
  if session == nil or session.reassembly == nil then return end
  if now ~= nil then
    for key, buf in pairs(session.reassembly) do
      if buf.createdAt ~= nil and (now - buf.createdAt) > REASSEMBLY_MAX_AGE then
        session.reassembly[key] = nil
      end
    end
  end
  local keys = {}
  for key in pairs(session.reassembly) do keys[#keys + 1] = key end
  if #keys > REASSEMBLY_MAX_BUFFERS then
    table.sort(keys, function(a, b)
      local ba = session.reassembly[a]
      local bb = session.reassembly[b]
      return (ba and ba.createdAt or 0) < (bb and bb.createdAt or 0)
    end)
    for i = 1, #keys - REASSEMBLY_MAX_BUFFERS do
      session.reassembly[keys[i]] = nil
    end
  end
end
PartySync.PruneReassembly = pruneReassembly

function PartySync.UpdateLeader(session)
  local newLeader
  if session.partnerTimedOut then
    -- Timeout failover (plan 1.7, fix pass 8 party M1): the leader's
    -- session went stale on timeout, so the remaining member is
    -- leader immediately, ahead of the roster and name-order paths.
    newLeader = session.myName
  elseif session.status ~= "synced" and session.status ~= "connecting"
      and session.status ~= "stale" then
    newLeader = session.myName
  elseif session.partyLeaderName ~= nil and session.partyLeaderName ~= "" then
    newLeader = session.partyLeaderName
  elseif session.partnerName ~= nil and session.partnerName ~= "" then
    if session.myName == nil then
      newLeader = session.partnerName
    else
      newLeader = (session.myName <= session.partnerName)
        and session.myName or session.partnerName
    end
  else
    newLeader = session.myName
  end
  local changed = session.lastLeader ~= nil and newLeader ~= session.lastLeader
  session.leader = newLeader
  session.lastLeader = newLeader
  if changed and newLeader == session.myName
      and (session.status == "synced" or session.status == "connecting"
        or session.status == "stale") then
    -- Failover (reconciliation step 1 plus fresh commit): becoming leader
    -- re-checks the partner versions, then the new leader must issue a
    -- fresh PLAN_COMMIT from its reconciled snapshot even if the plan
    -- signature is unchanged.
    if session.partnerHello ~= nil and versionGateFails(session, session.partnerHello) then
      applyVersionMismatch(session, session.partnerName, session.partnerHello)
      return session.leader
    end
    session.needsPlanCommit = true
    session.lastBroadcastPlanHash = nil
  end
  return session.leader
end

function PartySync.IsLeader(session)
  return PartySync.UpdateLeader(session) == session.myName
end

-- The HELLO payload, shared by StartHandshake and by the
-- handshake-completion reply in the HELLO receive branch (fix
-- pass 50, V1), so both announcements carry identical fields.
local function helloPayload(session, p)
  p = p or {}
  return {
    proto = PartySync.PROTO_VERSION,
    sp = PartySync.SYNC_PROTOCOL,
    bv = session.buildVersion,
    name = session.myName,
    dataVersion = session.dataVersion,
    tuningVersion = session.tuningVersion,
    level = p.level or 1,
    class = p.class or "Warrior",
    faction = session.faction,
    race = p.race or "Human",
    -- Capability announcement (publication contract D9):
    -- this seat publishes planning revisions and
    -- projection hashes, version 1 of each. A peer whose
    -- HELLO carries neither key is a legacy seat: its
    -- publications are interpreted as before, and absence
    -- is never evidence of staleness.
    planRev = "1",
    phash = "1",
  }
end

function PartySync.StartHandshake(session, snapshot, now)
  if session == nil or snapshot == nil then return end
  if not hasPickedPartner(session) then return end
  -- Already synced (fix pass 50, V2): a handshake is complete, so
  -- re-running one can only break the pair. The presser's HELLO
  -- flipped the partner to connecting while its own snapshot
  -- reply rule (it replies only when it has sent no snapshot
  -- this session) stranded the partner there with the delta
  -- channel dead. A manual sync on a healthy pair is a no-op;
  -- divergence on a synced pair is the checksum machinery's job.
  if session.status == "synced" then return end
  local p = snapshot.player or {}
  session.myName = p.name or session.myName
  session.faction = p.faction or session.faction
  if session.status == "solo" or session.status == "stale_fallback"
      or session.status == "stale" then
    -- A (re)formed party is a new session: retire any previous
    -- remote session identity and clear its revision/stage/protocol
    -- bookkeeping so delayed frames or old high-water marks cannot
    -- poison the new handshake.
    if session.remoteSessionId ~= nil
        and (session.status == "stale" or session.status == "stale_fallback"
          or session.partnerHello ~= nil) then
      session.retiredSessionIds = session.retiredSessionIds or {}
      session.retiredSessionIds[session.remoteSessionId] = true
    end
    session.sessionId = generateSessionId(session.myName)
    session.seq = 0
    session.lastSeenSeq = 0
    session.remoteSessionId = nil
    session.lastAppliedSnapshotVersion = 0
    session.snapshotCounter = 0
    session.missingPickupWarned = {}
    -- Sent baselines reset with the session (fix pass 50, B-1):
    -- a lastSentSnapshot surviving the reset suppressed the
    -- returning side's snapshot reply (the SNAPSHOT branch
    -- replies only when none was sent this session), so the
    -- peer that answered the handshake was left connecting on
    -- the HELLO skeleton until a heartbeat rescued it.
    session.lastSentSnapshot = nil
    session.lastSentRecord = nil
    session.shadowState = nil
    session.shadowHash = nil
    session.helloSent = nil
    session.partnerHello = nil
    session.partnerSyncProto = nil
    session.partnerPlanRevCap = nil
    session.partnerPhashCap = nil
    session.announcedPartnerRev = nil
    session.incorporatedPartnerRev = nil
    session.lastCommitProvenance = nil
    session.projectionStage = nil
    session.srcStageLog = nil
    session.srcStageCompleted = nil
  end
  -- Connecting window stamp (fix pass 67): set only on the
  -- transition into connecting, never refreshed while the
  -- session stays there, so the Tick bound measures the age
  -- of the handshake attempt itself. A re-run of the handshake
  -- inside the window (a manual sync press) re-sends the
  -- HELLO but does not extend the window.
  if session.status ~= "connecting" then
    session.connectingSince = now or 0
  end
  session.status = "connecting"
  session.statusMessage = "Connecting to party..."
  session.lastHeartbeatSentAt = now or 0
  PartySync.UpdateLeader(session)
  local frames = emitFrames(session, "HELLO",
    helloPayload(session, p), session.partnerName)
  if frames ~= nil then session.helloSent = true end
  return frames
end

-- Wire precision for coordinates (publication contract,
-- DR-R4-08(a)): positions cross the wire at two decimals,
-- so every record carries exactly the transmitted values.
-- Before this, the sender priced its own seat from
-- unrounded coordinates its partner could never hold, and
-- the two seats' records of the same seat differed by up
-- to a third of a yard on every position.
local function wireCoord(v)
  if type(v) ~= "number" then return v end
  return tonumber(string.format("%.2f", v))
end

local function snapshotToRecord(snapshot)
  local p = snapshot.player or {}
  local logCopy = {}
  for i = 1, #(snapshot.questLog or {}) do
    local q = snapshot.questLog[i]
    local objs = {}
    for j = 1, #(q.objectives or {}) do
      objs[#objs + 1] = {
        have = q.objectives[j].have or 0, need = q.objectives[j].need or 0,
        finished = q.objectives[j].finished == true,
      }
    end
    logCopy[#logCopy + 1] = {
      questId = q.questId, readyToTurnIn = q.readyToTurnIn,
      isFailed = q.isFailed == true, objectives = objs,
    }
  end
  local compCopy = {}
  for k, v in pairs(snapshot.completedQuests or {}) do
    if v then compCopy[k] = true end
  end
  local modesCopy = {}
  for k, v in pairs(snapshot.dungeonModes or {}) do
    if v ~= "Off" then modesCopy[k] = v end
  end
  local skippedCopy = {}
  for k, v in pairs(snapshot.skippedStops or {}) do
    if v then skippedCopy[k] = true end
  end
  local pinnedCopy = {}
  for i = 1, #(snapshot.pinnedStops or {}) do pinnedCopy[#pinnedCopy + 1] = snapshot.pinnedStops[i] end
  local hearthLocCopy = nil
  if snapshot.hearthstoneLocation ~= nil then
    hearthLocCopy = {
      zoneId = snapshot.hearthstoneLocation.zoneId,
      x = snapshot.hearthstoneLocation.x,
      y = snapshot.hearthstoneLocation.y,
    }
  end
  local intentCopy = {}
  for k, v in pairs(snapshot.runIntent or {}) do
    if v then intentCopy[k] = v end
  end
  local flightCopy = {}
  for k, v in pairs(snapshot.flightPaths or {}) do
    if v then flightCopy[k] = true end
  end
  -- Gate facts (fix pass 50, V4): the record shape carries the
  -- same five fact groups the local snapshot carries, so a
  -- record rebuilt from the wire can be evaluated by the same
  -- eligibility gates as a local snapshot.
  local profCopy = {}
  for k, v in pairs(snapshot.professions or {}) do profCopy[k] = v end
  local repCopy = {}
  for k, v in pairs(snapshot.reputations or {}) do repCopy[k] = v end
  local spellsCopy = {}
  for k, v in pairs(snapshot.knownSpells or {}) do
    if v then spellsCopy[k] = true end
  end
  -- Shortcut spell cooldowns (Gemini pass B): the record
  -- carries the seat's own remaining-cooldown map, so the
  -- receiving seat's planner gates the partner's shortcuts on
  -- the partner's cooldowns, never the local seat's.
  local spellCdsCopy = nil
  if type(snapshot.spellCooldownSeconds) == "table" then
    spellCdsCopy = {}
    for k, v in pairs(snapshot.spellCooldownSeconds) do
      if type(v) == "number" then spellCdsCopy[k] = v end
    end
  end
  -- Shortcut spell usability (Gemini pass B round 2): the
  -- record carries the seat's usability map under the same
  -- absence rule as the snapshot: nil stays nil (dimension
  -- never captured), a captured map copies its boolean
  -- entries only.
  local spellUseCopy = nil
  if type(snapshot.spellUsable) == "table" then
    spellUseCopy = {}
    for k, v in pairs(snapshot.spellUsable) do
      if type(v) == "boolean" then spellUseCopy[k] = v end
    end
  end
  return {
    -- Identity (publication contract D3): the projection
    -- covers identity, so the record shape carries it; the
    -- receiver's records have always held these fields
    -- from the SNAPSHOT payload.
    name = p.name,
    class = p.class,
    faction = p.faction,
    race = p.race,
    level = p.level or 1,
    zoneId = p.zoneId,
    x = wireCoord(p.x),
    y = wireCoord(p.y),
    xp = p.xp,
    xpMax = p.xpMax,
    restedXp = p.restedXp,
    completedQuests = compCopy,
    questLog = logCopy,
    dungeonModes = modesCopy,
    skippedStops = skippedCopy,
    pinnedStops = pinnedCopy,
    flightPaths = flightCopy,
    hearthAvailable = snapshot.hearthAvailable,
    hearthCooldownSeconds = snapshot.hearthCooldownSeconds,
    spellCooldownSeconds = spellCdsCopy,
    spellUsable = spellUseCopy,
    hearthstoneLocation = hearthLocCopy,
    runIntent = intentCopy,
    professions = profCopy,
    professionsComplete = snapshot.professionsComplete == true,
    reputations = repCopy,
    knownSpells = spellsCopy,
    knownSpellsComplete = snapshot.knownSpellsComplete == true,
    -- Completion-history confidence (Corrective Program
    -- Pass 1, DR-R4-12): whether this seat's completed set
    -- is a partial observation. It rides the record so the
    -- receiving client's reconstructions of this seat
    -- evaluate prerequisite confidence exactly as this
    -- seat's own client does.
    completedHistoryPartial =
      snapshot.completedHistoryPartial == true,
  }
end

-- Deep copy of a record in snapshotToRecord's shape (the SendDelta
-- diff baseline, the sender shadow state, and a partner record all
-- share it).
local function copyRecord(rec)
  local out = {
    name = rec.name,
    class = rec.class,
    faction = rec.faction,
    race = rec.race,
    level = rec.level,
    zoneId = rec.zoneId,
    x = rec.x,
    y = rec.y,
    -- Publication bookkeeping (contract D10, D12, D17):
    -- receiver-local stamps on the record, copied so a
    -- rollback backup restores them with the contents.
    positionSampledAt = rec.positionSampledAt,
    projectionRev = rec.projectionRev,
    announcedRev = rec.announcedRev,
    buildMismatch = rec.buildMismatch,
    -- Trust-layer identities (Passes 1 to 3): the source
    -- generations and statuses and the D13 applied-frame
    -- stamps are record state. A staged revision commit
    -- replaces the live record with its shadow, so a copy
    -- that dropped them would erase the trust layer's
    -- identities at every commit (caught by the yoyo
    -- trust suite's Part F arms during Pass 5 close-out).
    -- The staged-generation markers are NOT copied: they
    -- describe an in-flight application against one
    -- record instance, and a shadow stages its own.
    logSrcGen = rec.logSrcGen,
    logSrcSession = rec.logSrcSession,
    logSrcStatus = rec.logSrcStatus,
    completedSrcGen = rec.completedSrcGen,
    completedSrcSession = rec.completedSrcSession,
    completedSrcStatus = rec.completedSrcStatus,
    logObsSession = rec.logObsSession,
    logObsSeq = rec.logObsSeq,
    completedObsSession = rec.completedObsSession,
    completedObsSeq = rec.completedObsSeq,
    hash = rec.hash,
    stateVersion = rec.stateVersion,
    xp = rec.xp,
    xpMax = rec.xpMax,
    restedXp = rec.restedXp,
    completedQuests = {},
    questLog = {},
    dungeonModes = {},
    skippedStops = {},
    pinnedStops = {},
    flightPaths = {},
    hearthAvailable = rec.hearthAvailable,
    hearthCooldownSeconds = rec.hearthCooldownSeconds,
    spellCooldownSeconds = nil,
    spellUsable = nil,
    runIntent = {},
    professions = {},
    professionsComplete = rec.professionsComplete == true,
    reputations = {},
    knownSpells = {},
    knownSpellsComplete = rec.knownSpellsComplete == true,
    completedHistoryPartial = rec.completedHistoryPartial == true,
  }
  for k, v in pairs(rec.professions or {}) do out.professions[k] = v end
  for k, v in pairs(rec.reputations or {}) do out.reputations[k] = v end
  if type(rec.spellCooldownSeconds) == "table" then
    out.spellCooldownSeconds = {}
    for k, v in pairs(rec.spellCooldownSeconds) do
      if type(v) == "number" then
        out.spellCooldownSeconds[k] = v
      end
    end
  end
  if type(rec.spellUsable) == "table" then
    out.spellUsable = {}
    for k, v in pairs(rec.spellUsable) do
      if type(v) == "boolean" then
        out.spellUsable[k] = v
      end
    end
  end
  for k, v in pairs(rec.knownSpells or {}) do
    if v then out.knownSpells[k] = true end
  end
  for k, v in pairs(rec.completedQuests or {}) do
    if v then out.completedQuests[k] = true end
  end
  for i = 1, #(rec.questLog or {}) do
    local q = rec.questLog[i]
    local objs = {}
    for j = 1, #(q.objectives or {}) do
      objs[#objs + 1] = {
        have = q.objectives[j].have or 0,
        need = q.objectives[j].need or 0,
        finished = q.objectives[j].finished == true,
      }
    end
    out.questLog[#out.questLog + 1] = {
      questId = q.questId, readyToTurnIn = q.readyToTurnIn,
      isFailed = q.isFailed == true,
      objectives = objs,
    }
  end
  for k, v in pairs(rec.dungeonModes or {}) do out.dungeonModes[k] = v end
  for k, v in pairs(rec.skippedStops or {}) do
    if v then out.skippedStops[k] = true end
  end
  for i = 1, #(rec.pinnedStops or {}) do
    out.pinnedStops[#out.pinnedStops + 1] = rec.pinnedStops[i]
  end
  for k, v in pairs(rec.flightPaths or {}) do
    if v then out.flightPaths[k] = true end
  end
  if rec.hearthstoneLocation ~= nil then
    out.hearthstoneLocation = {
      zoneId = rec.hearthstoneLocation.zoneId,
      x = rec.hearthstoneLocation.x,
      y = rec.hearthstoneLocation.y,
    }
  end
  for k, v in pairs(rec.runIntent or {}) do
    if v then out.runIntent[k] = v end
  end
  return out
end

function PartySync.SendFullSnapshot(session, snapshot, now)
  if session == nil or snapshot == nil then return end
  -- Engagement gate: a snapshot only ever travels inside an
  -- engaged session (handshake in flight, synced, or stale). In
  -- solo there is no picked partner in the party to send to, so
  -- triggers that fire regardless of status (instance exit, a
  -- resync request from a stale peer record) stay silent.
  if not hasPickedPartner(session) then return end
  -- Protocol gate (fix pass 16): no snapshot travels while the
  -- announced protocols differ. Since fix pass 18 (sync F5) every
  -- send path carries this explicit check as defense in depth,
  -- instead of resting on the status invariant alone.
  if protocolGateFails(session) then return end
  if session.status ~= "connecting" and session.status ~= "synced"
      and session.status ~= "stale" then
    return end
  local p = snapshot.player or {}
  local snapVer = session.snapshotCounter + 1
  -- Publication revision (contract D2): a snapshot
  -- publishes the whole projection, so it carries the
  -- revision its contents define: the current revision
  -- when the projection is unchanged since the last
  -- publication, the next one when it moved. The
  -- bookkeeping commits below, with the baselines, only
  -- once the transport accepts the emit.
  local snapRecord = snapshotToRecord(snapshot)
  local snapProjHash = PartySync.ProjectionHash(snapRecord)
  local snapRev = session.currentRevision
  if session.lastPublishedProjectionHash == nil
      or snapProjHash ~= session.lastPublishedProjectionHash then
    snapRev = session.currentRevision + 1
  end
  local frames = emitFrames(session, "SNAPSHOT", {
    name = session.myName,
    dataVersion = session.dataVersion,
    tuningVersion = session.tuningVersion,
    snapVer = snapVer,
    sv = snapshot.stateVersion or 1,
    planRev = snapRev,
    -- Position sample stamp (D10, pass 5 closure): server
    -- time, the clock the receiver compares against. The
    -- timeSeconds fallback serves callers whose snapshot
    -- predates the server-clock field (test fixtures, a
    -- legacy local build); a receiver on this build reads
    -- such a stamp as unknown age, never as an age.
    posAt = snapshot.serverTimeSeconds or snapshot.timeSeconds,
    level = p.level or 1,
    class = p.class or "Warrior",
    faction = p.faction or session.faction,
    race = p.race or "Human",
    zoneId = p.zoneId or 0,
    x = string.format("%.2f", p.x or 0),
    y = string.format("%.2f", p.y or 0),
    xp = p.xp,
    xpMax = p.xpMax,
    rst = p.restedXp,
    comp = PartySync.EncodeIdRanges(snapshot.completedQuests),
    log = encodeQuestLog(snapshot.questLog),
    modes = encodeModes(snapshot.dungeonModes),
    flight = encodeKeySet(snapshot.flightPaths),
    skipped = PartySync.EncodeIdRanges(snapshot.skippedStops),
    pinned = encodeIdList(snapshot.pinnedStops),
    hearthAvail = snapshot.hearthAvailable == true and "1"
      or (snapshot.hearthAvailable == false and "0" or nil),
    hearthCd = snapshot.hearthCooldownSeconds,
    -- Shortcut spell cooldowns (Gemini pass B): an additive
    -- key under protocol 6, the trust metadata's mechanism.
    -- A peer that does not send it leaves the receiver's map
    -- unset, which the capability contract reads through the
    -- pre-contract knowledge-only rule; a peer that sends it
    -- gates on the real remaining seconds per seat.
    -- Cooldown map absence rule (DR-R4-07): the key is
    -- set ONLY when the sender captured the map, exactly
    -- the usability rule below. Before this, an uncaptured
    -- map still sent an empty encoding, which the receiver
    -- decoded as a captured empty map, and the two maps'
    -- absence semantics disagreed on the same payload.
    spellCds = snapshot.spellCooldownSeconds ~= nil
      and encodeNumMap(snapshot.spellCooldownSeconds) or nil,
    -- Shortcut spell usability (Gemini pass B round 2): an
    -- additive key under protocol 6, set ONLY when the
    -- sender captured the dimension. An absent key keeps
    -- the receiver's map nil (dimension not captured); a
    -- present key, even an empty encoding, decodes to a
    -- captured map whose missing entries fail closed.
    spellUse = snapshot.spellUsable ~= nil
      and encodeBoolMap(snapshot.spellUsable) or nil,
    hearthLoc = encodeHearthLoc(snapshot.hearthstoneLocation),
    intent = encodeIntent(snapshot.runIntent),
    -- Gate facts (fix pass 50, V4, protocol 5): the receiver
    -- evaluates this seat's skill, reputation, and spell gates
    -- from these facts, the same ones the sender's own client
    -- used. The completeness flags travel as explicit 1/0 so an
    -- incomplete read stays unresolved on both seats instead of
    -- reading as a complete empty set on the receiving one.
    prof = encodeNumMap(snapshot.professions),
    profC = snapshot.professionsComplete and "1" or "0",
    rep = encodeNumMap(snapshot.reputations),
    spells = PartySync.EncodeIdRanges(snapshot.knownSpells),
    spellsC = snapshot.knownSpellsComplete and "1" or "0",
    -- Completion-history confidence (Corrective Program
    -- Pass 1, DR-R4-12): an additive key under protocol 6,
    -- sent as an explicit 1/0 like the other completeness
    -- flags, so a partial observation stays partial on the
    -- receiving seat instead of reading as a complete set.
    -- A peer that does not send it leaves the receiver's
    -- flag false, the pre-pass treatment.
    compPartial = snapshot.completedHistoryPartial and "1" or "0",
    -- Source trust metadata (round 2, V6): the trust
    -- layer's per-source generations and statuses for the
    -- quest log and the completed set, carried as additive
    -- payload keys under protocol 6 (not a wire-format or
    -- version change; HashState does not cover them, and a
    -- peer that does not send them simply leaves the
    -- receiver's source identity unset, which the receiver
    -- treats as unavailable for destructive confirmation,
    -- never as an invented identity).
    logGen = snapshot.questLogGeneration,
    logTrust = snapshot.questLogStatus,
    compGen = snapshot.completedGeneration,
    compTrust = snapshot.completedStatus,
    hash = PartySync.HashState(snapshot),
  }, session.partnerName)
  -- The sent baselines commit only once the transport accepted
  -- the snapshot (fix pass 29): an unsent snapshot absorbed into
  -- the diff baseline hides every change it carried. Diff and
  -- hash state are kept as private record copies: the caller's
  -- snapshot table is mutated by its owner, so aliasing it would
  -- erase the very changes SendDelta exists to detect.
  if frames == nil then return nil end
  session.lastSentSnapshot = snapshot
  session.lastSentLogGeneration = snapshot.questLogGeneration
  session.lastSentLogTrust = snapshot.questLogStatus
  session.lastSentCompletedGeneration = snapshot.completedGeneration
  session.lastSentCompletedTrust = snapshot.completedStatus
  session.lastSentRecord = snapRecord
  session.shadowState = snapshotToRecord(snapshot)
  session.shadowHash = PartySync.HashState(session.shadowState)
  session.currentRevision = snapRev
  session.lastPublishedRevision = snapRev
  session.lastPublishedProjectionHash = snapProjHash
  session.revCarrierTotal = nil
  session.projectionDiverged = false
  -- A snapshot sent while still connecting (fix pass 50, B-1)
  -- was sent before this side's handshake completed, so there
  -- is no evidence the partner ever applied it: the send is
  -- owed a re-send if the partner's snapshot later completes
  -- our side (see the reply rule in the SNAPSHOT branch). A
  -- snapshot sent while synced needs no such marker: the
  -- checksum heartbeat verifies the partner's record from then
  -- on.
  if session.status == "connecting" then
    session.snapshotReplyOwed = true
  end
  session.pendingPosition = nil
  session.lastPositionSent = { zoneId = p.zoneId,
    x = wireCoord(p.x), y = wireCoord(p.y) }
  session.lastSeenLocalAt = now or 0
  session.snapshotCounter = snapVer
  return frames
end

-- Apply one typed change to a partner-shaped record. Shared by the DELTA
-- receiver and by the sender-side shadow state that produces the per-delta
-- integrity hash, so both sides evolve identically.
local function applyChange(rec, change)
  local dtype = change.changeType
  if dtype == "LEVEL" then
    rec.level = change.level or rec.level
  elseif dtype == "QUEST_COMPLETE" then
    if change.questId ~= nil then
      rec.completedQuests[change.questId] = true
      for i = #rec.questLog, 1, -1 do
        if rec.questLog[i].questId == change.questId then
          table.remove(rec.questLog, i)
        end
      end
    end
  elseif dtype == "QUEST_ACCEPT" then
    if change.entry ~= nil and change.entry.questId ~= nil then
      local found = false
      for i = 1, #rec.questLog do
        if rec.questLog[i].questId == change.entry.questId then
          rec.questLog[i] = change.entry
          found = true
          break
        end
      end
      if not found then
        -- Sorted insert (fix pass 50, V8): the sender's log is
        -- sorted by questId (State.Build sorts it), and HashState
        -- encodes the log in list order, so appending an accept
        -- of a lower-id quest left the record's order different
        -- from the sender's state for the identical quest set,
        -- and every checksum after it manufactured a full resync.
        -- Inserting at the sorted position keeps the record's
        -- order identical to the sender's by construction.
        local pos = #rec.questLog + 1
        for i = 1, #rec.questLog do
          if (rec.questLog[i].questId or 0) > change.entry.questId then
            pos = i
            break
          end
        end
        table.insert(rec.questLog, pos, change.entry)
      end
    end
  elseif dtype == "QUEST_ABANDON" then
    if change.questId ~= nil then
      for i = #rec.questLog, 1, -1 do
        if rec.questLog[i].questId == change.questId then
          table.remove(rec.questLog, i)
        end
      end
    end
  elseif dtype == "PIN" then
    if change.questId ~= nil then
      local present = false
      for i = 1, #(rec.pinnedStops or {}) do
        if rec.pinnedStops[i] == change.questId then present = true break end
      end
      if not present then
        rec.pinnedStops = rec.pinnedStops or {}
        rec.pinnedStops[#rec.pinnedStops + 1] = change.questId
      end
      if rec.skippedStops ~= nil then rec.skippedStops[change.questId] = nil end
    end
  elseif dtype == "SKIP" then
    if change.questId ~= nil then
      rec.skippedStops = rec.skippedStops or {}
      rec.skippedStops[change.questId] = true
      if rec.pinnedStops ~= nil then
        for i = #rec.pinnedStops, 1, -1 do
          if rec.pinnedStops[i] == change.questId then
            table.remove(rec.pinnedStops, i)
          end
        end
      end
    end
  elseif dtype == "UNPIN" then
    -- Pin removal (fix pass 9 Wave C, F09): PIN alone could never
    -- retract a pin, so a cleared pin lived on the partner's seat
    -- until the next full snapshot.
    if change.questId ~= nil and rec.pinnedStops ~= nil then
      for i = #rec.pinnedStops, 1, -1 do
        if rec.pinnedStops[i] == change.questId then
          table.remove(rec.pinnedStops, i)
        end
      end
    end
  elseif dtype == "UNSKIP" then
    if change.questId ~= nil and rec.skippedStops ~= nil then
      rec.skippedStops[change.questId] = nil
    end
  elseif dtype == "PINS" then
    -- The sender's whole pin list in planner order (fix pass
    -- 29), replacing the record's list: a reorder cannot be
    -- expressed by PIN and UNPIN set operations, and the
    -- Planner consumes the list in order, so order travels
    -- whole, the same shape FLIGHTS gives set-valued state.
    if change.pinnedStops ~= nil then
      local copy = {}
      for i = 1, #change.pinnedStops do
        copy[#copy + 1] = change.pinnedStops[i]
      end
      rec.pinnedStops = copy
    end
  elseif dtype == "FLIGHTS" then
    -- The sender's whole known flight set (fix pass 9 Wave C,
    -- F09), replacing the record's set: flight discoveries and
    -- removals both travel this way, as one set-valued delta.
    if change.flightPaths ~= nil then
      local copy = {}
      for k, v in pairs(change.flightPaths) do
        if v then copy[k] = true end
      end
      rec.flightPaths = copy
    end
  elseif dtype == "DUNGEON_MODES" and change.dungeonModes ~= nil then
    rec.dungeonModes = {}
    for id, mode in pairs(change.dungeonModes) do rec.dungeonModes[id] = mode end
  elseif dtype == "DUNGEON_MODE" then
    if change.dungeonId ~= nil and change.mode ~= nil then
      if change.mode == "Off" then rec.dungeonModes[change.dungeonId] = nil
      else rec.dungeonModes[change.dungeonId] = change.mode end
    end
  elseif dtype == "POSITION" then
    rec.zoneId = change.zoneId
    rec.x = change.x
    rec.y = change.y
    -- Position sampling stamp (contract D10): the sample
    -- carries the server time it was taken (pass 5
    -- closure: server time, not the sender's local clock,
    -- so the receiver's age computation compares like
    -- with like), so the receiver can state the position's
    -- age instead of treating every held position as
    -- current.
    if change.posAt ~= nil then
      rec.positionSampledAt = change.posAt
    end
  elseif dtype == "XP" then
    if change.xp ~= nil then rec.xp = change.xp end
    if change.xpMax ~= nil then rec.xpMax = change.xpMax end
    if change.restedXp ~= nil then rec.restedXp = change.restedXp end
  elseif dtype == "FACTS" then
    -- Canonical planning facts (fix pass 8 party M4): hearth and
    -- runIntent travel as one typed delta, since no existing delta
    -- type has a natural carrier for them.
    if change.hearthAvailable ~= nil then rec.hearthAvailable = change.hearthAvailable end
    if change.hearthCooldownSeconds ~= nil then
      rec.hearthCooldownSeconds = change.hearthCooldownSeconds
    end
    if change.spellCooldownUnknown then
      -- Became unknown (DR-R4-07): the sender's capture
      -- surface disappeared, and the change says so
      -- explicitly. Assigning the nil is the whole point:
      -- the pre-fix shape skipped nil maps, so a stale
      -- captured map survived every later publication.
      rec.spellCooldownSeconds = nil
    elseif change.spellCooldownSeconds ~= nil then
      rec.spellCooldownSeconds = change.spellCooldownSeconds
    end
    if change.spellUsableUnknown then
      rec.spellUsable = nil
    elseif change.spellUsable ~= nil then
      rec.spellUsable = change.spellUsable
    end
    rec.hearthstoneLocation = change.hearthstoneLocation
    if change.runIntent ~= nil then rec.runIntent = change.runIntent end
  end
end

-- Advance a diff baseline record by one change that was actually
-- sent (the SendDelta rebase rule, fix pass 9 Wave C, F09). Mirrors
-- applyChange, with two differences: a QUEST_ACCEPT entry is stored
-- as a private copy (the baseline must not alias the caller's
-- snapshot tables, which their owner keeps mutating), and a FACTS
-- change assigns its fields outright, including nil, because the
-- sender's current fact values are the baseline truth once the
-- delta carrying them has been emitted.
local function applyToRecord(rec, change)
  if change.changeType == "QUEST_ACCEPT" and change.entry ~= nil then
    local e = change.entry
    local objs = {}
    for j = 1, #(e.objectives or {}) do
      objs[#objs + 1] = {
        have = e.objectives[j].have or 0,
        need = e.objectives[j].need or 0,
        finished = e.objectives[j].finished == true,
      }
    end
    applyChange(rec, {
      changeType = "QUEST_ACCEPT",
      entry = {
        questId = e.questId, readyToTurnIn = e.readyToTurnIn,
        isFailed = e.isFailed == true,
        objectives = objs,
      },
    })
  elseif change.changeType == "FACTS" then
    rec.hearthAvailable = change.hearthAvailable
    rec.hearthCooldownSeconds = change.hearthCooldownSeconds
    -- The header contract above ("assigns outright,
    -- including nil") now holds for the spell maps too
    -- (DR-R4-07): a became-unknown transition assigns the
    -- nil into the baseline, which is what lets the
    -- sender's readiness digest converge with its own
    -- snapshot instead of re-emitting the same FACTS
    -- carrier on every later cycle.
    if change.spellCooldownUnknown then
      rec.spellCooldownSeconds = nil
    elseif change.spellCooldownSeconds ~= nil then
      local cdsCopy = {}
      for k, v in pairs(change.spellCooldownSeconds) do
        if type(v) == "number" then cdsCopy[k] = v end
      end
      rec.spellCooldownSeconds = cdsCopy
    end
    if change.spellUsableUnknown then
      rec.spellUsable = nil
    elseif change.spellUsable ~= nil then
      local useCopy = {}
      for k, v in pairs(change.spellUsable) do
        if type(v) == "boolean" then useCopy[k] = v end
      end
      rec.spellUsable = useCopy
    end
    if change.hearthstoneLocation ~= nil then
      rec.hearthstoneLocation = {
        zoneId = change.hearthstoneLocation.zoneId,
        x = change.hearthstoneLocation.x,
        y = change.hearthstoneLocation.y,
      }
    else
      rec.hearthstoneLocation = nil
    end
    if change.runIntent ~= nil then
      local intentCopy = {}
      for k, v in pairs(change.runIntent) do
        if v then intentCopy[k] = v end
      end
      rec.runIntent = intentCopy
    end
  else
    applyChange(rec, change)
  end
end

--- Send one typed DELTA change. POSITION changes are gated: at most once
--- every 5 seconds and only after moving more than 10 yards from the last
--- sent position; a gated POSITION is queued as pendingPosition for Tick.
function PartySync.SendTypedDelta(session, change, now)
  if session == nil or change == nil or change.changeType == nil then return nil end
  if not hasPickedPartner(session) then return nil end
  if protocolGateFails(session) then return nil end
  if session.status ~= "synced" then return nil end
  now = now or 0
  local isPosition = change.changeType == "POSITION"
  if isPosition then
    -- Canonical transmitted values (DR-R4-08(a)): the
    -- change is rounded to wire precision here, at the
    -- single emission boundary, so the payload, the sent
    -- markers, the shadow, and the diff baseline all hold
    -- exactly what the partner receives.
    change.x = wireCoord(change.x)
    change.y = wireCoord(change.y)
    if change.posAt == nil then
      change.posAt = change.timeSeconds
    end
    local last = session.lastPositionSent
    if last ~= nil and last.zoneId == change.zoneId
        and last.x ~= nil and change.x ~= nil and last.y ~= nil and change.y ~= nil then
      local scale = session.zoneDimensions and session.zoneDimensions[change.zoneId]
      local dx = (change.x - last.x) * (scale and scale.x_span and scale.x_span / 100 or PartySync.YARDS_PER_UNIT)
      local dy = (change.y - last.y) * (scale and scale.y_span and scale.y_span / 100 or PartySync.YARDS_PER_UNIT)
      if math.sqrt(dx * dx + dy * dy) <= PartySync.POSITION_MIN_YARDS then
        session.pendingPosition = nil
        return nil
      end
    end
    -- Interval gate, with the contract's zone-crossing
    -- exemption (D7): a zone change is a projection
    -- change, not sampling, and is never held behind the
    -- sampling interval.
    local zoneCrossing = last ~= nil
      and change.zoneId ~= last.zoneId
    if not zoneCrossing
        and (now - (session.lastPositionDeltaAt or -999))
          < PartySync.POSITION_MIN_INTERVAL then
      session.pendingPosition = change
      return nil
    end
    -- The sent markers (lastPositionSent, lastPositionDeltaAt)
    -- commit only after the emit below is accepted (fix pass
    -- 29): marking them here, before emit, absorbed a refused
    -- position into the baseline and lost a stationary
    -- partner's final move for good.
  end
  session.lastDeltaSentAt = now
  -- The shadow change is staged on a private copy and committed
  -- only once the transport accepts the emit below (fix pass 42,
  -- lens B1, the fp29 baseline rule): a refused delta must leave
  -- the shadow and its hash exactly as they were, or every later
  -- delta hash is computed from state the partner never received
  -- and the next SendDelta diff cannot re-emit the lost change.
  local stagedShadow
  if session.shadowState == nil then
    stagedShadow = snapshotToRecord(session.lastSentSnapshot or {})
  else
    stagedShadow = copyRecord(session.shadowState)
  end
  applyChange(stagedShadow, change)
  -- A POSITION change touches only fields HashState never reads
  -- (position, and by the same exclusion level and zone), so the
  -- cached shadow hash is provably still the hash of the shadow
  -- state; recomputing it cost up to 0.8 ms per position frame
  -- at large completed sets for an identical value (deep review
  -- 4, lens 3 F1). Every other change type recomputes and
  -- refreshes the cache.
  local hash
  if isPosition and session.shadowHash ~= nil then
    hash = session.shadowHash
  else
    hash = PartySync.HashState(stagedShadow)
  end
  local payload = {
    name = session.myName,
    dtype = change.changeType,
    sv = session.lastSentSnapshot and session.lastSentSnapshot.stateVersion or 1,
    hash = hash,
  }
  -- Publication stamps (contract D2, D8, D9, D10): inside
  -- a SendDelta publication cycle every carrier names the
  -- cycle's revision, and the cycle's state-bearing
  -- carriers name its carrier total, so the receiver can
  -- hold the revision at its completion boundary (D15).
  -- A direct typed delta is a within-revision publication
  -- and names the current published revision. A position
  -- names its sample time; a position that crosses zones
  -- is state-bearing (zone is a projection component) and
  -- names the revision too.
  local cycle = session.publicationCycle
  if cycle ~= nil then
    payload.planRev = cycle.rev
    if change.cycleBearing and cycle.total ~= nil then
      payload.revN = cycle.total
    end
  elseif change.changeType ~= "POSITION" then
    payload.planRev = session.currentRevision
  end
  if isPosition then
    if change.posAt ~= nil then payload.posAt = change.posAt end
    if payload.planRev == nil and change.zoneId ~= nil
        and session.lastSentRecord ~= nil
        and change.zoneId ~= session.lastSentRecord.zoneId then
      payload.planRev = session.currentRevision
    end
  end
  if change.questId ~= nil then payload.questId = change.questId end
  if change.level ~= nil then payload.level = change.level end
  if change.dungeonId ~= nil then payload.dungeonId = change.dungeonId end
  if change.mode ~= nil then payload.mode = change.mode end
  if change.dungeonModes then payload.modes = encodeModes(change.dungeonModes) end
  if change.pinnedStops ~= nil then payload.pins = encodeIdList(change.pinnedStops) end
  if change.zoneId ~= nil then payload.zoneId = change.zoneId end
  if change.x ~= nil then payload.x = string.format("%.2f", change.x) end
  if change.y ~= nil then payload.y = string.format("%.2f", change.y) end
  if change.xp ~= nil then payload.xp = change.xp end
  if change.xpMax ~= nil then payload.xpMax = change.xpMax end
  if change.restedXp ~= nil then payload.rst = change.restedXp end
  if change.entry ~= nil then payload.entry = encodeQuestLog({ change.entry }) end
  -- Source trust metadata (round 2, V6), additive keys as
  -- on the SNAPSHOT payload: a log-bearing or completed-
  -- bearing change carries the source generation and
  -- status of the observation it publishes.
  if change.logGeneration ~= nil then
    payload.logGen = change.logGeneration
  end
  if change.logTrust ~= nil then payload.logTrust = change.logTrust end
  if change.completedGeneration ~= nil then
    payload.compGen = change.completedGeneration
  end
  if change.completedTrust ~= nil then
    payload.compTrust = change.completedTrust
  end
  -- Generation completion boundary (round 3, W3),
  -- additive keys beside the generation keys above: the
  -- number of carriers this source generation has in the
  -- sender's current publication cycle. A carrier sent
  -- outside SendDelta (a direct typed delta) is a cycle
  -- of one and says so explicitly (round 4, X2): the
  -- receiver fails closed on a source-bearing delta with
  -- no total, so the sender states the total it knows
  -- rather than leaving the key absent.
  if change.logTotal ~= nil then payload.logN = change.logTotal
  elseif change.logGeneration ~= nil then payload.logN = 1 end
  if change.compTotal ~= nil then
    payload.compN = change.compTotal
  elseif change.completedGeneration ~= nil then
    payload.compN = 1
  end
  if change.flightPaths ~= nil then payload.flight = encodeKeySet(change.flightPaths) end
  if change.hearthAvailable ~= nil then
    payload.hearthAvail = change.hearthAvailable and "1" or "0"
  end
  if change.hearthCooldownSeconds ~= nil then payload.hearthCd = change.hearthCooldownSeconds end
  if change.changeType == "FACTS" then
    payload.hearthLoc = encodeHearthLoc(change.hearthstoneLocation)
    if change.spellCooldownSeconds ~= nil then
      payload.spellCds = encodeNumMap(change.spellCooldownSeconds)
    elseif change.spellCooldownUnknown then
      -- Explicit unknown (DR-R4-07): an absent spellCds
      -- key alone cannot say "became unknown" (the
      -- receiver reads absence as "unchanged"), so the
      -- transition carries its own additive key.
      payload.spellCdsUnknown = "1"
    end
    if change.spellUsable ~= nil then
      payload.spellUse = encodeBoolMap(change.spellUsable)
    elseif change.spellUsableUnknown then
      payload.spellUseUnknown = "1"
    end
    if change.runIntent ~= nil then payload.intent = encodeIntent(change.runIntent) end
  end
  local frames = emitFrames(session, "DELTA", payload, session.partnerName)
  if frames == nil then
    -- Refused by the transport: a position goes back on the
    -- pending slot so Tick retries it instead of the move being
    -- absorbed unsent; the sent markers stay where they were.
    -- The staged shadow is dropped uncommitted, so the change
    -- stays visible to the next SendDelta diff.
    if isPosition then session.pendingPosition = change end
    return nil
  end
  session.shadowState = stagedShadow
  session.shadowHash = hash
  if change.logGeneration ~= nil then
    session.lastSentLogGeneration = change.logGeneration
  end
  if change.logTrust ~= nil then
    session.lastSentLogTrust = change.logTrust
  end
  if change.completedGeneration ~= nil then
    session.lastSentCompletedGeneration = change.completedGeneration
  end
  if change.completedTrust ~= nil then
    session.lastSentCompletedTrust = change.completedTrust
  end
  if isPosition then
    session.pendingPosition = nil
    session.lastPositionDeltaAt = now
    session.lastPositionSent = { zoneId = change.zoneId, x = change.x, y = change.y }
  end
  return frames
end

function PartySync.SendPosition(session, position, now)
  if not session or session.status ~= "synced" then return end
  if not position.zoneId or not position.x or not position.y then return end
  local record = session.lastSentRecord
  local zoneCrossed = record ~= nil and record.zoneId ~= nil
    and position.zoneId ~= record.zoneId
  local sampledAt = position.serverTimeSeconds or position.timeSeconds
  local change = {
    changeType = "POSITION",
    zoneId = position.zoneId, x = position.x, y = position.y,
    timeSeconds = sampledAt,
    posAt = sampledAt,
  }
  local nextRev = nil
  local prevCycle = session.publicationCycle
  if zoneCrossed then
    nextRev = (session.currentRevision or 0) + 1
    change.cycleBearing = true
    session.publicationCycle = { rev = nextRev, total = 1 }
  end
  local frames = PartySync.SendTypedDelta(session, change, now)
  if zoneCrossed then
    session.publicationCycle = prevCycle
  end
  if frames == nil then return nil end
  -- Typed motion bypasses the material diff. Rebase only its position.
  local last = session.lastPositionSent
  if last and record then
    record.zoneId, record.x, record.y = last.zoneId, last.x, last.y
    if sampledAt ~= nil then
      record.positionSampledAt = sampledAt
    end
    if zoneCrossed then
      session.currentRevision = nextRev
      session.lastPublishedRevision = nextRev
      session.lastPublishedProjectionHash = PartySync.ProjectionHash(record)
    end
  end
  return frames
end

local function logEntryDiffers(a, b)
  if a == nil or b == nil then return true end
  if (a.readyToTurnIn == true) ~= (b.readyToTurnIn == true) then return true end
  if (a.isFailed == true) ~= (b.isFailed == true) then return true end
  local ao, bo = a.objectives or {}, b.objectives or {}
  if #ao ~= #bo then return true end
  for j = 1, #ao do
    if (ao[j].have or 0) ~= (bo[j].have or 0) or (ao[j].need or 0) ~= (bo[j].need or 0)
        or (ao[j].finished == true) ~= (bo[j].finished == true) then
      return true
    end
  end
  return false
end

--- Diff the current snapshot against the last sent snapshot and emit one
--- typed DELTA per change. Never carries a full quest list: a QUEST_ACCEPT
--- carries only that one quest's log entry.
function PartySync.SendDelta(session, snapshot, now)
  if session == nil or snapshot == nil then return nil end
  if not hasPickedPartner(session) then return nil end
  if protocolGateFails(session) then return nil end
  if session.status ~= "synced" then return nil end
  now = now or 0
  if session.lastSentSnapshot == nil then
    return PartySync.SendFullSnapshot(session, snapshot, now)
  end
  if session.projectionDiverged then
    -- A previous cycle published partially (some carriers
    -- landed, some were refused): the receiver may hold a
    -- staged revision that can never complete from the
    -- remaining diff, so this publication is a complete
    -- replacement, the contract's convergence answer for
    -- the partial shape (D8, DR-R4-03).
    return PartySync.SendFullSnapshot(session, snapshot, now)
  end
  local prev = session.lastSentRecord or snapshotToRecord(session.lastSentSnapshot)
  local p = snapshot.player or {}
  local pp = { level = prev.level, zoneId = prev.zoneId, x = prev.x, y = prev.y }

  -- Full-snapshot fallbacks (fix pass 50, V9 and V4): two change
  -- shapes no typed delta can carry. (1) A hearth cooldown going
  -- from a known value to unknown (nil): the FACTS delta omits a
  -- nil cooldown and the receiver skips nil fields, so "became
  -- unknown" was indistinguishable from "unchanged" and the
  -- partner planned on a stale ready stone. (2) Any gate-fact
  -- change (professions, reputations, known spells, or their
  -- completeness flags): the facts travel in the SNAPSHOT
  -- payload only (protocol 5), never in a delta. Both fall back
  -- to a full SNAPSHOT, whose payload expresses both exactly (an
  -- omitted hearthCd key decodes to nil; the fact keys carry the
  -- new values), and SendFullSnapshot resets every baseline from
  -- the same snapshot, so returning its frames here is the whole
  -- send for this call.
  local function numMapDiffers(a, b)
    a, b = a or {}, b or {}
    for k, v in pairs(a) do if b[k] ~= v then return true end end
    for k, v in pairs(b) do if a[k] ~= v then return true end end
    return false
  end
  -- Shortcut readiness digest (Gemini pass B round 2): the
  -- FACTS trigger below compares digests, not raw maps, so
  -- a countdown tick publishes nothing (a DELTA receipt
  -- forces a partner-refresh replan on the receiving seat,
  -- and per-second publications would churn it), while a
  -- readiness transition publishes the current maps on the
  -- FACTS carrier as before. The digest itself is the
  -- module-level readinessDigestOf, shared with the
  -- ProjectionHash (publication contract DR4-06).
  local function spellReadinessDigest(rec)
    return readinessDigestOf(rec)
  end
  local function factSetDiffers(a, b)
    a, b = a or {}, b or {}
    for k, v in pairs(a) do if v and not b[k] then return true end end
    for k, v in pairs(b) do if v and not a[k] then return true end end
    return false
  end
  local hearthBecameUnknown = prev.hearthCooldownSeconds ~= nil
    and snapshot.hearthCooldownSeconds == nil
  local gateFactsChanged = numMapDiffers(prev.professions, snapshot.professions)
    or (prev.professionsComplete == true)
      ~= (snapshot.professionsComplete == true)
    or numMapDiffers(prev.reputations, snapshot.reputations)
    or factSetDiffers(prev.knownSpells, snapshot.knownSpells)
    or (prev.knownSpellsComplete == true)
      ~= (snapshot.knownSpellsComplete == true)
    -- Completion-history confidence (Corrective Program
    -- Pass 1, DR-R4-12): no typed delta carries it, so a
    -- flip takes the same full-snapshot fallback as the
    -- gate facts above; otherwise a seat whose history
    -- source degraded or recovered would keep publishing
    -- the old confidence until the next unrelated snapshot.
    or (prev.completedHistoryPartial == true)
      ~= (snapshot.completedHistoryPartial == true)
  if hearthBecameUnknown or gateFactsChanged then
    return PartySync.SendFullSnapshot(session, snapshot, now)
  end
  -- Changes are QUEUED, not emitted, until every diff
  -- section below has run (round 3, W3): the sender knows
  -- a source update spans several row deltas only once the
  -- whole cycle is computed, and the generation completion
  -- boundary rides on that knowledge. Each queued carrier
  -- is annotated at flush time with the total number of
  -- carriers its source has in this cycle (logTotal and
  -- compTotal, additive payload keys), and the receiver
  -- publishes a generation only when that many carriers of
  -- it have been applied. Emission order is queue order,
  -- exactly the order the sections compute changes in.
  local queuedChanges = {}
  local function send(change)
    -- Source trust metadata (round 2, V6): a log-bearing
    -- change publishes the log source's generation and
    -- status; a QUEST_COMPLETE also publishes the
    -- completed source's; a FACTS change carries both, so
    -- hearth traffic doubles as a generation carrier.
    if change.changeType == "QUEST_ACCEPT"
        or change.changeType == "QUEST_ABANDON"
        or change.changeType == "QUEST_COMPLETE"
        or change.changeType == "FACTS" then
      if change.logGeneration == nil then
        change.logGeneration = snapshot.questLogGeneration
      end
      if change.logTrust == nil then
        change.logTrust = snapshot.questLogStatus
      end
    end
    if change.changeType == "QUEST_COMPLETE"
        or change.changeType == "FACTS" then
      if change.completedGeneration == nil then
        change.completedGeneration = snapshot.completedGeneration
      end
      if change.completedTrust == nil then
        change.completedTrust = snapshot.completedStatus
      end
    end
    queuedChanges[#queuedChanges + 1] = change
  end

  if (p.level or 1) ~= (pp.level or 1) then
    send({ changeType = "LEVEL", level = p.level or 1 })
  end
  local function xpBucket(xp, xpMax)
    if type(xp) ~= "number" or type(xpMax) ~= "number" or xpMax <= 0 then
      return nil
    end
    if xpMax - xp <= xpMax * 0.30 then
      return math.floor(xp / xpMax * 100)
    end
    return math.floor(xp / xpMax * 20) * 5
  end
  -- XP publication triggers (publication contract D6):
  -- the bucket change and the rested sign flip above, an
  -- xpMax change, and the ding-relevant raw change. The
  -- receiver derives ding from the published canonical XP
  -- against its priced ready turn-ins; the sender cannot
  -- price the partner's turn-ins (the sync layer holds no
  -- quest XP table), so the sender-side form of the
  -- ding trigger is the codebase's own fine region, the
  -- last 30 percent of the bar where the bucket above is
  -- already at one-percent granularity: inside it, any
  -- raw XP change publishes the exact value. Outside it,
  -- the bucket rules govern exactly, and a sub-bucket
  -- change moves the projection hash (integrity) without
  -- advancing the revision (D6, test T5).
  local xpFineRegion = type(p.xp) == "number"
    and type(p.xpMax) == "number" and p.xpMax > 0
    and (p.xpMax - p.xp) <= p.xpMax * 0.30
  if xpBucket(p.xp, p.xpMax) ~= xpBucket(prev.xp, prev.xpMax)
      or p.xpMax ~= prev.xpMax
      or (xpFineRegion and p.xp ~= prev.xp)
      or ((type(p.restedXp) == "number" and p.restedXp > 0)
        ~= (type(prev.restedXp) == "number" and prev.restedXp > 0)) then
    if p.xp ~= nil or p.xpMax ~= nil or p.restedXp ~= nil then
      send({
        changeType = "XP",
        xp = p.xp,
        xpMax = p.xpMax,
        restedXp = p.restedXp,
      })
    end
  end

  local added = {}
  for k, v in pairs(snapshot.completedQuests or {}) do
    if v and not (prev.completedQuests and prev.completedQuests[k]) then
      added[#added + 1] = tonumber(k) or k
    end
  end
  table.sort(added, function(a, b) return tostring(a) < tostring(b) end)
  for i = 1, #added do
    send({ changeType = "QUEST_COMPLETE", questId = added[i] })
  end

  local prevLog = {}
  for i = 1, #(prev.questLog or {}) do prevLog[prev.questLog[i].questId] = prev.questLog[i] end
  local curLog = {}
  for i = 1, #(snapshot.questLog or {}) do
    local entry = snapshot.questLog[i]
    curLog[entry.questId] = entry
    if logEntryDiffers(prevLog[entry.questId], entry) then
      send({ changeType = "QUEST_ACCEPT", questId = entry.questId, entry = entry })
    end
  end
  for qid in pairs(prevLog) do
    if curLog[qid] == nil and not (snapshot.completedQuests and snapshot.completedQuests[qid]) then
      send({ changeType = "QUEST_ABANDON", questId = qid })
    end
  end

  -- Mode diff on effective modes (fix pass 24, F10a): a missing
  -- entry means "Off" on both sides, so nil versus an explicit
  -- "Off" is not a change and sends nothing. Keys dropped from
  -- the current set fall back to "Off" the same way.
  local modeKeys = {}
  for k in pairs(snapshot.dungeonModes or {}) do modeKeys[#modeKeys + 1] = k end
  for k in pairs(prev.dungeonModes or {}) do
    if (snapshot.dungeonModes or {})[k] == nil then
      modeKeys[#modeKeys + 1] = k
    end
  end
  table.sort(modeKeys)
  local modeChanges = {}
  for i = 1, #modeKeys do
    local k = modeKeys[i]
    local prevMode = (prev.dungeonModes or {})[k] or "Off"
    local curMode = (snapshot.dungeonModes or {})[k] or "Off"
    if prevMode ~= curMode then
      modeChanges[#modeChanges + 1] = { changeType = "DUNGEON_MODE", dungeonId = k, mode = curMode }
    end
  end

  if #modeChanges == 1 then
    send(modeChanges[1])
  elseif #modeChanges > 1 then
    local modes = {}
    for dungeonId, mode in pairs(snapshot.dungeonModes or {}) do
      if mode ~= "Off" then modes[dungeonId] = mode end
    end
    send({ changeType = "DUNGEON_MODES", dungeonModes = modes })
  end

  -- Pins and skips diff in BOTH directions (fix pass 9 Wave C,
  -- F09): additions as PIN and SKIP, removals as UNPIN and UNSKIP.
  -- Additions-only diffing left every cleared pin and skip on the
  -- partner's seat until the next full snapshot.
  local prevPinned = {}
  for i = 1, #(prev.pinnedStops or {}) do prevPinned[prev.pinnedStops[i]] = true end
  local curPinned = {}
  for i = 1, #(snapshot.pinnedStops or {}) do curPinned[snapshot.pinnedStops[i]] = true end
  for i = 1, #(snapshot.pinnedStops or {}) do
    if not prevPinned[snapshot.pinnedStops[i]] then
      send({ changeType = "PIN", questId = snapshot.pinnedStops[i] })
    end
  end
  local unpinned = {}
  for qid in pairs(prevPinned) do
    if not curPinned[qid] then unpinned[#unpinned + 1] = qid end
  end
  table.sort(unpinned, function(a, b) return tostring(a) < tostring(b) end)
  for i = 1, #unpinned do
    send({ changeType = "UNPIN", questId = unpinned[i] })
  end
  local curSkipped = {}
  for k, v in pairs(snapshot.skippedStops or {}) do
    if v then curSkipped[k] = true end
  end
  for k, v in pairs(snapshot.skippedStops or {}) do
    if v and not (prev.skippedStops and prev.skippedStops[k]) then
      send({ changeType = "SKIP", questId = tonumber(k) or k })
    end
  end
  local unskipped = {}
  for k, v in pairs(prev.skippedStops or {}) do
    if v and not curSkipped[k] then
      unskipped[#unskipped + 1] = tonumber(k) or k
    end
  end
  table.sort(unskipped, function(a, b) return tostring(a) < tostring(b) end)
  for i = 1, #unskipped do
    send({ changeType = "UNSKIP", questId = unskipped[i] })
  end

  -- Pin ORDER (fix pass 29): the set diff above cannot express a
  -- reorder, and the Planner consumes pinnedStops in list order,
  -- so when the order the partner would hold after the set
  -- changes differs from the current order, the whole ordered
  -- list travels as one PINS delta. Sent after the PIN and UNPIN
  -- changes so the sender shadow, the diff baseline, and the
  -- partner record all settle on this order last.
  local resultingOrder = {}
  for i = 1, #(prev.pinnedStops or {}) do
    if curPinned[prev.pinnedStops[i]] then
      resultingOrder[#resultingOrder + 1] = prev.pinnedStops[i]
    end
  end
  for i = 1, #(snapshot.pinnedStops or {}) do
    if not prevPinned[snapshot.pinnedStops[i]] then
      resultingOrder[#resultingOrder + 1] = snapshot.pinnedStops[i]
    end
  end
  local orderDiffers = #resultingOrder ~= #(snapshot.pinnedStops or {})
  if not orderDiffers then
    for i = 1, #resultingOrder do
      if resultingOrder[i] ~= snapshot.pinnedStops[i] then
        orderDiffers = true
        break
      end
    end
  end
  if orderDiffers then
    local pinsCopy = {}
    for i = 1, #(snapshot.pinnedStops or {}) do
      pinsCopy[#pinsCopy + 1] = snapshot.pinnedStops[i]
    end
    send({ changeType = "PINS", pinnedStops = pinsCopy })
  end

  -- Flight paths diff (fix pass 9 Wave C, F09): any change to the
  -- known set, discovery or removal, travels as one FLIGHTS delta
  -- carrying the sender's whole current set.
  local function flightSetDiffers(a, b)
    a, b = a or {}, b or {}
    for k, v in pairs(a) do if v and not b[k] then return true end end
    for k, v in pairs(b) do if v and not a[k] then return true end end
    return false
  end
  if flightSetDiffers(prev.flightPaths, snapshot.flightPaths) then
    local flightCopy = {}
    for k, v in pairs(snapshot.flightPaths or {}) do
      if v then flightCopy[k] = true end
    end
    send({ changeType = "FLIGHTS", flightPaths = flightCopy })
  end

  -- Canonical facts diff (fix pass 8 party M4): any hearth or
  -- runIntent change travels as one FACTS delta.
  local function intentDiffers(a, b)
    a, b = a or {}, b or {}
    for k, v in pairs(a) do if v and not b[k] then return true end end
    for k, v in pairs(b) do if v and not a[k] then return true end end
    return false
  end
  local function hearthLocDiffers(a, b)
    if (a == nil) ~= (b == nil) then return true end
    if a == nil then return false end
    return a.zoneId ~= b.zoneId or a.x ~= b.x or a.y ~= b.y
  end
  -- Shortcut spell cooldowns (Gemini pass B) travel on the
  -- same FACTS carrier as the hearth facts: a cooldown change
  -- is a planning fact both seats must share, per seat. The
  -- trigger is readiness-based (round 2): the raw map is
  -- carried whenever the FACTS delta fires, but the delta
  -- fires for spell state only when a readiness digest
  -- changes, never for a countdown tick.
  local spellCdsCopy = nil
  if type(snapshot.spellCooldownSeconds) == "table" then
    spellCdsCopy = {}
    for k, v in pairs(snapshot.spellCooldownSeconds) do
      if type(v) == "number" then spellCdsCopy[k] = v end
    end
  end
  local spellUseCopy = nil
  if type(snapshot.spellUsable) == "table" then
    spellUseCopy = {}
    for k, v in pairs(snapshot.spellUsable) do
      if type(v) == "boolean" then spellUseCopy[k] = v end
    end
  end
  if snapshot.hearthAvailable ~= prev.hearthAvailable
      or snapshot.hearthCooldownSeconds ~= prev.hearthCooldownSeconds
      or spellReadinessDigest(snapshot)
        ~= spellReadinessDigest(prev)
      or hearthLocDiffers(snapshot.hearthstoneLocation, prev.hearthstoneLocation)
      or intentDiffers(snapshot.runIntent, prev.runIntent) then
    local locCopy = nil
    if snapshot.hearthstoneLocation ~= nil then
      locCopy = {
        zoneId = snapshot.hearthstoneLocation.zoneId,
        x = snapshot.hearthstoneLocation.x,
        y = snapshot.hearthstoneLocation.y,
      }
    end
    local intentCopy = {}
    for k, v in pairs(snapshot.runIntent or {}) do
      if v then intentCopy[k] = v end
    end
    send({
      changeType = "FACTS",
      hearthAvailable = snapshot.hearthAvailable,
      hearthCooldownSeconds = snapshot.hearthCooldownSeconds,
      spellCooldownSeconds = spellCdsCopy,
      spellUsable = spellUseCopy,
      hearthstoneLocation = locCopy,
      runIntent = intentCopy,
    })
  end

  -- Source-generation publication (round 2, V6, Rowan
  -- Q2): a new trusted source observation must reach the
  -- partner even when its contents are identical to the
  -- last publication, or a confirmation the partner is
  -- counting on can never land (the missed-confirmation
  -- failure). When the snapshot's source generations or
  -- statuses differ from the last sent values and no
  -- change above already carried them, they travel on a
  -- FACTS delta carrying the current hearth facts
  -- (unchanged values: a planning no-op).
  -- Independent tracks (round 3, W4): each source is
  -- satisfied only when its OWN generation and trust
  -- status are on a queued carrier in this cycle. Round 2
  -- tracked one shared generationsCarried Boolean, so a
  -- QUEST_ACCEPT (log metadata only) silently suppressed
  -- a completed-source trust change queued in the same
  -- cycle. The fallback FACTS below carries both sources,
  -- so either source's gap closes it.
  local logGenerationCarried = false
  local completedGenerationCarried = false
  for i = 1, #queuedChanges do
    if queuedChanges[i].logGeneration ~= nil then
      logGenerationCarried = true
    end
    if queuedChanges[i].completedGeneration ~= nil then
      completedGenerationCarried = true
    end
  end
  local logGenerationStale = snapshot.questLogGeneration ~= nil
    and (session.lastSentLogGeneration
        ~= snapshot.questLogGeneration
      or session.lastSentLogTrust ~= snapshot.questLogStatus)
  local completedGenerationStale =
    snapshot.completedGeneration ~= nil
    and (session.lastSentCompletedGeneration
        ~= snapshot.completedGeneration
      or session.lastSentCompletedTrust
        ~= snapshot.completedStatus)
  if (not logGenerationCarried and logGenerationStale)
      or (not completedGenerationCarried
        and completedGenerationStale) then
    local locCopy = nil
    if snapshot.hearthstoneLocation ~= nil then
      locCopy = {
        zoneId = snapshot.hearthstoneLocation.zoneId,
        x = snapshot.hearthstoneLocation.x,
        y = snapshot.hearthstoneLocation.y,
      }
    end
    local intentCopy = {}
    for k, v in pairs(snapshot.runIntent or {}) do
      if v then intentCopy[k] = v end
    end
    send({
      changeType = "FACTS",
      hearthAvailable = snapshot.hearthAvailable,
      hearthCooldownSeconds = snapshot.hearthCooldownSeconds,
      spellCooldownSeconds = spellCdsCopy,
      spellUsable = spellUseCopy,
      hearthstoneLocation = locCopy,
      runIntent = intentCopy,
    })
  end

  if p.zoneId ~= pp.zoneId or p.x ~= pp.x or p.y ~= pp.y then
    send({ changeType = "POSITION", zoneId = p.zoneId, x = p.x, y = p.y,
      timeSeconds = snapshot.serverTimeSeconds
        or snapshot.timeSeconds })
  end

  -- Became-unknown spell maps (DR-R4-07): a FACTS change
  -- whose spell map is nil while the baseline still holds
  -- a captured map is a removal, and it must say so
  -- explicitly, or the receiver reads the absent key as
  -- "unchanged" and the sender's own baseline never
  -- absorbs the nil (the digest then differs forever and
  -- the carrier re-emits on every cycle). Marked here,
  -- once, for every FACTS carrier however it was queued.
  for i = 1, #queuedChanges do
    local ch = queuedChanges[i]
    if ch.changeType == "FACTS" then
      if ch.spellCooldownSeconds == nil
          and prev.spellCooldownSeconds ~= nil then
        ch.spellCooldownUnknown = true
      end
      if ch.spellUsable == nil
          and prev.spellUsable ~= nil then
        ch.spellUsableUnknown = true
      end
    end
  end

  -- Publication cycle (publication contract D2, D8): the
  -- would-be published record is the diff baseline plus
  -- every queued change; its projection hash decides the
  -- cycle's revision. A cycle whose projection differs
  -- from the last published one opens the next revision,
  -- and its state-bearing carriers (every change except a
  -- same-zone position, which is sampling) carry the
  -- revision and the cycle's carrier total, so the
  -- receiver holds the revision whole at its completion
  -- boundary. A retry of an incompletely published
  -- revision re-states the total the revision was first
  -- published with, never a smaller recount: the
  -- receiver's boundary was established by the first
  -- publication (DR-R4-03's rule, at revision level).
  local cycleRecord = copyRecord(prev)
  for i = 1, #queuedChanges do
    applyToRecord(cycleRecord, queuedChanges[i])
  end
  local cycleHash = PartySync.ProjectionHash(cycleRecord)
  local cycleRev = session.currentRevision
  if session.lastPublishedProjectionHash == nil
      or cycleHash ~= session.lastPublishedProjectionHash then
    cycleRev = session.currentRevision + 1
  end
  local cycleBearing = 0
  for i = 1, #queuedChanges do
    local ch = queuedChanges[i]
    if ch.changeType ~= "POSITION" or ch.zoneId ~= prev.zoneId then
      ch.cycleBearing = true
      cycleBearing = cycleBearing + 1
    end
  end
  local cycleTotal = nil
  if cycleRev > session.currentRevision and cycleBearing > 0 then
    if session.revCarrierTotal ~= nil
        and session.revCarrierTotal.hash == cycleHash then
      cycleTotal = session.revCarrierTotal.total
    else
      cycleTotal = cycleBearing
    end
    session.revCarrierTotal = { hash = cycleHash,
      total = cycleTotal }
  end
  session.publicationCycle = { rev = cycleRev,
    total = cycleTotal }

  -- Flush (round 3, W3): annotate every carrier with its
  -- source's carrier total in this cycle, then emit in
  -- queue order. The totals are the receiver's explicit
  -- completion boundary for each generation: no inference
  -- from frame timing, queue drainage, or the coalescing
  -- window is involved on either side.
  local logCarrierTotal = 0
  local completedCarrierTotal = 0
  for i = 1, #queuedChanges do
    if queuedChanges[i].logGeneration ~= nil then
      logCarrierTotal = logCarrierTotal + 1
    end
    if queuedChanges[i].completedGeneration ~= nil then
      completedCarrierTotal = completedCarrierTotal + 1
    end
  end
  for i = 1, #queuedChanges do
    if queuedChanges[i].logGeneration ~= nil then
      queuedChanges[i].logTotal = logCarrierTotal
    end
    if queuedChanges[i].completedGeneration ~= nil then
      queuedChanges[i].compTotal = completedCarrierTotal
    end
  end
  local frames = {}
  local sentChanges = {}
  for i = 1, #queuedChanges do
    local change = queuedChanges[i]
    local f = PartySync.SendTypedDelta(session, change, now)
    if f ~= nil then
      for j = 1, #f do frames[#frames + 1] = f[j] end
      sentChanges[#sentChanges + 1] = change
    elseif change.changeType == "POSITION"
        and session.lastPositionSent ~= nil
        and session.lastPositionSent.zoneId == change.zoneId
        and session.lastPositionSent.x == change.x
        and session.lastPositionSent.y == change.y then
      -- Not emitted here, but already on the wire: a pending
      -- position queued earlier was flushed by Tick with exactly
      -- these coordinates, so the baseline may absorb it.
      sentChanges[#sentChanges + 1] = change
    end
  end

  session.lastSentSnapshot = snapshot
  -- Rebase rule (fix pass 9 Wave C, F09): the diff baseline
  -- advances ONLY by the changes that were actually emitted,
  -- applied onto the previous baseline. The old code copied the
  -- whole current snapshot into the baseline unconditionally, so a
  -- change SendTypedDelta gated or dropped (a POSITION inside its
  -- distance or interval gate, queued as pendingPosition) was
  -- absorbed without ever being sent, and no later SendDelta could
  -- emit it: the divergence was permanent until a full snapshot.
  local newRecord = copyRecord(prev)
  for i = 1, #sentChanges do
    applyToRecord(newRecord, sentChanges[i])
  end
  session.lastSentRecord = newRecord
  -- Revision bookkeeping (contract D2): the cycle's
  -- revision commits only for what actually published.
  -- Complete: the baseline reached the cycle's
  -- projection, and the revision stands. Nothing landed:
  -- the revision stays unpublished and its carrier total
  -- stands for the retry. Partial: the baseline moved to
  -- a projection neither side named; the revision number
  -- is spent on it, and the next publication is a full
  -- snapshot, so the pair converges on a complete
  -- replacement instead of an unrecoverable stage.
  session.publicationCycle = nil
  if cycleTotal ~= nil then
    local publishedHash =
      PartySync.ProjectionHash(session.lastSentRecord)
    if publishedHash == cycleHash then
      session.currentRevision = cycleRev
      session.lastPublishedRevision = cycleRev
      session.lastPublishedProjectionHash = cycleHash
      session.revCarrierTotal = nil
      session.projectionDiverged = false
    elseif publishedHash
        == session.lastPublishedProjectionHash then
      -- Nothing landed; bookkeeping stands for the retry.
    else
      session.currentRevision = cycleRev
      session.lastPublishedRevision = cycleRev
      session.lastPublishedProjectionHash = publishedHash
      session.revCarrierTotal = nil
      session.projectionDiverged = true
    end
  end
  if #frames == 0 then return nil end
  return frames
end

function PartySync.BroadcastPlanCommit(session, horizon, now)
  if session == nil or horizon == nil then return nil end
  if not hasPickedPartner(session) then return nil end
  if protocolGateFails(session) then return nil end
  session.localPlanHash = horizon.planHash
  if session.status ~= "synced" then return nil end
  if not PartySync.IsLeader(session) then return nil end
  local sig = horizon.planHash or ""
  if sig == session.lastBroadcastPlanHash and not session.needsPlanCommit then
    return nil
  end
  local qid = horizon.currentStep and horizon.currentStep.questId or 0
  local nextIds = {}
  for i = 1, #(horizon.nextSteps or {}) do
    nextIds[#nextIds + 1] = tostring(horizon.nextSteps[i].questId or 0)
  end
  -- The broadcast baseline commits only once the transport
  -- accepts the emit (fix pass 42, lens B2, the fp29 baseline
  -- rule): a refused PLAN_COMMIT must leave needsPlanCommit set
  -- and lastBroadcastPlanHash unset, or no later call retries
  -- and the partner never learns the plan.
  -- Commit provenance (contract D18): the commit names
  -- what it was priced from, as audit data, never as a
  -- gate: the leader's own planning revision at commit,
  -- the partner revision the leader had incorporated when
  -- it priced the plan, the partner session identity, the
  -- position sample of the partner record consumed, and
  -- the projection hashes on both sides where available.
  -- A commit without the keys audits as unknown on the
  -- receiver, never as mismatched. The legacy stateVersion
  -- key keeps its existing meaning (the leader's local
  -- snapshot counter); it is not comparable across
  -- clients and no provenance reading may treat it as a
  -- revision.
  local partnerRec = session.partnerState
  local frames = emitFrames(session, "PLAN_COMMIT", {
    leader = PartySync.UpdateLeader(session),
    planHash = sig,
    stateVersion = horizon.stateVersion or 0,
    stepQuest = qid,
    nextQuests = table.concat(nextIds, ","),
    t = math.floor(now or 0),
    cRev = session.currentRevision,
    iRev = session.incorporatedPartnerRev,
    iSid = session.remoteSessionId,
    iPosAt = partnerRec ~= nil
      and partnerRec.positionSampledAt or nil,
    phash = session.lastPublishedProjectionHash,
    iPhash = partnerRec ~= nil
      and PartySync.ProjectionHash(partnerRec) or nil,
  }, session.partnerName)
  if frames == nil then return nil end
  session.lastBroadcastPlanHash = sig
  session.needsPlanCommit = false
  return frames
end

function PartySync.SendChecksum(session, snapshot, localHorizon, now)
  if session == nil or snapshot == nil then return nil end
  if not hasPickedPartner(session) then return nil end
  -- Protocol gate (fix pass 16): no checksum travels while the
  -- announced protocols differ.
  if protocolGateFails(session) then return end
  if session.status ~= "synced" and session.status ~= "connecting" then
    return nil
  end
  local sig = (localHorizon and localHorizon.planHash)
    or (session.localPlanHash or "")
  -- The heartbeat timestamp advances only on an accepted emit
  -- (fix pass 42, lens B5): a refused checksum must not push the
  -- next heartbeat 30 seconds out.
  -- Projection attestation (contract D9): beside the
  -- legacy hash, the checksum carries the projection hash
  -- of the sender's last PUBLISHED projection (its diff
  -- baseline, the record the receiver should hold) and
  -- the revision it was published as. Hashing the
  -- published baseline, not the live snapshot, is what
  -- keeps unpublished drift (a sub-bucket XP change the
  -- triggers have not published) from manufacturing a
  -- mismatch. A session that has published nothing yet
  -- omits both keys.
  local frames = emitFrames(session, "CHECKSUM", {
    name = session.myName,
    hash = PartySync.HashState(snapshot),
    planHash = sig,
    phash = session.lastSentRecord ~= nil
      and PartySync.ProjectionHash(session.lastSentRecord)
      or nil,
    planRev = session.lastSentRecord ~= nil
      and session.lastPublishedRevision or nil,
  }, session.partnerName)
  if frames == nil then return nil end
  session.lastHeartbeatSentAt = now or 0
  return frames
end

function PartySync.SendResyncRequest(session, now)
  if session == nil or not hasPickedPartner(session) then return nil end
  -- Protocol gate (fix pass 18, sync F5): a resync request invites
  -- a full snapshot reply, so it is itself paused while the
  -- announced protocols differ.
  if protocolGateFails(session) then return nil end
  if now ~= nil and session.lastResyncAt ~= nil
      and (now - session.lastResyncAt) < PartySync.RESYNC_COOLDOWN then
    return nil
  end
  -- The cooldown timestamp and the count advance only on an
  -- accepted emit (fix pass 42, lens B5): a refused request must
  -- neither count as sent nor start the cooldown that would
  -- suppress the next genuine request.
  local frames = emitFrames(session, "RESYNC_REQUEST", {
    name = session.myName,
    reason = "checksum_or_plan_mismatch",
    lastSeq = session.lastSeenSeq or 0,
  }, session.partnerName)
  if frames == nil then return nil end
  if now ~= nil then session.lastResyncAt = now end
  session.resyncCount = session.resyncCount + 1
  return frames
end

function PartySync.Disconnect(session, sendBye)
  if session == nil then return end
  if sendBye and hasPickedPartner(session)
      and (session.status == "synced" or session.status == "connecting") then
    emitFrames(session, "BYE", { name = session.myName }, session.partnerName)
  end
  clearSyncState(session)
  session.status = "solo"
  session.statusMessage = "Solo mode"
  session.leader = session.myName
  session.lastLeader = session.myName
end

--- Receive a single raw addon frame string from `sender`. The transport
--- sender is authoritative: payload names are never trusted over it, and
--- messages from anyone other than the configured partner are ignored.
-- Build classification (contract D17): at equal protocol,
-- a partner running a different build has its observation
-- classified degraded for trust purposes. The flag rides
-- the partner record, where State's trust judgement reads
-- it; sync itself continues, and the hard version gates
-- are unchanged. Both builds must be known: an unknown
-- build on either side is no evidence.
local function stampBuildMismatch(session, record)
  if record == nil then return end
  if session.partnerBuildVersion ~= nil
      and session.buildVersion ~= nil
      and session.partnerBuildVersion ~= session.buildVersion then
    record.buildMismatch = true
  else
    record.buildMismatch = nil
  end
end

function PartySync.ReceiveFrame(session, sender, frame, localSnapshot, localHorizon, now)
  if session == nil or type(frame) ~= "string" then return nil end
  now = now or 0
  local proto, msgType, frameSender, seqRaw, sid, partRaw, totalRaw, chunk = string.match(
    frame, "^FG(%d+)|([A-Z_]+)|([^|]+)|(%d+)|([^|]*)|(%d+)/(%d+)|(.*)$"
  )
  if proto == nil then
    -- Legacy frame shape without senderName/sessionId fields.
    local p2, t2, s2, pa2, to2, c2 = string.match(
      frame, "^FG(%d+)|([A-Z_]+)|(%d+)|(%d+)/(%d+)|(.*)$")
    if p2 == nil then return nil, "malformed_frame" end
    proto, msgType, seqRaw, partRaw, totalRaw, chunk = p2, t2, s2, pa2, to2, c2
    frameSender, sid = nil, nil
  end
  if tonumber(proto) ~= PartySync.PROTO_VERSION then
    return nil, "unsupported_proto"
  end
  local seq = tonumber(seqRaw)
  local part = tonumber(partRaw)
  local total = tonumber(totalRaw)
  if not seq or not part or not total or part < 1 or part > total then
    return nil, "malformed_frame"
  end

  local senderClean = stripRealm(sender)
  if senderClean == nil or senderClean == session.myName then
    return nil, "self_echo"
  end
  local configured = session.configuredPartnerName or session.partnerName
  local unpaired = configured == nil or configured == ""
    or configured == stripRealm(session.myName)
  if not unpaired and senderClean ~= configured then
    return "IGNORED_NOT_PARTNER"
  end
  if unpaired and msgType ~= "HELLO" then
    -- No picked partner: no frame from anyone may move this
    -- session out of solo or draw a reply. A HELLO still falls
    -- through to its version and faction gates below, so a
    -- mismatched peer is reported as a mismatch rather than
    -- silently paired; the HELLO branch itself refuses to engage
    -- (no connecting state, no snapshot reply) while unpaired.
    return "IGNORED_NOT_PARTNER"
  end

  local rkey = tostring(sender) .. "|" .. msgType .. "|" .. tostring(sid or "")
    .. "|" .. tostring(seq)
  local buf = session.reassembly[rkey]
  if buf == nil then
    buf = { parts = {}, count = 0, total = total, createdAt = now }
    session.reassembly[rkey] = buf
    pruneReassembly(session, now)
    buf = session.reassembly[rkey]
    if buf == nil then return nil, "buffering" end
  end
  if buf.parts[part] == nil then
    buf.parts[part] = chunk
    buf.count = buf.count + 1
  end
  if buf.count < buf.total then
    return nil, "buffering"
  end
  session.reassembly[rkey] = nil

  local fullParts = {}
  for i = 1, buf.total do
    if buf.parts[i] == nil then return nil, "missing_chunk" end
    fullParts[i] = buf.parts[i]
  end
  local payload = deserializeKV(table.concat(fullParts, ""))
  local pName = senderClean

  -- Unpaired HELLO isolation (fix pass 18, sync F6): a HELLO from
  -- a player who was never picked records only a lightweight
  -- announcement (name and when heard). It must not set status,
  -- statusMessage, partnerSyncProto, partnerState, partnerHello,
  -- partnerPresence, or any sequence state, so a mismatched
  -- stranger cannot block or poison the real pairing path. This
  -- runs before the session-identity and sequence blocks below
  -- for exactly that reason.
  if unpaired and msgType == "HELLO" then
    session.unpairedAnnouncements = session.unpairedAnnouncements or {}
    local ann = session.unpairedAnnouncements
    ann[#ann + 1] = { name = pName, at = now }
    while #ann > 8 do table.remove(ann, 1) end
    return "IGNORED_NOT_PARTNER"
  end

  -- Refusal pre-checks (fix pass 50, B-2): two refusals are
  -- judged before session identity or sequence state moves, so
  -- they are side-effect free. A duplicate frame in the current
  -- session (sequence at or below the last seen) is STALE_SEQ,
  -- exactly what the sequence block below returns for it;
  -- judging it here first keeps a duplicate SNAPSHOT from being
  -- misreported as a snapshot problem. A SNAPSHOT with no
  -- snapshot version cannot apply in any session, and one whose
  -- version the current session already applied cannot apply
  -- again: both are STALE_SNAPSHOT here. The gated-out frame in
  -- the B-2 scenario carried a fresh sessionId and seq 5000, and
  -- under the old order the session-identity and sequence
  -- blocks re-keyed the session, wiped the partner record and
  -- protocol announcement, and set the sequence floor to 5000
  -- before the SNAPSHOT branch's own snapVer gate refused it;
  -- the partner's genuine next frame was then refused too,
  -- because the announcement was gone. A frame from a genuinely
  -- new session skips the same-session halves of both checks
  -- and is judged after the session change, as before (the
  -- fp42 rotation rule: the rotation is recorded, the old
  -- record dies with the old session, and the HELLO-first gate
  -- below refuses the frame itself). A version-mismatched
  -- snapshot also falls through, so the branch's version gate
  -- reports it exactly as before.
  -- Reject out-of-party presence and state before advancing sequence
  -- numbers, liveness, or session identity.
  if session.partyRoster ~= nil and not session.partyRoster[pName]
      and (msgType == "DELTA" or isStateBearing(msgType, payload)) then
    return "IGNORED_NOT_IN_PARTY"
  end
  local sameSession = sid == nil or sid == ""
    or session.remoteSessionId == nil or sid == session.remoteSessionId
  if sameSession and seq <= (session.lastSeenSeq or 0) then
    return "STALE_SEQ"
  end
  if msgType == "SNAPSHOT" and not versionGateFails(session, payload) then
    local snapVerPre = tonumber(payload.snapVer)
    if snapVerPre == nil then
      return "STALE_SNAPSHOT"
    end
    if sameSession
        and snapVerPre <= (session.lastAppliedSnapshotVersion or 0) then
      return "STALE_SNAPSHOT"
    end
  end

  -- Session identity: a new sessionId from the partner invalidates their
  -- old sequence numbers and snapshots, so tracking resets before the
  -- sequence check below.
  if sid ~= nil and sid ~= "" then
    if session.retiredSessionIds ~= nil
        and session.retiredSessionIds[sid] then
      return "IGNORED_RETIRED_SESSION"
    end
    if session.remoteSessionId == nil then
      session.remoteSessionId = sid
    elseif sid ~= session.remoteSessionId then
      if msgType ~= "HELLO" then
        return "IGNORED_SESSION_NOT_ADMITTED"
      end
      -- After a one-sided timeout the initiator has retired our old
      -- identity too. Rotate once on the synced responder, never on
      -- crossed HELLOs between two already connecting peers.
      if session.status == "synced" then
        clearSyncState(session)
        session.sessionId = generateSessionId(session.myName)
        session.seq = 0
        session.status = "connecting"
        session.connectingSince = now
      else
        session.retiredSessionIds = session.retiredSessionIds or {}
        session.retiredSessionIds[session.remoteSessionId] = true
      end
      session.remoteSessionId = sid
      session.lastSeenSeq = 0
      session.lastAppliedSnapshotVersion = 0
      session.reassembly = {}
      -- The old session's partner record, HELLO, and protocol
      -- announcement die with it (fix pass 42, lens B3): if they
      -- survived, the stale HELLO would satisfy the HELLO-first
      -- gate below and a delta from the restarted session would
      -- land on the old record with no new HELLO.
      session.partnerState = nil
      session.partnerHello = nil
      session.partnerSyncProto = nil
      -- Our HELLO announcement was made to the old session
      -- (fix pass 50, V1): the new session's HELLO draws a fresh
      -- one, which is what lets a reloaded partner's handshake
      -- complete against a session that handshaked long ago.
      session.helloSent = nil
      -- Revision bookkeeping is per session identity
      -- (contract D16): the new identity's revisions count
      -- from its own first publication, so the old
      -- identity's announced and incorporated high-water
      -- marks, its capability announcement, and its commit
      -- provenance die with it, exactly as its record does.
      session.partnerPlanRevCap = nil
      session.partnerPhashCap = nil
      session.announcedPartnerRev = nil
      session.incorporatedPartnerRev = nil
      session.lastCommitProvenance = nil
      session.projectionStage = nil
      session.srcStageLog = nil
      session.srcStageCompleted = nil
    end
  end

  -- Per-sender sequence enforcement within the current session.
  if seq <= (session.lastSeenSeq or 0) then
    return "STALE_SEQ"
  end
  local hadGap = seq > (session.lastSeenSeq or 0) + 1
  session.lastSeenSeq = seq
  session.lastSeenPartnerAt = now

  if msgType == "BYE" then
    clearSyncState(session)
    session.status = "solo"
    session.statusMessage = pName .. " disconnected. You are planning solo now; duo steps stay off until you sync again."
    session.leader = session.myName
    session.lastLeader = session.myName
    return "BYE"
  end

  if msgType == "HELLO" then
    session.partnerHello = payload
    session.partnerDataVersion = payload.dataVersion
    session.partnerTuningVersion = payload.tuningVersion
    -- Protocol announcement (fix pass 16): recorded from the
    -- picked partner's HELLO. An unpaired HELLO never reaches
    -- this branch (fix pass 18, sync F6).
    session.partnerSyncProto = tonumber(payload.sp) or 0
    session.helloKickSent = nil
    session.partnerBuildVersion = payload.bv
    -- Capability announcement (contract D9): recorded
    -- from the same HELLO. A peer that announced neither
    -- key is legacy for the whole session identity; the
    -- fields stay nil and every enforcement below keys on
    -- their presence, never on absence.
    session.partnerPlanRevCap = tonumber(payload.planRev)
    session.partnerPhashCap = tonumber(payload.phash)
    if session.partnerState ~= nil then
      stampBuildMismatch(session, session.partnerState)
    end
    session.partnerPresence = {
      name = pName,
      level = tonumber(payload.level) or 1,
      class = payload.class or "Warrior",
      faction = payload.faction or session.faction,
      race = payload.race or "Human",
      zoneId = nil,
      x = nil,
      y = nil,
    }
    -- Gate precedence on HELLO (fix pass 16): faction first, then
    -- protocol, then the data version gate. Faction is an identity
    -- property of the HELLO itself and no update can fix it, so it
    -- outranks both version gates (the phase suite's
    -- ps_faction_mismatch_rejected caught an initial protocol-first
    -- order pre-empting it for pre-announcement peers). Protocol
    -- outranks the data gate so a pre-announcement partner
    -- (protocol 0, whose data version also differs) gets the
    -- old-version warning and live presence instead of the data
    -- gate's dead partner record. The one precedence this changes
    -- from before fix pass 16: a HELLO failing both the faction and
    -- data gates now reports the faction mismatch.
    -- Faction gate (fix pass 30): a mismatch requires both sides
    -- to actually know their faction. An unknown faction (nil, a
    -- failed read) is not a mismatch; it is no evidence either
    -- way, and the version gates below still apply.
    if payload.faction ~= nil and session.faction ~= nil
        and payload.faction ~= session.faction then
      session.status = "faction_mismatch"
      session.partnerState = nil
      session.statusMessage = "Faction mismatch with " .. pName
      return "FACTION_MISMATCH"
    end
    if hasPickedPartner(session) and protocolGateFails(session) then
      return applyProtocolMismatch(session, pName)
    end
    if versionGateFails(session, payload) then
      return applyVersionMismatch(session, pName, payload)
    end
    if not hasPickedPartner(session) then
      -- Versions and faction agree, but nobody was picked: the
      -- handshake does not engage and no snapshot is returned.
      return "IGNORED_NOT_PARTNER"
    end
    -- Handshake honesty (fix pass 8 party H1): HELLO alone does not
    -- sync. The session stays in the connecting state until a
    -- positioned partner SNAPSHOT has been applied, so neither seat
    -- reports synced (or plans duo as if it were) during the window
    -- where the partner position is still unknown.
    -- A HELLO received while already synced (fix pass 50, V2) does
    -- not downgrade the session to connecting: the full partner
    -- record is already held, and flipping to connecting would
    -- kill this side's delta channel until a snapshot exchange
    -- the reply rules do not guarantee. The snapshot reply below
    -- still goes out, so a peer that re-announced because it lost
    -- its own state gets what it needs.
    if session.status ~= "synced" then
      -- Connecting window stamp (fix pass 67): as in
      -- StartHandshake, only the transition into connecting
      -- stamps it; a further HELLO inside the window leaves
      -- the original stamp standing.
      if session.status ~= "connecting" then
        session.connectingSince = now
      end
      session.status = "connecting"
      session.statusMessage = "Connecting to " .. pName .. "..."
    end
    session.partnerTimedOut = false
    PartySync.UpdateLeader(session)
    if session.partnerState == nil then
      -- A fresh skeleton supersedes any staged revision
      -- (Stage S3): the stage described the old record.
      session.projectionStage = nil
      -- Position stays unknown (nil) until a SNAPSHOT or POSITION delta
      -- supplies it. Nothing may fabricate it from the local player.
      session.partnerState = {
        name = pName,
        level = tonumber(payload.level) or 1,
        class = payload.class or "Warrior",
        faction = payload.faction or session.faction,
        race = payload.race or "Human",
        zoneId = nil,
        x = nil,
        y = nil,
        completedQuests = {},
        questLog = {},
        dungeonModes = {},
        flightPaths = {},
        skippedStops = {},
        pinnedStops = {},
        hearthAvailable = nil,
        hearthCooldownSeconds = nil,
        spellCooldownSeconds = nil,
        spellUsable = nil,
        hearthstoneLocation = nil,
        runIntent = {},
        professions = {},
        professionsComplete = false,
        reputations = {},
        knownSpells = {},
        knownSpellsComplete = false,
      }
    end
    -- Handshake completion (fix pass 50, V1): the reply to a HELLO
    -- is a SNAPSHOT, and the sender's SNAPSHOT is refused at the
    -- HELLO-first gate until the sender's protocol is announced
    -- here. A client that never started its own handshake (it
    -- booted grouped before its reconcile could engage, so no
    -- roster event ever fired on its side) therefore deadlocked
    -- the pair: it answered every HELLO with a SNAPSHOT the peer
    -- had to refuse, and the one-shot kick could not break the
    -- loop. When this session has sent no HELLO of its own, the
    -- received HELLO draws exactly one, announcing our protocol
    -- so the snapshot exchange can proceed in both directions.
    -- A session that already announced itself never replies with
    -- a second HELLO, so two handshaking clients cannot ping-pong.
    if not session.helloSent and localSnapshot ~= nil then
      local helloFrames = emitFrames(session, "HELLO",
        helloPayload(session, localSnapshot.player),
        session.partnerName)
      if helloFrames ~= nil then session.helloSent = true end
    end
    if localSnapshot ~= nil then
      PartySync.SendFullSnapshot(session, localSnapshot, now)
    end
    return "HELLO"
  end

  if session.status == "version_mismatch" or session.status == "faction_mismatch" then
    return "IGNORED_MISMATCH"
  end

  -- Party membership gate (fix pass 18, sync F3): when Init has
  -- reported a roster for this session, a state-bearing message
  -- counts only while its sender is currently in the party. A
  -- picked partner who left can no longer re-engage sync by frame
  -- alone (the send path falls back to whisper, which reaches
  -- ex-members). Presence and POSITION traffic are not gated here.
  -- HELLO-first gate (fix pass 18, sync F2): state-bearing types
  -- require the partner's announced protocol this session. Without
  -- a HELLO, partnerSyncProto is nil and the fp16 pause never
  -- engages, so nothing is applied and a handshake is kicked
  -- instead. A SNAPSHOT still runs its version gate first, so a
  -- lone mismatched snapshot reports the mismatch as before. The
  -- gate's position in the flow is deliberate (fix pass 50,
  -- B-2): it judges the CURRENT session, after the session
  -- change above has recorded a rotation and cleared the old
  -- session's announcement, which is what makes a restarted
  -- partner's pre-HELLO delta refuse here (the fp42 rule) while
  -- the pre-checks above keep an inapplicable SNAPSHOT from
  -- reaching the session change at all.
  if isStateBearing(msgType, payload) then
    if session.partnerSyncProto == nil then
      if msgType == "SNAPSHOT" and versionGateFails(session, payload) then
        return applyVersionMismatch(session, pName, payload)
      end
      -- Kick at most once per no-HELLO episode: the reply to a
      -- HELLO is a SNAPSHOT, not a HELLO, so kicking on every
      -- state frame would ping-pong HELLO and SNAPSHOT frames
      -- with a peer that never handshakes back. The flag clears
      -- when a HELLO lands (below) and on clearSyncState.
      if localSnapshot ~= nil and not session.helloKickSent then
        session.helloKickSent = true
        PartySync.StartHandshake(session, localSnapshot, now)
      end
      return "IGNORED_NO_HELLO"
    end
  end

  -- Protocol pause (fix pass 16): while protocols differ, no
  -- state-bearing traffic is applied in either direction (snapshots,
  -- deltas, plan commits, checksums, and resync replies all stop
  -- here). A POSITION delta still updates the display-only presence
  -- record so the partner stays visible. The gate keys off the
  -- announced protocol, not the status, so a StartHandshake status
  -- flip cannot reopen the pause before the partner re-announces.
  if protocolGateFails(session) then
    if msgType == "DELTA" and payload.dtype == "POSITION" then
      local pres = session.partnerPresence
      if pres ~= nil then
        pres.zoneId = tonumber(payload.zoneId) or pres.zoneId
        pres.x = tonumber(payload.x) or pres.x
        pres.y = tonumber(payload.y) or pres.y
      end
      return "POSITION"
    end
    return "IGNORED_PROTOCOL_MISMATCH"
  end

  if msgType == "RESYNC_REQUEST" then
    if localSnapshot ~= nil then
      PartySync.SendFullSnapshot(session, localSnapshot, now)
    end
    return "RESYNC_REQUEST"
  end

  if msgType == "SNAPSHOT" then
    -- Reconciliation step 1: the version gate applies on SNAPSHOT receipt,
    -- not only on HELLO. A lone snapshot with mismatched versions never
    -- syncs and never merges.
    if versionGateFails(session, payload) then
      return applyVersionMismatch(session, pName, payload)
    end
    -- Capability downgrade protection (contract D9): a
    -- peer that announced revision support owes every
    -- state-bearing publication its revision. A snapshot
    -- without one is an incomplete publication: it is
    -- refused whole, before any session state moves, and
    -- the observation is degraded by the refusal itself
    -- (nothing incorporates, nothing counts). A peer that
    -- never announced the capability is legacy and this
    -- check never fires for it.
    local snapPlanRev = payload.planRev ~= nil and tonumber(payload.planRev) or nil
    if snapPlanRev ~= nil and (snapPlanRev < 0 or snapPlanRev ~= math.floor(snapPlanRev)) then
      return "IGNORED_MALFORMED_PUBLICATION"
    end
    if snapPlanRev == nil
        and (session.partnerPlanRevCap ~= nil or payload.planRev ~= nil) then
      return "IGNORED_MALFORMED_PUBLICATION"
    end
    session.partnerDataVersion = payload.dataVersion or session.partnerDataVersion
    session.partnerTuningVersion = payload.tuningVersion or session.partnerTuningVersion
    local snapVer = tonumber(payload.snapVer)
    if snapVer == nil then
      -- snapVer gate (fix pass 8 party L5): a SNAPSHOT without a
      -- snapshot version fails the version gate like a stale one;
      -- it must not bypass the monotonic check. Sequence gating
      -- above is unchanged.
      return "STALE_SNAPSHOT"
    end
    if snapVer <= (session.lastAppliedSnapshotVersion or 0) then
      return "STALE_SNAPSHOT"
    end
    session.lastAppliedSnapshotVersion = snapVer
    local partnerCompleted = PartySync.DecodeIdRanges(payload.comp)
    -- Cooldown decode (DR-R4-07): an absent key means the
    -- dimension was never captured and the field stays
    -- nil. Written as an explicit branch, not the and/or
    -- idiom: `cond and nil or decode(...)` evaluates the
    -- decode on the absent path too, and the numeric
    -- codec returns an empty table for nil, which would
    -- fabricate a captured empty map.
    local snapSpellCds = nil
    if payload.spellCds ~= nil then
      snapSpellCds = decodeNumMap(payload.spellCds)
    end
    local newRecord = {
      name = pName,
      level = tonumber(payload.level) or 1,
      class = payload.class or "Warrior",
      faction = payload.faction or session.faction,
      race = payload.race or "Human",
      zoneId = tonumber(payload.zoneId),
      x = tonumber(payload.x),
      y = tonumber(payload.y),
      xp = tonumber(payload.xp),
      xpMax = tonumber(payload.xpMax),
      restedXp = tonumber(payload.rst),
      completedQuests = partnerCompleted,
      questLog = decodeQuestLog(payload.log),
      dungeonModes = decodeModes(payload.modes),
      flightPaths = decodeKeySet(payload.flight),
      skippedStops = PartySync.DecodeIdRanges(payload.skipped),
      pinnedStops = decodeIdList(payload.pinned),
      hearthAvailable = decodeTriState(payload.hearthAvail),
      hearthCooldownSeconds = tonumber(payload.hearthCd),
      -- Cooldowns (DR-R4-07): the absent-key rule above,
      -- decoded into snapSpellCds before this literal.
      spellCooldownSeconds = snapSpellCds,
      -- Usability (round 2): an absent key decodes to nil
      -- (dimension never captured), a present key to a
      -- captured map, preserving the nil versus empty
      -- distinction the numeric codec collapses.
      spellUsable = payload.spellUse == nil and nil
        or decodeBoolMap(payload.spellUse),
      hearthstoneLocation = decodeHearthLoc(payload.hearthLoc),
      runIntent = decodeIntent(payload.intent),
      -- Gate facts (fix pass 50, V4, protocol 5): decoded from
      -- the payload keys the sender's SNAPSHOT now carries, in
      -- the same shapes the local snapshot carries them.
      professions = decodeNumMap(payload.prof),
      professionsComplete = payload.profC == "1",
      reputations = decodeNumMap(payload.rep),
      knownSpells = PartySync.DecodeIdRanges(payload.spells),
      knownSpellsComplete = payload.spellsC == "1",
      -- Completion-history confidence (Corrective Program
      -- Pass 1, DR-R4-12): an absent key decodes to false,
      -- the pre-pass treatment of a peer that does not send
      -- it.
      completedHistoryPartial = payload.compPartial == "1",
      stateVersion = tonumber(payload.sv) or 1,
      hash = payload.hash,
      -- Position sampling stamp (contract D10) and the
      -- revision this snapshot publishes (D2): receiver
      -- bookkeeping on the record, not wire format, and
      -- neither is covered by HashState.
      positionSampledAt = tonumber(payload.posAt),
      projectionRev = tonumber(payload.planRev),
    }
    -- Carried-hash verification (fix pass 50, B-3): the DELTA
    -- path has always verified its per-change hash and rolled
    -- back on a mismatch; the SNAPSHOT path stored the carried
    -- hash without ever checking it, and reassembly keeps the
    -- first copy of a chunk, so one conflicting chunk produced a
    -- record whose contents did not match its own hash and was
    -- applied as synced. The record is built locally first and
    -- verified here, before any session state moves: a mismatch
    -- rejects the snapshot and asks for a fresh one, exactly the
    -- DELTA path's answer to a failed verify.
    if payload.hash ~= nil
        and PartySync.HashState(newRecord) ~= payload.hash then
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    -- A6 reconciliation list (fix pass 8 party M2): the differing
    -- completed quest ids, completed by exactly one side at
    -- reconciliation time, stored explicitly on the session for
    -- the party display, not as counts only.
    if localSnapshot ~= nil and localSnapshot.completedQuests ~= nil then
      local differing = {}
      for k, v in pairs(localSnapshot.completedQuests) do
        if v and not partnerCompleted[k] then differing[#differing + 1] = tonumber(k) or k end
      end
      for k, v in pairs(partnerCompleted) do
        if v and not localSnapshot.completedQuests[k] then
          differing[#differing + 1] = tonumber(k) or k
        end
      end
      table.sort(differing, function(a, b)
        if type(a) == "number" and type(b) == "number" then return a < b end
        return tostring(a) < tostring(b)
      end)
      session.lastReconciliation = { differingQuestIds = differing, at = now }
    end
    session.status = "synced"
    session.connectingSince = nil
    session.statusMessage = "Synced with " .. pName
    session.partnerTimedOut = false
    -- Applied-frame observation identity (publication
    -- contract D13): a SNAPSHOT restates the whole log and
    -- the completed set, so this frame is the latest
    -- observation of both partner sources. The stamp is
    -- receiver-local bookkeeping on the record; it is not
    -- wire format and HashState does not cover it.
    newRecord.logObsSession = sid
    newRecord.logObsSeq = seq
    newRecord.completedObsSession = sid
    newRecord.completedObsSeq = seq
    -- Source observation identity (round 2, V6): the
    -- sender's per-source generations and trust statuses,
    -- stamped here, after the carried-hash verification
    -- above, so an unverified frame never mints an
    -- identity. A peer whose payload carries no source
    -- keys leaves these nil: unavailable for destructive
    -- confirmation, never an invented identity (Rowan Q2).
    -- Verified publication (round 5): the stamp is no
    -- longer a direct copy of the payload. The carried
    -- hash check above runs only when a hash is present,
    -- so a generation-bearing snapshot without one was
    -- never verified at all, and a malformed generation
    -- or a missing session identity passed through as a
    -- trusted identity. resolveSnapshotSource applies
    -- the DELTA path's classification per source: only
    -- verified metadata incorporates; unverified or
    -- malformed metadata stamps the source degraded; and
    -- omission by a peer already source-aware in this
    -- session degrades instead of reading as legacy.
    local hashVerified = payload.hash ~= nil
    local logGen, logStatus = resolveSnapshotSource(
      session, "log", payload.logGen, payload.logTrust,
      hashVerified, sid)
    newRecord.logSrcSession = sid
    newRecord.logSrcGen = logGen
    newRecord.logSrcStatus = logStatus
    local compGen, compStatus = resolveSnapshotSource(
      session, "completed", payload.compGen,
      payload.compTrust, hashVerified, sid)
    newRecord.completedSrcSession = sid
    newRecord.completedSrcGen = compGen
    newRecord.completedSrcStatus = compStatus
    -- A snapshot restates both sources whole, so it IS
    -- their completion boundary (round 3, W3): any staged
    -- generation from the delta stream is superseded, and
    -- the staging counters reset with the record.
    session.srcStageLog = nil
    session.srcStageCompleted = nil
    -- Revision incorporation (contract D2, D16): the
    -- snapshot's revision is incorporated whole, and the
    -- announced high-water mark moves with it. A snapshot
    -- also supersedes any staged partial revision: the
    -- stage is discarded, never merged (Stage S3).
    session.projectionStage = nil
    if payload.planRev ~= nil then
      local rev = tonumber(payload.planRev)
      if rev ~= nil then
        session.incorporatedPartnerRev = rev
        if session.announcedPartnerRev == nil
            or rev > session.announcedPartnerRev then
          session.announcedPartnerRev = rev
        end
        newRecord.announcedRev = session.announcedPartnerRev
      end
    end
    stampBuildMismatch(session, newRecord)
    session.partnerState = newRecord
    recordPartnerPosition(session, session.partnerState.zoneId,
      session.partnerState.x, session.partnerState.y, now)
    PartySync.UpdateLeader(session)
    if hadGap then PartySync.SendResyncRequest(session, now) end
    -- Snapshot reply rule: reply with our snapshot when we have
    -- sent none this session, or when the one we sent went out
    -- while we were still connecting and is therefore owed a
    -- re-send (fix pass 50, B-1: a multi-chunk snapshot partly
    -- lost in that window otherwise never travels again, and
    -- the sender waits on the skeleton record until a heartbeat
    -- rescues it). The owed marker is consumed by the re-send,
    -- and this branch runs with the status already synced, so
    -- the re-send does not re-arm it: the exchange terminates.
    if localSnapshot ~= nil
        and (session.lastSentSnapshot == nil or session.snapshotReplyOwed) then
      local replyFrames = PartySync.SendFullSnapshot(session, localSnapshot, now)
      if replyFrames ~= nil then session.snapshotReplyOwed = nil end
    end
    return "SNAPSHOT"
  end

  if msgType == "DELTA" then
    if session.partnerState == nil then
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    local dtype = payload.dtype
    if dtype == nil then
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    local ps = session.partnerState
    -- Capability downgrade protection (contract D9), the
    -- DELTA arm of the SNAPSHOT check above: a capable
    -- peer's state-bearing delta without a valid numeric
    -- revision is an incomplete publication and is refused
    -- before the record backup is even taken, so nothing
    -- about the frame incorporates or counts. Position
    -- sampling is not state-bearing; a position that crosses
    -- zones is (zone is a projection component).
    local frameRev = nil
    if payload.planRev ~= nil then
      local parsedRev = tonumber(payload.planRev)
      if parsedRev == nil or parsedRev < 0 or parsedRev ~= math.floor(parsedRev) then
        return "IGNORED_MALFORMED_PUBLICATION"
      end
      frameRev = parsedRev
    end
    local frameRevN = nil
    if payload.revN ~= nil then
      local parsedN = tonumber(payload.revN)
      if parsedN == nil or parsedN < 1 or parsedN ~= math.floor(parsedN) then
        return "IGNORED_MALFORMED_PUBLICATION"
      end
      frameRevN = parsedN
    end
    if frameRev == nil
        and session.partnerPlanRevCap ~= nil
        and (dtype ~= "POSITION"
          or (tonumber(payload.zoneId) ~= nil
            and ps.zoneId ~= nil
            and tonumber(payload.zoneId) ~= ps.zoneId)) then
      return "IGNORED_MALFORMED_PUBLICATION"
    end
    -- Revision staging (contract D15, DR-R4-02; Stage
    -- S3): a state-bearing carrier of the NEXT revision
    -- does not apply to the live record. It stages on a
    -- shadow record, verifies against the sender's
    -- per-delta hash chain there, and the whole revision
    -- commits at the cycle's carrier boundary (revN). A
    -- bearing zone-crossing POSITION also stages on the
    -- shadow record so its hash verifies against earlier
    -- staged carriers in the same cycle and the whole
    -- revision commits atomically on the boundary carrier.
    local stageTarget = nil
    if frameRev ~= nil
        and session.partnerPlanRevCap ~= nil then
      local incorporated = session.incorporatedPartnerRev or 0
      local bearing = dtype ~= "POSITION" or frameRevN ~= nil
      if bearing and frameRev > incorporated + 1 then
        session.projectionStage = nil
        PartySync.SendResyncRequest(session, now)
        return "RESYNC_NEEDED"
      end
      if bearing and frameRev == incorporated + 1 then
        local st = session.projectionStage
        if st ~= nil and st.rev == frameRev
            and frameRevN ~= nil and st.total ~= frameRevN then
          session.projectionStage = nil
          return "IGNORED_MALFORMED_PUBLICATION"
        end
        if st == nil or st.rev ~= frameRev then
          st = { rev = frameRev,
            total = frameRevN or 1, count = 0,
            record = nil }
          session.projectionStage = st
        end
        stageTarget = st
      end
    end
    -- Snapshot the record before applying anything (fix pass 42,
    -- lens B4): under staging, the record being snapshotted and
    -- applied to is the stage's shadow record, and the live
    -- record is not touched at all until the revision commits.
    local target = ps
    if stageTarget ~= nil then
      if stageTarget.record == nil then
        stageTarget.record = copyRecord(ps)
      end
      target = stageTarget.record
    end
    local recordBackup = copyRecord(target)
    local versionBackup = target.stateVersion
    target.stateVersion = tonumber(payload.sv)
      or target.stateVersion
    -- Pre-change projection hash (Stage S4, DR-R4-05):
    -- compared against the applied record at the return
    -- to classify a verified delta that changed no
    -- projection content as metadata-only.
    local preProjHash = PartySync.ProjectionHash(recordBackup)
    local change = { changeType = dtype }
    change.questId = tonumber(payload.questId)
    change.level = tonumber(payload.level)
    -- Publication stamps (contract D2, D8, D10): the
    -- revision the frame belongs to, the carrier total of
    -- its publication cycle where the sender stated one,
    -- and the position sample time.
    change.planRev = tonumber(payload.planRev)
    change.revN = tonumber(payload.revN)
    change.posAt = tonumber(payload.posAt)
    change.dungeonId = payload.dungeonId
    change.mode = payload.mode
    change.zoneId = tonumber(payload.zoneId)
    change.x = tonumber(payload.x)
    change.y = tonumber(payload.y)
    change.xp = tonumber(payload.xp)
    change.xpMax = tonumber(payload.xpMax)
    change.restedXp = tonumber(payload.rst)
    if payload.entry ~= nil and payload.entry ~= "" then
      local entries = decodeQuestLog(payload.entry)
      change.entry = entries[1]
      if change.questId == nil and change.entry ~= nil then
        change.questId = change.entry.questId
      end
    end
    if payload.hearthAvail ~= nil then
      -- Same tri-state field as the snapshot decode: route it
      -- through decodeTriState so a malformed value decodes to
      -- nil (unknown) here too, never to a fabricated false.
      change.hearthAvailable = decodeTriState(payload.hearthAvail)
    end
    change.hearthCooldownSeconds = tonumber(payload.hearthCd)
    if payload.spellCds ~= nil then
      change.spellCooldownSeconds = decodeNumMap(payload.spellCds)
    end
    if payload.spellCdsUnknown ~= nil then
      change.spellCooldownUnknown = true
    end
    if payload.spellUse ~= nil then
      change.spellUsable = decodeBoolMap(payload.spellUse)
    end
    if payload.spellUseUnknown ~= nil then
      change.spellUsableUnknown = true
    end
    if payload.hearthLoc ~= nil then
      change.hearthstoneLocation = decodeHearthLoc(payload.hearthLoc)
    end
    if payload.intent ~= nil then
      change.runIntent = decodeIntent(payload.intent)
    end
    if payload.modes ~= nil then change.dungeonModes = decodeModes(payload.modes) end
    if payload.pins ~= nil then
      change.pinnedStops = decodeIdList(payload.pins)
    end
    if payload.flight ~= nil then
      change.flightPaths = decodeKeySet(payload.flight)
    end
    applyChange(target, change)
    -- Integrity: the sender hashes its state after this single change;
    -- a mismatch means the delta stream diverged and a resync follows.
    -- The periodic CHECKSUM remains the backstop verification.
    local actualHash = PartySync.HashState(target)
    if payload.hash ~= nil and payload.hash ~= actualHash then
      -- Verify failed, so the change never happened on this
      -- record: restore every field applyChange can touch (plus
      -- the stateVersion written above) from the backup. Under
      -- staging the record restored is the shadow, which the
      -- resync's snapshot supersedes anyway; the stage is
      -- discarded so no later carrier can commit a chain
      -- whose middle failed verification.
      target.level = recordBackup.level
      target.zoneId = recordBackup.zoneId
      target.x = recordBackup.x
      target.y = recordBackup.y
      target.xp = recordBackup.xp
      target.xpMax = recordBackup.xpMax
      target.restedXp = recordBackup.restedXp
      target.completedQuests = recordBackup.completedQuests
      target.questLog = recordBackup.questLog
      target.dungeonModes = recordBackup.dungeonModes
      target.skippedStops = recordBackup.skippedStops
      target.pinnedStops = recordBackup.pinnedStops
      target.flightPaths = recordBackup.flightPaths
      target.hearthAvailable = recordBackup.hearthAvailable
      target.hearthCooldownSeconds = recordBackup.hearthCooldownSeconds
      target.spellCooldownSeconds = recordBackup.spellCooldownSeconds
      target.spellUsable = recordBackup.spellUsable
      target.hearthstoneLocation = recordBackup.hearthstoneLocation
      target.runIntent = recordBackup.runIntent
      target.professions = recordBackup.professions
      target.professionsComplete = recordBackup.professionsComplete
      target.reputations = recordBackup.reputations
      target.knownSpells = recordBackup.knownSpells
      target.knownSpellsComplete = recordBackup.knownSpellsComplete
      target.positionSampledAt = recordBackup.positionSampledAt
      target.stateVersion = versionBackup
      if stageTarget ~= nil then
        session.projectionStage = nil
      end
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    -- Applied-frame observation identity (publication
    -- contract D13), stamped only after the delta verifies:
    -- a QUEST_ACCEPT, QUEST_COMPLETE, or QUEST_ABANDON delta
    -- is a new observation of the partner quest log; a
    -- QUEST_COMPLETE delta is also a new observation of the
    -- completed set. POSITION, XP, LEVEL, and the other
    -- delta types observe neither source, however much they
    -- advance the record.
    if dtype == "QUEST_ACCEPT" or dtype == "QUEST_COMPLETE"
        or dtype == "QUEST_ABANDON" then
      target.logObsSession = sid
      target.logObsSeq = seq
      if dtype == "QUEST_COMPLETE" then
        target.completedObsSession = sid
        target.completedObsSeq = seq
      end
    end
    -- Source observation identity (round 2, V6), likewise
    -- stamped only after the delta's hash verified: a
    -- delta carrying source keys restates the sender's
    -- current source generations, whatever its type (a
    -- FACTS delta is the generation-only carrier). Absent
    -- keys leave the fields as they were.
    -- Completion boundary (round 3, W3): the stamp no
    -- longer lands on the first carrier. Each source's
    -- generation publishes through stageSourceGeneration,
    -- which counts this generation's applied carriers
    -- against the total the sender carried (logN, compN)
    -- and publishes only at the boundary; while a
    -- generation is staged, the record keeps the previous
    -- published identity and carries the staged marker
    -- State preserves the previous observation under.
    -- Validation (round 4, X2): a generation-bearing
    -- frame's metadata must be complete and well-formed
    -- before a carrier counts toward publication: a
    -- nonempty session identity, an integral non-negative
    -- source generation, a recognized trust status, a
    -- positive integer carrier total, and a hash on the
    -- frame that verified (a mismatch returned above; an
    -- absent hash was never verified, so it fails here).
    -- Missing or malformed metadata on a generation-
    -- bearing frame degrades the source's staged
    -- observation through the same helper; it never
    -- publishes as a single-carrier generation.
    -- Classification: a frame is generation-bearing for a
    -- source only when it carries that source's
    -- generation key. State stamps a trust status on
    -- every snapshot, including verdict-less adapters
    -- that supply no generation at all, so a trust key
    -- (or a carrier total) without a generation is the
    -- legacy surface, not malformed metadata: it stages
    -- nothing and keeps the pre-round-3 behaviour
    -- (round 2, Q2; the fp50 suite's verdict-less pair is
    -- the standing witness). The pre-generation contents
    -- handed to the helper are the record backup's,
    -- captured before applyChange ran (D1).
    local function stageDeltaSource(source, genRaw,
        trustRaw, totalRaw, preContents)
      if genRaw == nil then return end
      local gen = tonumber(genRaw)
      local total = tonumber(totalRaw)
      local valid = payload.hash ~= nil
        and sid ~= nil and sid ~= ""
        and gen ~= nil and gen >= 0
        and gen == math.floor(gen)
        and (trustRaw == "trusted"
          or trustRaw == "degraded"
          or trustRaw == "unavailable")
        and total ~= nil and total >= 1
        and total == math.floor(total)
      stageSourceGeneration(session, target, source, gen,
        trustRaw, total, sid, preContents, valid)
    end
    stageDeltaSource("log", payload.logGen,
      payload.logTrust, payload.logN,
      recordBackup.questLog)
    stageDeltaSource("completed", payload.compGen,
      payload.compTrust, payload.compN,
      recordBackup.completedQuests)
    -- Omission by a source-aware peer (round 5): a
    -- source-mutating delta carrying no generation key
    -- for a source is the legacy surface only when the
    -- peer never entered the source-generation protocol
    -- (the J5 classification pin: a trust key or a total
    -- without a generation stages nothing, and a
    -- non-mutating frame mutates no source either way).
    -- When the peer has established source-generation
    -- support for that source in this session (awareness
    -- recorded from verified publications only), the
    -- omission is a protocol gap on a publication that
    -- did mutate the source: the source's observation
    -- degrades through the staging poison, so State
    -- serves the pre-publication contents under a
    -- degraded stamp and the mutation mints no
    -- confirmation, exactly the fail-closed shape an
    -- invalid carrier gets above.
    local function degradeOmittedSource(source, genRaw,
        mutates, preContents)
      if genRaw ~= nil or not mutates then return end
      local awareKey = source == "log" and "srcAwareLog"
        or "srcAwareCompleted"
      if sid == nil or sid == ""
          or session[awareKey] ~= sid then return end
      local genField = source == "log" and "logSrcGen"
        or "completedSrcGen"
      local statusField = source == "log" and "logSrcStatus"
        or "completedSrcStatus"
      stageSourceGeneration(session, target, source,
        target[genField], target[statusField], nil, sid,
        preContents, false)
    end
    degradeOmittedSource("log", payload.logGen,
      dtype == "QUEST_ACCEPT" or dtype == "QUEST_COMPLETE"
        or dtype == "QUEST_ABANDON",
      recordBackup.questLog)
    degradeOmittedSource("completed", payload.compGen,
      dtype == "QUEST_COMPLETE",
      recordBackup.completedQuests)
    if dtype == "POSITION" then
      if stageTarget ~= nil then
        stageTarget.hasBearingPosition = true
      else
        recordPartnerPosition(session, ps.zoneId, ps.x, ps.y, now)
      end
    end
    -- Revision bookkeeping (contract D2, D16; staging
    -- Stage S3): the announced high-water mark moves on
    -- any verified frame that names a higher revision,
    -- staged or not (an announcement is metadata about
    -- the sender, not an incorporation). Incorporation
    -- moves only when a revision commits whole at its
    -- carrier boundary; a carrier applying directly at or
    -- below the incorporated revision is republication
    -- and moves nothing.
    local stageCommitted = false
    if change.planRev ~= nil then
      if session.announcedPartnerRev == nil
          or change.planRev > session.announcedPartnerRev then
        session.announcedPartnerRev = change.planRev
      end
      ps.announcedRev = session.announcedPartnerRev
      if stageTarget ~= nil then
        stageTarget.count = stageTarget.count + 1
        if stageTarget.count >= stageTarget.total
            and stageTarget.record ~= nil then
          local rec = stageTarget.record
          -- If no bearing POSITION updated the staged record, copy the
          -- live record's newest same-zone sample onto the committed
          -- record. If a bearing zone-crossing POSITION staged inside
          -- this revision, keep the staged position unless a strictly
          -- newer live sample arrived after it.
          local liveNewer = not stageTarget.hasBearingPosition
            or (ps.positionSampledAt ~= nil
              and rec.positionSampledAt ~= nil
              and ps.positionSampledAt > rec.positionSampledAt
              and ps.zoneId == rec.zoneId)
          if liveNewer then
            rec.zoneId = ps.zoneId
            rec.x = ps.x
            rec.y = ps.y
            rec.positionSampledAt = ps.positionSampledAt
          end
          rec.announcedRev = session.announcedPartnerRev
          rec.projectionRev = stageTarget.rev
          rec.hash = actualHash
          session.partnerState = rec
          session.incorporatedPartnerRev = stageTarget.rev
          session.projectionStage = nil
          stageCommitted = true
          if stageTarget.hasBearingPosition
              and rec.zoneId ~= nil and rec.x ~= nil and rec.y ~= nil then
            recordPartnerPosition(session, rec.zoneId, rec.x, rec.y, now)
          end
        end
      elseif change.planRev
          <= (session.incorporatedPartnerRev or 0) then
        ps.projectionRev = session.incorporatedPartnerRev
      end
    end
    target.hash = actualHash
    if hadGap then PartySync.SendResyncRequest(session, now) end
    if stageTarget ~= nil then
      if not stageCommitted then
        -- Held (Stage S3): the revision is not incorporated
        -- yet, so the frame is not a state change for
        -- planning; the last incorporated revision stays in
        -- force until the boundary carrier lands.
        return "DELTA_STAGED"
      end
      return "DELTA"
    end
    -- Presence classification (fix pass 24, F06a): a non-bearing
    -- same-zone POSITION delta is display-only presence, so it
    -- returns its own result and Init does not treat it as a
    -- state-bearing delta.
    if dtype == "POSITION" then return "POSITION" end
    if stageTarget == nil
        and PartySync.ProjectionHash(ps) == preProjHash then
      -- Metadata-only (Stage S4, DR-R4-05): the verified
      -- delta changed no projection content. The standing
      -- shape is a fresh source observation of identical
      -- contents on the generation carrier the protocol
      -- requires for confirmation counting. The record
      -- already holds the metadata; Init's frame handler
      -- schedules recomputes for DELTA and SNAPSHOT only,
      -- so this classification is what stops an idle
      -- observation from sustaining replanning, while the
      -- tracker still counts the observation at the next
      -- natural recompute.
      return "DELTA_META"
    end
    return "DELTA"
  end

  if msgType == "PLAN_COMMIT" then
    -- Leader only: a commit from anyone who is not the session leader is
    -- ignored outright.
    local leader = PartySync.UpdateLeader(session)
    if pName ~= leader then
      return "IGNORED_NOT_LEADER"
    end
    if payload.leader ~= nil and stripRealm(payload.leader) ~= leader then
      return "IGNORED_NOT_LEADER"
    end
    session.partnerPlanHash = payload.planHash
    -- Commit provenance (contract D18): stored as audit
    -- data only. A commit that carries none of the keys
    -- (a legacy leader) audits as unknown in every field,
    -- never as mismatched, and no gate reads this table.
    session.lastCommitProvenance = {
      commitRevision = tonumber(payload.cRev),
      incorporatedRevision = tonumber(payload.iRev),
      incorporatedSessionId = payload.iSid,
      incorporatedPositionAt = tonumber(payload.iPosAt),
      leaderProjectionHash = payload.phash,
      incorporatedProjectionHash = payload.iPhash,
    }
    -- The commit's own revision is also an announcement
    -- of the leader's latest published revision (D12's
    -- announced-versus-incorporated distinction).
    if payload.cRev ~= nil then
      local announced = tonumber(payload.cRev)
      if announced ~= nil and (session.announcedPartnerRev == nil
          or announced > session.announcedPartnerRev) then
        session.announcedPartnerRev = announced
        if session.partnerState ~= nil then
          session.partnerState.announcedRev = announced
        end
      end
    end
    local mySig = localHorizon and localHorizon.planHash
    if mySig ~= nil and payload.planHash ~= "" and payload.planHash ~= mySig then
      PartySync.SendResyncRequest(session, now)
      return "PLAN_MISMATCH_RESYNC"
    end
    return "PLAN_COMMIT"
  end

  if msgType == "CHECKSUM" then
    if session.partnerState == nil then
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    local ps = session.partnerState
    local expected = PartySync.HashState(ps)
    local mySig = localHorizon and localHorizon.planHash
    if payload.hash ~= expected or (mySig ~= nil and payload.planHash ~= ""
        and payload.planHash ~= mySig) then
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    -- Announced revision (contract D12): the checksum
    -- names the sender's latest published revision; when
    -- it runs ahead of the revision this seat has
    -- incorporated, the held record is stale by the
    -- contract's own bookkeeping, and the record says so
    -- for State to stamp.
    if payload.planRev ~= nil then
      local announced = tonumber(payload.planRev)
      if announced ~= nil and (session.announcedPartnerRev == nil
          or announced > session.announcedPartnerRev) then
        session.announcedPartnerRev = announced
        ps.announcedRev = announced
      end
    end
    -- Projection attestation (contract D9): enforced only
    -- when both seats announced the phash capability. The
    -- legacy hash above has already agreed, so a phash
    -- mismatch names a divergence in exactly the state
    -- HashState cannot see (level, XP, gate facts), and
    -- the answer is the same resync.
    if payload.phash ~= nil
        and session.partnerPhashCap ~= nil
        and payload.phash ~= PartySync.ProjectionHash(ps) then
      PartySync.SendResyncRequest(session, now)
      return "RESYNC_NEEDED"
    end
    return "CHECKSUM"
  end

  return msgType
end

--- Note that a new horizon was committed while the partner is stale. The
--- last reconciled plan survives at most one horizon change; after that
--- the session falls back to solo.
function PartySync.NoteHorizonChange(session)
  if session == nil or session.status ~= "stale" then return nil end
  session.staleHorizonChanges = (session.staleHorizonChanges or 0) + 1
  if session.staleHorizonChanges >= 1 then
    local name = session.partnerName or "Partner"
    clearSyncState(session)
    session.status = "stale_fallback"
    session.statusMessage = name .. " has not answered for 60 seconds. You are planning solo now; sync resumes on its own when they are back."
    session.leader = session.myName
    session.lastLeader = session.myName
    return "STALE_TIMEOUT"
  end
  return nil
end

--- Periodic tick: 60s without a message marks the partner stale (a
--- distinct status: position stops feeding consumers and the reconciled
--- plan is kept for at most one more horizon change), pending POSITION
--- flush, pending snapshot-delta flush, and the 30s checksum heartbeat.
function PartySync.Tick(session, localSnapshot, localHorizon, now)
  if session == nil then return nil end
  now = now or 0
  pruneReassembly(session, now)
  if not hasPickedPartner(session) then
    -- No picked partner: heartbeats, pending flushes, and stale
    -- tracking are all inert, and a session that somehow holds a
    -- non-solo status without a picked partner settles back to
    -- solo quietly, sending nothing.
    if session.status ~= "solo" then
      clearSyncState(session)
      session.status = "solo"
      session.statusMessage = "Solo mode"
      session.leader = session.myName
      session.lastLeader = session.myName
    end
    return nil
  end
  if session.status == "connecting" then
    -- The connecting window is bounded (fix pass 67): Init
    -- plans nothing while the session is connecting (the fix
    -- pass 50 handshake gate), so a window without an exit
    -- freezes the guide on its last committed plan for the
    -- whole session, rendering live progress on a plan that
    -- can never advance. The fix pass 42 timeout below was
    -- keyed to lastSeenPartnerAt alone, which has two holes:
    -- a partner who never sends a frame leaves it nil (the
    -- condition's first clause never holds), and a partner
    -- whose frames keep arriving while her snapshot never
    -- applies keeps refreshing it (the 60 second clock never
    -- matures). The bound is therefore measured from
    -- connectingSince, stamped when the session ENTERS
    -- connecting and never refreshed while it stays there, so
    -- neither silence nor chatter can extend the window. The
    -- original lastSeen condition is kept alongside it: the
    -- fix pass 42 case (HELLO, then silence) times out on
    -- exactly the boundary it always did. Stale is one of the
    -- states Init's saved-partner reconcile engages from, so
    -- the session can still re-handshake.
    if session.connectingSince == nil then
      -- Defensive stamp: the two entry points stamp on
      -- transition, so a connecting session without a stamp
      -- should not exist; if one ever appears, its window
      -- starts at its last partner sighting, or now.
      session.connectingSince = session.lastSeenPartnerAt or now
    end
    local lastSeenStale = session.lastSeenPartnerAt ~= nil
      and (now - session.lastSeenPartnerAt) >= PartySync.STALE_TIMEOUT
    local windowExpired =
      (now - session.connectingSince) >= PartySync.STALE_TIMEOUT
    if lastSeenStale or windowExpired then
      session.status = "stale"
      session.staleHorizonChanges = 0
      session.connectingSince = nil
      session.statusMessage = (session.partnerName or "Partner")
        .. " has not answered for 60 seconds. Your last shared plan is kept for now."
      return "STALE"
    end
  end
  if session.status == "synced" and session.lastSeenPartnerAt ~= nil then
    if (now - session.lastSeenPartnerAt) >= PartySync.STALE_TIMEOUT then
      -- Timeout failover (plan 1.7, fix pass 8 party M1): if the
      -- timed out partner is the leader, leadership passes to the
      -- remaining member immediately. UpdateLeader applies the
      -- failover and marks needsPlanCommit, as the roster path does.
      local currentLeader = PartySync.UpdateLeader(session)
      if currentLeader == session.partnerName
          and currentLeader ~= session.myName then
        session.partnerTimedOut = true
      end
      session.status = "stale"
      session.staleHorizonChanges = 0
      session.statusMessage = (session.partnerName or "Partner")
        .. " has not answered for 60 seconds. Your last shared plan is kept for now."
      if session.partnerTimedOut then PartySync.UpdateLeader(session) end
      return "STALE"
    end
    if session.pendingPosition ~= nil then
      local pending = session.pendingPosition
      PartySync.SendPosition(session, pending, now)
    end
    if session.pendingDelta ~= nil then
      local pending = session.pendingDelta
      session.pendingDelta = nil
      PartySync.SendDelta(session, pending, now)
    end
    -- Forced publication bound (contract D7): a planning
    -- projection change is published within one recompute
    -- or one Tick, whichever comes first. The recompute
    -- path publishes through its own SendDelta; this is
    -- the bound for the changes no recompute carried (a
    -- gated XP or position change the event stream noted
    -- without a replan). The comparison is against the
    -- last published projection, so a settled pair
    -- publishes nothing here.
    if localSnapshot ~= nil
        and session.lastPublishedProjectionHash ~= nil
        and PartySync.ProjectionHash(
          snapshotToRecord(localSnapshot))
            ~= session.lastPublishedProjectionHash then
      PartySync.SendDelta(session, localSnapshot, now)
    end
    if localSnapshot ~= nil
        and (now - (session.lastHeartbeatSentAt or -999)) >= PartySync.HEARTBEAT_INTERVAL then
      PartySync.SendChecksum(session, localSnapshot, localHorizon, now)
    end
  end
  return nil
end

--- Scoped missing-pickup warning (plan 1.7, A11). Fires only when ALL of
--- these hold: both players are eligible for the quest at the same giver;
--- the quest is in the joint horizon; the local player has accepted it (it
--- is in the local log); the partner has not accepted or completed it; and
--- the partner has moved more than 25 yards AWAY FROM THE GIVER (distance
--- between the partner position and the giver position from data). Never
--- for dungeon quests, never when only one player is eligible. Fires once
--- per quest ID until the party reforms or the quest is accepted (latch
--- on the session).
--- opts: { session, horizon | horizonIds, eligibleLocal, eligiblePartner }
--- where the eligibility values are sets (questId -> true) or ID lists.
--- Init supplies the local frontier eligible set plus a partner frontier
--- built from the snapshot facts the partner record carries.
function PartySync.CheckMissingPickupWarning(mySnapshot, partnerState, data, tuning, opts)
  if mySnapshot == nil or partnerState == nil or data == nil or tuning == nil then
    return nil
  end
  if opts == nil then return nil end
  if partnerState.zoneId == nil or partnerState.x == nil or partnerState.y == nil then
    return nil
  end

  local function toSet(v)
    if v == nil then return nil end
    local out = {}
    for k, val in pairs(v) do
      if type(k) == "number" and val == true then
        out[k] = true
      elseif type(val) == "number" then
        out[val] = true
      end
    end
    return out
  end

  local horizonIds = toSet(opts.horizonIds)
  if horizonIds == nil and opts.horizon ~= nil then
    horizonIds = {}
    local h = opts.horizon
    if h.currentStep ~= nil and h.currentStep.questId ~= nil then
      horizonIds[h.currentStep.questId] = true
    end
    for i = 1, #(h.nextSteps or {}) do
      if h.nextSteps[i].questId ~= nil then horizonIds[h.nextSteps[i].questId] = true end
    end
  end
  local eligibleLocal = toSet(opts.eligibleLocal)
  local eligiblePartner = toSet(opts.eligiblePartner)
  if horizonIds == nil or eligiblePartner == nil then return nil end

  local latch
  if opts.session ~= nil then
    opts.session.missingPickupWarned = opts.session.missingPickupWarned or {}
    latch = opts.session.missingPickupWarned
  else
    partnerState._missingPickupWarned = partnerState._missingPickupWarned or {}
    latch = partnerState._missingPickupWarned
  end

  -- Movement condition (plan A11, fix pass 8 party L1): the warning
  -- is about the partner MOVING away from the giver, never distance
  -- alone. The partner's recent positions live on the session (fed
  -- by SNAPSHOT and POSITION deltas); each evaluation also records
  -- the current position, so a partner first seen near a giver and
  -- later seen far from it counts as having moved away, while a
  -- partner who was never near the giver does not fire.
  local posHistory
  if opts.session ~= nil then
    recordPartnerPosition(opts.session, partnerState.zoneId,
      partnerState.x, partnerState.y, nil)
    posHistory = opts.session.partnerPositionHistory
  else
    partnerState._positionHistory = partnerState._positionHistory or {}
    posHistory = partnerState._positionHistory
    local lastP = posHistory[#posHistory]
    if lastP == nil or lastP.zoneId ~= partnerState.zoneId
        or lastP.x ~= partnerState.x or lastP.y ~= partnerState.y then
      posHistory[#posHistory + 1] = {
        zoneId = partnerState.zoneId, x = partnerState.x, y = partnerState.y,
      }
      while #posHistory > 32 do table.remove(posHistory, 1) end
    end
  end

  local pLogSet = {}
  if partnerState.questLog ~= nil then
    for i = 1, #partnerState.questLog do
      pLogSet[partnerState.questLog[i].questId] = true
    end
  end
  local pComp = partnerState.completedQuests or {}
  local quests = data.quests or {}
  local myLog = mySnapshot.questLog or {}
  local pName = partnerState.name or "Partner"
  -- A11 yard check, per-axis zone dimensions (fix pass 9 Wave B,
  -- F07): the 25 yard threshold is in true yards, so each axis of
  -- the partner-to-giver distance converts through the giver
  -- zone's rect from data.zones.zone_dimensions when the shipped
  -- data carries one. A zone with no dimensions entry falls back
  -- to the flat yards-per-unit scale on both axes, expressed as a
  -- span so the conversion shape is identical either way.
  local flatSpan = (tuning.mapUnitYards or PartySync.YARDS_PER_UNIT) * 100
  local zoneDims = data.zones ~= nil and data.zones.zone_dimensions or nil

  for i = 1, #myLog do
    local qid = myLog[i].questId
    local quest = quests[qid]
    if quest ~= nil and quest.dungeon_id == nil
        and not latch[qid]
        and not pLogSet[qid] and not pComp[qid]
        and horizonIds[qid]
        and eligiblePartner[qid]
        and (eligibleLocal == nil or eligibleLocal[qid]) then
      local gZone = quest.giver_zone_id or quest.zone_id
      if gZone ~= nil and gZone == partnerState.zoneId
          and quest.giver_x ~= nil and quest.giver_y ~= nil then
        local rect = zoneDims ~= nil and zoneDims[gZone] or nil
        local xSpan = flatSpan
        local ySpan = flatSpan
        if rect ~= nil then
          if rect.x_span ~= nil then xSpan = rect.x_span end
          if rect.y_span ~= nil then ySpan = rect.y_span end
        end
        local gdx = (partnerState.x - quest.giver_x) / 100 * xSpan
        local gdy = (partnerState.y - quest.giver_y) / 100 * ySpan
        local distYards = math.sqrt(gdx * gdx + gdy * gdy)
        local wasNearGiver = false
        if distYards > 25 then
          for h = 1, #(posHistory or {}) do
            local hp = posHistory[h]
            if hp.zoneId == gZone and hp.x ~= nil and hp.y ~= nil then
              local hdx = (hp.x - quest.giver_x) / 100 * xSpan
              local hdy = (hp.y - quest.giver_y) / 100 * ySpan
              if math.sqrt(hdx * hdx + hdy * hdy) <= 25 then
                wasNearGiver = true
                break
              end
            end
          end
        end
        if distYards > 25 and wasNearGiver then
          latch[qid] = true
          return {
            questId = qid,
            questName = quest.name or ("Quest " .. tostring(qid)),
            giverName = quest.giver_npc_name,
            partnerName = pName,
            distanceYards = distYards,
            message = string.format("%s may have missed pickup: %s at %s",
              pName, quest.name or tostring(qid),
              quest.giver_npc_name or "the quest giver"),
          }
        end
      end
    end
  end
  return nil
end

if type(FG) == "table" then
  FG.PartySync = PartySync
end

return PartySync
