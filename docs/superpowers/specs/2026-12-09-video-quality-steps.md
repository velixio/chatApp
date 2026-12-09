# Video quality steps

Owner report 2026-12-09 (0.4.14, Wi-Fi): video still not stable, and video sent from the Mac is
"good but not great". An audit of the Mac call at 10:54 the same day found the cause in our own
quality rules (`QualityAdaptor`), not in the network, camera or encoder:

- the first bandwidth estimate arrives before any video has been sent, and the startup rule jumps
  to whatever tier it supports (p540 to p720), then falls back ten seconds later;
- an estimate that sits exactly at our own cap is treated as unlimited room, so p720 went to p1080
  on a number that was never measured;
- a step up needs the estimate at 1.3 times the next tier's minimum, but the estimate cannot rise
  far above what is really being sent, so a quiet picture stayed at p540 for a minute;
- a failed startup jump starts no hold-off.

Every step changes the picture size and makes the encoder start over, which the eye sees.

## Rules (Apple and Android, same numbers)
1. **No startup jump on an unmeasured estimate.** The startup jump is allowed only after video has
   been sent for 3 seconds, and only one tier at a time.
2. **A capped estimate is not proof.** An estimate within 2% of our own cap does not count as room.
   To step up from a capped estimate the adaptor needs 10 seconds of: no limit reported by the
   encoder (`none`), packet loss under 2%, and round-trip time not rising (within 1.25 times its
   call median).
3. **Step up without the 1.3 times estimate when the link is clearly healthy.** The same three
   conditions as rule 2, held for 10 seconds, allow one step up even when the estimate is below
   1.3 times the next tier's minimum, as long as it is at least the next tier's minimum.
4. **Hold-off after every step up, including the startup jump:** no further step up for 10
   seconds; if the adaptor steps down within 20 seconds of a step up, the next step up to that tier
   waits 60 seconds.
5. **p1080 is earned:** stepping from p720 to p1080 needs the conditions of rule 2 for 20 seconds.
6. Stepping down keeps its present rules.

## Logging
The stats line gains `loss=` (percent, last 10 seconds), `jitterMs=`, `rttMs=`, the encoder target
and the bitrate really sent (`targetKbps=`, `sentKbps=`), and each tier change logs its reason:
`tier p540->p720 reason=<startup|estimate|healthy|limit|loss|cap>`. No addresses.

## Not in this change
Codec choice, encoder profile, `degradationPreference`, and the ladder's bitrates. They are
measured first with the new log fields.

## Tests
Pure adaptor tests on both platforms replaying the 10:54 call: the same estimates must give
p540 for the first seconds, no p720 to p540 fallback, and no p1080 from a capped estimate alone.

## Safety net (added 2026-12-09)
If packet loss or round-trip time is not available at all for 30 seconds of sent video, the adaptor
falls back to stepping up on the estimate alone (the estimate at 1.3 times the next tier's
minimum, as before this change), still with the hold-offs of rule 4, so a call can never be stuck
at its starting tier because a measurement is missing. Rules 2 to 5 apply to video tiers only;
audio-only levels keep their present recovery rule.
