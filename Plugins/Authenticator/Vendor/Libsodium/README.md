# Authenticator's libsodium dependency

The Ente Auth v1 password-encrypted backup uses Argon2id and libsodium secretstream (XChaCha20-Poly1305), which are not implemented together by Apple's CryptoKit. We use the upstream C implementation rather than reimplementing cryptographic primitives or importing Ente's source. Only Authenticator's plugin and its test linkage use this dependency. The shipped bundle links the universal archive statically, so no Homebrew, runtime library installation, or network connection is required.

- Upstream: [libsodium 1.0.23](https://github.com/jedisct1/libsodium/tree/b31e16007ab367999aa20228e6e47bb069dd0693), ISC.
- Corresponding source: [official immutable release tarball](https://download.libsodium.org/libsodium/releases/libsodium-1.0.23.tar.gz), SHA-256 `7a43b97568d3a6b6dbfe1ccef8f13a7a0a04d8ec06499c0353014d5bfe47adf4`.
- Verified the official detached GPG signature with the publisher's public key before building.
- Archive in this checkout: arm64 and x86_64, minimum macOS 14, static, upstream minimal API configuration; SHA-256 `2379bee4b3c71e22d7e294e0f39bde68707d5c6417732ecc7442b0176b9b37e4`. The exact archive hash identifies this build, not a reproducibility requirement for different Xcode versions.
- The unmodified public headers used by the small Clang module are from that same release. The upstream license is in the central third-party notice inventory.

## Rebuild for maintenance

With Xcode's macOS SDK, obtain the verified source tarball above and extract it to a temporary directory. For each architecture, configure the unmodified source using the same macOS flags as the upstream Apple build script, with a separate output path. Use `aarch64-apple-darwin23` for arm64 and `x86_64-apple-darwin23` for x86_64:

```sh
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
CC="$(xcrun --sdk macosx --find clang)"
# Set arch, host, source, build, and prefix to the paths/architecture for this build.
mkdir -p "$build"
cd "$build"
CC="$CC" CFLAGS="-O3 -arch $arch -mmacosx-version-min=14.0 -isysroot $SDKROOT" \
  CPPFLAGS="-isysroot $SDKROOT" LDFLAGS="-arch $arch -mmacosx-version-min=14.0 -isysroot $SDKROOT" \
  "$source/configure" --build="$(sh "$(find "$source" -name config.guess -print -quit)")" \
    --host="$host" --prefix="$prefix" --enable-minimal --disable-shared --enable-static
make -j4 install
```

Combine the two resulting `lib/libsodium.a` files with `xcrun lipo -create`. Verify both architectures and the upstream test vectors, then replace this archive and its imported public headers as a unit. Update the central license notice and recorded source/archive hashes together.
