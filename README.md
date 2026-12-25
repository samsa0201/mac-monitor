# Dọn Mac

A small native macOS app that shows what your Mac is doing and helps you clean it up. It lives in the menu bar and has no dependencies.

- **Menu bar:** CPU, GPU, RAM, temperature, power and battery, each optional.
- **Monitor:** which apps use the most CPU and memory, with a plain-language summary.
- **Power:** input from the charger (W, V, A), CPU and GPU watts, whole-Mac draw, battery health, and what is preventing sleep.
- **Clean Up:** finds caches, logs and old installers. Selected items go to the Trash, unless you choose to delete them permanently.
- **Startup:** shows what opens at login and lets you turn items off.

## Build

Requires macOS 14 or later and the Xcode command line tools.

```sh
./build.sh           # builds build/Dọn Mac.app
./build.sh test      # runs the tests
./build.sh install   # builds, then replaces the copy in /Applications
```

The app is signed ad hoc, so build it on the Mac you want to run it on.

## Limits

- Developed and tested only on a MacBook Air M3 with macOS 27.
- Temperature, CPU and GPU power come from private macOS interfaces, which may change in any update. A value that can't be read is hidden or shown as unavailable.
- CPU watts use the chip's energy counter where it works. On macOS 27 that counter doesn't move, so on a base M3 the app reads the CPU's main supply line instead. It may not include all of the efficiency cores.
- Power figures are averaged over about 9 seconds.
