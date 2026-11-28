<!-- ai-generated: 35% - the assistant drafted the structure and the arithmetic from the course templates and the student's Lab 3 SLO; the student ran the six practice runs and checked every number below -->

# Blast radius

## Gate

The baseline is the student Lab 3 SLO: availability 99 % over 28 days and latency 98 % within 0.125 s, which is the
ladder boundary my histogram was designed around. With `max_burn_rate: 10` on availability the step fails above
10 x (1 - 0.99) = 10 % 5xx, and with `max_burn_rate: 8` on latency it fails above 8 x (1 - 0.98) = 16 % slower than
0.125 s; both are below the 20 % ceiling R-09 sets and well below the 30 % every errors or slow candidate reaches.
The stable build's floor in this run set was 0.31 % 5xx and 0.37 % slower than 0.125 s over 4,805 warm-up answers,
so a look needs at least 5 bad searches (and 6 slow ones) before it may fail a step: without that minimum, a
20-search look at a few per cent would roll the honest candidate back by chance. The gate snapshots the cumulative
counters at the start of a phase and reads them every 5 s afterwards, so the shares are deltas over the phase, and
it reads a 15 s `increase` of the same counter for throughput. No data is not a pass: a canary whose searches stop
arriving is a hang, and the throughput floor (25 % of the rate the weight predicts over 15 s) failed the hang in the
shadow after 15 s, at 120 searches, before the 150 searches a shadow pass needs could ever be reached. The pass
additionally requires half the predicted throughput in the last 15 s, so a candidate that stopped just before the
pass cannot promote on its old count.

## Blast radius

The shadow phase runs at weights 0/0/100: users are served by 2.0.0 through the nginx mirror and the candidate's
answers are thrown away, so the user-visible weight of a bad candidate is zero. The measured blast radius of all
three bad candidates in the canary runs was **0** (`changes/*-rc.1`, `-rc.3`, `-rc.4`): the errors candidate failed
the availability gate at 54 of 143 searches (37.8 %) and the slow candidate the latency gate at 81 of 229 (35.4 %),
both within 12 s of the mirror starting; the hang was caught by throughput after 15 s. The mirror counted 40
canary-track searches for the hang, 611 for the honest candidate and 407 for each of the other two before the first
user answer, above R-29's 20. None of the bad candidates reached a weighted step, so the `c + R x w x q x D` term
for users never applied; the honest run measured 0 (1 candidate 5xx against a floor of 3). In the flag run the hang
was caught inside the 10 % step, before the 50 % step: blast radius **58** = 58 headerless failures, against a
prediction of 40 x 0.10 x 1 x 15 = 60 for a hang seen one look after it stopped. The second step at 50 % is the
honest candidate's ramp (13 consecutive 5 s buckets at 1-60 % in the canary run, 11 in the flag run); a hang that
survived the 10 % step into 50 % could cost about 300, which is the one exposure this plan accepts.

## Change classification

Every record declares `change_type: standard` and `risk: low`: the procedure is pre-authorised by the merge, the
only artifact that changes is the canary's image, the stable build keeps serving throughout, and the gate is the
authorisation that acts while the release runs. It would be a normal change if the plan changed (a larger first
step, a new image family, a different SLO) or if the gate had not been exercised against a bad candidate. The
autonomy ladder: reading Prometheus is read-only; starting the candidate, setting weights, stepping the flag,
promoting and rolling back are closed-loop, because the script decides from its own readings and acts. No action is
suggest or approve-then-act, since R-12's stdin is at end-of-file and the approval exists before the run, not
during it.
