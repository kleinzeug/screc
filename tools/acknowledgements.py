#!/usr/bin/env python3
"""Writes screc/Resources/Acknowledgements.json: the licences of everything that is
linked into the app. Run it after changing a package or the vendored sources.

    tools/acknowledgements.py <DerivedData>/SourcePackages/checkouts

A unit test fails if a vendored component or a pinned package is missing or outdated.
"""
import json, os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VENDOR = os.path.join(ROOT, "Packages/ScrecRTC/Vendor")

# Checked out, but not linked: swift-asn1, swift-atomics, swift-collections, swift-nio.
PACKAGES = [
    ("KeyboardShortcuts", "KeyboardShortcuts", "MIT", "sindresorhus/KeyboardShortcuts"),
    ("MCP Swift SDK", "swift-sdk", "Apache-2.0, partly MIT", "modelcontextprotocol/swift-sdk"),
    ("Swift Crypto", "swift-crypto", "Apache-2.0", "apple/swift-crypto"),
    ("SwiftLog", "swift-log", "Apache-2.0", "apple/swift-log"),
    ("Swift System", "swift-system", "Apache-2.0", "apple/swift-system"),
    ("Yams", "Yams", "MIT", "jpsim/Yams"),
]
VENDORED = {
    "libdatachannel": ("libdatachannel", "MPL-2.0"), "libjuice": ("libjuice", "MPL-2.0"),
    "libsrtp": ("libSRTP", "BSD-3-Clause"), "usrsctp": ("usrsctp", "BSD-3-Clause"),
    "plog": ("plog", "MIT"), "mbedtls": ("Mbed TLS", "Apache-2.0"),
    "secp256k1": ("libsecp256k1", "MIT"),
}
# Part of Yams, which does not include its licence.
LIBYAML = """Copyright (c) 2017-2020 Ingy döt Net
Copyright (c) 2006-2016 Kirill Simonov

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
of the Software, and to permit persons to whom the Software is furnished to do
so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE."""


def read(*path):
    with open(os.path.join(*path), encoding="utf-8") as file:
        return file.read().strip("\n").rstrip()


def git(folder, *arguments):
    return subprocess.run(["git", "-C", folder, *arguments], check=True,
                          capture_output=True, text=True).stdout.strip()


def main():
    checkouts = sys.argv[1]
    result = []
    for name, folder, licence, repository in PACKAGES:
        path = os.path.join(checkouts, folder)
        files = {file.lower().split(".")[0]: file for file in os.listdir(path)}
        text = read(path, files["license"])
        if "notice" in files:
            text += "\n\n\n" + read(path, files["notice"])
        source = f"https://github.com/{repository}/tree/{git(path, 'rev-parse', 'HEAD')}"
        version = git(path, "describe", "--tags", "--exact-match")
        result.append({"name": name, "version": version, "licence": licence,
                       "text": text, "source": source})
        if folder == "Yams":
            result.append({"name": "LibYAML", "version": f"in Yams {version}", "licence": "MIT",
                           "text": LIBYAML, "source": source})
    for line in read(VENDOR, "VERSIONS").splitlines():
        if line.startswith("#"):
            continue
        folder, version, commit, repository = line.split("|")
        name, licence = VENDORED[folder]
        text = read(VENDOR, folder, "LICENSE")
        if folder == "mbedtls":
            # Offered under either licence; screc takes this one.
            text = text[text.index("                                 Apache License"):]
            text = text[:text.index("GNU GENERAL PUBLIC LICENSE")].rstrip(" \n=")
        result.append({"name": name, "version": version if version.startswith("v") else commit[:7],
                       "licence": licence, "text": text,
                       "source": re.sub(r"\.git$", "", repository) + f"/tree/{commit}"})
    result.sort(key=lambda component: component["name"].lower())
    with open(os.path.join(ROOT, "screc/Resources/Acknowledgements.json"), "w", encoding="utf-8") as file:
        json.dump(result, file, ensure_ascii=False, indent=1)
        file.write("\n")


main()
