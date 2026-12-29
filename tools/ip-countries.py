#!/usr/bin/env python3
"""Packs DB-IP's free country list (CC BY 4.0, https://db-ip.com) for the app.

    curl https://download.db-ip.com/free/dbip-country-lite-YYYY-MM.csv.gz | gunzip > list.csv
    tools/ip-countries.py list.csv screc/Resources/ip-countries.bin

Big-endian: the numbers of IPv4 and IPv6 entries (UInt32 each), the first addresses of the
IPv4 ranges (UInt32) and their countries (two letters each), then the same for IPv6, of whose
addresses only the first 64 bits count. A range ends where the next begins.
"""
import csv, ipaddress, struct, sys

ranges = {4: [], 6: []}
for start, _, country in csv.reader(open(sys.argv[1])):
    address = ipaddress.ip_address(start)
    first = int(address) >> (64 if address.version == 6 else 0)
    known = ranges[address.version]
    if known and known[-1][0] == first: known.pop()
    if not known or known[-1][1] != country: known.append((first, country))
with open(sys.argv[2], 'wb') as out:
    out.write(struct.pack('>II', len(ranges[4]), len(ranges[6])))
    for version, size in ((4, 'I'), (6, 'Q')):
        known = ranges[version]
        out.write(struct.pack(f'>{len(known)}{size}', *(first for first, _ in known)))
        out.write(''.join(country for _, country in known).encode())
