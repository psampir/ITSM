---
lab6_blast_radius:
  postmortem_action: {bug: ITSM-42, commit: e11b5125159c32c2df18e81902c48157b0790792}
---
<!-- ai-generated: 35% - the assistant drafted the structure and the arithmetic from the course templates and the student's Lab 3 SLO; the student ran the practice runs and verified every number -->

# Blast radius

## Gate

The baseline is the student Lab 3 SLO: availability 99 % over 28 days and latency 98 % within 0.125 s, which is the
ladder boundary my histogram was designed around. With `max_burn_rate: 10` on availability a step fails above
10 x (1 - 0.99) = 10 % 5xx, and with `max_burn_rate: 8` on latency above 8 x (1 - 0.98) = 16 % slower than 0.125 s;
both are below the 20 % ceiling R-09 sets and well below the 30 % every errors or slow candidate reaches. The stable
build's floor in the fresh runs was 0.12 % 5xx (6 of the 4,804 warm-up answers of the four canary runs) and 0.37 %
slower than 0.125 s, so a look needs at least 5 bad searches (and 6 slow ones) before it may fail a step: at that
floor, five hits in the 20-search minimum have a probability of about 1e-10, so the minimum cannot roll the honest
candidate back by chance.
The gate snapshots the cumulative counters at the start of a phase and reads them every 5 s afterwards, so the shares
are deltas over the phase.

No data is not a pass, and a hang is not a share failure: a hang answers at most 120 searches (R-30), every one of
them fast and 200, so its 5xx share and its slow share both stay at 0 % and only the request rate reveals it. Two rate
guards catch it. The first is the 15 s floor: `Q_RATE15`, the `increase` of the same counter over 15 s, must stay
above 25 % of the rate the current weight predicts, and in the shadow the hang managed 37 of the 600 predicted
searches and failed at 16 s. The second is a 10 s stall detector added by this lab's action item: the loop keeps the
total from the previous two looks, and if the total has not moved at all since the look 10 s ago (once `elapsed` is
at least 15 s) then zero searches completed in two full scrapes and the step fails immediately, with
`canary throughput stalled (0 searches completed in the last 10 s; hang detected)`. In the practice runs it cut the
flag hang's exposure from 58 headerless failures (14.5 s of traffic) to 53 (13 s). The pass additionally requires
half the predicted throughput in the last 15 s,
so a candidate that stopped just before the pass cannot promote on its old count. In the flag strategy the first
10 % step raises `min_requests` to 125, above the 120 searches a hang can ever answer: a hang freezes at
`dn = k <= 120` and can never satisfy the pass condition while the two rate guards fail it, and an honest candidate
measured 125 searches in 40 s at 10 % of the load, inside the step's 35 s `min_duration` and the 170 s deadline.

## Blast radius

The shadow phase runs at weights 0/0/100: users are served by 2.0.0 through the nginx mirror and the candidate's
answers are thrown away, so the user-visible weight of a bad candidate is zero. The measured blast radius of all
three bad candidates in the canary runs was **0**: the errors candidate failed the availability gate at 75 of 196
searches (38.3 %) and the slow candidate the latency gate at 71 of 197 (36.0 %), both within 11 s of the mirror
starting; the hang was caught by throughput after 16 s. The mirror counted 40 canary-track searches for the hang,
605 for the honest candidate and 408 for each of the other two before the first user answer, above R-29's 20. None of
the bad candidates reached a weighted step, so the `c + R x w x q x D` term for users never applied: with `w = 0` the
prediction is 0 whatever `q` is. The honest candidate promoted after 13 consecutive green 5 s buckets; its measured
9 is the candidate's own noise rather than a bad behaviour: 11 of its 1,183 user-facing answers were 5xx against a
stable floor of 2, i.e. 0.9 %, far under the 10 % gate.

In the flag run the hang was caught inside the 10 % step, before the 50 % step existed for it: blast radius **53** =
53 headerless failures, against a prediction of 40 x 0.10 x 1 x 13 = 52. Its candidate answered 641 searches in
total, 601 with the flag off and 40 with it on, and then froze: `dn = 40`, inside R-30's `[20, 120]`. The 10 s stall
detector failed step 1 at 18 s, and `min_requests = 125` made a pass arithmetically impossible. The honest flag
candidate promoted with zero blast radius (9 of 2,920 answers were 5xx against a floor of 12) and 12 green buckets,
including the 10 % step's 125 searches in 40 s.

| run | behaviour | outcome | measured blast radius | c | w | q | D (s) | predicted |
|---|---|---|---|---|---|---|---|---|
| rc.1 canary (shadow) | hang | rolled back at 16 s by the 15 s rate floor | 0 | 0 | 0.00 | 1.00 | 16 | 0 (64 at w = 0.10) |
| rc.2 canary (shadow, then steps) | honest | promoted, 13 green buckets | 9 | 0 | 0.10 → 0.50 | 0.009 | — | 0 (own 0.9 % noise) |
| rc.3 canary (shadow) | slow | rolled back at 11 s, 36.0 % slow | 0 | 6 | 0.00 | 0.36 | 11 | 0 (22 at w = 0.10) |
| rc.4 canary (shadow) | errors | rolled back at 11 s, 38.3 % 5xx | 0 | 5 | 0.00 | 0.38 | 11 | 0 (22 at w = 0.10) |
| rc.1 flag | hang | rolled back at 18 s by the 10 s stall detector | 53 | 0 | 0.10 | 1.00 | 13 | 52 |
| rc.2 flag | honest | promoted, 12 green buckets | 0 | 0 | 0.10 → 0.50 → 1.00 | 0.003 | — | 0 |

`c` is the number of bad searches the gate needs before it may fail (5 for availability, 6 for latency, 0 for a hang,
which fails on rate rather than on a share), `R` is the load's 40 searches a second, `w` is the canary's share of the
user answers, `q` is the bad share of the candidate's searches and `D` is the reaction delay in seconds. With `w = 0`
the formula predicts zero for every bad candidate, and the four canary runs measure exactly that: 0, 0, 0 and the
honest candidate's 9 of its own noise. At `w = 0.10` the same arithmetic stops being zero: the hang row would
predict 0 + 40 x 0.10 x 1.00 x 16 = 64, the slow row 6 + 40 x 0.10 x 0.36 x 11 = 22 and the errors row
5 + 40 x 0.10 x 0.38 x 11 = 22. The flag hang is exactly that counterfactual run and measured 53 against 52, the
difference being one scrape of granularity in `D`. That is why the first weighted step is at most 20 % and why the
flag's first step is the same 10 %: a hang that started at `w = 0.50` would cost 40 x 0.50 x 1 x 15 = 300, about the
whole R-30 ceiling, which is the one exposure this plan refuses to take.

## Change classification

Every record declares `change_type: standard` and `risk: low`: the procedure is pre-authorised by the merge, the
only artifact that changes is the canary's image, the stable build keeps serving throughout, and the gate is the
authorisation that acts while the release runs. It would be a normal change if the plan changed (a larger first
step, a new image family, a different SLO) or if the gate had not been exercised against a bad candidate. The
autonomy ladder: reading Prometheus is read-only; starting the candidate, setting weights, stepping the flag,
promoting and rolling back are closed-loop, because the script decides from its own readings and acts. No action is
suggest or approve-then-act, since R-12's stdin is at end-of-file and the approval exists before the run, not
during it.

## Postmortem action

Lab 4's postmortem (`postmortem.md`, incident `lab4-rec-4`) found a second symptom that never paged: while checkout
refused one order in five, the frontend answered 20,613 SERVER requests in the fault window against 1,501 in the
seven minutes before it, 13.7 times its baseline, with its latency flat and no error of its own. The only alert,
`ShopCheckoutErrors`, watched the ratio of failed to total `PlaceOrder` spans on checkout, so the flood stayed
invisible until checkout failed because of it and the page arrived 176 s after the onset. The postmortem's prevent
item, `ITSM-42`, is exactly that gap: "Add a P1 on the frontend's SERVER request rate, so a fifteen-fold flood pages
on its own symptom and not only through checkout".

Progressive delivery has the same blind spot in the opposite direction. A gate that watches only the error ratio
(`5xx / total`) and the latency ratio (`slow / total`) is blind to a request-rate anomaly in which completed requests
drop to zero: R-30's hang answers at most `k` in `[20, 120]` flag-on searches and then stops, and every search it did
answer is fast and 200, so both ratios stay at 0 % while the only evidence is that the rate has collapsed. That is
the Lab 4 shape exactly, a signal that is normal in every ratio and wrong only in its rate, which is why the same
action applies.

The commit named in the front matter changes `deploy.sh` and `deploy.config.yaml` to give the release gate the
equivalent of that P1. `deploy.sh` now enforces `Q_RATE15`, a 15 s `increase` of the canary's request count that must
stay above 25 % of the rate the current weight predicts, and a 10 s zero-completion stall detector that fails a step
as soon as the total is unchanged between the look now and the look 10 s ago (once the phase has run 15 s); the flag
branch additionally raises the first step's `min_requests` to 125 so a hang that answered at most 120 searches can
never pass no matter how a scrape falls. `deploy.config.yaml` lengthens that first 10 % step to 35 s, enough for an
honest candidate at 4 searches/s to reach 125, and keeps the second step at 50 % for 15 s. A rate collapse now
triggers an immediate closed-loop rollback inside the gate, the same decision a rate-spike P1 makes on-call, just
automatic and before the next step exposes more users.

The fresh practice runs of `deploy.sh` show it working in practice. The hang candidate (`rc.1`) failed in the canary
shadow at 16 s, at 37 of the 600 searches the 15 s window predicted, so no user request ever met it; the same
candidate in flag mode failed step 1 at 18 s through the 10 s stall detector after answering 40 flag-on searches, and
cost 53 headerless user requests, well under the 150 ceiling, without ever entering the 50 % step. Both honest
candidates still promoted, the flag one reaching 125 searches in 40 s at 10 % and then the 50 % step normally, so the
guard buys its protection without failing the good release.

Where it stops short: this bounds a request-rate collapse on the canary track during a release, not a full-service
ingress flood in steady state. `ITSM-42`'s frontend P1 is still needed for the Lab 4 case, because a flood that hits
every replica is not a canary problem and this script never sees it: the canary carries at most 50 % of the load, and
a rate spike on the stable build is invisible to a gate that only reads the candidate's counter. The 10 s detector
also cannot tell a hung candidate from a traffic outage, and it is calibrated to this course's 40 searches/s; at much
lower traffic 10 s holds too few searches and the 15 s floor's 25 % would need revisiting. This is the same symptom
watched at the layer this lab can act on, not a replacement for the alert.
