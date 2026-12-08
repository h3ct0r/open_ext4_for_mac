#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Read and rewrite the LVM2 metadata of a physical-volume image.

For Tests/run_lvm_tests.sh, which needs metadata that LVM would never write
-- a segment past the end of the volume, a ring location larger than its
ring -- but with checksums that are right, so that the reader under test is
refused by its bounds checks and not merely by a CRC. An independent
implementation on purpose: the suite first checks that every checksum this
computes agrees with what LVM wrote on every committed fixture, so a rewrite
here is trusted only as far as that check goes.

    lvm_meta.py check <img>                       every checksum LVM wrote verifies
    lvm_meta.py text  <img>                       the current metadata text
    lvm_meta.py put   <img> <text-file>           replace it, checksums fixed
    lvm_meta.py rlocn <img> offset|size <value>   move the ring pointer, header fixed
    lvm_meta.py mda   <img> start|size <value>    the area header's own fields
    lvm_meta.py pvh   <img> mda_offset|mda_size|data_offset <value>
                                                  the PV header, label CRC fixed

Plain images only: the first metadata area, no LUKS.
"""
import struct
import sys

INITIAL_CRC = 0xF597A6CF
_TAB = [0x00000000, 0x1DB71064, 0x3B6E20C8, 0x26D930AC, 0x76DC4190, 0x6B6B51F4,
        0x4DB26158, 0x5005713C, 0xEDB88320, 0xF00F9344, 0xD6D6A3E8, 0xCB61B38C,
        0x9B64C2B0, 0x86D3D2D4, 0xA00AE278, 0xBDBDF21C]


def crc(data, value=INITIAL_CRC):
    for b in data:
        value ^= b
        value = (value >> 4) ^ _TAB[value & 0xF]
        value = (value >> 4) ^ _TAB[value & 0xF]
    return value


class PV:
    def __init__(self, path):
        self.path = path
        with open(path, 'rb') as f:
            self.d = bytearray(f.read())
        for s in range(4):
            if self.d[s * 512:s * 512 + 8] == b'LABELONE':
                self.label = s * 512
                break
        else:
            sys.exit('no LVM label')
        off = struct.unpack_from('<I', self.d, self.label + 20)[0]
        self.pvh = self.label + off
        i = self.pvh + 40
        self.data_at = i
        while struct.unpack_from('<QQ', self.d, i) != (0, 0):
            i += 16
        i += 16
        self.mda_at = i                  # the first metadata area's locn
        self.mda = struct.unpack_from('<Q', self.d, i)[0]

    def save(self):
        with open(self.path, 'wb') as f:
            f.write(self.d)

    def fix_label(self):
        c = crc(self.d[self.label + 20:self.label + 512])
        struct.pack_into('<I', self.d, self.label + 16, c)

    def fix_mda(self):
        m = self.mda
        struct.pack_into('<I', self.d, m, crc(self.d[m + 4:m + 512]))

    def header(self):
        start, size = struct.unpack_from('<QQ', self.d, self.mda + 24)
        off, length, csum, flags = struct.unpack_from('<QQII', self.d, self.mda + 40)
        return start, size, off, length, csum

    def text(self):
        start, size, off, length, _ = self.header()
        wrap = max(0, off + length - size)
        first = self.d[start + off:start + off + length - wrap]
        return bytes(first) + bytes(self.d[start + 512:start + 512 + wrap])

    def check(self):
        bad = []
        if struct.unpack_from('<I', self.d, self.label + 16)[0] != crc(self.d[self.label + 20:self.label + 512]):
            bad.append('label')
        m = self.mda
        if struct.unpack_from('<I', self.d, m)[0] != crc(self.d[m + 4:m + 512]):
            bad.append('mda header')
        if self.header()[4] != crc(self.text()):
            bad.append('text')
        return bad


def main(argv):
    if len(argv) < 3:
        sys.exit(__doc__)
    verb, pv = argv[1], PV(argv[2])
    if verb == 'check':
        bad = pv.check()
        print('ok' if not bad else 'bad: ' + ', '.join(bad))
        return 0 if not bad else 1
    if verb == 'text':
        sys.stdout.buffer.write(pv.text().rstrip(b'\0'))
        return 0
    if verb == 'put':
        new = open(argv[3], 'rb').read().rstrip(b'\0') + b'\0'
        start, size, off, _, _ = pv.header()
        if off + len(new) > size:
            sys.exit('put: the new text does not fit before the end of the ring')
        pv.d[start + off:start + off + len(new)] = new
        struct.pack_into('<QI', pv.d, pv.mda + 48, len(new), crc(new))
        pv.fix_mda()
    elif verb == 'rlocn':
        field = {'offset': 40, 'size': 48}[argv[3]]
        struct.pack_into('<Q', pv.d, pv.mda + field, int(argv[4]))
        pv.fix_mda()
    elif verb == 'mda':
        field = {'start': 24, 'size': 32}[argv[3]]
        struct.pack_into('<Q', pv.d, pv.mda + field, int(argv[4]))
        pv.fix_mda()
    elif verb == 'pvh':
        where = {'mda_offset': pv.mda_at, 'mda_size': pv.mda_at + 8,
                 'data_offset': pv.data_at}[argv[3]]
        struct.pack_into('<Q', pv.d, where, int(argv[4]))
        pv.fix_label()
    else:
        sys.exit(__doc__)
    pv.save()
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
