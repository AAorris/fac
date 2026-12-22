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
8. **Unloading has no rate.** The first stop that unloads a car's item
   takes all it can hold. A car that serves two takers (a manifold) only
   works when supply covers them both. Otherwise the later taker gets
   what is left, or nothing.
9. **The round trip sets how much a car must carry.** One car can carry
   no more than its capacity per round trip. A faster maker needs a
   second car, a shorter loop, or a second train.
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
| `split_unrated` | Two stops unload this car's item, and the first takes all it can. |
| `no_taker` / `no_maker` | An item is loaded and never unloaded, or the other way round. |
| `not_made_here` / `not_taken_here` | A car job names an item the factory doesn't make or take. |

Before the simulation runs, `excess` and `short` weigh each item across
the whole line. The simulation then runs 12 round trips and skips the
first 2, when the platforms are still filling. Rates and amounts are exact. Time is counted
in whole seconds.

Until fac's data includes them, the simulation assumes:

- 100 items to a stack;
- a freight car holds 32 stacks (3,200 items), and a fluid car 1,600 m3;
- a platform holds 48 stacks (4,800 items), and a fluid platform 2,400 m3;
- a train averages 25 m/s and stops for 30 s at each station.

Each line runs as a single train. Each station keeps one buffer per item.

## Commands

```text
line <n> <n> ...                                   a line through those factories' stations, in order
line clear                                         take every line off
car <line> <car> at <n> load|unload <item> | clear what a car does at a stop
simulate                                           run the lines; 'dump' lists what fails (world.trains)
```

## Not yet

- Dragging a line's route by hand. For now, fac routes the track between
  the stations you choose.
- Saving lines with the state.
- Stack sizes from the game's data.
- A rate cap on unloading, or a sink on the line.
- More than one train on a line.
- Lines that cross each other.
