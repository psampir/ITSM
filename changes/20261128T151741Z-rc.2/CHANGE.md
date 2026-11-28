---
lab6_change:
  id: CHG-20261128T151741Z
  candidate: "itsmlab.local/lab6-candidate:244ce714dbdf"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "Reset routing weights to 100 0 0 via Caddy admin API (or set flag svcdesk-2-1 to 0% off via flagd); svcdesk-stable 2.0.0 remains running throughout and absorbs 100% of traffic immediately."
  started: 2026-11-28T15:17:41Z
  finished: 2026-11-28T15:19:03Z
  outcome: promoted
  reason: "the candidate passed the shadow pre-gate and every weighted step within the gate thresholds"
  actions:
    - {at: 2026-11-28T15:17:42Z, action: "start svcdesk-canary with itsmlab.local/lab6-candidate:244ce714dbdf at weight 0", autonomy: closed-loop}
    - {at: 2026-11-28T15:17:42Z, action: "set weights 0/0/100: every user request is served by svcdesk-stable through the nginx shadow, which mirrors a copy of it to the candidate and discards the answer", autonomy: closed-loop}
    - {at: 2026-11-28T15:17:42Z, action: "read the shadow (nginx, no user answers) baseline from Prometheus: 0 canary searches, 0 5xx, 0 at or under 0.125s", autonomy: read-only}
    - {at: 2026-11-28T15:17:57Z, action: "the shadow passed: the candidate answered the mirrored searches without a bad share, and no user request had reached it", autonomy: read-only}
    - {at: 2026-11-28T15:17:57Z, action: "set weights 90/10: 10 % of user requests reach the candidate, 90 % stay on 2.0.0", autonomy: closed-loop}
    - {at: 2026-11-28T15:17:57Z, action: "read the canary step 1 (10 %) baseline from Prometheus: 405 canary searches, 1 5xx, 405 at or under 0.125s", autonomy: read-only}
    - {at: 2026-11-28T15:18:43Z, action: "set weights 50/50: 50 % of user requests reach the candidate, 50 % stay on 2.0.0", autonomy: closed-loop}
    - {at: 2026-11-28T15:18:43Z, action: "read the canary step 2 (50 %) baseline from Prometheus: 765 canary searches, 4 5xx, 764 at or under 0.125s", autonomy: read-only}
    - {at: 2026-11-28T15:19:03Z, action: "set weights 0/100: the candidate serves every user request (promote)", autonomy: closed-loop}
---
# Change record

## Why this change type

This is a standard change under ITIL 4: a low-risk, pre-authorised change whose procedure is fixed before the run
and whose authorisation is the merge of this process into the repository, not a decision taken while it runs. What
changes is one container's image - svcdesk-canary - behind Caddy on edge; the stable build 2.0.0 keeps running and
keeps every weight unless the gate explicitly gives the candidate a share. The procedure is well understood: the
weights go from 100/0 through a shadow and two small weighted steps to 100/0 or 0/100, the gate reads the same two
Lab 3 SLIs on the canary track, and every action is automatic and idempotent. It would be a normal change instead
if the plan changed materially - a new first step above 20 %, a different candidate family, a different SLO, or a
change to edge or the proxy configuration rather than to one service's image - or if this procedure had never been
seen to roll a bad candidate back in practice. It would be an emergency change only to stop an active incident, and
then the same gate would lose its meaning: an emergency release is authorised by the incident, not by the evidence.

## Risk and what bounds it

A user can meet a bad candidate only from the first weighted step; during the shadow step the mirror's answers are
discarded, so a bad candidate costs nothing there and is caught before any user is answered. The cost of a bad
candidate that reaches users is bounded by Lecture 6's c + R * w * q * D. c is the failures the gate needs before it
fails: 5 canary 5xx for availability and 6 searches slower than 0.125 s for latency; R is the traffic's 40 searches
a second; w is the canary's share of the user answers; q is the bad share of the candidate's searches; D is the
reaction delay, about 12 s (one scrape, one look of the 5 s interval, the admin call). In the shadow phase w is 0
for users, so the worst case is 0 whatever q is, however bad the candidate; the gate sees about 600 canary searches
in 15 s, and a hang - which answers at most 120 searches and then stops - is caught by the throughput floor
(0.25 x 40 x 15 = 150 searches per 15 s) before it can ever reach the 150 searches a shadow pass needs. At the first
weighted step w = 0.10 and q = 0.30, so 5 + 40 x 0.10 x 0.30 x 12 is about 19 failures for the errors or slow
candidate. At w = 0.50 the same arithmetic gives 40 x 0.50 x 1 x 12 = 240 for a hang that somehow started there,
which is why the shadow runs first, why the first step is at most 20 %, and why the gate looks every 5 s with a 15 s
throughput window. The second bound is the deadline: timeout 170 s is shorter than the runner's kill at 180 s, so a
gate still undecided rolls back and writes its record instead of being killed without an outcome. What is left
unbounded: a candidate whose failures stay under the thresholds, the 5xx share the stable build itself produces,
and anything the gate cannot observe - a held search is never recorded, which is exactly why throughput, not only
the two SLIs, is the signal.

## The actions and their autonomy

Reading Prometheus is read-only: it changes nothing, and it is recorded as such in every phase. Starting the
candidate in svcdesk-canary at weight 0, switching the weights, stepping the flag, promoting and rolling back are
closed-loop: the script decides from its own readings and acts, with nobody at the keyboard, and it can always put
the weights back to 100/0 because the stable build never stopped. No action is suggest or approve-then-act: the
pre-authorisation is the change classification above and the gate, not an approval obtained during the run, and
R-12's stdin at end-of-file means there is nobody to ask. If this were not a course lab, I would still keep the
weight changes closed-loop but put a person on the other side of the first weighted step for a new image family -
an approve-then-act with a ticket that existed before the run - and I would keep the rollback automatic in every
case, because waiting for an approval to stop a bad candidate spends the users' error budget.
