"""ath11k board-2.bin: list entries, or append one BOARD entry (name + data)."""
import struct, sys

MAGIC = b"QCA-ATH11K-BOARD\0"


def ie(i, data):
    return struct.pack("<II", i, len(data)) + data + b"\0" * (-len(data) % 4)


def entries(buf):
    assert buf.startswith(MAGIC), "not a QCA-ATH11K-BOARD container"
    off = (len(MAGIC) + 3) // 4 * 4
    while off < len(buf):
        i, n = struct.unpack_from("<II", buf, off)
        data = buf[off + 8:off + 8 + n]
        off += 8 + (n + 3) // 4 * 4
        if i != 0:  # BOARD only (1 = REGDB)
            yield i, None, len(data)
            continue
        sub, names, size = 0, [], 0
        while sub < len(data):
            j, m = struct.unpack_from("<II", data, sub)
            if j == 0:
                names.append(data[sub + 8:sub + 8 + m].decode())
            elif j == 1:
                size = m
            sub += 8 + (m + 3) // 4 * 4
        yield i, names, size


if sys.argv[1] == "list":
    for i, names, size in entries(open(sys.argv[2], "rb").read()):
        print(i, size, names)
elif sys.argv[1] == "add":
    base, data, name, out = sys.argv[2:6]
    buf = open(base, "rb").read()
    have = [n for i, ns, _ in entries(buf) if ns for n in ns]
    assert name not in have, f"{name} already in {base}"
    assert len(buf) % 4 == 0
    open(out, "wb").write(buf + ie(0, ie(0, name.encode()) + ie(1, open(data, "rb").read())))
