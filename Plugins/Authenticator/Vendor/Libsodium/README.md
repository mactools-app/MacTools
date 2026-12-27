# Authenticator's libsodium dependency

The Ente Auth v1 password-encrypted backup uses Argon2id and libsodium secretstream (XChaCha20-Poly1305), which are not implemented together by Apple's CryptoKit. We use the upstream C implementation rather than reimplementing cryptographic primitives or importing Ente's source. Only Authenticator's plugin and its test linkage use this dependency. The shipped bundle links the universal archive statically, so no Homebrew, runtime library installation, or network connection is required.

- Upstream: [libsodium 1.0.23](https://github.com/jedisct1/libsodium/tree/b31e16007ab367999aa20228e6e47bb069dd0693), ISC.
- Corresponding source: [official immutable release tarball](https://download.libsodium.org/libsodium/releases/libsodium-1.0.23.tar.gz), SHA-256 `7a43b97568d3a6b6dbfe1ccef8f13a7a0a04d8ec06499c0353014d5bfe47adf4`.
- The unmodified public headers for the Clang module are from this release. The central third-party notice inventory includes its ISC license.

## Building and updating

The Authenticator core target runs [prepare-libsodium.py](../../../../scripts/plugins/prepare-libsodium.py) before the plugin or tests link. It verifies the source SHA-256 before extraction, builds the upstream minimal static configuration for arm64 and x86_64 with macOS 14 as the deployment target, and verifies both slices after merging them.

To prepare the dependency separately, run the following command from the repository root.

```sh
/usr/bin/python3 scripts/plugins/prepare-libsodium.py --destination build/Dependencies/Libsodium/1.0.23
```

The ignored destination holds the source archive, `libsodium.a`, and `native-build.json`. The script reuses the library only when its digest, source pin, script, Xcode and SDK match the recorded build. Set `MACTOOLS_BUILD_OFFLINE=1` to require a valid cached library or a verified source tarball in that directory. No prebuilt library belongs in Git.

When updating libsodium, verify the release signature and update the source pin, imported headers, versioned paths in the plugin and CI, and third-party notices together. Run the Authenticator tests, including encrypted Ente import, against the rebuilt library.
