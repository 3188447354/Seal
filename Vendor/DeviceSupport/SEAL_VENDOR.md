# Vendored Device Support

Seal vendors the same libimobiledevice source revisions used by SideStore:

- libimobiledevice: `e7cc53a65b0f975754760032015f58dfbb87e1a0`
- libimobiledevice-glue: `214bafdde6a1434ead87357afe6cb41b32318495`
- libplist: `258d3c24aa05ade06aac4b5dd5148fd04c02893e`
- libusbmuxd: `30e678d4e76a9f4f8a550c34457dab73909bdd92`
- SideStore integration reference: `4deda9229c6746234f1ace7df16eb9af9e19f3fd`

The included C and C++ sources provide the native symbols required by the
vendored Minimuxer Rust bridge. They are compiled into Seal as an iOS static
library using SideStore's source list, header paths, and feature definitions.


## Seal network endpoint adaptation (2026-12-08)

For a network device only, `idevice_connect` can read a nonzero Lockdown
forwarding port from its advertised sockaddr. Only requests for 62078 are mapped;
StartService ports and USB connections are unchanged. The advertised sockaddr
is immutable: `socket_connect_addr` receives a per-call copy. Explicit local
IPv6 interface scopes are retained by the glue socket path.

Run the native endpoint regression on macOS with:

```sh
xcrun clang -std=c11 -Wall -Wextra -Werror Vendor/DeviceSupport/Tests/NetworkEndpointTests.c -o /tmp/seal-network-endpoint-tests
/tmp/seal-network-endpoint-tests
```

This checks both address families over every valid TCP port, service isolation,
immutable saved addresses, default behavior, and a real loopback TCP connection.
It does not replace testing an actual VPN provider or device pairing.
