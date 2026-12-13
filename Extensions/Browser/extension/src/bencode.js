/**
 * Bounded-depth bencode parser, .torrent validator, and SHA-1 infoHash calculator.
 * Never logs or exposes announce / announce-list URLs.
 */

export const MAX_TORRENT_BYTES = 16 * 1024 * 1024;
export const MAX_BENCODE_DEPTH = 64;

const utf8Decoder = new TextDecoder("utf-8", { fatal: false });
const asciiDecoder = new TextDecoder("latin1");

function startsWithHtmlMarker(bytes) {
  let i = 0;
  while (i < bytes.length && i < 64 && (bytes[i] === 0x20 || bytes[i] === 0x09 || bytes[i] === 0x0a || bytes[i] === 0x0d)) {
    i += 1;
  }
  const head = asciiDecoder.decode(bytes.subarray(i, Math.min(bytes.length, i + 32))).toLowerCase();
  return head.startsWith("<!doctype") || head.startsWith("<html") || head.startsWith("<?xml");
}

function decodeNode(bytes, state, depth) {
  if (depth > MAX_BENCODE_DEPTH) {
    throw new Error(`Bencode nesting depth exceeds ${MAX_BENCODE_DEPTH}`);
  }
  if (state.offset >= bytes.length) {
    throw new Error("Unexpected end of bencode data");
  }

  const marker = bytes[state.offset];

  // Integer: i<num>e
  if (marker === 0x69) {
    state.offset += 1;
    const endIdx = bytes.indexOf(0x65, state.offset);
    if (endIdx === -1) {
      throw new Error("Unterminated bencode integer");
    }
    const rawNum = asciiDecoder.decode(bytes.subarray(state.offset, endIdx));
    if (!/^-?(?:0|[1-9]\d*)$/.test(rawNum)) {
      throw new Error("Invalid bencode integer");
    }
    state.offset = endIdx + 1;
    const num = Number(rawNum);
    if (!Number.isSafeInteger(num)) {
      return rawNum;
    }
    return num;
  }

  // List: l...e
  if (marker === 0x6c) {
    state.offset += 1;
    const items = [];
    while (state.offset < bytes.length && bytes[state.offset] !== 0x65) {
      items.push(decodeNode(bytes, state, depth + 1));
    }
    if (state.offset >= bytes.length || bytes[state.offset] !== 0x65) {
      throw new Error("Unterminated bencode list");
    }
    state.offset += 1;
    return items;
  }

  // Dictionary: d...e
  if (marker === 0x64) {
    state.offset += 1;
    const dict = new Map();
    while (state.offset < bytes.length && bytes[state.offset] !== 0x65) {
      const keyBytes = decodeByteString(bytes, state);
      const key = utf8Decoder.decode(keyBytes);
      const valueStart = state.offset;
      const value = decodeNode(bytes, state, depth + 1);
      const valueEnd = state.offset;
      if (depth === 0 && key === "info") {
        state.infoStart = valueStart;
        state.infoEnd = valueEnd;
      }
      dict.set(key, value);
    }
    if (state.offset >= bytes.length || bytes[state.offset] !== 0x65) {
      throw new Error("Unterminated bencode dictionary");
    }
    state.offset += 1;
    return dict;
  }

  // Byte string: <len>:<bytes>
  if (marker >= 0x30 && marker <= 0x39) {
    return decodeByteString(bytes, state);
  }

  throw new Error("Invalid bencode token");
}

function decodeByteString(bytes, state) {
  const colonIdx = bytes.indexOf(0x3a, state.offset);
  if (colonIdx === -1) {
    throw new Error("Malformed bencode string length");
  }
  const lenText = asciiDecoder.decode(bytes.subarray(state.offset, colonIdx));
  if (!/^(?:0|[1-9]\d*)$/.test(lenText)) {
    throw new Error("Invalid bencode string length");
  }
  const len = Number(lenText);
  if (!Number.isSafeInteger(len) || len < 0) {
    throw new Error("Bencode string length out of range");
  }
  const start = colonIdx + 1;
  const end = start + len;
  if (end > bytes.length) {
    throw new Error("Truncated bencode string");
  }
  state.offset = end;
  return bytes.subarray(start, end);
}

/**
 * Parse and validate a .torrent payload.
 * Returns { name, isPrivate, totalLength, infoRange: { start, end } }.
 */
export function parseTorrentMetadata(uint8Array) {
  if (!(uint8Array instanceof Uint8Array)) {
    throw new Error("Expected Uint8Array for torrent data");
  }
  if (uint8Array.length === 0) {
    throw new Error("Empty torrent payload");
  }
  if (uint8Array.length > MAX_TORRENT_BYTES) {
    throw new Error(`Torrent payload exceeds ${MAX_TORRENT_BYTES} bytes`);
  }
  if (startsWithHtmlMarker(uint8Array)) {
    throw new Error("Response is HTML rather than a valid .torrent file — check tracker login");
  }
  if (uint8Array[0] !== 0x64) {
    throw new Error("Invalid .torrent file: root must be a bencode dictionary");
  }

  const state = { offset: 0, infoStart: -1, infoEnd: -1 };
  const root = decodeNode(uint8Array, state, 0);
  if (!(root instanceof Map) || state.offset !== uint8Array.length) {
    throw new Error("Invalid .torrent file: trailing or malformed bencode data");
  }

  const info = root.get("info");
  if (!(info instanceof Map) || state.infoStart < 0 || state.infoEnd <= state.infoStart) {
    throw new Error("Invalid .torrent file: missing info dictionary");
  }

  const rawName = info.get("name.utf-8") ?? info.get("name");
  const name = rawName instanceof Uint8Array ? utf8Decoder.decode(rawName) : "";
  const isPrivate = info.get("private") === 1;

  let totalLength = 0;
  const singleLength = info.get("length");
  if (typeof singleLength === "number" && singleLength >= 0) {
    totalLength = singleLength;
  } else {
    const files = info.get("files");
    if (Array.isArray(files)) {
      for (const fileEntry of files) {
        if (fileEntry instanceof Map) {
          const fileLen = fileEntry.get("length");
          if (typeof fileLen === "number" && fileLen >= 0) {
            totalLength += fileLen;
          }
        }
      }
    }
  }

  return {
    name,
    isPrivate,
    totalLength,
    infoRange: { start: state.infoStart, end: state.infoEnd },
  };
}

/**
 * Compute lowercase 40-char SHA-1 infoHash hex from valid .torrent bytes.
 */
export async function computeInfoHashHex(uint8Array) {
  const meta = parseTorrentMetadata(uint8Array);
  const infoSlice = uint8Array.subarray(meta.infoRange.start, meta.infoRange.end);
  const copy = new Uint8Array(infoSlice.byteLength);
  copy.set(infoSlice);
  const digest = await globalThis.crypto.subtle.digest("SHA-1", copy);
  const hashBytes = new Uint8Array(digest);
  let hex = "";
  for (let i = 0; i < hashBytes.length; i += 1) {
    hex += hashBytes[i].toString(16).padStart(2, "0");
  }
  return hex;
}

/**
 * Chunked Uint8Array -> Base64 encoder (avoids call-stack overflow on large buffers).
 */
export function bytesToBase64(uint8Array) {
  const chunkSize = 0x8000;
  const parts = [];
  for (let i = 0; i < uint8Array.length; i += chunkSize) {
    const chunk = uint8Array.subarray(i, Math.min(i + chunkSize, uint8Array.length));
    parts.push(String.fromCharCode(...chunk));
  }
  return btoa(parts.join(""));
}

export function base64ToBytes(base64Str) {
  const binary = atob(base64Str);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}
