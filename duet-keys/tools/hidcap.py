#!/usr/bin/python3 -I
# Usage: sudo python3 -I hidcap.py /dev/hidrawN SECONDS   (see README.md: "Adding a new Fn key")
# Print raw HID reports from the Duet 5 dock keyboard interface (consumer +
# keyboard reports) for a few seconds. Press only Fn keys while it runs.
import os, select, sys, time
dev, secs = sys.argv[1], float(sys.argv[2])
fd = os.open(dev, os.O_RDONLY)
end = time.monotonic() + secs
t0 = time.monotonic()
while (left := end - time.monotonic()) > 0:
    r, _, _ = select.select([fd], [], [], left)
    if r:
        data = os.read(fd, 64)
        kind = {3: "consumer", 4: "keyboard"}.get(data[0], "other")
        print(f"+{time.monotonic()-t0:6.3f}s {kind:9s} {data.hex(' ')}", flush=True)
