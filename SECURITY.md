# Security

Glance may use your camera, so a fault in it matters.

## Report a vulnerability

Please use **Report a vulnerability** under the Security tab of this repository, not a public issue. Say
what somebody could do with it and how to see it happen. Only the newest version gets fixes.

## What Glance promises

- The camera picture is handled entirely on your Mac. Glance makes no network connections: no account, no
  telemetry, no analytics, no check for updates.
- The picture is written to disk only when you take a photo.
- Glance asks for the camera and nothing else, never the microphone. The camera is off when Glance is closed.
- The app is signed with the hardened runtime, which keeps other programs from putting their code into it
  and using its camera permission. The camera is its only entitlement.

## What to know

- Photos are ordinary files in `~/Pictures/Glance`, or in the folder you choose. They are not encrypted, and
  if you sync that folder, the service you use gets them.
- The gallery reads the pictures in that folder, also those that Glance did not take.
- Glance keeps the folder you choose in `~/Library/Application Support/Glance/prefs.txt`, and nothing else.
- Deleted photos go to the Trash and stay there until you empty it.
- Glance is written in Blood, which is pre-alpha. Its checks for memory safety may have gaps.
