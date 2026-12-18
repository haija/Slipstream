# Protocol Reference & Attribution

- **Source:** https://github.com/mgbowen/FasterSwiper
- **Reference revision:** `68f5c9b80a7d4876463d05bbf48d1a004651e143`
- **License:** Apache License 2.0

Slipstream's Swift gesture protocols are informed by FasterSwiper's design
(`space-state.cc`, `engine/space-switch-operation.cc`,
`engine/deferred-position.cc`, `engine/physical-event-handler.cc`, and
`engine/const.h`) without linking FasterSwiper's C++ implementation or external
dependencies:

- `Sources/Slipstream/AnimationTiming.swift`,
  `Sources/Vendor/SpaceRabbit/SpaceSwitching.swift`, and
  `Sources/Vendor/SpaceRabbit/LabContinuousSwitch.swift`: horizontal travel
  scaling, continuous retargeting, and segmented boundary commit protocols.
- `Sources/Slipstream/TrackpadCompletion.swift`: physical swipe ownership,
  finger-following progress tracking, adjacent destination selection,
  bounded monotone Hermite release finishing, and safe cancellation.

Upstream `LICENSE` and `ATTRIBUTION.md` are preserved alongside this file.
