# Research references

The Swift package and the two application targets use Apple frameworks. The following projects informed the design. They are not linked packages. The links identify the projects reviewed, not a claim about the exact revisions consulted during development.

| Topic | Reference and use |
| --- | --- |
| Virtual monitors | [BetterDisplay](https://github.com/waydabber/BetterDisplay) for compatibility reports and [DeskPad](https://github.com/Stengo/DeskPad) for the virtual monitor workflow |
| Display configuration | [hidpi-mirror](https://github.com/pasky/hidpi-mirror) for mode ordering and [Crisp](https://github.com/didriksg/Crisp) for display lifetime and configuration |
| USB transport | [peertalk](https://github.com/rsms/peertalk) for the usbmuxd transport model |
| Tablet events | [qunub-pen-macos](https://github.com/korostelevm/qunub-pen-macos) for proximity and pressure event semantics |
| Touch input | [Blender Sidecar gestures, fa494ce9](https://projects.blender.org/blender/blender/commit/fa494ce9a0ada672f351d404dc6a1ce17c2e13a0) for finger-count transitions and fractional scrolling in [TouchController](../ios/OmniDisplayReceiver/OmniDisplayReceiver/TouchController.swift) |

[XcodeGen](https://github.com/yonaskolb/XcodeGen) generates local Xcode projects. Install it separately. No upstream binaries or project history are bundled.
