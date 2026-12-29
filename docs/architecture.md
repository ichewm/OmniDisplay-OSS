# How a window gets to the iPad

[Setup](06-quickstart.md) · [Security](../SECURITY.md) · [Testing](../CONTRIBUTING.md)

The Mac creates a separate display. A window appears on the receiver when it moves onto that display. A single receiver can use two transports during a switch, with one active path for input.

```mermaid
flowchart LR
    Mac["Mac display<br/>Capture and encode"]
    Pad["iPad<br/>Decode and display"]
    Video["QUIC video"]
    Control["TLS control"]
    USB["USB tunnel"]
    Input["Mac pointer<br/>Input injection"]
    Mac --> Video --> Pad
    Mac --> USB --> Pad
    Pad -->|Touch| Control --> Input
    Pad -->|Touch| USB --> Input
    classDef mac fill:#123647,stroke:#174357,color:#fff
    classDef pad fill:#ccfbf1,stroke:#218070,color:#122f34
    classDef route fill:#f1f5f9,stroke:#64748b,color:#1e293b
    class Mac,Input mac
    class Pad pad
    class Video,USB,Control route
```

## Start and stop

[AppModel](../mac/OmniDisplayApp/OmniDisplayApp/AppModel.swift) coordinates permissions and the service. [VDService](../mac/OmniDisplayAgent/Sources/OmniDisplayAgent/VDService.swift) launches a helper that owns the virtual display. On Stop Service or Quit the app shuts down the pipeline, terminates the helper and checks the system display list. The service can recover a surviving helper after an interrupted exit.

## Pair and switch

1. The receiver discovers the Mac via Bonjour. The control channel uses TLS. Check the [first-use trust assumptions](../SECURITY.md) before approving a connection.
2. [PairingManager](../mac/OmniDisplayAgent/Sources/OmniDisplayAgent/PairingManager.swift) tracks the requesting connection, user decision and remembered credential. An additional channel has to prove it belongs to the same approved receiver.
3. On Wi-Fi, a ticket from the control channel authorizes QUIC video. On USB, [USBTransport](../mac/OmniDisplayAgent/Sources/OmniDisplayAgent/USBTransport.swift) connects through usbmuxd and carries framed video and control traffic. The iPad validates the Mac against its saved identity.
4. [AgentRuntime](../mac/OmniDisplayAgent/Sources/OmniDisplayAgent/AgentRuntime.swift) selects the route and requests a keyframe on handoff. Loss of the last authorized route stops streaming. A missing network peer can take time to detect.

## Decode and interact

[Session](../ios/OmniDisplayReceiver/OmniDisplayReceiver/Session.swift) owns connection state and delegates incomplete video frames to [FrameAssembler](../ios/OmniDisplayReceiver/OmniDisplayReceiver/FrameAssembler.swift). A static desktop can legitimately produce very few frames. An incomplete frame that stops progressing triggers recovery. Display readiness enables input for the current renderer.

[TouchController](../ios/OmniDisplayReceiver/OmniDisplayReceiver/TouchController.swift) maps contacts inside the displayed image to normalized coordinates. [InputInjector](../mac/OmniDisplayAgent/Sources/OmniDisplayAgent/InputInjector.swift) maps them to the virtual display and releases held buttons on disconnection.

## Change the protocol

Keep [Mac ODP](../mac/OmniDisplayAgent/Sources/OmniDisplayAgent/ODP.swift) and [receiver ODP](../ios/OmniDisplayReceiver/OmniDisplayReceiver/ODP.swift) identical. Control messages use newline-delimited JSON on the network. The video datagram header is 11 bytes, with a total datagram budget of 1,180 bytes. Cover any new behavior with both sender and receiver tests.
