#!/usr/bin/env python3
"""boot_n2a - switch the Fairphone 6 from nixos (slot A) to android (slot B)
from the running linux, by redoing exactly what the phone's own bootloader
does for `fastboot set_active b`.

EXPERIMENTAL. DANGEROUS. read README.md first. the same class of write is
what qbootctl does, and qbootctl bricks this phone into EDL (repair center).

subcommands (only `switch` writes anything):
  status                 slot flags, guid ownership, boot lun, partition table health
  plan SLOT --out DIR    simulate SetActiveSlot(SLOT) in memory, save the before and
                         after partition tables + plan.json to DIR, print every change
  dump --out DIR         save the live partition tables + boot lun (for verify --images)
  verify DIR             compare the live state (or --images DUMP) with DIR's predicted
                         after-state. run after a REAL `fastboot set_active`; a full match
                         records that direction as validated
  bootlun                read bBootLunEn over ufs-bsg and compare it with sysfs
  switch SLOT            plan, pass every gate, write the tables + boot lun, read them
                         back, reboot to the bootloader

---------------------------------------------------------------------------
how the FP6 picks a slot (what this tool has to reproduce)

the phone's storage is UFS with 6 logical units (luns), each with its own GPT
partition table: /dev/sda .. /dev/sdf. A/B partitions come in pairs, X_a and
X_b. three things decide which copy boots:

1. the UFS attribute bBootLunEn (1 or 2). the boot ROM loads xbl from lun 1
   (xbl_a, /dev/sdb) or lun 2 (xbl_b, /dev/sdc). no partition table involved.

2. the partition TYPE guid. every later stage (xbl, uefi, abl) looks its next
   image up by type guid, so for most pairs the active copy carries the real
   type guid and the inactive copy carries a placeholder,
   77036cd4-03d5-42bb-8ed1-37e5a88baa34. some pairs have two different real
   guids (uefi, vbmeta_system, ...) or the same guid twice (init_boot, xbl).

3. the slot byte: bits 48-55 of each entry's attribute field.
     bits 48-49 priority (0-3)    bit 50 active    bits 51-53 retry count
     bit 54 boot successful       bit 55 unbootable
   abl only interprets it on boot_a / boot_b. on every boot it picks the
   active boot_X: if successful it boots; if not and retries are left it
   decrements the retry count and boots; at 0 it marks the slot unbootable
   and switches to the other slot by itself (HandleActiveSlotUnbootable).

---------------------------------------------------------------------------
what abl's SetActiveSlot(new, ResetSuccessBit) does - decompiled from the FP6
16.115 abl (LinuxLoader.efi, SetActiveSlot @0x176b0), same as qualcomm's
reference QcomModulePkg/Library/BootLib/PartitionTableUpdate.c:

  1. boot_<new>: |= priority 3 | active | retry 7, &= ~unbootable;
     ResetSuccessBit (TRUE from fastboot): &= ~successful
  2. boot_<old>: &= ~(priority | active), |= priority 2
  3. only if the slot really changes:
     a. SwitchPtnSlots: build the list of pairs by scanning the partition
        tables of ALL luns (GetMultiSlotPartsList), then swap the type guids
        of every pair. 34 pairs on this phone.
     b. flip bBootLunEn: 1 -> 2 for _b, 2 -> 1 for _a
     c. MarkPtnActive: on every partition of every lun, set the active bit
        if the name ends in the new suffix, clear it otherwise
  if the slot does not change, only 1 and 2 happen, plus a boot lun fix
  when the lun disagrees with the slot.

---------------------------------------------------------------------------
how this tool does it safely (as far as that goes)

- every read path opens the block devices O_RDONLY; nothing but `switch`
  writes, and `switch` refuses unless all gates pass:
    1. a `verify` record for this exact direction exists: the port's
       prediction once matched what the real abl wrote, byte for byte
    2. the partition tables are in a clean state for the current slot
       (real guids on the current side, boot lun agrees with the slot)
    3. block-guard was lifted BY HAND on exactly the disks it will write
    4. the operator types "switch to b"
    5. the tables did not change between planning and writing
- write order: every backup GPT first, then every primary GPT, then
  bBootLunEn. firmware reads the primary tables, so a crash during the
  backups leaves the old slot bootable. each write is O_SYNC, then fsync,
  the block cache is dropped (BLKFLSBUF) and the bytes are read back.
- after the write it reboots to the bootloader, so fastboot is the
  checkpoint: `fastboot getvar current-slot` before letting android boot,
  and `fastboot set_active a|b` (abl's own code) as the repair path.
"""

import argparse
import ctypes
import fcntl
import glob
import hashlib
import json
import os
import struct
import subprocess
import sys
import time
import uuid
import zlib

# ---------------------------------------------------------------- constants

# the slot byte, as 64-bit attribute masks (PartitionTableUpdate.h names)
PRIO_SHIFT = 48
PRIO_MASK = 3 << 48           # PART_ATT_PRIORITY_VAL
ACTIVE = 1 << 50              # PART_ATT_ACTIVE_VAL
RETRY_SHIFT = 51
RETRY_MASK = 7 << 51          # PART_ATT_MAX_RETRY_COUNT_VAL
SUCCESSFUL = 1 << 54          # PART_ATT_SUCCESSFUL_VAL
UNBOOTABLE = 1 << 55          # PART_ATT_UNBOOTABLE_VAL
MAX_PRIORITY = 3

# type guid that marks the inactive copy of a pair. stored little-endian
# (mixed-endian GPT guid layout), hence bytes_le.
PLACEHOLDER = uuid.UUID("77036cd4-03d5-42bb-8ed1-37e5a88baa34").bytes_le

# where verify records and switch runs are kept (on the nixos sd card, never on UFS)
STATE_DIR = "/var/lib/boot_n2a"
VALIDATED_DIR = STATE_DIR + "/validated"

# read-only view of bBootLunEn, exported by the ufs driver
BOOTLUN_SYSFS = "/sys/devices/platform/soc@0/1d84000.ufshc/attributes/boot_lun_enabled"

BLKFLSBUF = 0x1261  # ioctl: flush and drop a block device's page cache

# pairs whose real guid sits on the wrong side on this phone and that do not
# take part in booting. studybk: the factory table (16.115 gpt_main4.bin) has
# the real guid on studybk_a, but the live table with slot A active has it on
# studybk_b. its parity drifted once, most likely when an OTA switched slots
# through android's boot HAL instead of abl. abl swaps it blindly like every
# other pair, so the port does too; the guard only reports it.
GUID_PARITY_IGNORE = {"studybk"}


class Refuse(Exception):
    """any reason to stop before (or instead of) writing."""


# ---------------------------------------------------------------- gpt model
#
# GPT layout used below (UEFI spec, offsets in bytes):
#   header (LBA 1, backup at the disk's last LBA):
#     0 "EFI PART"   12 header size   16 header crc32   24 my LBA
#     32 alternate LBA   72 entries LBA   80 entry count   84 entry size
#     88 entries crc32
#   entry (128 bytes on this phone):
#     0 type guid   16 unique guid   32 first LBA   40 last LBA
#     48 attributes (u64)   56 name (UTF-16LE, 36 chars)

def pread(path, off, n):
    """read n bytes at off from a device or file, opened read-only."""
    fd = os.open(path, os.O_RDONLY)
    try:
        return os.pread(fd, n, off)
    finally:
        os.close(fd)


def crc(b):
    return zlib.crc32(b) & 0xFFFFFFFF


def hdr_with_crcs(hdr, entries):
    """header with the entries crc and its own crc recomputed."""
    h = bytearray(hdr)
    struct.pack_into("<I", h, 88, crc(entries))
    struct.pack_into("<I", h, 16, 0)
    struct.pack_into("<I", h, 16, crc(h))
    return bytes(h)


def check_hdr(hdr, entries, what):
    """refuse a header whose signature or crcs are off."""
    if hdr[:8] != b"EFI PART":
        raise Refuse(f"{what}: no GPT signature")
    h = bytearray(hdr)
    want = struct.unpack_from("<I", h, 16)[0]
    struct.pack_into("<I", h, 16, 0)
    if crc(h) != want:
        raise Refuse(f"{what}: header crc mismatch")
    if crc(entries) != struct.unpack_from("<I", hdr, 88)[0]:
        raise Refuse(f"{what}: entries crc mismatch")


class Disk:
    """one lun's GPT: primary + backup header and entry array, kept in memory.
    edits go to self.ent; rendered() produces the bytes that would be written."""

    def __init__(self, name, lbs, hdr, ent, bhdr, bent):
        self.name, self.lbs = name, lbs           # e.g. "sde", 4096-byte sectors
        self.hdr, self.ent, self.bhdr, self.bent = hdr, bytearray(ent), bhdr, bent
        self.n = struct.unpack_from("<I", hdr, 80)[0]
        self.esz = struct.unpack_from("<I", hdr, 84)[0]
        self.path = None

    @classmethod
    def from_device(cls, path):
        """read both copies of a lun's GPT (O_RDONLY) and validate them."""
        name = os.path.basename(path)
        with open(f"/sys/block/{name}/queue/logical_block_size") as f:
            lbs = int(f.read())
        sector = pread(path, lbs, lbs)
        hdr = sector[:struct.unpack_from("<I", sector, 12)[0]]
        if hdr[:8] != b"EFI PART":
            return None
        alt, elba = struct.unpack_from("<Q", hdr, 32)[0], struct.unpack_from("<Q", hdr, 72)[0]
        n, esz = struct.unpack_from("<II", hdr, 80)
        ent = pread(path, elba * lbs, n * esz)
        bsector = pread(path, alt * lbs, lbs)
        bhdr = bsector[:struct.unpack_from("<I", bsector, 12)[0]]
        bent = pread(path, struct.unpack_from("<Q", bhdr, 72)[0] * lbs, n * esz)
        d = cls(name, lbs, hdr, ent, bhdr, bent)
        d.path = path
        d.validate()
        return d

    @classmethod
    def from_images(cls, ddir, name):
        """load a lun saved by save() (plan/dump directories, offline tests)."""
        def rd(suffix):
            with open(os.path.join(ddir, f"{name}.{suffix}"), "rb") as f:
                return f.read()
        meta = json.loads(rd("json"))
        d = cls(name, meta["lbs"], rd("hdr"), rd("ent"), rd("bhdr"), rd("bent"))
        d.path = meta["path"]
        d.validate()
        return d

    def validate(self):
        """both copies intact and identical - abl keeps them in sync, and a
        mismatch is exactly the kind of half-written state qbootctl leaves."""
        check_hdr(self.hdr, bytes(self.ent), f"{self.name} primary")
        check_hdr(self.bhdr, self.bent, f"{self.name} backup")
        if bytes(self.ent) != self.bent:
            raise Refuse(f"{self.name}: primary and backup entry arrays differ")
        if struct.unpack_from("<Q", self.bhdr, 24)[0] != struct.unpack_from("<Q", self.hdr, 32)[0]:
            raise Refuse(f"{self.name}: backup header is not where the primary says")

    # entry accessors
    def entry(self, i):
        return memoryview(self.ent)[i * self.esz:(i + 1) * self.esz]

    def name_of(self, i):
        return bytes(self.entry(i)[56:128]).decode("utf-16le").rstrip("\0")

    def attrs(self, i):
        return struct.unpack_from("<Q", self.ent, i * self.esz + 48)[0]

    def set_attrs(self, i, v):
        struct.pack_into("<Q", self.ent, i * self.esz + 48, v)

    def tguid(self, i):
        return bytes(self.entry(i)[0:16])

    def set_tguid(self, i, g):
        self.ent[i * self.esz:i * self.esz + 16] = g

    def used(self, i):
        return any(self.entry(i)[0:16])

    def rendered(self):
        """(primary header, entries, backup header) with fresh crcs - the bytes
        a write would put on the disk."""
        e = bytes(self.ent)
        return hdr_with_crcs(self.hdr, e), e, hdr_with_crcs(self.bhdr, e)

    def save(self, ddir):
        ph, e, bh = self.rendered()
        for suffix, b in (("hdr", ph), ("ent", e), ("bhdr", bh), ("bent", e)):
            with open(os.path.join(ddir, f"{self.name}.{suffix}"), "wb") as f:
                f.write(b)
        with open(os.path.join(ddir, f"{self.name}.json"), "w") as f:
            json.dump({"path": self.path, "lbs": self.lbs}, f)

    def copy(self):
        d = Disk(self.name, self.lbs, self.hdr, bytes(self.ent), self.bhdr, self.bent)
        d.path = self.path
        return d


class State:
    """everything abl's SetActiveSlot reads and writes: the GPTs of all luns
    (abl's PtnEntries array spans every lun) plus bBootLunEn."""

    def __init__(self, disks, bootlun):
        self.disks, self.bootlun = disks, bootlun

    @classmethod
    def live(cls):
        disks = []
        for p in sorted(glob.glob("/dev/sd[a-z]")):
            d = Disk.from_device(p)
            if d:
                disks.append(d)
        with open(BOOTLUN_SYSFS) as f:
            lun = int(f.read().strip(), 0)
        return cls(disks, lun)

    @classmethod
    def from_images(cls, ddir):
        with open(os.path.join(ddir, "state.json")) as f:
            meta = json.load(f)
        return cls([Disk.from_images(ddir, n) for n in meta["disks"]], meta["bootlun"])

    def save(self, ddir):
        os.makedirs(ddir, exist_ok=True)
        for d in self.disks:
            d.save(ddir)
        with open(os.path.join(ddir, "state.json"), "w") as f:
            json.dump({"disks": [d.name for d in self.disks], "bootlun": self.bootlun}, f)

    def copy(self):
        return State([d.copy() for d in self.disks], self.bootlun)

    def digest(self):
        """sha256 over every byte that a switch could change."""
        h = hashlib.sha256()
        for d in self.disks:
            for b in d.rendered():
                h.update(b)
        h.update(str(self.bootlun).encode())
        return h.hexdigest()

    def entries(self):
        """(disk, index, name) of every used entry, lun order then table order -
        the order abl enumerates them in."""
        out = []
        for d in self.disks:
            for i in range(d.n):
                if d.used(i):
                    out.append((d, i, d.name_of(i)))
        return out

    def find_prefix(self, s):
        """abl looks a partition up with StrnCmp(name, s, StrLen(s)) - a PREFIX
        match - and keeps the last hit. on this phone every lookup is unique,
        but refuse if a prefix would ever hit more than the exact name."""
        hits = [(d, i) for d, i, n in self.entries() if n[:len(s)] == s]
        exact = [(d, i) for d, i, n in self.entries() if n == s]
        if len(hits) > 1 or (hits and not exact):
            raise Refuse(f"lookup '{s}' is ambiguous under abl's prefix match: "
                         f"{[d.name_of(i) for d, i in hits]}")
        return hits[-1] if hits else None


def slot_byte(attr):
    """decode bits 48-55 of an attribute field."""
    return {"prio": attr >> 48 & 3, "active": attr >> 50 & 1, "retry": attr >> 51 & 7,
            "successful": attr >> 54 & 1, "unbootable": attr >> 55 & 1}


def multislot_bases(st):
    """abl's GetMultiSlotPartsList, quirks included: for every name, take the
    first LATER name of equal length that matches in all but the last char, if
    the first name contains "_a" or "_b" anywhere; the pair's base is the name
    minus its last two chars. 34 pairs on this phone, across 4 luns."""
    names = [n for _, _, n in st.entries()]
    bases = []
    for i, a in enumerate(names):
        for b in names[i + 1:]:
            if len(b) == len(a) and b[:len(a) - 1] == a[:len(a) - 1] and ("_a" in a or "_b" in a):
                bases.append(a[:len(a) - 2])
                break
    return bases


def active_slot(st):
    """the slot whose boot_X entry has the active bit (abl's GetActiveSlot)."""
    a, b = st.find_prefix("boot_a"), st.find_prefix("boot_b")
    if not a or not b:
        raise Refuse("boot_a/boot_b not found")
    fa, fb = slot_byte(a[0].attrs(a[1])), slot_byte(b[0].attrs(b[1]))
    if fa["active"] and not fb["active"]:
        return "a"
    if fb["active"] and not fa["active"]:
        return "b"
    raise Refuse(f"no single active slot (boot_a {fa}, boot_b {fb})")


def guid_report(st, cur):
    """for every pair, who holds the real type guid. abl swaps blindly without
    looking, so before a switch the real guid must sit on the CURRENT slot for
    every placeholder pair - otherwise the swap would hand the placeholder to
    the new slot and its firmware would not be found."""
    rep = {"owned_by_current": [], "shared_or_distinct": [], "drifted_ignored": [], "BAD": []}
    other = "b" if cur == "a" else "a"
    for base in multislot_bases(st):
        c, o = st.find_prefix(f"{base}_{cur}"), st.find_prefix(f"{base}_{other}")
        if not c or not o:
            rep["BAD"].append(f"{base}: half a pair")
            continue
        gc, go = c[0].tguid(c[1]), o[0].tguid(o[1])
        if gc == PLACEHOLDER and go == PLACEHOLDER:
            rep["BAD"].append(f"{base}: placeholder on both")
        elif gc == PLACEHOLDER and base in GUID_PARITY_IGNORE:
            rep["drifted_ignored"].append(base)
        elif gc == PLACEHOLDER:
            rep["BAD"].append(f"{base}: real guid on the INACTIVE slot")
        elif go == PLACEHOLDER:
            rep["owned_by_current"].append(base)
        else:
            rep["shared_or_distinct"].append(base)
    return rep


# ----------------------------------------------------------- the abl port

def set_active_slot(st, new, reset_success=True):
    """abl's SetActiveSlot(new, ResetSuccessBit), applied to a COPY of st in
    memory. nothing touches the device here. reset_success=True is what
    `fastboot set_active` passes; the automatic fallback passes False."""
    st = st.copy()
    cur = active_slot(st)
    alt = "b" if new == "a" else "a"

    # 1. new slot's boot entry: priority 3, active, retry 7, not unbootable.
    #    decompiled: attr & 0xff7f.. (clear bit 55), & 0xff3f.. if also
    #    clearing bit 54, then hi32 |= 0x3f0000 (bits 48-53).
    d, i = st.find_prefix(f"boot_{new}")
    v = d.attrs(i) | (MAX_PRIORITY << PRIO_SHIFT) | ACTIVE | RETRY_MASK
    v &= ~UNBOOTABLE
    if reset_success and (v & SUCCESSFUL):
        v &= ~SUCCESSFUL
    d.set_attrs(i, v)

    # 2. other slot's boot entry: not active, priority 2.
    d, i = st.find_prefix(f"boot_{alt}")
    v = d.attrs(i) & ~PRIO_MASK & ~ACTIVE
    v |= (MAX_PRIORITY - 1) << PRIO_SHIFT
    d.set_attrs(i, v)

    if cur == new:
        # "SetActiveSlot: %s already active slot": no swap, only re-align a
        # boot lun that disagrees ("Boot lun mismatch switch from 1 to 2")
        if st.bootlun == 1 and cur == "b":
            st.bootlun = 2
        elif st.bootlun == 2 and cur == "a":
            st.bootlun = 1
        return st

    # 3a. SwitchPtnSlots: swap the type guid of every pair, unconditionally
    #     (three gBS->CopyMem calls through a temp in the decompile)
    for base in multislot_bases(st):
        c, n = st.find_prefix(f"{base}_{alt}"), st.find_prefix(f"{base}_{new}")
        if c and n:
            gc, gn = c[0].tguid(c[1]), n[0].tguid(n[1])
            c[0].set_tguid(c[1], gn)
            n[0].set_tguid(n[1], gc)

    # 3b. xbl is chosen by lun, not guid: "Switching the boot lun from 1 to 2"
    if st.bootlun == 1 and new == "b":
        st.bootlun = 2
    elif st.bootlun == 2 and new == "a":
        st.bootlun = 1

    # 3c. MarkPtnActive: every partition on every lun, by name suffix
    for dd, ii, name in st.entries():
        if name.endswith(f"_{new}"):
            dd.set_attrs(ii, dd.attrs(ii) | ACTIVE)
        else:
            dd.set_attrs(ii, dd.attrs(ii) & ~ACTIVE)
    return st


def diff(before, after):
    """human-readable list of every type guid, slot byte and boot lun change."""
    def fmt(g):
        return "PLACEHOLDER" if g == PLACEHOLDER else str(uuid.UUID(bytes_le=g))[:8]

    lines = []
    for b, a in zip(before.disks, after.disks, strict=True):
        for i in range(b.n):
            if not (b.used(i) or a.used(i)):
                continue
            name = b.name_of(i)
            if b.tguid(i) != a.tguid(i):
                lines.append(f"{b.name} {name:20s} type guid {fmt(b.tguid(i))} -> {fmt(a.tguid(i))}")
            if b.attrs(i) != a.attrs(i):
                lines.append(f"{b.name} {name:20s} slot byte 0x{b.attrs(i) >> 48 & 0xff:02x} -> "
                             f"0x{a.attrs(i) >> 48 & 0xff:02x}  {slot_byte(a.attrs(i))}")
    if before.bootlun != after.bootlun:
        lines.append(f"ufs bBootLunEn {before.bootlun} -> {after.bootlun}")
    return lines


# ------------------------------------------------------------------ ufs-bsg
#
# bBootLunEn can only be WRITTEN through a UFS "query request" UPIU, sent with
# the SG_IO ioctl on the ufs-bsg node (/dev/bsg/ufs-bsg0, CONFIG_SCSI_UFS_BSG=y
# on this kernel). this is a port of qbootctl's ufs-bsg.c, the same request abl
# sends from UEFI. layouts from include/uapi/scsi/scsi_bsg_ufs.h and
# include/uapi/linux/bsg.h.

class SgIoV4(ctypes.Structure):
    """struct sg_io_v4 (linux/bsg.h)."""
    _fields_ = [("guard", ctypes.c_int32), ("protocol", ctypes.c_uint32),
                ("subprotocol", ctypes.c_uint32), ("request_len", ctypes.c_uint32),
                ("request", ctypes.c_uint64), ("request_tag", ctypes.c_uint64),
                ("request_attr", ctypes.c_uint32), ("request_priority", ctypes.c_uint32),
                ("request_extra", ctypes.c_uint32), ("max_response_len", ctypes.c_uint32),
                ("response", ctypes.c_uint64), ("dout_iovec_count", ctypes.c_uint32),
                ("dout_xfer_len", ctypes.c_uint32), ("din_iovec_count", ctypes.c_uint32),
                ("din_xfer_len", ctypes.c_uint32), ("dout_xferp", ctypes.c_uint64),
                ("din_xferp", ctypes.c_uint64), ("timeout", ctypes.c_uint32),
                ("flags", ctypes.c_uint32), ("usr_ptr", ctypes.c_uint64),
                ("spare_in", ctypes.c_uint32), ("driver_status", ctypes.c_uint32),
                ("transport_status", ctypes.c_uint32), ("device_status", ctypes.c_uint32),
                ("retry_delay", ctypes.c_uint32), ("info", ctypes.c_uint32),
                ("duration", ctypes.c_uint32), ("response_len", ctypes.c_uint32),
                ("din_resid", ctypes.c_int32), ("dout_resid", ctypes.c_int32),
                ("generated_tag", ctypes.c_uint64), ("spare_out", ctypes.c_uint32),
                ("padding", ctypes.c_uint32)]


SG_IO = 0x2285
BSG_PROTOCOL_SCSI, BSG_SUB_PROTOCOL_SCSI_TRANSPORT = 0, 2
UPIU_TRANSACTION_QUERY_REQ = 0x16
QUERY_FUNC_READ, QUERY_FUNC_WRITE = 0x01, 0x81
QUERY_OP_READ_ATTR, QUERY_OP_WRITE_ATTR = 0x03, 0x04
ATTR_IDN_BOOT_LU_EN = 0x00


def bsg_node():
    nodes = glob.glob("/dev/bsg/ufs-bsg*")
    if len(nodes) != 1:
        raise Refuse(f"expected one /dev/bsg/ufs-bsg* node, found {nodes}")
    return nodes[0]


def ufs_attr(idn, write=False, value=0):
    """read (or write) a UFS device attribute. request = struct ufs_bsg_request,
    36 bytes: msgcode (u32, host order) + utp_upiu_header (3 big-endian dwords:
    transaction code | query function | data segment length) + utp_upiu_query
    (opcode, idn, index, selector, be16 osf, be16 length, be32 value, 8 reserved).
    reply = struct ufs_bsg_reply: result, rcv_len, then the response upiu."""
    func = QUERY_FUNC_WRITE if write else QUERY_FUNC_READ
    op = QUERY_OP_WRITE_ATTR if write else QUERY_OP_READ_ATTR
    req = struct.pack("<I", UPIU_TRANSACTION_QUERY_REQ)
    req += struct.pack(">III", UPIU_TRANSACTION_QUERY_REQ << 24, func << 16, 0)
    req += struct.pack(">BBBBHHI8x", op, idn, 0, 0, 0, 0, value if write else 0)
    assert len(req) == 36
    reqbuf = ctypes.create_string_buffer(req, len(req))
    rspbuf = ctypes.create_string_buffer(40)
    io = SgIoV4(guard=ord("Q"), protocol=BSG_PROTOCOL_SCSI,
                subprotocol=BSG_SUB_PROTOCOL_SCSI_TRANSPORT, request_len=len(req),
                request=ctypes.addressof(reqbuf), max_response_len=40,
                response=ctypes.addressof(rspbuf), timeout=5000)
    fd = os.open(bsg_node(), os.O_RDWR)
    try:
        fcntl.ioctl(fd, SG_IO, io)
    finally:
        os.close(fd)
    result = struct.unpack_from("<i", rspbuf.raw, 0)[0]
    upiu_response = rspbuf.raw[8 + 6]  # response header dword1: cmd set, query func, RESPONSE, status
    if result or upiu_response or io.driver_status or io.transport_status or io.device_status:
        raise Refuse(f"ufs-bsg query failed: result {result} upiu response {upiu_response} "
                     f"driver {io.driver_status} transport {io.transport_status} "
                     f"device {io.device_status}")
    # value: reply header (8) + upiu header (12) + query opcode..length (8)
    return struct.unpack_from(">I", rspbuf.raw, 8 + 12 + 8)[0]


# ------------------------------------------------------------- subcommands

def load(args):
    return State.from_images(args.images) if getattr(args, "images", None) else State.live()


def cmd_status(args):
    st = load(args)
    cur = active_slot(st)
    print(f"active slot: {cur}   ufs bBootLunEn: {st.bootlun}   state digest: {st.digest()[:16]}")
    for s in "ab":
        d, i = st.find_prefix(f"boot_{s}")
        print(f"  boot_{s} on {d.name}: 0x{d.attrs(i) >> 48 & 0xff:02x} {slot_byte(d.attrs(i))}")
    rep = guid_report(st, cur)
    print(f"  pairs: {len(multislot_bases(st))}, real guid on current slot: {len(rep['owned_by_current'])}, "
          f"shared/distinct guids: {len(rep['shared_or_distinct'])}, "
          f"drifted (ignored): {rep['drifted_ignored']}, BAD: {rep['BAD']}")
    print("  gpt: primary/backup headers, crcs and entry arrays consistent on "
          + ", ".join(d.name for d in st.disks))
    print(f"  boot lun matches slot: {(st.bootlun, cur) in ((1, 'a'), (2, 'b'))}")


def cmd_plan(args, st=None):
    """simulate, refuse unclean starting states, save before/after + plan.json."""
    st = st or load(args)
    cur = active_slot(st)
    rep = guid_report(st, cur)
    if rep["BAD"]:
        raise Refuse(f"partition table is not in a clean slot-{cur} state: {rep['BAD']}")
    if (st.bootlun, cur) not in ((1, "a"), (2, "b")):
        raise Refuse(f"boot lun {st.bootlun} disagrees with slot {cur}")
    after = set_active_slot(st, args.slot)
    if os.path.exists(args.out):
        raise Refuse(f"{args.out} exists - pick a new directory")
    st.save(os.path.join(args.out, "before"))
    after.save(os.path.join(args.out, "after"))
    lines = diff(st, after)
    plan = {"from": cur, "to": args.slot, "before": st.digest(), "after": after.digest(),
            "created": time.strftime("%Y-%m-%d %H:%M:%S"), "changes": lines,
            "pairs": multislot_bases(st)}
    with open(os.path.join(args.out, "plan.json"), "w") as f:
        json.dump(plan, f, indent=1)
    print(f"plan {cur} -> {args.slot}: {len(lines)} changes, saved to {args.out}")
    for line in lines:
        print("  " + line)
    return plan


def cmd_dump(args):
    st = State.live()
    st.save(args.out)
    print(f"saved the live tables + boot lun ({st.digest()[:16]}) to {args.out}")


def cmd_verify(args):
    """the validation step: did the real abl write what the port predicted?"""
    with open(os.path.join(args.dir, "plan.json")) as f:
        plan = json.load(f)
    want = State.from_images(os.path.join(args.dir, "after"))
    live = load(args)
    bad = diff(want, live)
    if not bad and want.digest() != live.digest():
        bad = ["tables differ outside the type guid / slot byte fields (compare the image files)"]
    if bad:
        print(f"MISMATCH: live state differs from the predicted {plan['from']} -> {plan['to']} result:")
        for line in bad:
            print("  " + line)
        sys.exit(1)
    os.makedirs(VALIDATED_DIR, exist_ok=True)
    rec = os.path.join(VALIDATED_DIR, f"{plan['from']}2{plan['to']}-{plan['before'][:16]}.json")
    with open(rec, "w") as f:
        json.dump(dict(plan, verified=time.strftime("%Y-%m-%d %H:%M:%S")), f, indent=1)
    print(f"MATCH: the port predicted abl's {plan['from']} -> {plan['to']} byte for byte. recorded {rec}")


def cmd_bootlun(args):
    with open(BOOTLUN_SYSFS) as f:
        sysfs = int(f.read().strip(), 0)
    bsg = ufs_attr(ATTR_IDN_BOOT_LU_EN)
    print(f"bBootLunEn: sysfs {sysfs}, ufs-bsg {bsg} -> {'agree' if sysfs == bsg else 'DISAGREE'}")


def write_disk(d_after, which):
    """write one lun's backup or primary copy (entries, then header), sync it,
    drop the block cache and compare what the device now returns."""
    ph, e, bh = d_after.rendered()
    hdr, ent = (bh, e) if which == "backup" else (ph, e)
    lba_hdr = struct.unpack_from("<Q", hdr, 24)[0]
    lba_ent = struct.unpack_from("<Q", hdr, 72)[0]
    fd = os.open(d_after.path, os.O_WRONLY | os.O_SYNC)
    try:
        os.pwrite(fd, ent, lba_ent * d_after.lbs)
        os.pwrite(fd, hdr, lba_hdr * d_after.lbs)
        os.fsync(fd)
        fcntl.ioctl(fd, BLKFLSBUF)
    finally:
        os.close(fd)
    if pread(d_after.path, lba_ent * d_after.lbs, len(ent)) != ent or \
       pread(d_after.path, lba_hdr * d_after.lbs, len(hdr)) != hdr:
        raise Refuse(f"{d_after.name} {which}: read-back differs after write")


def validated_directions():
    out = set()
    for r in glob.glob(VALIDATED_DIR + "/*.json"):
        with open(r) as f:
            rec = json.load(f)
        out.add(rec["from"] + rec["to"])
    return out


def cmd_switch(args):
    live = State.live()
    cur = active_slot(live)
    if args.slot == cur:
        print(f"note: slot {cur} is already active - this only re-arms boot_{cur} "
              f"(retry 7), like `fastboot set_active {cur}`")

    # gate 1: the port matched the real abl for this exact direction
    dirs = validated_directions()
    if cur + args.slot not in dirs and not args.unvalidated:
        raise Refuse(f"not validated: need a verified {cur}->{args.slot} record in {VALIDATED_DIR}, "
                     f"have {sorted(dirs) or 'none'} (README.md, validation)")
    if args.unvalidated:
        if input("UNVALIDATED write. type 'i accept an edl brick' to go on: ") != "i accept an edl brick":
            raise Refuse("aborted")

    # gate 2: plan from the live state (refuses unclean states), show every change
    args.out = os.path.join(STATE_DIR, "runs", time.strftime("%Y%m%d-%H%M%S") + f"-{cur}2{args.slot}")
    plan = cmd_plan(args, live)
    after = State.from_images(os.path.join(args.out, "after"))
    changed = [(b, a) for b, a in zip(live.disks, after.disks, strict=True)
               if b.rendered() != a.rendered()]

    # gate 3: block-guard lifted by hand on exactly the disks we write
    for b, _ in changed:
        with open(f"/sys/block/{b.name}/ro") as f:
            if f.read().strip() != "0":
                raise Refuse(f"/dev/{b.name} is read-only (block-guard). lift it yourself for "
                             f"{[x.name for x, _ in changed]} and rerun")
    if live.bootlun != after.bootlun:
        bsg_node()

    # gate 4: typed confirmation
    if input(f"write {len(changed)} partition tables {[b.name for b, _ in changed]}"
             f"{' + boot lun' if live.bootlun != after.bootlun else ''}? "
             f"type 'switch to {args.slot}': ") != f"switch to {args.slot}":
        raise Refuse("aborted")

    # gate 5: nothing changed since the plan
    if State.live().digest() != plan["before"]:
        raise Refuse("the partition tables changed since planning - aborting")

    # write: backups, primaries, boot lun - see the module docstring for why
    for _, a in changed:
        write_disk(a, "backup")
    for _, a in changed:
        write_disk(a, "primary")
    if live.bootlun != after.bootlun:
        ufs_attr(ATTR_IDN_BOOT_LU_EN, write=True, value=after.bootlun)
        if ufs_attr(ATTR_IDN_BOOT_LU_EN) != after.bootlun:
            raise Refuse("boot lun read-back differs - DO NOT REBOOT, see README.md recovery")
    for b, _ in changed:
        subprocess.run(["blockdev", "--setro", f"/dev/{b.name}"], check=False)

    # checkpoint: the bootloader, not android
    print("written and read back. rebooting to the bootloader - check `fastboot getvar "
          "current-slot` there, then `fastboot reboot`")
    if os.path.exists("/sys/bus/platform/drivers/nvmem-reboot-mode/reboot-mode"):
        subprocess.run(["systemctl", "reboot", "--reboot-argument=bootloader"], check=False)
    else:
        print("no nvmem-reboot-mode in this kernel: HOLD VOLUME DOWN NOW, rebooting in 15 s")
        time.sleep(15)
        subprocess.run(["systemctl", "reboot"], check=False)


def main():
    ap = argparse.ArgumentParser(prog="boot_n2a", description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("status")
    p.add_argument("--images", help="read saved tables instead of the device")
    p = sub.add_parser("plan")
    p.add_argument("slot", choices="ab")
    p.add_argument("--out", required=True)
    p.add_argument("--images", help="plan from saved tables (offline test)")
    p = sub.add_parser("dump")
    p.add_argument("--out", required=True)
    p = sub.add_parser("verify")
    p.add_argument("dir")
    p.add_argument("--images", help="compare against a dump taken elsewhere instead of the device")
    sub.add_parser("bootlun")
    p = sub.add_parser("switch")
    p.add_argument("slot", choices="ab")
    p.add_argument("--unvalidated", action="store_true")
    args = ap.parse_args()
    try:
        {"status": cmd_status, "plan": cmd_plan, "dump": cmd_dump, "verify": cmd_verify,
         "bootlun": cmd_bootlun, "switch": cmd_switch}[args.cmd](args)
    except Refuse as e:
        print(f"boot_n2a: REFUSED: {e}", file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
