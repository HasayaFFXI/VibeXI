-- VibeXI -- read-only combat event recorder.
--
-- Watches incoming action packets, resolves the ids in them against the
-- client's own entity table, and appends one JSON line per (action, target) to
-- a local file -- plus one per death the battle messages announce, of a
-- monster we killed or of one of ours. That file is the only output, apart
-- from the local chat-log reply to `/vibexi restart`, which starts a new file.
--
-- Horizon Approved Addon -- ticket addon-0032, approved by Aerec 2026-09-04.
-- Approval covers this addon as described below: read-only, no outgoing
-- anything. Widening that surface needs a new ticket, not a local edit.
--
-- ============================================================================
-- THIS ADDON NEVER SENDS ANYTHING TO THE GAME SERVER.
--
--   * No outgoing-packet subscription and no injection call.
--   * No chat manager, so no QueueCommand -- the only route to a command.
--   * No socket library, so no network capability of any kind.
--   * The packet_in callback ALWAYS returns false. Returning true would BLOCK
--     the packet from reaching the client, which is interference with the game
--     even though it is inbound. We observe; we never intervene.
--
-- This is enforced mechanically, not by discipline: dev/check-apis.py diffs
-- every external call in this directory against dev/ALLOWED_APIS.txt and
-- fails on anything unlisted. Run it before you commit.
-- ============================================================================
--
-- Conventions in this tree:
--   * Dot-calls only on our own modules -- every ':' call
--     you see is therefore an Ashita SDK call or a file handle.
--   * string.xxx(s, ...) rather than s:xxx(...), for the same reason.
--   * Nothing on the packet path may throw. It runs on the game's thread.

require('common')

local E        = require('vx_enums')
local Action   = require('vx_action')
local Entity   = require('vx_entity')
local Emit     = require('vx_emit')
local Config   = require('vx_config')

-- Horizon=1 in vibexi.ini, which is also what a missing file or line means.
local HORIZON = Config.horizon

addon.name    = 'VibeXI'
addon.author  = 'HasayaFFXI'
addon.version = '2.0.0'


-- ---------------------------------------------------------------- state

local S = {
    use          = 0,       -- monotonic id shared by every row of one action
    seq          = 0,       -- ordering among lines that share one millisecond
    seq_at       = 0,
    owner        = nil,     -- our character name, for the filename
    loaded_at    = 0,       -- now_ms() when the addon loaded, or the log rolled: the meta line's t
    meta_written = false,   -- the current file has its meta line
    dropped      = 0,       -- packets that failed to decode
    dupes        = 0,
}

-- ---------------------------------------------------------------- clock

--- Whole-number division, for the non-negative numbers below.
local function idiv(a, b)
    return (a - a % b) / b
end

--- Read the PC clock as Unix time in whole MILLISECONDS, UTC. May throw;
--- now_ms below is the only caller and checks it once before trusting it.
---
--- No packet carries a timestamp of its own -- a sub-packet header is an id, a
--- size and a sync counter -- so when the packet reached us is the only time
--- there is, and this is the clock that says so.
---
--- GetSystemTime, through Ashita, rather than os.time: the same wall clock
--- with the millisecond added. ONE call gives the second and the millisecond
--- together; os.time plus a separate millisecond read could pair a second
--- with the millisecond of the next one. Its fields are UTC, so they are
--- turned into a day count by hand (Howard Hinnant's days_from_civil, with
--- March as month one so the leap day falls last) rather than by
--- os.time{...}, which would read them as local time.
local function systemtime_ms()
    local st = ashita.time.get_systemtime()
    local y, m = st.year, st.month
    if m <= 2 then y = y - 1 end
    local era  = idiv(y, 400)
    local yoe  = y - era * 400
    local doy  = idiv(153 * ((m + 9) % 12) + 2, 5) + st.day - 1
    local doe  = yoe * 365 + idiv(yoe, 4) - idiv(yoe, 100) + doy
    local days = era * 146097 + doe - 719468
    return ((days * 24 + st.hour) * 60 + st.minute) * 60000
         + st.second * 1000 + st.ms
end

local clock_ok = nil    -- nil until the first read; then whether systemtime_ms works

--- Unix time in whole milliseconds: the `t` of every line.
---
--- The first call tries systemtime_ms once and keeps it only if it ran and
--- agrees with os.time to within two seconds. Anything else -- the call
--- missing in some Ashita build, a field named differently -- would otherwise
--- throw inside every packet and drop every line, so it falls back to
--- os.time's whole second, in milliseconds, for the rest of the load.
---
--- The millisecond is only as fine as the Windows timer tick: 1 ms when the
--- game has raised the timer resolution, up to 15.6 ms when it has not. Every
--- line of one packet shares one reading.
local function now_ms()
    if clock_ok == nil then
        local ok, v = pcall(systemtime_ms)
        clock_ok = ok and type(v) == 'number'
                   and math.abs(v - os.time() * 1000) < 2000
    end
    if clock_ok then return systemtime_ms() end
    return os.time() * 1000
end

-- Duplicate suppression. Ashita can hand the same packet to an addon twice
-- across chunk boundaries, which would double every number. The comparison is
-- done on Lua strings rather than with FFI over raw pointers, because FFI is a
-- foreign-function escape hatch this addon deliberately does not have.
--
-- The packet event table really does carry the chunk: Ashita exports
-- chunk_data, chunk_data_raw and chunk_size next to data, data_raw,
-- data_modified and data_modified_raw. Ashita's own addons use the non-_raw
-- members as Lua strings (struct.unpack over e.data) and the _raw ones as FFI
-- pointers (ffi.cast over e.data_modified_raw), which is the pairing this
-- relies on.
local last_chunk    = {}
local current_chunk = {}

--- Retire the previous chunk when this packet opens a new one.
---
--- EVERY PACKET, not just the action packets that are checked for duplicates.
--- A new chunk is recognised by its FIRST packet, and that is whatever the
--- server put first -- an entity update as often as an action. Seeing only the
--- action packets, a chunk that opens with anything else never rotates, the
--- previous chunk's packets are never compared against, and a re-delivered
--- action goes through twice.
---
--- The first two bytes are the packet's id and size, so comparing them turns
--- away nearly every packet that is not the head without building a string.
---
--- A chunk that is not a string fails OPEN -- no rotation, so no duplicate is
--- caught -- rather than raising on every packet and recording nothing at
--- all.
local function note_chunk(chunk, data)
    if type(chunk) ~= 'string' then return end
    local c1, c2 = string.byte(chunk, 1, 2)
    local d1, d2 = string.byte(data, 1, 2)
    if c1 ~= d1 or c2 ~= d2 then return end
    if string.sub(chunk, 1, #data) == data then
        last_chunk    = current_chunk
        current_chunk = {}
    end
end

--- Was this action packet already delivered in the previous chunk?
local function is_duplicate(data)
    -- Lua strings are interned, so each comparison is a pointer check.
    for i = 1, #last_chunk do
        if last_chunk[i] == data then return true end
    end

    current_chunk[#current_chunk + 1] = data
    -- Bound the buffer; a chunk never holds many packets and an unbounded table
    -- on the packet path is a slow leak.
    if #current_chunk > 64 then table.remove(current_chunk, 1) end

    return false
end

-- ---------------------------------------------------------------- naming

-- id -> name, for every lookup that found one. The resource tables do not
-- change while the game runs, and each lookup marshals a whole resource record
-- out of the SDK. Misses are not kept, so a miss is asked again next time.
local ability_names = {}
local spell_names   = {}

--- The client's ability table: weaponskills from 0 (1 is Combo), job and pet
--- abilities from E.ABILITY_ID_OFFSET. Its unused slots are named '.' (63,
--- 205, ...), which is no name, so they miss.
local function ability_name(id)
    local n = ability_names[id]
    if n then return n end
    local rm = AshitaCore:GetResourceManager()
    if not rm then return nil end
    local a = rm:GetAbilityById(id)
    if a and a.Name and a.Name[1] and a.Name[1] ~= '' and a.Name[1] ~= '.' then
        n = a.Name[1]
        ability_names[id] = n
        return n
    end
    return nil
end

local function spell_name(id)
    local n = spell_names[id]
    if n then return n end
    local rm = AshitaCore:GetResourceManager()
    if not rm then return nil end
    local s = rm:GetSpellById(id)
    if s and s.Name and s.Name[1] and s.Name[1] ~= '' then
        n = s.Name[1]
        spell_names[id] = n
        return n
    end
    return nil
end

local mob_skill_names = {}

--- A monster TP move's name, from the client's own table of them, which
--- Ashita loads as the 'monsters.abilities' strings. That table starts at
--- move 256, so it is indexed by the id less E.MOB_SKILL_ID_OFFSET. Covers
--- every move a pet can use on category 11: a jug pet's Ready move, a charmed
--- monster's TP move, an automaton's weaponskill.
---
--- The string may carry the dialog file's trailing NULs, which are cut off.
--- Ashita loads this table on a thread after the addon may already be
--- running, so a miss is not kept and is asked again next time.
local function mob_skill_name(id)
    local n = mob_skill_names[id]
    if n then return n end
    if id < E.MOB_SKILL_ID_OFFSET then return nil end
    local rm = AshitaCore:GetResourceManager()
    if not rm then return nil end
    local s = rm:GetString('monsters.abilities', id - E.MOB_SKILL_ID_OFFSET)
    if type(s) ~= 'string' then return nil end
    s = (string.gsub(s, '%z+$', ''))
    if s == '' then return nil end
    mob_skill_names[id] = s
    return s
end

local function melee_name(animation)
    if animation == E.Animation.MELEE_OFFHAND then return 'Offhand Attack' end
    if animation == E.Animation.MELEE_KICK
       or animation == E.Animation.MELEE_KICK2 then return 'Kick Attack' end
    if animation == E.Animation.DAKEN then return 'Throwing' end
    return 'Attack'
end

--- Resolve the display name for an action. Always paired with the raw id in the
--- event, so a lookup miss degrades to "#123" and loses nothing but readability.
local function action_name(category, param, first_result)
    if category == E.Category.MELEE then
        return melee_name(first_result and first_result.animation or 0)
    elseif category == E.Category.RANGED then
        return 'Ranged Attack'
    elseif category == E.Category.WEAPONSKILL then
        -- Category 3 also carries a handful of job abilities (Mug, Steal,
        -- Shield Bash, the Jumps...). Weaponskills first, then abilities --
        -- which only reaches an ability whose id no weaponskill has. The ones
        -- that share an id never get here as category 3 with Horizon on:
        -- record() has already turned them into abilities.
        local n = nil
        if param < E.ABILITY_ID_OFFSET then n = ability_name(param) end
        if n then return n end
        n = ability_name(param + E.ABILITY_ID_OFFSET)
        if n then return n end
    elseif category == E.Category.MAGIC then
        local n = spell_name(param)
        if n then return n end
    elseif category == E.Category.ABILITY then
        local n = ability_name(param + E.ABILITY_ID_OFFSET)
        if n then return n end
    elseif category == E.Category.PET_ABILITY then
        -- A blood pact, a ward, a wyvern's breath, a pet command: its id is
        -- the server's ability id, as a job ability's is on category 6 (598
        -- is Predator Claws), so it takes the same offset into the client's
        -- table (1110).
        local n = ability_name(param + E.ABILITY_ID_OFFSET)
        if n then return n end
    elseif category == E.Category.MOB_TP then
        local n = mob_skill_name(param)
        if n then return n end
    end
    -- Only an id the client has no name for lands here: the event still
    -- carries the id, so nothing is lost but the name.
    return '#' .. tostring(param)
end

-- ---------------------------------------------------------------- emit

--- Write one line per party member whose job changed since the last look.
---
--- Fed by Entity.refresh_party, which is the only thing in the addon that reads
--- the party table and therefore the only thing that can see a job at all. It
--- returns nil on the overwhelming majority of passes -- jobs change about once
--- a session -- so this runs a handful of times per file.
---
--- The job of a party member who never swings is still recorded, and that is the
--- point: the file describes the party, not only the characters who dealt damage.
local function record_jobs(changed, now)
    for i = 1, #changed do
        local m = changed[i]
        Emit.write_job({
            t       = now,
            actor   = m.name,
            main    = E.job(m.main),
            mainId  = m.main,
            mainLvl = m.main_lvl,
            sub     = E.job(m.sub),
            subId   = m.sub,
            subLvl  = m.sub_lvl,
        })
    end
end

local function next_seq(now)
    if now ~= S.seq_at then
        S.seq_at = now
        S.seq = 0
    end
    S.seq = S.seq + 1
    return S.seq
end

--- Write a heal: one kind:"heal" line per resolved target result.
---
--- Every result on every target the client can resolve, its value as the
--- amount, whatever its message says. A target that does not resolve is
--- skipped. Proc trailers are not read: a heal has no skillchain or additional
--- effect to carry.
---
--- ONE `use` FOR THE WHOLE ACTION. A heal has no multi-attack dimension, so the
--- per-slot rule record() uses for swings does not apply: a Curaga on five
--- people is one cast.
---
--- One table for every heal line, for the same reason as `row` below: the
--- fields that are the action's are set once, and each line sets the rest.
local heal_row = {}

local function record_heal(act, actor, actor_kind, owner, pet_name, via, now)
    local name = action_name(act.category, act.param, nil)

    S.use = S.use + 1

    local h = heal_row
    h.t         = now
    h.use       = S.use
    h.via       = via
    h.actor     = actor.name
    h.actorKind = actor_kind
    h.action    = name
    h.actionId  = act.param
    h.owner     = owner
    h.pet       = pet_name

    for _, target in ipairs(act.targets) do
        local tgt = Entity.by_id(target.id)
        if tgt then
            local tgt_kind = Entity.kind(tgt)
            for _, res in ipairs(target.results) do
                h.seq        = next_seq(now)
                h.target     = tgt.name
                h.targetKind = tgt_kind
                h.hp         = res.value or 0
                h.msg        = res.message
                Emit.write_heal(h)
            end
        end
    end
end

--- Write an enfeeble: one kind:"enfeeble" line per result on a target that
--- is not one of ours.
---
--- Whether it took effect is the message's to say (E.enfeebled); a message
--- that says neither is dropped. A result on one of ours is never written:
--- a Lullaby a charmed member sings over the party is a debuff on our side,
--- which the file does not hold. A target the client cannot resolve is
--- written as `Unknown`, as a damage row's is, so the cast still counts.
--- Proc trailers are not read: an enfeeble deals no damage to carry one.
---
--- ONE `use` FOR THE WHOLE ACTION, as a heal's: a Sleepga on three monsters
--- is one cast.
local enfeeble_row = {}

local function record_enfeeble(act, category, actor, actor_kind, owner, pet_name, via, now)
    local name = action_name(category, act.param, nil)

    local f = enfeeble_row
    f.t         = now
    f.use       = nil
    f.via       = via
    f.actor     = actor.name
    f.actorKind = actor_kind
    f.action    = name
    f.actionId  = act.param
    f.owner     = owner
    f.pet       = pet_name

    for _, target in ipairs(act.targets) do
        local tgt = Entity.by_id(target.id)
        local tgt_name, tgt_kind = 'Unknown', 'other'
        if tgt then
            tgt_name = tgt.name
            tgt_kind = Entity.kind(tgt)
        end
        f.targetId = nil
        if tgt_kind == 'mob' then f.targetId = target.id end
        if tgt_kind ~= 'player' and tgt_kind ~= 'pet' then
            for _, res in ipairs(target.results) do
                local took = E.enfeebled(res.message)
                if took ~= nil then
                    -- Minted on the first line written, so an action whose
                    -- every result was dropped costs no id.
                    if not f.use then
                        S.use = S.use + 1
                        f.use = S.use
                    end
                    f.seq        = next_seq(now)
                    f.target     = tgt_name
                    f.targetKind = tgt_kind
                    f.hit        = took
                    f.msg        = res.message
                    Emit.write_enfeeble(f)
                end
            end
        end
    end
end

--- The first result in the packet, or nil when no target carries one.
local function first_result(act)
    for _, target in ipairs(act.targets) do
        local res = target.results[1]
        if res then return res end
    end
    return nil
end

--- The `use` id for result slot `slot` of the action record() is writing,
--- minted on first sight. See ONE USE ID PER SWING in record().
local function use_for(use_by_slot, slot)
    local u = use_by_slot[slot]
    if not u then
        S.use = S.use + 1
        u = S.use
        use_by_slot[slot] = u
    end
    return u
end

-- The damage line being written, ONE TABLE REFILLED FOR EVERY LINE. Emit.write
-- encodes a line on the spot and keeps nothing, so a fresh table per line would
-- only be garbage for the game's thread to collect.
--
-- Every writer assigns every field, nil included -- that is how owner and pet
-- are cleared -- so nothing carries over from one line to the next. record()
-- sets the action's five (t, actor, actorKind, owner, pet) once, each target's
-- three (target, targetKind, targetId) at the top of its loop, and the other
-- ten per line; emit_reaction sets all eighteen itself.
local row = {}

--- Turn one decoded action packet into rows and write them. `actor_kind` and
--- `pet_owner` are what classify() already worked out for the actor.
local function record(act, actor, actor_kind, pet_owner, now)
    -- A JOB ABILITY SENT AS A WEAPONSKILL is recorded as the ability: named
    -- from the ability table and written as kind 'ability', exactly as if it
    -- had arrived on category 6. Decided once for the whole action, from its
    -- first result -- see E.WsAbilities for why not per result. Only the name
    -- and the kind follow `category`; anything that asks what the packet
    -- said (the heal check below) still reads act.category.
    local category = act.category
    if HORIZON and category == E.Category.WEAPONSKILL then
        local first = first_result(act)
        if first and E.ws_ability(act.param, first.message) then
            category = E.Category.ABILITY
        end
    end

    local kind = E.EmitCategory[category]
    if not kind then return end

    local owner, pet_name
    if pet_owner then
        owner    = pet_owner.name
        pet_name = actor.name
    end

    -- HEALING IS DECIDED BY THE ACTION'S ID, BEFORE ANY MESSAGE IS LOOKED AT, and
    -- a healing action never reaches the damage branch below (see the HEALING
    -- block in vx_enums.lua): a cure is healing whatever its result message
    -- says, and healing never counts as damage.
    local heal_name, via = E.healing(act.category, act.param)
    if heal_name then
        record_heal(act, actor, actor_kind, owner, pet_name, via, now)
        return
    end

    -- AN ENFEEBLE IS DECIDED THE SAME WAY, and never reaches the damage branch
    -- either (see the ENFEEBLES block in vx_enums.lua): a Sleep is an enfeeble
    -- whether it landed or was resisted. Asked of `category`, so a job ability
    -- sent as a weaponskill (Tomahawk, Angon, Shadowbind) is asked as one.
    if E.enfeeble(category, act.param) then
        record_enfeeble(act, category, actor, actor_kind, owner, pet_name, kind, now)
        return
    end

    -- ONE USE ID PER SWING, SHARED ACROSS THE TARGETS THAT SWING REACHED.
    --
    -- The two dimensions of an action packet mean different things and must not
    -- be collapsed together:
    --
    --   several TARGETS, one result each   an AoE. One use of the action; the
    --                                      packet states the target list.
    --   one target, several RESULTS        a multi-attack round. Genuinely two
    --                                      or three separate swings, each with
    --                                      its own hit-or-miss outcome.
    --
    -- So the id is keyed on the result's position, not on the action: result 1
    -- across every target is one use, result 2 across every target is the next.
    -- Sharing a single id for the whole action instead would fold a multi-attack
    -- round into one swing -- and to a reader that groups rows by `use` and
    -- treats `hit` as "any", a round where the first swing landed and the second
    -- whiffed would read as one hit and NO miss. The swing count is the
    -- denominator accuracy divides by, so that reads as a party that never
    -- misses.
    local use_by_slot = {}

    -- The proc trailers are per ACTION, not per swing: one weaponskill closes
    -- one skillchain however many targets or swings it involved. Minted lazily,
    -- so an action with no trailer costs no id.
    local sc_use, addl_use

    local name_resolved = nil

    row.t         = now
    row.actor     = actor.name
    row.actorKind = actor_kind
    row.owner     = owner
    row.pet       = pet_name

    for _, target in ipairs(act.targets) do
        local tgt = Entity.by_id(target.id)
        row.target     = 'Unknown'
        row.targetKind = 'other'
        row.targetId   = nil
        if tgt then
            row.target     = tgt.name
            row.targetKind = Entity.kind(tgt)
            if row.targetKind == 'mob' then row.targetId = target.id end
        end

        for slot, res in ipairs(target.results) do
            local use = use_for(use_by_slot, slot)

            -- Four outcomes, and the default is DROP. A message in none of
            -- the tables is not an event we write -- a cure, an enfeeble, a
            -- status tick, a buff on a monster -- and its `value` field means something other than
            -- hit points, so emitting it would put a non-damage number into a
            -- field that is summed as damage. See vx_enums.E.Damage. Nothing
            -- is written about a dropped message either: the file holds only
            -- what the allowlists name.
            --
            -- On a target of ours the only outcome is support, decided by the
            -- action's id: true took effect, false had none, nil is dropped
            -- (see E.support). Never damage, a miss or a debuff on our side.
            local support = nil
            local is_damage, is_attempt = false, false
            if row.targetKind == 'player' or row.targetKind == 'pet' then
                support = E.support(category, act.param, res.message)
            else
                is_damage  = E.Damage[res.message] == true
                is_attempt = E.Attempt[res.message] == true
            end
            local is_support = support ~= nil

            if is_damage or is_attempt or is_support then
                -- Resolved on the first row we actually emit, not the first row
                -- we see, so an action whose every result was dropped costs no
                -- resource lookup.
                if not name_resolved then
                    name_resolved = action_name(category, act.param, res)
                end

                local dmg = 0
                if is_damage then dmg = res.value or 0 end

                row.seq      = next_seq(now)
                row.use      = use
                row.kind     = kind
                row.action   = name_resolved
                row.actionId = act.param
                row.dmg      = dmg
                row.hit      = is_damage or support == true
                row.crit     = E.Crit[res.message] == true
                row.burst    = res.message == E.Message.BURST
                row.msg      = res.message
                Emit.write(row)
            end

            -- The PROC trailer, which is a second event riding on this result.
            --
            -- Read INDEPENDENTLY of the branch above, never inside it: a
            -- skillchain must not be lost because its closing weaponskill's own
            -- message happened to be one we do not recognise. The trailer names
            -- its own outcome and carries its own damage in proc_value.
            if res.has_proc and res.proc_message and res.proc_message > 0 then
                -- The skillchain table is consulted ONLY on a weaponskill. The
                -- same proc message means different things by category: 229 is
                -- 'DRG Jump Effect' on a weaponskill and an ENSPELL on a melee
                -- swing, so reading the table globally would file every enspell
                -- proc in the game as a skillchain. See E.Skillchains.
                local sc_name = nil
                if kind == 'ws' then sc_name = E.skillchain(res.proc_message) end

                if sc_name then
                    -- A skillchain is its own row, so it needs its own `use`:
                    -- sharing the weaponskill's would let a reader that groups
                    -- by `use` fold the chain's damage into the weaponskill and
                    -- lose it as a separate action. Minted once per action, not once per
                    -- target, so an AoE weaponskill closing on three mobs is one
                    -- chain of summed damage -- the same rule the weaponskill
                    -- itself is under.
                    if not sc_use then
                        S.use = S.use + 1
                        sc_use = S.use
                    end
                    row.seq      = next_seq(now)
                    row.use      = sc_use
                    row.kind     = 'skillchain'
                    row.action   = 'Skillchain: ' .. sc_name
                    row.actionId = res.proc_message
                    -- proc_value, never res.value: the chain's damage is its
                    -- own and is not part of the weaponskill's.
                    row.dmg      = res.proc_value or 0
                    row.hit      = true
                    row.crit     = false
                    row.burst    = false
                    row.msg      = res.proc_message
                    Emit.write(row)

                elseif E.Damage[res.proc_message] == true then
                    -- An additional effect: an enspell, a Sneak Attack proc, an
                    -- HP drain. Real damage the actor dealt, in a row of its own
                    -- rather than folded into the swing. Its own `use` for the
                    -- same reason.
                    if not addl_use then
                        S.use = S.use + 1
                        addl_use = S.use
                    end
                    row.seq      = next_seq(now)
                    row.use      = addl_use
                    row.kind     = 'addl'
                    row.action   = 'Additional Effect'
                    row.actionId = res.proc_message
                    row.dmg      = res.proc_value or 0
                    row.hit      = true
                    row.crit     = false
                    row.burst    = false
                    row.msg      = res.proc_message
                    Emit.write(row)
                end
            end
        end
    end
end

--- Is this action worth recording? ONLY if one of OURS is the actor.
---
--- This addon records damage the party dealt. Damage dealt TO the party is
--- explicitly not wanted, so a monster's own swings are dropped here rather
--- than written for a reader to filter out -- on a long pull those rows would
--- be a large fraction of the file.
---
--- "Ours" is party or alliance: Entity.refresh_party walks all 18 slots, and
--- trusts occupy party slots like anyone else. A pet qualifies only through
--- Entity.pet_owner, which searches those same members, so a passing
--- stranger's pet is not ours and is not recorded.
---
--- NOT the whole test, because it asks only about the packet's actor. Damage
--- our side dealt as a REACTION -- a counter, spikes, retaliation -- rides on a
--- packet the monster is the actor of, so `Action.has_reaction` gets a second
--- look at everything this returns false for. The same predicate then decides
--- it, asked of the entity that reacted rather than of the one that swung.
---
--- Returns the answer along with the entity's kind and, for a pet, its owner's
--- record -- the two things every caller needs next. The owner search is a
--- round of SDK calls per party member, so it is done once, here, and handed on.
local function classify(ent)
    local kind = Entity.kind(ent)
    local owner = nil
    if kind == 'pet' then owner = Entity.pet_owner(ent) end
    local ours = Entity.in_party(ent.name) or owner ~= nil
    return ours, kind, owner
end

--- One reaction row: `defender` dealt `dmg` back to `attacker`.
local function emit_reaction(now, defender, d_kind, attacker, atk_kind,
                             owner, pet_name, name, message, dmg)
    -- A reaction that dealt nothing is not written. It would enter the
    -- accuracy denominator as a swing this actor never took, and a zero would
    -- drag the average of an action whose entire content is its damage. The
    -- reaction ATTEMPTS that would be the honest denominator are unwired on
    -- purpose -- see the 535/592/14 note in vx_enums.lua.
    if not dmg or dmg <= 0 then return end
    S.use = S.use + 1
    row.t          = now
    row.seq        = next_seq(now)
    row.use        = S.use
    row.kind       = 'reaction'
    row.actor      = defender.name
    row.actorKind  = d_kind
    row.action     = name
    row.actionId   = message
    row.target     = attacker.name
    row.targetKind = atk_kind
    row.targetId   = nil
    if atk_kind == 'mob' then row.targetId = attacker.id end
    row.dmg        = dmg
    row.hit        = true
    row.crit       = false
    row.burst      = false
    row.msg        = message
    row.owner      = owner
    row.pet        = pet_name
    Emit.write(row)
end

--- Emit what our side dealt back on somebody else's action.
---
--- THE INVERSION IS THE WHOLE FUNCTION. `attacker` is the packet's actor and
--- becomes the TARGET of every row written here; the result's target -- whoever
--- countered, retaliated, or had spikes up -- becomes the ACTOR. Read straight
--- instead, each of these credits a victim with their attacker's damage. See
--- the REACTION DAMAGE block in vx_enums.lua.
---
--- The classify() test is applied to the ENTITY THAT REACTED, which is what makes
--- this symmetric rather than a special case for monsters: when the swing is
--- ours and the spikes are the monster's, the inverted actor is a monster and
--- nothing is written, exactly as for any other damage the monsters dealt.
---
--- ONE `use` PER ROW, minted fresh. A reaction is one entity's own answer to
--- one swing: an AoE that lands on two party members with spikes up is two
--- events by two different actors, and a shared id would let a reader that
--- groups by `use` fold them into a single row under whichever came first.
local function record_reactions(act, attacker, atk_kind, now)
    for _, target in ipairs(act.targets) do
        local defender = Entity.by_id(target.id)
        local ours, d_kind, d_owner = false, nil, nil
        if defender then ours, d_kind, d_owner = classify(defender) end
        if ours then
            local owner, pet_name
            if d_owner then
                owner    = d_owner.name
                pet_name = defender.name
            end

            for _, res in ipairs(target.results) do
                -- Counter, Retaliation and Spikes all ride the react (spike)
                -- trailer, whatever the main message said, with the damage in
                -- res.react_value rather than res.value.
                if res.has_react and res.react_message then
                    local reaction = E.Reaction[res.react_message]
                    if reaction then
                        emit_reaction(now, defender, d_kind, attacker, atk_kind,
                                      owner, pet_name, reaction, res.react_message,
                                      res.react_value)
                    end
                end
            end
        end
    end
end

--- Write a death: one kind:"death" line, from a battle message E.Deaths
--- names (see the DEATHS block in vx_enums.lua).
---
--- A MONSTER's death is ours only when our alliance holds its claim AND,
--- when it had a killer, that killer is ours: a party member, a trust, or a
--- pet one of them owns. Either alone is not enough -- a mob we claimed and
--- a stranger finished is not our kill, and nor is one we finished on
--- somebody else's claim. A mob with no killer (20) is ours by the claim.
---
--- A PLAYER's death is written when they are in the party or alliance, and
--- says only who died. The killer is never named: what a monster did to our
--- side is not recorded, and its killing blow is no exception.
---
--- Anything else is dropped: a 6 on something not a monster, a 97 on
--- something not a player, a 20 on an NPC or a pet.
local death_row = {}

local function record_death(actor_id, target_id, message, now)
    local tgt = Entity.by_id(target_id)
    if not tgt then return end
    local tgt_kind = Entity.kind(tgt)

    local d = death_row
    d.actor     = nil
    d.actorKind = nil
    d.owner     = nil
    d.pet       = nil
    d.targetId  = nil

    if tgt_kind == 'mob' and message ~= E.Death.DEFEATED then
        if not Entity.claimed_by_party(tgt) then return end
        if message == E.Death.DEFEATS then
            local killer = Entity.by_id(actor_id)
            if not killer then return end
            local ours, k_kind, k_owner = classify(killer)
            if not ours then return end
            d.actor     = killer.name
            d.actorKind = k_kind
            if k_owner then
                d.owner = k_owner.name
                d.pet   = killer.name
            end
        end
        d.targetId = target_id
    elseif tgt_kind == 'player' and message ~= E.Death.DEFEATS then
        if not Entity.in_party(tgt.name) then return end
    else
        return
    end

    d.t          = now
    d.seq        = next_seq(now)
    d.target     = tgt.name
    d.targetKind = tgt_kind
    d.msg        = message
    Emit.write_death(d)
end

-- ---------------------------------------------------------------- events

--- Open the current file, once the character is known, and see that its first
--- line is the meta line. The load event, packet_in's lazy open and
--- `/vibexi restart` all come through here.
---
--- ONE META LINE PER FILE, not one per open: a reopen after a failed write
--- appends to the same file, which already has its line. A meta line that
--- fails to write closes the handle like any other, so the next open tries it
--- again before any event can go in ahead of it. Its `t` is when the addon
--- loaded (or the log rolled), not when the file opened -- loaded at character
--- select, the file opens only on the first packet after login.
local function open_file()
    S.owner = Entity.me() or S.owner
    if not S.owner or not Emit.open(S.owner) then return end
    if not S.meta_written then
        S.meta_written = Emit.write_meta({ t = S.loaded_at, version = addon.version })
    end
end

ashita.events.register('load', 'vibexi_load', function()
    S.loaded_at = now_ms()
    -- Only once the character is known: the file is named for them, and named
    -- once per load. Loaded from the character select screen, the first packet
    -- after login opens it instead (see packet_in).
    open_file()
    -- No packet has run yet to flush, and the meta line should be readable as
    -- soon as the file exists.
    Emit.flush()
end)

ashita.events.register('unload', 'vibexi_unload', function()
    Emit.close()
end)

-- ---------------------------------------------------------------- commands

--- Chat-log feedback. Local only: print writes to this client's chat log and
--- sends nothing to the server.
local function say(msg)
    print('[VibeXI] ' .. msg)
end

--- The last part of a backslash path, for a chat line that fits.
local function file_name(path)
    return string.match(path or '', '[^\\]+$') or path
end

--- `/vibexi restart`: close the current file and start a new one. The new file
--- is a whole file in its own right -- its own meta line, and a job line for
--- every party member again on the next action -- so it reads the same as one
--- started by loading the addon.
local function new_log()
    local old = Emit.path
    Emit.rotate()
    Entity.forget_jobs()
    S.loaded_at    = now_ms()
    S.meta_written = false
    open_file()
    Emit.flush()

    if Emit.is_open() then
        say('New log: ' .. file_name(Emit.path)
            .. (old and (' (closed ' .. file_name(old) .. ')') or ''))
    elseif not S.owner then
        -- At character select: packet_in opens it once the character is known.
        say('New log starts when you log in.')
    else
        say('Could not open a new log file.')
    end
end

local function on_command(e)
    local words = {}
    for w in string.gmatch(string.lower(e.command or ''), '%S+') do
        words[#words + 1] = w
    end
    if words[1] ~= '/vibexi' then return end

    -- Ours: keep the client from handling it as an unknown command.
    e.blocked = true

    if words[2] == 'restart' then
        new_log()
    else
        say('Commands: /vibexi restart -- close the current log and start a new one.')
    end
end

ashita.events.register('command', 'vibexi_command', function(e)
    -- Runs on the game's thread like packet_in, so it must never throw.
    pcall(on_command, e)
end)

--- Everything packet_in does, as a named function so the callback can pcall it
--- directly: it runs for every packet the client receives, and a fresh closure
--- per packet is garbage the game's thread has to collect.
local function on_packet_in(p)
    if not p then return end
    local data = p.data
    if not data then return end
    local id = p.id

    -- Before any packet is turned away by id: see note_chunk.
    local injected = p.injected
    if not injected then note_chunk(p.chunk_data, data) end

    -- ROSTER UPDATES. 0x0C8 announces an alliance change, 0x0DD a party
    -- member change; between them they cover forming an alliance, merging a
    -- party into one, and anyone joining or leaving. Neither is read here --
    -- we only mark the cached roster stale, because the client's party
    -- memory does not update in the same breath as the packet that
    -- announced the change. Entity.refresh_party then re-reads on the next
    -- action.
    --
    -- Without this the roster is refreshed ONLY by its 3-second TTL, and
    -- only when an action packet arrives to consult it. An alliance that
    -- pulls the moment it is assembled therefore spends its first seconds
    -- with the other twelve members absent from the name set that classify()
    -- tests against, and every one of their swings is dropped.
    if id == E.Packet.ALLIANCE or id == E.Packet.PARTY then
        Entity.party_changed()
        return
    end

    -- DEATHS. A battle message is one of dozens of things -- out of range, an
    -- effect wearing off -- and only three are read, so the message id is
    -- asked before anything else, the duplicate check included. One that
    -- gets past goes through the same gates as an action below.
    local death_actor, death_target, death_msg
    if id == E.Packet.MESSAGE then
        death_actor, death_target, death_msg = Action.message(data)
        if not E.Deaths[death_msg] then return end
    elseif id ~= E.Packet.ACTION then
        return
    end

    if not injected and is_duplicate(data) then
        S.dupes = S.dupes + 1
        return
    end

    -- Milliseconds, for every line this packet writes. The party roster's TTL
    -- is counted in seconds, so it is handed the second this falls in.
    local now = now_ms()

    -- Lazily (re)open: the character is not known at load time when the
    -- addon is loaded from the character select screen, and a failed write
    -- drops the handle. Either way it is the current file, not a new one.
    if not Emit.is_open() then
        open_file()
        if not Emit.is_open() then return end
    end

    if Entity.is_zoning() then return end

    local job_changes = Entity.refresh_party(idiv(now, 1000))
    if job_changes then record_jobs(job_changes, now) end

    if death_msg then
        record_death(death_actor, death_target, death_msg, now)
        return
    end

    -- THE ACTOR FIRST, THE PACKET SECOND. Most action packets in a busy zone
    -- are a stranger's or a monster's, and all that is ever wanted from one of
    -- those is a reaction our side dealt back -- which a walk over the bits
    -- answers without building a table. So the actor is resolved from its id
    -- alone, and the packet is decoded in full only when there is something
    -- in it to write.
    local actor_id = Action.actor_id(data)
    if not actor_id then S.dropped = S.dropped + 1 return end

    local actor = Entity.by_id(actor_id)
    if not actor then return end

    local ours, actor_kind, pet_owner = classify(actor)
    -- The one reason a monster's own packet is still looked at: the damage
    -- our side dealt back on it.
    if not ours and not Action.has_reaction(data, E.Reaction) then
        return
    end

    local act = Action.parse(data)
    if not act then S.dropped = S.dropped + 1 return end

    if ours then
        record(act, actor, actor_kind, pet_owner, now)
    else
        record_reactions(act, actor, actor_kind, now)
    end
end

ashita.events.register('packet_in', 'vibexi_packet_in', function(p)
    -- Wrapped whole: a decode bug must never surface as a Lua error on the
    -- game's thread. A dropped packet is a missing row; a thrown error is a
    -- broken client.
    pcall(on_packet_in, p)

    -- Whatever this packet wrote goes to the file now, in one flush. Emit.flush
    -- cannot throw.
    Emit.flush()

    -- ALWAYS false. True would block the packet from reaching the client.
    return false
end)
