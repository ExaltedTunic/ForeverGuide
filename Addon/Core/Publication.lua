-- Publication: the paired-publication coordinator for the
-- card's action buttons and the floating action prompt
-- (corrective pass 6, E3 follow-up; DR-R5-10).
--
-- The two surfaces are ONE publication generation
-- (invariant 3, execution publication): either both
-- publish the committed step's actions successfully, or
-- neither stands. The E3 closure established that rule on
-- presentDerived's synchronous path; Rowan's second
-- review found the three paths where it did not hold,
-- and they share one shape: the failure becomes visible
-- only after the caller's pcall has returned, or on a
-- path no caller wraps at all.
--
--   1. Init.PollPosition's route-progress block called
--      Viewer.Refresh and ActionPrompt.Refresh directly.
--      A card fault escaped the poll (its caller is an
--      OnUpdate handler) and the prompt was never reached,
--      so the previous leg's arm stood.
--   2. ActionPrompt's secure writes run inside
--      ApiCompat.RunOutOfCombat, which executes the
--      callback under its own pcall and records errors
--      instead of propagating them (the pass 30 discipline:
--      one throwing callback must not strand the combat
--      queue). A write fault inside that callback is
--      therefore invisible to any caller's pcall: the
--      outer call reports success while the prompt's arm
--      is torn or stale, beside a card that published and
--      stamped.
--   3. In combat both surfaces defer through the combat
--      queue under separate keys, and FlushCombatQueue
--      drains them independently, in arbitrary order,
--      after every synchronous wrapper has returned. No
--      caller's verdict can coordinate a failure that
--      happens at drain time.
--
-- The mechanism answers all three with one rule: outcomes
-- are reported at the point of execution, by the surface
-- whose write actually ran, into this coordinator, and
-- the coordinator resolves the pair from those reports:
-- a failure report inside the executing transaction
-- settles it at once, and success is declared by the
-- lifecycle callback itself, after both complete
-- refreshes return (transaction ownership, below). No
-- correctness property depends on error propagation
-- through RunOutOfCombat or on a caller's pcall seeing a
-- deferred failure.
--
-- An attempt opens when an orchestrator begins a paired
-- publication (Init's presentActionPair, used by both
-- presentDerived and the PollPosition route-progress
-- block). Each surface reports exactly once per attempt,
-- from inside its own write path: publishActions after
-- its internal pcall, and the prompt's write closure
-- after its own. While the transaction executes, a
-- success report records that surface's write on the
-- attempt; the card's generation stamp
-- (frame._fgActionGeneration) advances only when the
-- lifecycle callback declares success after both
-- complete refreshes return with both writes recorded,
-- so the stamp represents a published pair and nothing
-- else. A failure report inside the executing
-- transaction settles the attempt as failed at once
-- and disarms BOTH surfaces, whatever either currently
-- holds: the resolution is deliberately total and
-- order-independent. A drain-time failure cannot know
-- whether the partner surface has already overwritten
-- its side (the queue drains in arbitrary order), so a
-- resolution that tried to preserve "the previous pair"
-- on one side would be wrong in the other order; the
-- next clean cycle republishes whole, and cycles are
-- frequent (every recompute, every leg change). A
-- success report with no open attempt (card-only
-- republication: settings, geometry, dismissal paths)
-- is not consumed, and the card stamps itself exactly as
-- it did before this coordinator existed.
--
-- Deferred writes bind to the attempt that queued them:
-- the prompt's closure captures its attempt id at Refresh
-- time and checks it before writing, so a write whose
-- pair already failed at drain disarms instead of arming.
-- The card's queued entry is Viewer.Refresh itself, which
-- re-resolves at drain and binds to the open attempt at
-- execution time; publishActions likewise refuses to arm
-- under an already-failed attempt. A failure report that
-- arrives after its attempt settled (a late drain
-- straggler) still resolves fail-closed: disarm both,
-- never stamp, and establish the standing-failed state
-- (transaction ownership, below).
--
-- ApiCompat's contract is unchanged and unrelied-upon
-- here: its error record (callbackErrors) stays the
-- diagnostic for uncaught callback faults, while
-- publication correctness reads only these reports. The
-- last pair failure is kept on Publication.lastFailure,
-- which is what makes a swallowed write fault visible to
-- the publication discipline (Gap 2's requirement) even
-- though no error ever propagated.
--
-- Final correction (Rowan's third E3 hold): the reports
-- above coordinate the action WRITES, but two holes sat
-- outside them. A deferred Viewer.Refresh performs
-- substantial fallible work (card title, progress, and
-- text bands) BEFORE publishActions, and in combat it
-- queued itself under viewer_refresh, so at drain
-- ApiCompat invoked the whole refresh outside any pair
-- sequence: a fault before the writer produced no card
-- report at all, the attempt never settled, and the
-- prompt's queued write published beside a card still
-- holding the previous step's arm. And after a pair had
-- failed and settled, a prompt-only Refresh (the
-- SettingsPanel visibility toggle) bound no attempt, so
-- its write rearmed the prompt independently beside the
-- disarmed card. The transaction boundary is therefore
-- the complete publication lifecycle, owned here:
-- PublishPair opens the attempt and registers ONE keyed
-- out-of-combat callback (paired_publication) that, when
-- it EXECUTES, runs both surfaces' complete refreshes,
-- resolving the current committed activity at execution
-- time, and settles the attempt on every outcome: a
-- fault anywhere in either refresh (before, inside, or
-- after the action writers), a report-driven settlement,
-- or, if a side returns without ever reporting (a frame
-- that does not exist yet), a failure settlement naming
-- the silent side. Every attempt reaches a terminal
-- outcome. Viewer.Refresh's self-deferral under
-- viewer_refresh no longer carries a paired publication
-- at all: the pair's only queued unit is the lifecycle
-- callback, and card-only or prompt-only writes that
-- execute while the last pair stands failed refuse to
-- arm (publishActions' PairFailed guard on the card
-- side, publishWrite's standing-failed guard on the
-- prompt side), so rearming routes through the next
-- paired attempt and hiding stays free.
--
-- Transaction ownership (Rowan's fourth E3 hold): the
-- final correction opened the attempt before the
-- lifecycle callback was scheduled, so during combat a
-- pair stood open while its transaction had not begun
-- executing, and the surface reports settled that open
-- attempt without any check that they originated from
-- the callback. Independent card and prompt refreshes
-- queued in the same combat could drain first, complete
-- the pair, and advance the stamp, and the lifecycle
-- callback then executed, saw a settled attempt, and
-- returned: the transaction completed without its
-- designated callback ever performing the publication.
-- The same absence of ownership made the disclosed
-- layout-tail exception possible (success declared
-- inside publishActions on an unrelated earlier report,
-- before the complete refresh returned). The coordinator
-- now holds an explicit distinction between a QUEUED
-- transaction and an EXECUTING one: a surface report
-- carries weight for the open attempt only while the
-- callback is executing it, reports from independent
-- refreshes never satisfy a queued pair's completion
-- requirements, and only the lifecycle callback declares
-- transaction success, after both complete refreshes
-- return. The complete publication lifecycle is the
-- transaction boundary: a fault anywhere in the
-- executing transaction's refresh, including after the
-- action writes succeed, fails the transaction.
--
-- The standing publication state is the coordinator's own
-- fact, held in Publication.standingFailed, not derived
-- from whichever attempt occupies the slot: ANY
-- publication failure that invalidates the pair
-- establishes it, including failures arriving when no
-- transaction is open or after one settled successfully
-- (before this correction, such a failure disarmed both
-- surfaces but left the standing state reading
-- successful, so a prompt-only refresh could still rearm
-- independently). Only a successful paired publication
-- clears it, and until one does, independent rearming
-- stays prohibited: the card's writer disarms on a
-- standing failure, and the prompt's writer disarms a
-- write that binds no executing attempt.

local _, FG = ...
local Publication = {}

Publication.attemptSeq = 0
Publication.openAttempt = nil
Publication.publishedAttempt = 0
Publication.failedAttemptId = nil
Publication.lastFailure = nil
Publication.standingFailed = false

local function disarmBoth()
  if FG.Viewer ~= nil
      and type(FG.Viewer.DisarmActions) == "function" then
    pcall(FG.Viewer.DisarmActions)
  end
  if FG.ActionPrompt ~= nil
      and type(FG.ActionPrompt.Disarm) == "function" then
    pcall(FG.ActionPrompt.Disarm)
  end
end

local function settleSuccess(att)
  att.settled = true
  att.executing = nil
  Publication.publishedAttempt = att.id
  Publication.standingFailed = false
  local vf = FG.Viewer and FG.Viewer.frame
  if vf ~= nil then
    vf._fgActionGeneration = (vf._fgActionGeneration or 0) + 1
  end
end

local function settleFailure(att, surface, err)
  att.settled = true
  att.failed = true
  att.executing = nil
  Publication.failedAttemptId = att.id
  Publication.standingFailed = true
  Publication.lastFailure = { attempt = att.id,
    surface = surface, error = tostring(err) }
  disarmBoth()
end

-- A publication failure that arrives outside an
-- executing transaction (no transaction open, one
-- already settled, or a report bound to a different
-- attempt): the pair's publication is invalidated all
-- the same, so the standing-failed state is established
-- and both surfaces disarm, but the open attempt itself
-- is not settled by a report that is not its own: a
-- queued transaction judges itself when it executes.
-- failedAttemptId is advanced only when no unsettled
-- attempt stands open, so it can never equal the open
-- attempt's id while that attempt's own writes check it.
local function independentFailure(surface, err)
  local att = Publication.openAttempt
  if att == nil or att.settled then
    Publication.failedAttemptId = Publication.attemptSeq
  end
  Publication.standingFailed = true
  Publication.lastFailure = { surface = surface,
    error = tostring(err) }
  disarmBoth()
end

-- Open a paired-publication attempt. Returns the attempt
-- id, or nil when either surface is absent or partial (a
-- build or harness without the prompt's Disarm carries no
-- pair to coordinate, and every surface keeps its legacy
-- behaviour: publishActions stamps itself, and Init's
-- per-surface containment gates the prompt as before).
-- Opening an attempt supersedes any unsettled one: the
-- superseded cycle's queued writes were replaced under
-- the same queue keys by the newer cycle's, and the
-- surfaces still hold the last settled state. The
-- superseded attempt is marked settled here (final
-- correction): its lifecycle callback was replaced under
-- the paired_publication key by the newer cycle's, so it
-- can never execute, and marking it is what lets every
-- attempt reach a terminal outcome in the bookkeeping
-- as well as in fact.
function Publication.BeginPair()
  if FG.Viewer == nil or type(FG.Viewer.Refresh) ~= "function"
      or FG.ActionPrompt == nil
      or type(FG.ActionPrompt.Refresh) ~= "function"
      or type(FG.ActionPrompt.Disarm) ~= "function" then
    return nil
  end
  local prev = Publication.openAttempt
  if prev ~= nil and not prev.settled then
    prev.settled = true
    prev.superseded = true
    prev.executing = nil
  end
  Publication.attemptSeq = Publication.attemptSeq + 1
  Publication.openAttempt = { id = Publication.attemptSeq }
  return Publication.attemptSeq
end

-- The unsettled open attempt's id, or nil. Surfaces read
-- this at the moment they queue or execute a write.
function Publication.OpenAttemptId()
  local att = Publication.openAttempt
  if att ~= nil and not att.settled then return att.id end
  return nil
end

-- Whether the card's writer must refuse to arm: the open
-- attempt has already settled as failed, or the standing
-- publication has failed and no paired transaction is
-- executing to recover it (the card's execution-time
-- guard: a queued refresh that runs after its pair failed
-- must not arm, and neither may an independent refresh
-- while a failure stands; the executing transaction's own
-- card write proceeds, because its success is what clears
-- the standing failure).
function Publication.PairFailed()
  local att = Publication.openAttempt
  if att ~= nil and att.failed == true then return true end
  if Publication.standingFailed
      and not (att ~= nil and att.executing == true) then
    return true
  end
  return false
end

-- Whether the named attempt is the recorded failed one
-- (the prompt's execution-time guard for a write queued
-- by a cycle whose pair failed before the write ran).
function Publication.AttemptFailed(attemptId)
  return attemptId ~= nil
    and Publication.failedAttemptId == attemptId
end

-- Whether the named attempt is the transaction
-- currently EXECUTING (the prompt's recovery guard,
-- E3W (d)): the authoritative ownership fact the
-- standing-failed rule turns on. A queued attempt is
-- open but not executing: its lifecycle callback has
-- not run, so a write that captured its id (an
-- independent prompt Refresh during the same combat)
-- holds no execution authority. While a standing
-- failure stands, only the executing recovery
-- transaction may arm either surface: the card's
-- writer refuses on exactly this distinction through
-- PairFailed, and the prompt's writer reads this
-- predicate for the same refusal. Merely belonging to
-- a queued attempt is not sufficient.
function Publication.AttemptExecuting(attemptId)
  local att = Publication.openAttempt
  return attemptId ~= nil
    and att ~= nil
    and not att.settled
    and att.executing == true
    and att.id == attemptId
end

-- Whether the standing publication has failed
-- (transaction ownership): the coordinator's own flag,
-- established by every pair-invalidating failure (a
-- settled transaction failure, or an independent failure
-- arriving with no transaction open or after one
-- settled) and cleared only by a successful paired
-- publication. A surface write that binds no executing
-- attempt reads this at execution time: while it stands,
-- the write must not arm, because the surface beside it
-- is disarmed by that failure and an independent arm is
-- a mixed generation. Rearming routes through the next
-- paired attempt (PublishPair); disarming is never
-- gated.
function Publication.PairStandingFailed()
  return Publication.standingFailed == true
end

-- Record a failure that is not a pair report (a disarm
-- whose own writes faulted): nothing further can be
-- resolved from it, but it stays visible on the same
-- record the pair failures use, and it establishes the
-- standing-failed state, because a disarm whose writes
-- faulted leaves a surface possibly armed and the
-- standing publication can no longer be trusted. It does
-- not disarm again: it is called from inside the disarm
-- paths themselves.
function Publication.NoteFailure(surface, err)
  Publication.standingFailed = true
  Publication.lastFailure = { surface = surface,
    error = tostring(err) }
end

-- The card's report, made by publishActions at the point
-- of execution. A report carries weight for the open
-- attempt only while the lifecycle callback is EXECUTING
-- that attempt (transaction ownership): a success then
-- records the card's write, but does not settle; only
-- the callback declares success, after both complete
-- refreshes return. A failure inside the executing
-- transaction settles it failed at once. A report from
-- an independent refresh (a queued pair not yet
-- executing, no transaction open, or one already
-- settled) never satisfies the pair: its success is
-- still consumed while a pair stands in flight, so the
-- card does not stamp itself mid-flight, and its failure
-- invalidates the standing publication through
-- independentFailure without settling an attempt that is
-- not its own. Returns true when the report was consumed
-- (the stamp is the coordinator's to advance, on pair
-- completion or never); false when no pair stands in
-- flight, in which case the caller stamps the card
-- generation itself, as before.
function Publication.ReportCard(ok, err)
  local att = Publication.openAttempt
  if att ~= nil and not att.settled
      and att.executing == true then
    if not ok then
      settleFailure(att, "card", err)
      return true
    end
    att.card = true
    return true
  end
  if not ok then
    independentFailure("card", err)
    return att ~= nil and not att.settled
  end
  return att ~= nil and not att.settled
end

-- The prompt's report, made by its write closure at the
-- point of execution, against the attempt that queued it.
-- The same ownership rule as the card's: weight only
-- inside the executing transaction and bound to that
-- attempt; a success elsewhere is recorded nowhere, and
-- a failure elsewhere invalidates the standing
-- publication without settling an attempt that is not
-- its own (a mismatched failure no longer settles the
-- open attempt: the queued transaction judges itself
-- when it executes, against surfaces the failure already
-- disarmed).
function Publication.ReportPrompt(ok, err, attemptId)
  local att = Publication.openAttempt
  if att ~= nil and not att.settled
      and att.executing == true
      and (attemptId == nil or attemptId == att.id) then
    if not ok then
      settleFailure(att, "prompt", err)
      return
    end
    att.prompt = true
    return
  end
  if not ok then
    independentFailure("prompt", err)
  end
end

-- Execute one paired publication (final correction):
-- the coordinator's own lifecycle callback, registered
-- under the single key paired_publication. It runs when
-- the out-of-combat discipline executes it, immediately
-- for an out-of-combat PublishPair or at combat-queue
-- drain for a deferred one, and it resolves the current
-- committed activity at that moment, because both
-- surfaces' Refresh functions re-resolve from Init's
-- committed state when they run. The complete card
-- refresh runs first, contained HERE: a fault anywhere
-- in it (the header and text-band writes before the
-- action writer, the writer itself, or the layout tail
-- after it) settles the attempt, so no failure can occur
-- before the protected boundary and leave the attempt
-- open. publishActions and the prompt's write closure
-- still report their own outcomes into the attempt as
-- they execute; this callback adds the guarantee that
-- the attempt settles even when a report never comes.
-- A fault the callback itself catches synchronously is
-- kept on the attempt as syncError, for PublishPair to
-- hand back to the orchestrator's error recording when
-- the execution was synchronous; a report-driven
-- settlement (a prompt write fault, which no caller's
-- pcall can see) is recorded on lastFailure instead,
-- exactly as the follow-up established.
local function executePair()
  local att = Publication.openAttempt
  if att == nil or att.settled then return end
  -- The transaction begins executing: from here until it
  -- settles, surface reports carry weight for this
  -- attempt, and only this callback may declare its
  -- success, after both complete refreshes return.
  att.executing = true
  local okCard, errCard = true, nil
  if FG.Viewer ~= nil
      and type(FG.Viewer.Refresh) == "function" then
    okCard, errCard = pcall(FG.Viewer.Refresh)
  end
  if not okCard then
    att.syncError = errCard
    if not att.settled then
      settleFailure(att, "card", errCard)
    end
    return
  end
  if att.settled then return end
  local okPrompt, errPrompt = true, nil
  if FG.ActionPrompt ~= nil
      and type(FG.ActionPrompt.Refresh) == "function" then
    okPrompt, errPrompt = pcall(FG.ActionPrompt.Refresh)
  end
  if not okPrompt then
    att.syncError = errPrompt
    if not att.settled then
      settleFailure(att, "prompt", errPrompt)
    end
    return
  end
  if att.settled then return end
  -- Both complete refreshes have returned and the pair
  -- has not settled: this callback is the only place
  -- transaction success is declared (transaction
  -- ownership), and it is declared here, after the
  -- complete lifecycle ran. Both surfaces reported
  -- successful writes: the pair published, settle it
  -- successful and stamp. Otherwise a side returned
  -- without reaching its writer (a frame that does not
  -- exist yet is the production shape), so its report
  -- never came: the pair did not publish; settle it
  -- failed, naming the silent side, so the attempt still
  -- reaches a terminal outcome and the standing-failed
  -- guards engage until a paired cycle publishes whole.
  if att.card and att.prompt then
    settleSuccess(att)
    return
  end
  local missing = att.card and "prompt" or "card"
  settleFailure(att, missing,
    "paired publication produced no " .. missing
      .. " report")
end

-- Run one paired publication through the coordinator's
-- lifecycle (final correction): open the attempt, then
-- register the lifecycle callback under the one key
-- paired_publication with the out-of-combat discipline.
-- In combat the callback queues (a later PublishPair
-- replaces it under the same key, and the attempt it
-- serves is the one open when it executes); out of
-- combat it executes before this call returns. Returns
-- the attempt id, or nil when the pair cannot be
-- coordinated (BeginPair's prerequisites), in which case
-- the caller keeps its legacy sequence. When the
-- execution was synchronous and the lifecycle caught a
-- fault itself, the error is returned as the second
-- value, for the caller's own recording; deferred
-- outcomes are read from the surfaces and lastFailure,
-- as no caller is still on the stack when they land.
function Publication.PublishPair()
  if Publication.BeginPair() == nil then return nil end
  local att = Publication.openAttempt
  if FG.ApiCompat ~= nil
      and type(FG.ApiCompat.RunOutOfCombat) == "function" then
    FG.ApiCompat.RunOutOfCombat("paired_publication",
      executePair)
  else
    executePair()
  end
  if att.syncError ~= nil then
    return att.id, att.syncError
  end
  return att.id
end

if type(FG) == "table" then
  FG.Publication = Publication
end

return Publication
