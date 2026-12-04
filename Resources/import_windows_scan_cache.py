#!/usr/bin/env python3
"""Convert the Windows ScanCache into the macOS plist cache for one library.

The file's name and size identify a cached scan. Modification time is copied into the new macOS
stamp, but is never used to decide whether the cached metadata belongs to the file.
"""
import argparse
import datetime
import glob
import os
import plistlib
import struct
import sys
from collections import defaultdict


def read_exact(stream, length):
    data = stream.read(length)
    if len(data) != length:
        raise EOFError
    return data


def read_i32(stream):
    return struct.unpack('<i', read_exact(stream, 4))[0]


def read_i64(stream):
    return struct.unpack('<q', read_exact(stream, 8))[0]


def read_7bit(stream):
    value = shift = 0
    for _ in range(5):
        byte = read_exact(stream, 1)[0]
        value |= (byte & 0x7f) << shift
        if byte < 0x80:
            return value
        shift += 7
    raise ValueError('invalid string length')


def read_string(stream):
    return read_exact(stream, read_7bit(stream)).decode('utf-8')


def read_scan(path):
    entries = {}
    with open(path, 'rb') as stream:
        version = read_i32(stream)
        if version not in (2, 3):
            return entries
        while stream.tell() < os.fstat(stream.fileno()).st_size:
            relative = read_string(stream).replace('\\', '/')
            size, modified = read_i64(stream), read_i64(stream)
            metadata = None
            if stream.read(1) == b'\x01':
                width, height = read_i32(stream), read_i32(stream)
                duration = struct.unpack('<d', read_exact(stream, 8))[0]
                date = read_i64(stream) if stream.read(1) == b'\x01' else None
                place = struct.unpack('<dd', read_exact(stream, 16)) if stream.read(1) == b'\x01' else None
                metadata = (width, height, duration, date, place)
            digest = read_string(stream) if stream.read(1) == b'\x01' else None
            if version == 2 and metadata is not None and metadata[3] is None and relative.lower().endswith('.png'):
                metadata = None
            entries[relative] = {'size': size, 'modified': modified, 'metadata': metadata, 'hash': digest}
    return entries


def name_of(path):
    return path.replace('\\', '/').rsplit('/', 1)[-1].casefold()


def same(a, b):
    if a['hash'] is not None and b['hash'] is not None:
        return a['hash'] == b['hash']
    x, y = a['metadata'], b['metadata']
    return x is not None and y is not None and x == y


def record_for_entry(entry, stamp):
    result = {'stamp': stamp}
    if entry['metadata'] is not None:
        width, height, duration, ticks, place = entry['metadata']
        result['read'] = True
        result['v'] = 2
        result['size'] = [width, height]
        if duration > 0:
            result['duration'] = duration
        if ticks is not None:
            result['date'] = datetime.datetime(1, 1, 1) + datetime.timedelta(microseconds=ticks / 10)
        if place is not None:
            result['place'] = list(place)
    if entry['hash'] is not None:
        result['hash'] = entry['hash']
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', required=True)
    parser.add_argument('--support', required=True)
    parser.add_argument('--output', required=True)
    args = parser.parse_args()
    root = os.path.realpath(args.root)
    current = {}
    for base, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if not d.startswith('.')]
        for name in files:
            path = os.path.join(base, name)
            try:
                info = os.stat(path)
            except OSError:
                continue
            relative = os.path.relpath(path, root).replace(os.sep, '/')
            current[relative.casefold()] = (relative, path, info)

    current_by_name_size = defaultdict(list)
    for relative, path, info in current.values():
        current_by_name_size[(name_of(relative), info.st_size)].append((relative, path, info))

    best, best_path, best_score = {}, None, -1
    for path in glob.glob(os.path.join(args.support, 'scans', '*.bin')):
        try:
            entries = read_scan(path)
        except (OSError, EOFError, UnicodeError, ValueError, struct.error):
            continue
        source_by_name_size = defaultdict(list)
        entries_by_path = {relative.casefold(): entry for relative, entry in entries.items()}
        for relative, entry in entries.items():
            source_by_name_size[(name_of(relative), entry['size'])].append((relative, entry))
        score = 0
        for signature, items in current_by_name_size.items():
            candidates = source_by_name_size.get(signature, [])
            for relative, _, info in items:
                exact = entries.get(relative)
                if exact is None:
                    exact = entries_by_path.get(relative.casefold())
                if exact and exact['size'] == info.st_size:
                    score += 1
                elif len(candidates) == 1 or (candidates and all(same(candidates[-1][1], c[1]) for c in candidates[:-1])):
                    score += 1
        if score > best_score:
            best, best_path, best_score = entries, path, score
    if best_score <= 0:
        return 0

    best_by_path = {relative.casefold(): entry for relative, entry in best.items()}
    # First use the same relative path. For files moved within the library, use the Windows cache's
    # name-and-size index, accepting collisions only when its own metadata/hash says they are one file.
    by_name_size = defaultdict(list)
    for relative, entry in best.items():
        by_name_size[(name_of(relative), entry['size'])].append((relative, entry))
    migrated = {}
    for relative, path, info in current.values():
        exact = best_by_path.get(relative.casefold())
        entry = exact if exact and exact['size'] == info.st_size else None
        if entry is None:
            candidates = by_name_size.get((name_of(relative), info.st_size), [])
            if len(candidates) == 1:
                entry = candidates[0][1]
            elif candidates:
                selected = candidates[-1][1]
                if all(same(selected, candidate[1]) for candidate in candidates[:-1]):
                    entry = selected
        if entry is None:
            continue
        seconds, nanos = int(info.st_mtime), info.st_mtime_ns % 1_000_000_000
        stamp = f'{info.st_size}-{seconds}.{nanos:09d}'
        migrated[relative] = record_for_entry(entry, stamp)

    if migrated:
        try:
            with open(args.output, 'rb') as existing_file:
                old_cache = plistlib.load(existing_file)
            if old_cache.get('version') == 1 and isinstance(old_cache.get('files'), dict):
                old_cache['files'].update(migrated)
                migrated = old_cache['files']
        except (OSError, plistlib.InvalidFileException, AttributeError):
            pass
        os.makedirs(os.path.dirname(args.output), exist_ok=True)
        with open(args.output, 'wb') as output:
            plistlib.dump({'version': 1, 'files': migrated, 'source': best_path,
                           'source_matches': best_score}, output, fmt=plistlib.FMT_BINARY)
    print(f'matched {best_score} files by relative name and size; wrote {len(migrated)} scan records')
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, EOFError, UnicodeError, ValueError, struct.error) as error:
        print(f'Windows scan cache import failed: {error}', file=sys.stderr)
        raise SystemExit(1)
