<!-- SPDX-License-Identifier: MIT -->
# Gameplay pointer lock with idle release

**[V]** A signed executor built from the experimental branch ran through the
installed launcher on the M1 Max with macOS 26.6. The game view locked the
pointer on a gameplay click using Core Graphics and used a transparent cursor
rectangle in its game image. It did not call the system cursor hide API. A host
probe sampled the screen cursor and posted relative mouse movement through IOHID.
A loopback packet capture decoded mouse input sent to the guest on TCP 7002.

**[V]** The click-to-relock prototype allowed movement in Mission Control. One
capture also showed a spurious first delta of −546 points for a requested +6
after a test click. The final experiment discards the first motion event after
each lock, which can include movement made before the lock. It also resumes
an armed lock on game-view movement after an ordinary pause, so a click is
only needed after the armed state ends.

| Final experiment | Observation |
|---|---|
| Steady gameplay | The screen cursor moved 0 points during the 54-event steady turns; the guest received relative input. |
| Ordinary pause | After 550 ms without motion, movement inside the image resumed relative input without a click. The 36-event burst produced 34 relative messages. |
| Fullscreen Mission Control | VRChat stayed active. The cursor moved freely over the 54-point probe range. First movement was observed 535 ms after opening the overview and 415 ms after the last forwarded relative message. |
| Windowed Mission Control, 1209×680 points | VRChat stayed active in the overview. The cursor moved over the 54-point probe range. First movement was observed 447 ms after opening and 344 ms after the last forwarded relative message. |
| Fullscreen return from Mission Control | The first burst inside the active game image sent 16 of 18 relative events before any click. |
| Shift-Command-Escape | The pointer moved over 54 points and the next 36 motion events sent no relative messages. |
| Guest menu | The pointer moved over 54 points and all 36 motion events sent absolute positions. |
| Fast synthetic back-and-forth movement | At a requested 40 points per event, 399 of 400 events sent 39–40 point relative messages. The host cursor moved 0 points. |

**[V]** The Mission Control tests opened the system application through
Launch Services while running the movement probe. Both final trials forwarded
ten relative messages while the overview was opening. No relative messages
were sent after the pointer began moving in Mission Control. The measured
time includes overview event routing and probe sampling, so it is an observed
time to usable pointer movement. The timer itself checks every 100 ms and
releases after at least 300 ms without game-view motion.

**[V]** In a standalone AppKit view with a solid-color background, four
cursor-inclusive captures per condition showed the standard arrow in the
positive control and no cursor pixels with the transparent cursor, both with
and without the Core Graphics lock. The synthetic input did not reproduce
macOS's enlarged shake-to-locate pointer in either transparent-cursor condition.
Physical shake-to-locate behavior and presentation latency were not measured in
this experiment.

**[V]** All 12 executor tests passed. This change only touches host window
input and does not change the GPU protocol or its validation.
