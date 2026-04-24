# iPhone Multiplayer Tag

RealityKit/ARKit prototype for same-room multiplayer tag on iPhone.

## Build

```sh
xcodegen generate
xcodebuild -scheme iPhoneMultiplayerTag -destination 'generic/platform=iOS' build
```

The full AR gameplay loop requires physical iPhones on the same local network with camera and local network permissions granted.
