# Third-Party Licenses & Provenance

Slipstream's original code under `Sources/Slipstream/` is licensed under the
MIT License (see `LICENSE`). The following third-party components and research
references retain their respective licenses and notices, which are also bundled
inside `Slipstream.app/Contents/Resources/OpenSource/`.

## Space Rabbit

- **Project:** https://github.com/Tahul/space-rabbit
- **Reference revision:** `54d6eb40574a04be678f943132aa0117c9078ba5`
- **License:** Mozilla Public License 2.0 (MPL-2.0)
- **Modified source:** `Sources/Vendor/SpaceRabbit/`
- **License text:** `Sources/Vendor/SpaceRabbit/LICENSE.md`

Slipstream incorporates and adapts Space Rabbit's gesture/Space-switching
engine under MPL-2.0 (`PrivateAPI.swift`, `SpaceSwitching.swift`, `State.swift`,
`SwipeIntercept.swift`). `LabContinuousSwitch.swift` is Slipstream's continuous
and segmented switching layer built alongside Space Rabbit (informed by
FasterSwiper's Apache-2.0 protocol design) and is also distributed under
MPL-2.0. All files in `Sources/Vendor/SpaceRabbit/` remain available under
MPL-2.0 both in this repository and bundled inside built `.app` packages under
`Contents/Resources/OpenSource/Vendor/SpaceRabbit/`.

## FasterSwiper

- **Project:** https://github.com/mgbowen/FasterSwiper
- **Reference revision:** `68f5c9b80a7d4876463d05bbf48d1a004651e143`
- **License:** Apache License 2.0 (see `Sources/Vendor/FasterSwiper/ATTRIBUTION.md` for upstream notices)
- **Preserved notices:** `Sources/Vendor/FasterSwiper/`

Slipstream's horizontal travel scaling, gesture ownership, and
continuous/segmented commit protocols are Swift adaptations informed by
FasterSwiper's design. FasterSwiper's C++ implementation and dependencies are
not linked.

## InstantSpaceSwitcher & iss

- **InstantSpaceSwitcher:** https://github.com/jurplel/InstantSpaceSwitcher (MIT License; full notice preserved in `Sources/Vendor/FasterSwiper/ATTRIBUTION.md`)
- **iss:** https://github.com/joshuarli/iss (ISC License; full notice preserved in `Sources/Vendor/FasterSwiper/ATTRIBUTION.md`)

Referenced by Space Rabbit's private SkyLight/gesture declarations in
`Sources/Vendor/SpaceRabbit/PrivateAPI.swift`.

## Motion Research

Slipstream's native-derived motion model independently evaluates the
mathematical timing behavior documented at:
https://github.com/bisak/SpaceSwitchSpeed/blob/main/docs/REVERSE-ENGINEERING.md

No patcher, privileged helper, or live process injection from SpaceSwitchSpeed
is included. Slipstream keeps System Integrity Protection (SIP) enabled.
