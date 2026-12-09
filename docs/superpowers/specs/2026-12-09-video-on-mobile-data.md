# Video calls on mobile data

Owner decision 2026-12-09: a video call on mobile data must show video. Before this change a video
call on mobile data started with the camera off on both devices and showed no reason, so it looked
broken.

## What changes
1. **Default limit on mobile data is Balanced** (was Data saver). A person who already chose a
   value keeps it; only the default changes.
2. **"Start video calls with video off on mobile" defaults to off** (was on). A person who already
   changed it keeps their choice.
3. **Each device decides its own camera start.** Whether my camera starts off depends only on my
   own network and settings, never on the other person's. (Before, the answering device used the
   combined limit, so a Mac on Wi-Fi started with its camera off when a phone on mobile data
   called it.)
4. The quality ceiling still respects both sides: nobody is sent more than their own limit allows.
5. **Data saver and Ultra-low keep starting with the camera off** (GOAL.md section on data modes is
   unchanged), but the call screen now says why, under the name:
   "Video is off to save mobile data. Tap Video to turn it on."
   When the device is not on mobile data (a fixed Data saver or Ultra-low mode on Wi-Fi) the line is
   "Video is off to save data. Tap Video to turn it on."
   The line shows only while the camera is off for that reason and goes away when video is on. It does
   not show once the person has turned video off themselves during the call.
6. Video is never stopped automatically while the person has it on, as long as the lowest tier of
   their mode can be sent. If the adaptor must stop video for lack of bandwidth, the same place
   shows: "Video paused: the connection is too slow." and video comes back by itself when it can.

## Data cost (one direction; a call uses about double)
| Mode | Top video | About |
|---|---|---|
| Data saver | 180p, 100 kbps | 0.75 MB per minute |
| Balanced (new default on mobile data) | 360p, 600 kbps | 4.5 MB per minute |

## Strings
Both lines above go in the String Catalog / `strings.xml` and the copy deck.

## Tests
Pure policy tests on both platforms: the defaults; camera start uses only the device's own limit;
the ceiling uses both; the hint shows only for the data-mode reason.
