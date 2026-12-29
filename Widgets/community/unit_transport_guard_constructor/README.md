# Transport Constructor Guard

Light transports (Stork, Hercules, Aeolus) that guard a constructor carry it from job to job.

## Usage

1. Select a light transport and right-click one of your constructors. The guard command works too.
2. Queue jobs for the constructor as usual.

Any other order to the transport takes it back.

**This changes the right click:** without the widget, right-clicking a constructor with a transport loads it. Use the load
command for that, or set `GUARD_ON_RIGHT_CLICK = false` at the top of the file.

## What it does

- Flies only when that saves at least 2 seconds, pickup and landing included.
- Never picks up a constructor that is building, repairing or reclaiming.
- Sets it down in build range of the job, clear of trees and of the spots you are about to build on.
- Reaches jobs that cannot be reached on foot.
- Keeps the whole build queue, and follows new orders given during the flight.
- Flies a constructor that guards another constructor to where that one works. Each needs its own transport.

It gives orders to units, so it does not load in games that forbid unit control widgets. Commanders are too heavy, and
constructors of allies are not carried.

Source and tests: https://github.com/Nixhah/BARcontransai
