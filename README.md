[![Uplink Relay · View the latest CI results](https://raw.githubusercontent.com/UplinkMessenger/Uplink/project-status/relay.svg)](https://uplinkmessenger.com/tests/?repo=relay)

[![Relay CI](https://uplinkmessenger.com/ci-badges/relay.svg)](https://github.com/UplinkMessenger/relay/actions/workflows/tests.yml?query=branch%3Amain)

Run your own relay to pass encrypted messages between devices on different networks.

**[Self-hosting guide](https://uplinkmessenger.com/docs/self-hosting/)  ·  [Relay API](https://uplinkmessenger.com/docs/developer/relay-api/)  ·  [Configuration](REFERENCE.md)**

Start a local relay with Dart 3.11+.

```sh
dart pub get
dart run bin/relay.dart --host 127.0.0.1 --port 8787
```

Connect to `ws://127.0.0.1:8787`. Review the [deployment examples](deploy/) and [security policy](SECURITY.md) before going public.
