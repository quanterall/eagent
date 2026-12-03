# Vacuum pump P-301: maintenance and incident log (demo)

Simulated entries for the demonstration in examples/averato-call-demo.

## Normal operation

- A reactor switch's evacuation: P-301 at 100 %, XV-307 and XV-308 at 100 %, PT-101 from about 0.95 to below
  0.2 bar(a) in 2.2 to 2.8 minutes (30 switches in October and November: mean 2.4 minutes).

## Switching rules

- Reactor 2's steam valves open only once PT-101 is below 0.2 bar(a): with the steam lines above that, the new
  reactor would take in steam-side air and lose its vacuum. A switch that hangs is held on reactor 1 until the
  evacuation completes.

## Incidents

### 14 October 2026: XV-308 stuck at 60 %

- **Seen:** the evacuation took over 6 minutes; PT-101 stayed near 0.5 bar(a). P-301 at 100 % with normal sound and
  current; XV-307 at 100 %; XV-308 at 60 % although commanded to 100 %.
- **Cause:** XV-308's actuator air filter clogged; the actuator couldn't open the valve fully.
- **Solved:** the switch was held (reactor 1 stayed on); XV-308 cycled 0 → 100 % twice from the Control Board, which
  freed it for the moment; its actuator air filter replaced (procedure MP-308-2, 20 minutes); evacuation restarted:
  PT-101 below 0.2 bar(a) in 2.5 minutes.
- **Lesson:** a valve position that lags its command during evacuation points at the actuator, not at the pump.

### 3 September 2026: P-301 tripped on overload

- **Seen:** P-301 stopped during an evacuation; motor overload relay tripped.
- **Cause:** the inlet strainer partly blocked.
- **Solved:** the strainer cleaned; the relay reset; normal since.
