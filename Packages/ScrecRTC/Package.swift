// swift-tools-version:6.0
//
// The WebRTC stack behind live streaming, built from vendored source so that a
// clean clone still builds with two commands. Swift code sees only
// `CScrecRTC` (Sources/CScrecRTC/include/shim.h).
//
// `Vendor` is written by tools/vendor-rtc.sh; do not edit it by hand.
import PackageDescription

// Bounds-checked memcpy and friends: SDP, STUN, DTLS and RTCP come from strangers.
let hardened: [CSetting] = [.define("_FORTIFY_SOURCE", to: "2", .when(configuration: .release))]
let hardenedCXX: [CXXSetting] = [.define("_FORTIFY_SOURCE", to: "2", .when(configuration: .release))]

// Upstream code is not ours to clean up; its warnings would only bury our own.
// (Unsafe flags are allowed because this package is local.)
let vendored: [CSetting] = hardened + [.unsafeFlags(["-w"])]
let vendoredCXX: [CXXSetting] = hardenedCXX + [.unsafeFlags(["-w"])]

// Decides the layout of public libdatachannel types, so everything that
// includes its headers has to agree.
let dataChannelDefines: [CXXSetting] = [
    .define("RTC_STATIC"),
    .define("RTC_ENABLE_MEDIA", to: "1"),
    .define("RTC_ENABLE_WEBSOCKET", to: "0"),
]

let package = Package(
    name: "ScrecRTC",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScrecRTC", type: .static, targets: ["CScrecRTC"]),
        // Test counterpart for tools/live-harness. Never linked into the app.
        .library(name: "ScrecRTCLoopback", type: .static, targets: ["CScrecRTCLoopback"]),
    ],
    targets: [
        .target(
            name: "CScrecRTC", dependencies: ["CDataChannel", "CSecp"],
            cxxSettings: hardenedCXX + dataChannelDefines
                // Lets tests slow the connection down; not in the shipped app.
                + [.define("SCREC_TEST_LINK", .when(configuration: .debug))]),
        .target(
            name: "CScrecRTCLoopback", dependencies: ["CDataChannel"],
            cxxSettings: hardenedCXX + dataChannelDefines),

        .target(
            name: "CMbedTLS", path: "Vendor/mbedtls", exclude: ["LICENSE"],
            cSettings: vendored + [
                .headerSearchPath("library"),
                .headerSearchPath("3rdparty/everest/include"),
                .headerSearchPath("3rdparty/everest/include/everest"),
                .headerSearchPath("3rdparty/everest/include/everest/kremlib"),
                .headerSearchPath("3rdparty/p256-m/p256-m/include"),
                .headerSearchPath("3rdparty/p256-m/p256-m"),
            ]),
        .target(
            name: "CSRTP", dependencies: ["CMbedTLS"], path: "Vendor/libsrtp", exclude: ["LICENSE"],
            sources: [
                "srtp/srtp.c",
                "crypto/cipher/cipher.c", "crypto/cipher/cipher_test_cases.c",
                "crypto/cipher/null_cipher.c",
                "crypto/cipher/aes_icm_mbedtls.c", "crypto/cipher/aes_gcm_mbedtls.c",
                "crypto/hash/auth.c", "crypto/hash/auth_test_cases.c",
                "crypto/hash/null_auth.c", "crypto/hash/hmac_mbedtls.c",
                "crypto/kernel", "crypto/math", "crypto/replay",
            ],
            cSettings: vendored + [.define("HAVE_CONFIG_H"), .headerSearchPath("crypto/include")]),
        .target(
            name: "CUSRSCTP", path: "Vendor/usrsctp", exclude: ["LICENSE"],
            cSettings: vendored + [
                .headerSearchPath("usrsctplib"),
                .define("__Userspace__"),
                .define("SCTP_SIMPLE_ALLOCATOR"),
                .define("SCTP_PROCESS_LEVEL_LOCKS"),
                .define("HAVE_SYS_QUEUE_H"),
                .define("HAVE_NETINET_IP_ICMP_H"),
                .define("HAVE_NET_ROUTE_H"),
                .define("HAVE_STDATOMIC_H"),
                .define("HAVE_SA_LEN"),
                .define("HAVE_SIN_LEN"),
                .define("HAVE_SIN6_LEN"),
                .define("HAVE_SCONN_LEN"),
                .define("__APPLE_USE_RFC_2292"),
                // Its headers clash with the SDK's `netinet` module.
                .unsafeFlags(["-fno-modules"]),
            ]),
        .target(
            name: "CJuice", path: "Vendor/libjuice", exclude: ["LICENSE"],
            cSettings: vendored + [
                .define("JUICE_STATIC"),
                .define("NO_SERVER"),
                .headerSearchPath("include/juice"),
            ]),
        .target(
            name: "CDataChannel", dependencies: ["CMbedTLS", "CSRTP", "CUSRSCTP", "CJuice"],
            path: "Vendor/libdatachannel", exclude: ["LICENSE"],
            cxxSettings: vendoredCXX + dataChannelDefines + [
                .headerSearchPath("include/rtc"),
                .headerSearchPath("src"),
                .headerSearchPath("../plog/include"),
                .define("RTC_EXPORTS"),
                .define("RTC_SYSTEM_SRTP", to: "0"),
                .define("USE_MBEDTLS", to: "1"),
                .define("JUICE_STATIC"),
            ]),
        .target(
            name: "CSecp", path: "Vendor/secp256k1", exclude: ["LICENSE"],
            sources: ["src/secp256k1.c", "src/precomputed_ecmult.c", "src/precomputed_ecmult_gen.c"],
            cSettings: vendored + [
                .headerSearchPath("src"),
                .define("ENABLE_MODULE_EXTRAKEYS"),
                .define("ENABLE_MODULE_SCHNORRSIG"),
                .define("ECMULT_WINDOW_SIZE", to: "15"),
                .define("COMB_BLOCKS", to: "11"),
                .define("COMB_TEETH", to: "6"),
            ]),
    ],
    cxxLanguageStandard: .cxx17
)
