#!/usr/bin/env python3
"""Import Windows recognition.bin into the macOS analysis cache for one library."""
import argparse
import base64
import glob
import os
import plistlib
import struct
import sys
from collections import defaultdict

FILETIME_EPOCH_TICKS = 504911232000000000


class Reader:
    def __init__(self, stream):
        self.stream = stream

    def exact(self, count):
        value = self.stream.read(count)
        if len(value) != count:
            raise EOFError
        return value

    def i32(self):
        return struct.unpack('<i', self.exact(4))[0]

    def string(self):
        length = shift = 0
        for _ in range(5):
            byte = self.exact(1)[0]
            length |= (byte & 0x7f) << shift
            if byte < 0x80:
                return self.exact(length).decode('utf-8')
            shift += 7
        raise ValueError('bad .NET string length')

    def blob(self):
        length = self.i32()
        return None if length < 0 else self.exact(length)

    def float_map(self):
        count = self.i32()
        if count < 0:
            return None
        if count > 100_000:
            raise ValueError('bad .NET map length')
        result = {}
        for _ in range(count):
            key = self.string()
            result[key] = struct.unpack('<f', self.exact(4))[0]
        return result

    def entry(self):
        hash_value = struct.unpack('<Q', self.exact(8))[0] if self.exact(1)[0] else None
        faces, boxes = self.blob(), self.blob()
        people = self.i32()
        labels = self.float_map()
        objects = self.blob()
        nudity = self.float_map()
        text = self.string() if self.exact(1)[0] else None
        return {'hash': hash_value, 'faces': faces, 'boxes': boxes, 'people': people,
                'labels': labels, 'objects': objects, 'nudity': nudity, 'text': text}


def read_scan(path):
    entries = {}
    with open(path, 'rb') as stream:
        reader = Reader(stream)
        version = reader.i32()
        if version not in (2, 3):
            return entries
        while stream.tell() < os.fstat(stream.fileno()).st_size:
            relative = reader.string().replace('\\', '/')
            size, modified = struct.unpack('<qq', reader.exact(16))
            has_metadata = reader.exact(1)[0]
            if has_metadata:
                reader.exact(16)  # width, height, duration
                if reader.exact(1)[0]:
                    reader.exact(8)
                if reader.exact(1)[0]:
                    reader.exact(16)
            if reader.exact(1)[0]:
                reader.string()
            entries[relative.casefold()] = (size, modified)
    return entries


def portable_key(key):
    last = key.rfind('-')
    negative = last > 0 and key[last - 1] == '-'
    head = key[:last - 1 if negative else last].split('-')
    if len(head) == 2 and negative:
        # Older iCloud records have the beginning of their key cut off; keep their size/time
        # signature when it can be reconstructed. They are not needed for this library.
        return None
    if len(head) != 3:
        return None
    high, _file_index, low = map(int, head)
    stamp = int(key[last:]) & ((1 << 64) - 1)
    return ((high << 32) | (low >> 32), stamp & 0xffffffff)


def clip_vectors(blob):
    if blob is None or len(blob) == 0 or len(blob) % 1024:
        return None
    return [blob[offset:offset + 1024] for offset in range(0, len(blob), 1024)]


def as_signed_plist_integer(value):
    return value if value < (1 << 63) else value - (1 << 64)


def analysis_record(entry, relative, size):
    name = relative.rsplit('/', 1)[-1].casefold()
    key = f"windows|{base64.urlsafe_b64encode(relative.casefold().encode()).decode().rstrip('=')}|{size}"
    result = {'name': name, 'size': size, 'relative': relative.casefold()}
    if entry['labels'] is not None:
        result['l'] = entry['labels']
    if entry['hash'] is not None:
        result['h'] = as_signed_plist_integer(entry['hash'])
    if entry['faces'] is not None and len(entry['faces']) % 512 == 0:
        result['f'] = [entry['faces'][i:i + 512] for i in range(0, len(entry['faces']), 512)]
        boxes = entry['boxes'] or b''
        if len(boxes) % 16 == 0:
            flat = struct.unpack('<' + 'f' * (len(boxes) // 4), boxes) if boxes else ()
            result['b'] = [list(flat[i:i + 4]) for i in range(0, len(flat), 4)]
        result['p'] = entry['people']
    vectors = clip_vectors(entry['objects'])
    if vectors:
        result['kv'] = vectors
    if entry['nudity'] is not None:
        result['n'] = entry['nudity']
    if entry['text'] is not None:
        result['t'] = entry['text'].lower().replace('ё', 'е')
        result['te'] = False
    return key, result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--root', required=True)
    parser.add_argument('--support', required=True)
    parser.add_argument('--output', required=True)
    parser.add_argument('--compact-source')
    parser.add_argument('--recognition')
    args = parser.parse_args()
    root = os.path.realpath(args.root)
    current = {}
    for base, dirs, files in os.walk(root):
        dirs[:] = [d for d in dirs if not d.startswith('.')]
        for name in files:
            path = os.path.join(base, name)
            try:
                size = os.stat(path).st_size
            except OSError:
                continue
            relative = os.path.relpath(path, root).replace(os.sep, '/').casefold()
            current[relative] = size

    scan_files = glob.glob(os.path.join(args.support, 'scans', '*.bin'))
    best_scan, best_matches = {}, -1
    for path in scan_files:
        try:
            entries = read_scan(path)
        except (OSError, EOFError, UnicodeError, ValueError, struct.error):
            continue
        matches = sum(1 for relative, size in current.items()
                      if (entry := entries.get(relative)) is not None and entry[0] == size)
        if matches > best_matches:
            best_scan, best_matches = entries, matches
    if best_matches <= 0:
        print('no Windows scan cache matches this library', file=sys.stderr)
        return 2

    # First bind paths from Windows' scan cache to this library. Exact relative path wins;
    # moved files fall back to a unique filename-and-size match.
    source_by_name_size = defaultdict(list)
    for relative, (size, _modified) in best_scan.items():
        source_by_name_size[(relative.rsplit('/', 1)[-1], size)].append(relative)
    source_to_current = {}
    for relative, size in current.items():
        exact = best_scan.get(relative)
        if exact is not None and exact[0] == size:
            source_to_current[relative] = relative
            continue
        candidates = source_by_name_size.get((relative.rsplit('/', 1)[-1], size), [])
        if len(candidates) == 1:
            source_to_current[candidates[0]] = relative

    # Windows recognition keys retain size and a seven-minute FILETIME bucket, but not a name.
    # The companion ScanCache supplies the name. Refuse collisions rather than assign one photo's
    # recognition results to another photo with the same size and timestamp bucket.
    scan_by_signature = defaultdict(list)
    for relative, (size, modified) in best_scan.items():
        filetime = modified - FILETIME_EPOCH_TICKS
        if filetime >= 0:
            signature = (size, (filetime >> 32) & 0xffffffff)
            scan_by_signature[signature].append(relative.casefold())

    latest = {}
    source = args.recognition or os.path.join(args.support, 'recognition.bin')
    with open(source, 'rb') as stream:
        reader = Reader(stream)
        version = reader.i32()
        if version != 5:
            print(f'unsupported Windows recognition cache version {version}', file=sys.stderr)
            return 2
        while stream.tell() < os.fstat(stream.fileno()).st_size:
            record_start = stream.tell()
            key = reader.string()
            entry = reader.entry()
            signature = portable_key(key)
            if signature is not None:
                latest[key] = (signature, entry, stream.tell(), record_start)

    collisions = set()
    imported = {}
    by_signature = defaultdict(list)
    for key, (signature, entry, _end, _start) in latest.items():
        by_signature[signature].append((key, entry))
    kept = []
    for signature, matches in by_signature.items():
        candidates = scan_by_signature.get(signature, [])
        targets = {source_to_current[candidate] for candidate in candidates if candidate in source_to_current}
        # Retain every recognized record that belongs to this library, including the old
        # collisions whose filenames cannot be recovered from recognition.bin.
        if targets:
            kept.extend(key for key, _entry in matches)
        if len(targets) != 1:
            if targets:
                collisions.update(targets)
            continue
        relative = targets.pop()
        size = best_scan.get(relative, (None,))[0]
        if current.get(relative) != size:
            continue
        # Multiple Windows file IDs can represent copies of one file. Combine partial fields
        # in append order; later non-empty values win just like RecognitionStore.WithCopies.
        entry = matches[0][1].copy()
        for _key, other in matches[1:]:
            for field, value in other.items():
                if entry.get(field) is None and value is not None:
                    entry[field] = value
        key, record = analysis_record(entry, relative, size)
        imported[key] = record

    # Keep the existing Mac cache and only overlay fields that the Windows record actually has.
    existing = {}
    try:
        with open(args.output, 'rb') as stream:
            existing = plistlib.load(stream)
    except (OSError, plistlib.InvalidFileException, ValueError):
        pass
    records = existing if isinstance(existing, dict) else {}
    for key, record in imported.items():
        previous = records.get(key, {})
        previous.update(record)
        records[key] = previous
    os.makedirs(os.path.dirname(args.output), exist_ok=True)
    with open(args.output, 'wb') as stream:
        plistlib.dump(records, stream, fmt=plistlib.FMT_BINARY)
    if args.compact_source:
        # Keep a compact Windows-format cache for this one library as well. The original source
        # is untouched unless the temporary compact file has exactly the records we imported.
        compact = args.compact_source
        with open(source, 'rb') as original, open(compact, 'wb') as output:
            output.write(struct.pack('<i', 5))
            for key in kept:
                _, _entry, end, start = latest[key]
                original.seek(start)
                output.write(original.read(end - start))
    print(f'imported {len(imported)} recognition records; {len(collisions)} files have ambiguous Windows cache identities')
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, EOFError, UnicodeError, ValueError, struct.error) as error:
        print(f'Windows recognition cache import failed: {error}', file=sys.stderr)
        raise SystemExit(1)
