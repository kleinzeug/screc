# Third-party software in screc

screc itself is under the [MIT License](LICENSE). It contains the following
software by others, each under its own licence.

| Component | Version | Licence | Used for |
|---|---|---|---|
| [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) | 2.4.0 | MIT | Global hotkeys |
| [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk) | 1.0.0 | Apache-2.0, partly MIT | The agent interface |
| [Swift Crypto](https://github.com/apple/swift-crypto) | 5.4.0 | Apache-2.0 | Part of the MCP SDK |
| [SwiftLog](https://github.com/apple/swift-log) | 1.18.0 | Apache-2.0 | Part of the MCP SDK |
| [Swift System](https://github.com/apple/swift-system) | 1.9.1 | Apache-2.0 | Part of the MCP SDK |
| [Yams](https://github.com/jpsim/Yams) with [LibYAML](https://github.com/yaml/libyaml) | 6.4.1 | MIT | Part of the MCP SDK |
| [libdatachannel](https://github.com/paullouisageneau/libdatachannel) | 0.25.0 | [MPL-2.0](Packages/ScrecRTC/Vendor/libdatachannel/LICENSE) | WebRTC connections |
| [libjuice](https://github.com/paullouisageneau/libjuice) | `9924b45` | [MPL-2.0](Packages/ScrecRTC/Vendor/libjuice/LICENSE) | Finding a direct network path (ICE) |
| [libSRTP](https://github.com/cisco/libsrtp) | `d33b8ff` | [BSD-3-Clause](Packages/ScrecRTC/Vendor/libsrtp/LICENSE) | Encrypting video and sound |
| [usrsctp](https://github.com/paullouisageneau/usrsctp) | `6a768c4` | [BSD-3-Clause](Packages/ScrecRTC/Vendor/usrsctp/LICENSE) | The data channel |
| [Mbed TLS](https://github.com/Mbed-TLS/mbedtls) | 3.6.8 | [Apache-2.0](Packages/ScrecRTC/Vendor/mbedtls/LICENSE) (chosen over GPL-2.0-or-later) | DTLS and ciphers |
| [plog](https://github.com/SergiusTheBest/plog) | `94899e0` | [MIT](Packages/ScrecRTC/Vendor/plog/LICENSE) | libdatachannel's logging |
| [libsecp256k1](https://github.com/bitcoin-core/secp256k1) | 0.7.1 | [MIT](Packages/ScrecRTC/Vendor/secp256k1/LICENSE) | Signing Nostr events |

The app shows all of them with their licences under Settings › About ›
Acknowledgements. [tools/acknowledgements.py](tools/acknowledgements.py) writes that list.

The viewer page (`docs/live`) contains one library:

| Component | Version | Licence | Used for |
|---|---|---|---|
| [noble-secp256k1](https://github.com/paulmillr/noble-secp256k1) | 3.3.0 | [MIT](docs/live/vendor/noble-secp256k1.LICENSE) | Signing Nostr events |

## The vendored sources

Everything under `Packages/ScrecRTC/Vendor` was copied from the official
repositories by [tools/vendor-rtc.sh](tools/vendor-rtc.sh), at the commits listed
in [VERSIONS](Packages/ScrecRTC/Vendor/VERSIONS). The files are unmodified, except
that `MBEDTLS_SSL_DTLS_SRTP` is switched on in Mbed TLS's `mbedtls_config.h`.
The `module.modulemap` files and libSRTP's `config.h` are ours.

To verify that:

```sh
D=$(mktemp -d) && tools/vendor-rtc.sh "$D" && diff -r -x .swiftpm Packages/ScrecRTC "$D"
```

libdatachannel and libjuice are under the Mozilla Public License 2.0. It covers
their files, not the rest of screc: changes to those files have to be published
under the same licence, and this repository is where that would happen.

`docs/live/vendor/noble-secp256k1.js` is the unmodified `index.js` of the npm package
[@noble/secp256k1 3.3.0](https://registry.npmjs.org/@noble/secp256k1/-/secp256k1-3.3.0.tgz),
whose published integrity value is
`sha512-CK4x4wbZ69I1EoRMb4gtKlRXUwcRliCyuXfdwv93zcj8a9Ghn0JO+Ro8DB8GF+b4wh8wQE7rD6/BMqSxg15VWQ==`.
