#!/usr/bin/env python3
"""Planted bugs for StarterCore: each one is applied to a scratch copy of the
package, and the unit tests must fail on it by a real assertion.

    python3 scripts/startercore_break_test.py [--only B3,B7] [--keep-output]
    python3 -B scripts/startercore_break_test.py --check-anchors

The repository's own files are never changed: the package is copied to
~/.cache/briglia-mac-app/break/StarterCore (its .build is kept between runs)
and every bug is planted there. A bug whose text is not found, or that does
not compile, is reported as invalid, never as caught.
"""
import argparse, os, pathlib, shutil, subprocess, sys, time

REPO = pathlib.Path(__file__).resolve().parent.parent
SRC = REPO / "StarterCore"
WORK = pathlib.Path.home() / ".cache/briglia-mac-app/break/StarterCore"
LOGS = pathlib.Path.home() / ".cache/briglia-mac-app/break/logs"

S = "Sources/StarterCore/"

# (id, what is planted, [(file, old, new), ...])
BUGS = [
    ('B1', 'the intent written before a conditional quit',
     [(S + 'StopRules.swift', '            if op.condition == .confirmed {\n                if !intentStopped {', '            if op.condition != nil {\n                if !intentStopped {')]),
    ('B2', 'a refusal that writes the intent (CLI model)',
     [(S + 'QuitModel.swift', '        if r.stop, r.condition == .idle, taskActive { return .busy }\n        if hosted, r.stop {', '        if hosted, r.stop {'),
      (S + 'QuitModel.swift', '        acceptedAttempt = r.attempt\n        return .accepted', '        if r.stop, r.condition == .idle, taskActive { return .busy }\n        acceptedAttempt = r.attempt\n        return .accepted')]),
    ('B3', 'a starter intent write without the comparison',
     [(S + 'IntentRules.swift', '        if let expected = expectedCounter, expected != counter { return .superseded }\n', '')]),
    ('B4', 'a launch although the intent does not say running',
     [(S + 'Pass.swift', '        guard c.intent?.desired == .running else {\n            if c.obs.primaryBlocked', '        guard c.intent != nil else {\n            if c.obs.primaryBlocked')]),
    ('B5', 'a pending operation skipped when the child is alive',
     [(S + 'Pass.swift', '        if let op = records.pending.value {\n            // A pairing start', '        if let op = records.pending.value, !ownAlive {\n            // A pairing start')]),
    ('B6', 'an operation dropped while a sweep is owed',
     [(S + 'Pass.swift', '        if let debt = payDebts(c) { return debt }\n        let counter = c.intent?.counter ?? 0', '        if let debt = payDebts(c) { return PassResult(clear + debt.effects, debt.view) }\n        let counter = c.intent?.counter ?? 0')]),
    ('B7', 'evidence of an older generation used',
     [(S + 'LaunchRules.swift', 'guard let l = launch, l.intentCounter == counter, !l.neverRan else { return .launch }', 'guard let l = launch, !l.neverRan else { return .launch }')]),
    ('B8', 'a held lease reported as a failed clean-up',
     [(S + 'Pass.swift', 'guard let l = c.launch, l.owesSweep else { return nil }\n        if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }', 'guard let l = c.launch, l.owesSweep else { return nil }\n        if c.obs.leaseHeld { return PassResult([], .needsAttention("sweep")) }')]),
    ('B9', 'the same attempt deciding twice (CLI model)',
     [(S + 'QuitModel.swift', '            if r.seq == l.seq { return l.decision }\n', '')]),
    ('B10', 'a busy attempt sent again instead of a new one',
     [(S + 'Operations.swift', '                let (new, seqWrite) = c.newAttempt()\n                var next = op\n                next.attempt = new\n                return .result(PassResult([seqWrite, .writePending(next)], .waitingIdle))', '                var next = op\n                next.attempt?.decision = nil\n                return .result(PassResult([.writePending(next)], .waitingIdle))')]),
    ('B11', 'an unresolved attempt cleared on a timeout',
     [(S + 'StopRules.swift', '            return PassResult(sending, silent ? .didNotAnswer : .turningOff)', '            if silent { return PassResult([.writePending(nil)], .didNotAnswer) }\n            return PassResult(sending, .turningOff)')]),
    ('B12', "a lost hand-over reply treated as 'not accepted'",
     [(S + 'Operations.swift', '                return op.cancelling ? .result(PassResult([.writePending(nil)], .notKnown)) : .next', '                return .result(PassResult([.writePending(nil)], .notKnown))')]),
    ('B12b', "a lost reply to an outside Off treated as 'not accepted'",
     [(S + 'StopRules.swift', '                return (op.cancelling && !known) ? PassResult([.writePending(nil)], .notKnown) : tookEffect()', '                return !known ? PassResult([.writePending(nil)], .notKnown) : tookEffect()')]),
    ('B13', 'a confirmed Stop that skips its quit because the intent is already written',
     [(S + 'StopRules.swift', "            // idle or busy itself, and the user's condition travels with the request.\n            return PassResult(withNewAttempt(op, c), .turningOff)\n", "            // idle or busy itself, and the user's condition travels with the request.\n            if op.condition == .confirmed { var e = op; e.phase = .ending; return PassResult([.writePending(e)], .turningOff) }\n            return PassResult(withNewAttempt(op, c), .turningOff)\n")]),
    ('B14', "a Telegram start on 'configured' without the receipt",
     [(S + 'Operations.swift', '            if facts.telegramPairOperation == op.id {', '            if facts.telegramPairOperation == op.id || facts.telegram == true {')]),
    ('B15', 'a promotion accepted on a newer `stopped`',
     [(S + 'Operations.swift', '            if IntentRules.carries(c.obs.intent, operation: op.id, .running) {\n                var effects: [Effect] = []', '            if IntentRules.carries(c.obs.intent, operation: op.id, .running) || (c.intent?.desired == .stopped && (c.intent?.counter ?? 0) > op.counterAtRecord) {\n                var effects: [Effect] = []')]),
    ('B16', 'a promotion with the saved switch off',
     [(S + 'Operations.swift', '                    if saved, c.adoption.hostedConsent, c.adoption.permissionsPassed != nil {', '                    if saved || !saved, c.adoption.hostedConsent, c.adoption.permissionsPassed != nil {')]),
    ('B17', 'a promotion that stops after P1',
     [(S + 'Operations.swift', '                return PassResult(effects + [.writePending(nil)], .running)', '                return PassResult([.writePending(nil)], effects.isEmpty ? .running : .running)')]),
    ('B18', 'a pairing child that outlives the app',
     [(S + 'Operations.swift', '            var over = op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || c.now - op.at >= overallLimit',
       '            var over = op.cancelling || c.obs.withdrawn || (appSilent(op, c, &timers) && false) || c.now - op.at >= overallLimit')]),
    ('B19', 'a quit sent before the attempt was recorded',
     [(S + 'StopRules.swift', '        return [seqWrite, .writePending(next)]\n    }\n\n    private static func send(', '        return [seqWrite, .sendQuit(attempt, to: op.target!, stop: true, condition: op.condition ?? .confirmed), .writePending(next)]\n    }\n\n    private static func send(')]),
    ('B20', 'a suspended child resumed by a later starter',
     [(S + 'LaunchRules.swift', '                if obs.spawnedByThisStarter, !record.neverRan {', '                if !record.neverRan {')]),
    ('B21', 'a second spawn beside a child that was already resumed',
     [(S + 'LaunchRules.swift', '                var running = record\n                running.phase = .running\n                return .effects([.writeLaunch(running)])\n            case .alive(stopped: true):', '                return .effects([.writeLaunch(neverRan)])\n            case .alive(stopped: true):')]),
    ('B22', 'a relaunch after hold: not_ready',
     [(S + 'LaunchRules.swift', '        if let h = l.hold { return .hold(h) }', '        if let h = l.hold, h == .crashLoop { return .hold(h) }')]),
    ('B23', 'Briglia started again after an Off on another owner',
     [(S + 'StopRules.swift', '            if c.intent?.desired == .running {\n                return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: c.intent?.counter)], .turningOff)', '            if c.intent?.desired == .running, c.now < 0 {\n                return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: c.intent?.counter)], .turningOff)')]),
    ('B24', "a launch during the starter's shutdown",
     [(S + 'Pass.swift', '        if obs.shuttingDown { return PassResult([], .notKnown) }\n', '')]),
    ('B24b', 'the chat replaces the permissions at the first start',
     [(S + 'Pass.swift', '        if a.permissionsPassed == nil { return .permissions }\n', '        if a.permissionsPassed == nil, (running?.chat ?? facts?.chat) != true { return .permissions }\n')]),
    ('B25', 'one crash counted again on every pass',
     [(S + 'LaunchRules.swift', 'guard let entry = l.crashes.first(where: { $0.nonce == l.nonce }) else {', 'guard let entry = l.crashes.first(where: { $0.nonce == l.nonce && now - $0.at < 1 }) else {')]),
    ('B26', 'a held child that became ready is not ended first',
     [(S + 'Pass.swift', '                    if let h = l.hold, let p = l.process {', '                    if let h = l.hold, let p = l.process, obs.now < 0 {')]),
    ('B27', 'a recorded conditional Off dropped by a new starter',
     [(S + 'StopRules.swift', '            } else if let a = c.obs.answering, a.isProcess(target.process), a.instanceID != target.instanceID {', '            } else if timers.firstSeen.isEmpty || c.obs.answering.map({ $0.isProcess(target.process) && $0.instanceID != target.instanceID }) == true {')]),
    ('B28', 'an outside Off that meets `closing` is cleared',
     [(S + 'StopRules.swift', "                case .closing:\n                    // Someone else's shutdown: stays until the recorded process is gone.\n                    return PassResult([], .turningOff)", '                case .closing:\n                    return PassResult([.writePending(nil)], .stale)')]),
    ('B29', 'the pairing window closed during the hand-over drops the request',
     [(S + 'Operations.swift', '            case nil:\n                let send: [Effect] = due("cancel:\\(attempt.id)"', '            case nil where op.kind == .pairing:\n                return .result(PassResult([.writePending(nil)], .off))\n            case nil:\n                let send: [Effect] = due("cancel:\\(attempt.id)"')]),
    ('B32', 'a launch while another owner answers (G1)',
     [(S + 'Pass.swift', '        if c.obs.answering != nil { return PassResult(clear, .anotherOwner) }\n        // What is not known is looked at again', '        // What is not known is looked at again')]),
    ('B33', 'a launch beside a supervisor',
     [(S + 'Pass.swift', '        if (ordinary ? c.obs.primaryBlocked : c.obs.supervised) { return PassResult(clear, .supervised) }\n', '')]),
    ('B34', 'an unreadable pending record treated as absent',
     [(S + 'Pass.swift', 'records.launch.isNotKnown || records.pending.isNotKnown || obs.intent.isNotKnown {\n            return PassResult([], .needsAttention("records"))', 'records.launch.isNotKnown || obs.intent.isNotKnown {\n            return PassResult([], .needsAttention("records"))')]),
    ('B35', 'an unreadable exit record treated as a crash',
     [(S + 'LaunchRules.swift', '        if exit.isNotKnown { return .notKnown }\n', '')]),
    ('B36', 'the forced path on a Briglia the starter did not launch',
     [(S + 'StopRules.swift', '            return PassResult(sending, silent ? .didNotAnswer : .turningOff)', '            return PassResult(silent ? [.forcedEnd(target.process)] : sending, silent ? .didNotAnswer : .turningOff)')]),
    ('B37', 'an intent write before an outside Off was sent',
     [(S + 'StopRules.swift', '            if !answers(c, as: target) { return PassResult([.writePending(nil)], .stale) }\n            return PassResult(withNewAttempt(op, c), .turningOff)', '            if !answers(c, as: target) { return PassResult([.writePending(nil)], .stale) }\n            return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: nil)] + withNewAttempt(op, c), .turningOff)')]),
    ('B38', 'a cancelled outside Off whose target left writes `stopped`',
     [(S + 'StopRules.swift', '                return (op.cancelling && !known) ? PassResult([.writePending(nil)], .notKnown) : tookEffect()', '                return tookEffect()')]),
    ('B39', 'a start completed without readiness',
     [(S + 'Pass.swift', '            guard c.ownReady else { return Starter.awaitReadiness(c, &timers) }\n            // The only completion', '            // The only completion')]),
    ('B41', 'the crash loop never holds',
     [(S + 'LaunchRules.swift', '        if recent.count >= crashLimit {', '        if recent.count >= crashLimit, now < 0 {')]),
    ('B42', 'a paired phone with the saved switch off counts as a channel',
     [(S + 'Pass.swift', '        if let p = phones, let s = saved, p >= 1, s { return nil }', '        if let p = phones, p >= 1 { return nil }')]),
    ('B43', "unreadable pairing data read as 'nothing paired'",
     [(S + 'Pass.swift', '        if chat == nil || telegram == nil || phones == nil || saved == nil { return .notKnown }\n', '')]),
    ('B44', 'a Stop over an existing `stopped` writes no new generation (CLI model)',
     [(S + 'IntentRules.swift', '        if let e = existing, e.requestID == requestID, e.desired == .stopped { return .alreadyDone }', '        if let e = existing, e.desired == .stopped { return .alreadyDone }')]),
    ('B45', 'a hand-over sent to a Terminal Briglia without reading its PATH',
     [(S + 'Operations.swift', '            let capture: [Effect] = target.owned ? [] : [.capturePath(target)]', '            let capture: [Effect] = []')]),
    ('B46', 'a cancel that loses to sending the attempt again',
     [(S + 'Operations.swift', '        // Cancelling takes precedence over sending the attempt again.\n        if op.cancelling {', '        // Cancelling takes precedence over sending the attempt again.\n        if op.cancelling, decision != nil {')]),
    ('B47', 'Off with nothing to send to does not store `stopped`',
     [(S + 'StopRules.swift', '        case .recorded:\n            if !intentStopped {\n                return PassResult([.writeIntent(.stopped, operation: op.id, expectedCounter: nil)], .turningOff)\n            }\n            var ending = op', '        case .recorded:\n            var ending = op')]),
    ('B49', "a later answer replaces an attempt's one decision",
     [(S + 'Requests.swift', '        if attempt.decision == nil || (toCancel && attempt.decision != .accepted) { attempt.decision = decision }', '        attempt.decision = decision')]),
    ('B50', 'a Stop for an instance the window did not show',
     [(S + 'Requests.swift', '                return instance == target.instanceID ? bound(target) : .refused(.stale)', '                return bound(target)')]),
    ('B51', 'a second Stop replaces the one in flight',
     [(S + 'Requests.swift', '            return .nothing\n        }\n        let counter = obs.intent.value?.counter ?? 0\n        func bound(', '        }\n        let counter = obs.intent.value?.counter ?? 0\n        func bound(')]),
    ('B52', 'a start beside a child that is already there',
     [(S + 'Requests.swift', '        if launchInFlight(records, obs) { return .nothing }\n        if obs.answering != nil { return .refused(.anotherOwner) }\n        // Someone holds the lease and does not answer yet', '        // Someone holds the lease and does not answer yet')]),
    ('B53', 'a pairing start asked over a running intent',
     [(S + 'Requests.swift', '        if obs.intent.value?.desired == .running { return .refused(.needs(.notKnown)) }\n', '')]),
    ('B54', 'the readiness limit ends the child before the hold is stored',
     [(S + 'Pass.swift', '            return PassResult([.writeLaunch(held), .forcedEnd(p)], .needsAttention(Hold.notReady.rawValue))', '            return PassResult([.forcedEnd(p), .writeLaunch(held)], .needsAttention(Hold.notReady.rawValue))')]),
    ('B55', "a pairing launch that writes the running intent's generation and is retried as ordinary",
     [(S + 'Operations.swift', '            return Starter.gate(c, op: op, purpose: .pairing, &timers)', '            return Starter.gate(c, op: op, purpose: .ordinary, &timers)')]),
    ('B56', 'a Stop accepted by the CLI but not yet answered is forced after 30 s as if it were silent',
     [(S + 'StopRules.swift', '            if acceptedOnFile, answersClosing(target, c) { return PassResult([.writePending(ending)], .turningOff) }\n', '')]),
    ('B58', 'a launch into a lease that someone holds without answering',
     [(S + 'Pass.swift', '        if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }\n        // G2.', '        // G2.')]),
    ('B57', 'a start writes a running intent while another Briglia answers',
     [(S + 'Pass.swift', '            if c.obs.answering != nil, !c.ownReady { return PassResult([.writePending(nil)], .anotherOwner) }\n', '')]),
    ('B57b', 'a conditional Off on a child that is silent now recorded as a confirmed Off without a target',
     [(S + 'Requests.swift', '            if let own = ownChild(records, obs), obs.ownInstance == instance {\n                return bound(Target(process: own, instanceID: instance, owned: true))\n            }\n            return .refused(.stale)', '            return .record(PendingOperation(id: fresh.operationID, kind: .stop, phase: .recorded, counterAtRecord: counter,\n                                            condition: .confirmed, at: obs.now))')]),
    ('B58b', 'an Off pressed while nothing answered becomes a quit to a Briglia in Terminal',
     [(S + 'Requests.swift', '        if let target = answering, target.owned { return bound(target) }', '        if let target = answering { return bound(target) }')]),
    ('B59', 'an accepted hand-over dropped because a cancel came after it',
     [(S + 'Operations.swift', '            case .accepted?:\n                // Known to be accepted, also when a cancel came after it: what was promised follows.\n                return .next', '            case .accepted?:\n                return op.cancelling ? .result(PassResult([.writePending(nil)], .notKnown)) : .next')]),
    ('B60', 'an own Stop whose child left under an unresolved cancel writes `stopped`',
     [(S + 'StopRules.swift', '                    if op.cancelling { return PassResult([.writePending(nil)], .notKnown) }\n                    return PassResult([.writePending(ending)], .turningOff)\n                }\n            }\n', '                    return PassResult([.writePending(ending)], .turningOff)\n                }\n            }\n')]),
    ('B61', 'the pairing hand-over goes on although the app is gone',
     [(S + 'Operations.swift', '        guard !op.cancelling, c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)',
       '        guard !op.cancelling, c.obs.withdrawn || IntentRules.newerDecided(c.obs.intent, than: op)')]),
    ('B62', 'the pairing hand-over goes on after a newer decision',
     [(S + 'Operations.swift', '        guard !op.cancelling, c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)',
       '        guard !op.cancelling, c.obs.withdrawn || appSilent(op, c, &timers)')]),
    ('B63', 'a pairing launch after a newer decision',
     [(S + 'Operations.swift', '            if op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)\n                || c.now - op.at >= overallLimit {',
       '            if op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers)\n                || c.now - op.at >= overallLimit {')]),
    ('B64', 'a stop whose generation write failed accepted over an existing `stopped` (CLI model)',
     [(S + 'QuitModel.swift', '                guard store?(i) ?? intentWritable else { return .intentWriteFailed }', '                guard (store?(i) ?? intentWritable) || intent.value?.desired == .stopped else { return .intentWriteFailed }')]),
    ('B65', 'a forced end that was started waits another limit before it goes on',
     [(S + 'StopRules.swift', '                if op.forced == true || timers.elapsed("ending:\\(op.id)", now: c.now) >= Starter.silenceLimit {', '                if timers.elapsed("ending:\\(op.id)", now: c.now) >= Starter.silenceLimit {')]),
    ('B66', 'a quit to a Briglia in Terminal although a supervisor started after the request',
     [(S + 'Pass.swift', '                if obs.supervised { return PassResult([.writePending(nil)], .supervised) }\n', '')]),
    ('B67', 'a launch on what is not known (the supervisor, the lease)',
     [(S + 'Pass.swift', '        if !c.obs.supervisorSettled || c.obs.leaseNotKnown {\n            return unknown("gate-unknown"', '        if c.now < 0 {\n            return unknown("gate-unknown"')]),
    ('B68', "'off' claimed while someone who does not answer holds the lease",
     [(S + 'Pass.swift', '            if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }\n            return payDebts(c) ?? PassResult([], .off)', '            return payDebts(c) ?? PassResult([], .off)')]),
    ('B69', 'a start recorded into a held lease',
     [(S + 'Requests.swift', '        if obs.leaseHeld { return .refused(.oneMoment(leaseLabel: obs.leaseLabel)) }\n', '')]),
    ('B70', 'a running intent written into a held lease',
     [(S + 'Pass.swift', '                if c.obs.leaseHeld { return PassResult([], .oneMoment(leaseLabel: c.obs.leaseLabel)) }\n            }\n            if let need', '            }\n            if let need')]),
    ('B71', 'a known acceptance of an outside Off not recorded until the owner is gone',
     [(S + 'StopRules.swift', '                case .accepted:\n                    // §6.4: a known acceptance is recorded at once; the window shows the owner until it is gone.\n                    return tookEffect()', '                case .accepted:\n                    return PassResult([], .turningOff)')]),
    ('B72', 'a confirmed Stop that the CLI could not store is given up instead of going on by the forced path',
     [(S + 'StopRules.swift', '                    if op.condition == .confirmed, intentStopped {\n                        ending.forced = true', '                    if op.condition == .confirmed, intentStopped, c.now < 0 {\n                        ending.forced = true')]),
    # Beta B, B4: pairing from the app switched back on (§6.1 items 1-4).
    ('B73', "a pairing start goes on without the app's acknowledgement",
     [(S + 'Operations.swift', '        guard op.acknowledged != true else { return nil }\n        if op.cancelling || c.obs.withdrawn {', '        return nil\n        if op.cancelling || c.obs.withdrawn {')]),
    ('B74', 'an unacknowledged pairing start waits for ever',
     [(S + 'Operations.swift', 'return c.now - op.at >= acknowledgeLimit ? PassResult([.writePending(nil)], .pairingInterrupted) : PassResult([], .pairing)',
       'return PassResult([], .pairing)')]),
    ('B75', 'a cancel before the acknowledgement does not end the start at once',
     [(S + 'Operations.swift', '        if op.cancelling || c.obs.withdrawn { return PassResult([.writePending(nil)], .oneMoment(leaseLabel: nil)) }\n', '')]),
    ('B76', 'a pairing launch although its withdrawal has arrived',
     [(S + 'Operations.swift', '            if op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)\n                || c.now - op.at >= overallLimit {',
       '            if op.cancelling || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)\n                || c.now - op.at >= overallLimit {')]),
    ('B77', "the app's silence counted from the first look, not from the latest heartbeat's arrival",
     [(S + 'Operations.swift', '        if let age = c.obs.heartbeatAge { return age >= heartbeatLimit }\n', '')]),
    ('B78', 'a promotion on the number of phones, not on a new phone id',
     [(S + 'Operations.swift', 'let ids = a.phoneIDs, ids.contains(where: { !base.contains($0) }) {', 'let ids = a.phoneIDs, ids.count > base.count {')]),
    ('B79', 'a phone list that cannot be read taken as no phones (a baseline)',
     [(S + 'Operations.swift', '                    guard let ids = a.phoneIDs else { return PassResult([], .pairing) }\n', '                    let ids = a.phoneIDs ?? []\n')]),
    ('B80', 'a withdrawal that has arrived does not end a pairing child',
     [(S + 'Operations.swift', '            var over = op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || c.now - op.at >= overallLimit',
       '            var over = op.cancelling || appSilent(op, c, &timers) || c.now - op.at >= overallLimit')]),
    ('B81', 'a pairing start recorded as already acknowledged (on either entry point)',
     [(S + 'Requests.swift', 'counterAtRecord: counter, at: obs.now,\n                                        acknowledged: false))',
       'counterAtRecord: counter, at: obs.now,\n                                        acknowledged: true))')]),
    # B4 implementation review round 1.
    ('B82', 'a promotion for a window this starter process has not heard from',
     [(S + 'Operations.swift', 'if !over, alive(c), let base = op.phoneBaseline', 'if !over, let base = op.phoneBaseline')]),
    ('B83', 'a pairing launch for a window this starter process has not heard from',
     [(S + 'Pass.swift', '            guard PairingRules.alive(c) else { return PassResult([], .pairing) }\n', '')]),
    ('B84', "the hand-over's quit for a window this starter process has not heard from",
     [(S + 'Operations.swift', '            guard op.cancelling || alive(c) else { return PassResult([], .handingOver) }\n', '')]),
    ('B85', "a pairing start's deadlines only after the generic waits",
     [(S + 'Pass.swift', '            if op.kind == .pairing, let r = PairingRules.deadlines(op, c, &timers) { return r }\n', '')]),
    ('B86', 'no overall limit while a pairing start waits to launch',
     [(S + 'Operations.swift', "            if op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op)\n                || c.now - op.at >= overallLimit {",
       "            if op.cancelling || c.obs.withdrawn || appSilent(op, c, &timers) || IntentRules.newerDecided(c.obs.intent, than: op) {")]),
    ('B87', 'the no-code limit held while the baseline is awaited',
     [(S + 'Operations.swift', '                if a.pairingOpen { timers.restart("nocode:\\(op.id)", now: c.now) }\n                else if timers.elapsed("nocode:\\(op.id)", now: c.now) >= noCodeLimit { over = true }\n                // (3a)',
       '                // (3a)')]),
    ('B88', 'a first heartbeat that arrived in time ignored until the queue writes it',
     [(S + 'Operations.swift', '        if c.obs.acknowledgedInTime, !appSilent(op, c, &timers) { return PassResult([], .pairing) }\n', '')]),
    # B4 implementation review round 2.
    ('B89', 'an acknowledgement on its way holds off the deadline also for a silent window',
     [(S + 'Operations.swift', '        if c.obs.acknowledgedInTime, !appSilent(op, c, &timers) { return PassResult([], .pairing) }',
       '        if c.obs.acknowledgedInTime { return PassResult([], .pairing) }')]),
    ('B90', 'a withdrawn hand-over whose Briglia in Terminal is gone waits for the supervisor',
     [(S + 'Operations.swift', '        if op.cancelling, let target = op.target, Operations.targetState(target, c) == .gone {',
       '        if false, op.cancelling, let target = op.target, Operations.targetState(target, c) == .gone {')]),
    # B4 implementation review round 3.
    ('B91', 'a withdrawn hand-over that its Briglia in Terminal settled waits for the supervisor',
     [(S + 'Pass.swift', '            if op.phase == .handover, op.cancelling, let decided = op.attempt?.decision, decided != .accepted,',
       '            if false, op.phase == .handover, op.cancelling, let decided = op.attempt?.decision, decided != .accepted,')]),
    # B4 Telegram, implementation review round 1.
    ('B92', 'a receipt that could not be read taken as none',
     [(S + 'Operations.swift', '            guard let facts = c.obs.facts, facts.telegramPairOperationKnown else { return PassResult([], .notKnown) }',
       '            guard let facts = c.obs.facts else { return PassResult([], .notKnown) }')]),
    # B4 Telegram, implementation review round 2.
    ('B93', 'a Telegram operation admitted under another saved choice than the intro was made from',
     [(S + 'Requests.swift', '        guard !obs.intent.isNotKnown, obs.intent.value?.counter == seenCounter else { return .refused(.stale) }\n', '')]),
    ('B94', 'an Off that was never sent counted as unanswered',
     [(S + 'StopRules.swift', '            if c.obs.heldAttempt == attempt.id { timers.restart("silence:\\(attempt.id)", now: c.now) }\n', '')]),
    ('B95', 'a night of sleep counted towards the limit for an answer',
     [(S + 'Pass.swift', '        timers.wake(asleep: obs.asleep, now: obs.now)\n', '')]),
    ('B96', 'crashes from weeks ago make the wait after a new one longer',
     [(S + 'LaunchRules.swift', 'backoff[min(recent.count - 1,', 'backoff[min(l.crashes.count - 1,')]),
    ('B97', 'the list of crashes grows without end',
     [(S + 'LaunchRules.swift', 'l.crashes.filter { now - $0.at < crashWindow } + [', 'l.crashes + [')]),
    ('B98', 'a Briglia that had been running is recorded as one that never answered',
     [(S + 'Pass.swift', '            timers.restart("answered:\\(l.nonce)", now: c.now)\n', '')]),
    ('B99', 'a Briglia that never answered is recorded as one that had been running',
     [(S + 'Pass.swift', 'if timers.firstSeen["answered:\\(l.nonce)"] != nil { held.answered = true }', 'held.answered = true')]),
]


def run(cmd, log):
    with open(log, "ab") as f:
        f.write(("\n$ " + " ".join(cmd) + "\n").encode())
        f.flush()
        return subprocess.run(cmd, cwd=WORK, stdout=f, stderr=subprocess.STDOUT).returncode


def sync():
    WORK.mkdir(parents=True, exist_ok=True)
    for sub in ("Sources", "Tests"):
        shutil.rmtree(WORK / sub, ignore_errors=True)
        shutil.copytree(SRC / sub, WORK / sub)
    shutil.copy2(SRC / "Package.swift", WORK / "Package.swift")


def failed_tests(log):
    names = []
    for line in open(log, errors="replace"):
        if ": error: -[" in line:
            name = line.split(": error: -[", 1)[1].split("]", 1)[0].split(" ")[-1]
            if name not in names:
                names.append(name)
    return names


def check_anchors():
    stale = [f"{b[0]}: {rel}" for b in BUGS for rel, old, new in b[2] if old == new or (SRC / rel).read_text().count(old) != 1]
    print("\n".join(stale + [f"{len(stale)} texts of {len(BUGS)} planted bugs do not occur exactly once"]))
    return 1 if stale else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--check-anchors", action="store_true", help="only check that every text to change is there exactly once")
    args = ap.parse_args()
    only = {x for x in args.only.split(",") if x}
    if args.check_anchors:
        return check_anchors()
    LOGS.mkdir(parents=True, exist_ok=True)
    build = ["nice", "-n", "19", "swift", "build", "-j", "2", "--build-tests"]
    test = ["nice", "-n", "19", "swift", "test", "-j", "2", "--skip-build"]

    sync()
    control = LOGS / "control.log"
    control.unlink(missing_ok=True)
    if run(build, control) != 0 or run(test, control) != 0:
        print("✖ positive control: the unmodified copy does not pass; see", control)
        return 2
    print("✔ positive control: the unmodified copy passes")

    ids = [b[0] for b in BUGS]
    assert len(ids) == len(set(ids)), "duplicate bug ids"
    caught = missed = invalid = 0
    started = time.time()
    for bug_id, what, edits in BUGS:
        if only and bug_id not in only:
            continue
        sync()
        log = LOGS / f"{bug_id}.log"
        log.unlink(missing_ok=True)
        ok = True
        for rel, old, new in edits:
            path = WORK / rel
            text = path.read_text()
            if text.count(old) != 1:
                print(f"✖ {bug_id} INVALID: its text is found {text.count(old)} times in {rel}: {what}")
                ok = False
                break
            path.write_text(text.replace(old, new))
        if not ok:
            invalid += 1
            continue
        if run(build, log) != 0:
            print(f"✖ {bug_id} INVALID: does not compile ({log}): {what}")
            invalid += 1
            continue
        if run(test, log) == 0:
            print(f"✖ {bug_id} MISSED: {what}   (output kept: {log})")
            missed += 1
        else:
            names = failed_tests(log)
            if not names:
                print(f"✖ {bug_id} INVALID: the tests ended badly without a failed assertion ({log}): {what}")
                invalid += 1
                continue
            more = "" if len(names) <= 3 else f" (+{len(names) - 3})"
            print(f"✔ {bug_id} caught by {', '.join(names[:3])}{more}: {what}")
            caught += 1
    sync()   # leave the scratch copy unmodified
    total = caught + missed + invalid
    print(f"\n{caught}/{total} planted bugs caught, {missed} missed, {invalid} invalid, in {int(time.time() - started)} s")
    return 0 if missed == 0 and invalid == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
