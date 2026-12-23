# How fac's lines work

Lines between factories are the operator's to draw. fac doesn't choose
them for you. It lays a line out on the ground the way a train could run
on it, and it shows what goes wrong once the factories run. This page
gives the principles that fac-view follows and that a line should keep.
`src/view/rail.zig` lays the track, and `src/view/traffic.zig` runs the
simulation.

## Principles

1. **Factories are an unordered set.** A factory's number, and what it
   makes for another factory, don't decide a line. No line is laid until
   the operator draws one (`line 1 3 2`), and each line is independent of
   the others.
2. **Every factory has a station.** The station stands beside the
   factory's input side. Its platform has a station and two freight
   platforms, one in and one out, and a bypass track runs one row out. A
   line that stops there switches onto the platform, and a line that runs
   on takes the bypass.
3. **Track is laid so it can become rails.** It follows the 8 m
   foundation grid and turns only by 90 degrees, each turn a 28 m curve on
   4 x 4 foundations. Straights come in segments of 16 m to 96 m. Ramps
   climb 12.5% where they can, and 25% at most. Turns and stations are
   level, and the track never cuts into the ground. It keeps off the
   water where it can, going round a lake or a bay over land, and bridges
   it only where the way round is far longer.
4. **A train goes round.** It visits the line's stops in order and comes
   back to the first. With two stops, it goes back along the same leg.
5. **Each stop says what each car does.** For each car number, a station
   loads items, unloads them, or does nothing. Matching the car numbers
   across stations is the hard part, and it is the operator's call. fac
   offers one item a car as a starting point.
6. **One item a car.** A car that holds two items lets the faster one
   crowd out the slower one, and the slower taker then runs out.
7. **Every item loaded needs a taker or a sink on the line.** Without
   one, the car fills, and the maker stops once its platform is full.
8. **Unloading takes all the platform has room for.** The first stop
   that unloads a car's item takes all its platform can hold. A car that
   serves two takers (a manifold) only works when supply covers them
   both. Otherwise the later taker gets what is left, or nothing. A
   platform's belts carry the rest on to its factory no faster than two
   belts can, and stop while a train docks.
9. **The round trip sets how much a car must carry.** One car can carry
   no more than its capacity per round trip. A faster maker needs a
   second car, a shorter loop, or a second train. Trains on one line run
   the same cars, evenly spaced round it, so each carries its share:
   three trains visit a stop three times a round trip.
10. **Assume each factory works as planned, and watch the line.**
    `simulate` runs every line with each factory at its planned rate and
    reports where the line fails. It does not hard-code a fix.

## What the simulation reports

| Problem | What happens |
|---|---|
| `excess` | More is loaded than unloaded each round trip. The train fills in about `fills_in_trips` trips, then the maker stops, even when that is long after the trips simulated. |
| `short` | The takers need more each round trip than the makers on the line load. |
| `car_full` | The car fills, so the maker leaves items on its platform. |
| `crowded` | The car fills with another item, which crowds this one out. |
| `drained_early` | The car reaches this taker with none of the item left. |
| `maker_backs_up` | The maker's platform fills between visits, so the maker stops. |
| `taker_starves` | The taker's platform runs dry between visits, so the taker stops. |
| `split_unrated` | Two stops unload this car's item, and the first takes all its platform has room for. |
| `ports_too_slow` | The factory makes or takes more than the platform's two belts (or pipes) carry, before any train docks. |
| `docking_stalls` | The platform's belts stop while trains dock, and in the time left they can't carry the factory's rate: more waits than the factory's own belts hold, and it stops. |
| `queued` | A train reaches the station while another is at the platform, and waits for it to leave. `waited_s` adds up the seconds. |
| `no_taker` / `no_maker` | An item is loaded and never unloaded, or the other way round. |
| `not_made_here` / `not_taken_here` | A car job names an item the factory doesn't make or take. |

Before the simulation runs, `excess` and `short` weigh each item across
the whole line. The simulation then runs 12 round trips and skips the
first 2, when the platforms are still filling. Rates and amounts are exact. Time is counted
in whole seconds.

Cargo is counted as the game counts it:

- An item's stack size comes from the game's data (docs.json's
  `mStackSize`: 1, 50, 100, 200 or 500; `fac` keeps it as each item's
  `stack`). A freight car holds 32 stacks and a freight platform 48. Two
  items in one car share its 32 slots, each by its own stack size, so 50
  Heavy Modular Frames take a slot where 500 Screws do.
- A fluid car holds 1,600 m3, and a fluid platform 2,400 m3.
- A platform's two belts in and two out carry at most twice the fastest
  belt in the game's data (Conveyor Belt Mk.6: 2,400 a minute), and a
  fluid platform's pipes twice the fastest pipe (Pipeline Mk.2: 1,200 m3
  a minute).
- A platform takes 27.08 s to load or unload a train, full or not, and
  its belts stop meanwhile; the simulation counts 28 whole seconds. A
  platform with nothing to move doesn't stop.
- What the belts can't carry waits on the factory's own belts, up to 28
  seconds of its rate, and goes when they run again. Past that the
  factory stops (`docking_stalls`).
- One train docks at a station at a time. A train that arrives while
  another is there waits for it to leave (`queued`), and runs late from
  then on.

Sources: stack sizes as greeny/SatisfactoryTools' copy of the game's
docs.json gives them (`data/data1.0-ficsmas.json`), the four FICSMAS Data
Cartridges as the Satisfactory Wiki gives them; `zig build ir-check` with
`bootstrap/` proves them against the game's own file. The 48 slots, two
belts each way, 27.08 s and the belts stopping while a train docks are
from the wiki's Freight Platform page; 32 slots and 1,600 m3 are the
Freight Car's own description in the game's data. The fluid platform's
2,400 m3 (one and a half cars) is still unchecked.

The simulation still assumes:

- a train averages 25 m/s and stops for 30 s at each station;
- each platform holds the items it loads or unloads, one buffer each,
  their stacks sharing its 48 slots, where the game lets any mix in.

A line runs as many trains as the operator sets, each with the same
cars, spaced evenly round the line: train `j` of `n` leaves the first stop
`j` round trips over `n` after the first. Trains wait for one another
only at stations: the track between has signals and room to pass. Each
line runs on its own, so two lines that share a station don't wait for
each other yet.

## Drawing lines by mouse

The Draw lines button on the map (`lines on`) turns a left drag into
drawing lines; the camera stays where it is until the button is pressed
again.

- Drag from a factory, or its station, to another: a line between them,
  one item a car to start.
- Drag on from the last stop of the line just drawn to a third factory:
  the line goes on to it, round and back, its cars set one item each
  again.
- Drag from a line's track to a spot on open ground: that leg runs
  through the spot. fac still lays the track by the rules above, so it
  may swing wide to reach it; a spot it cannot reach by them leaves the
  leg broken (red), and a drag elsewhere, or `via <line> <leg> clear`,
  mends it. An accent post marks the spot.
- With a line drawn, buttons add a train or take one off, take the line
  off, and run every line.

## Lines are kept with your factories

Each change to a line is logged to the state as `fac state rail`, so it is
there when fac-view opens again, and `state undo` takes back the last
change. The log names each stop by its factory's goals and place, so a
line keeps its factories when a later factory is numbered before them:

```text
rail 1; trains 2; stop Desc_IronPlate_C 30 at -47,000 / -128,000; stop Desc_IronPlateReinforced_C 5 at -28,000 / -146,000; via 1 -40,000 / -140,000; car 1 at 1 load Desc_IronPlate_C; car 1 at 2 unload Desc_IronPlate_C
```

`fac world` lists the lines (`rails` in its JSON), their stops by factory
number. A stop whose factory is gone from the state reads as gone, and
fac-view leaves it out of the line.

## Commands

```text
lines on|off                                       a left drag draws lines (the Draw lines button)
line <n> <n> ...                                   a line through those factories' stations, in order
line extend <line> <n>                             the line on to factory n
line drop <line>                                   take that line off
line clear                                         take every line off
via <line> <leg> <x> / <y> | clear                 run a leg through a spot, or the way fac finds; leg 1 from stop 1 to 2
trains <line> <n>                                  n trains on the line, evenly spaced
car <line> <car> at <n> load|unload <item> | clear what a car does at a stop
simulate                                           run the lines; 'dump' lists what fails (world.trains)
```

From the command line, `fac state rail "1; stop 1; stop 3; trains 2"`
logs a line, its stops by their numbers in `fac world`; `fac state rail 1`
takes it off.

## Not yet

- A sink on the line.
- Trains that wait for one another on shared track, and signals; two
  lines that share a station.
- The belt tiers the player has unlocked: the platforms run at the
  game's fastest belt for now.
- Lines that cross each other.
- Dragging a car's job between stops: for now, `car` says what a car does
  where.
