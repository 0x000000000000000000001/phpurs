// Handwritten FFI for Phpurs.Frontend.MuHost.Perf (Node.js host fallback).

const CODEPOINT_CHUNK = 8192;
const DECIMAL_NUMBER_RE = /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/;
const HEX_INT_RE = /^[+-]?[0-9a-fA-F]+$/;

export const newNativePtrMemo = (_cap) => new Map();
export const nativePtrMemoApply = (m) => (f) => (v) => {
  if (m.has(v)) return m.get(v);
  const r = f(v);
  m.set(v, r);
  return r;
};

export const newNativeStrInterner = (_cap) => new Map();
export const nativeStrIntern = (m) => (s) => {
  const hit = m.get(s);
  if (hit !== undefined) return hit;
  const id = '#' + m.size;
  m.set(s, id);
  return id;
};

export const joinStrings = (sep) => (xs) => xs.join(sep);
export const joinInts = (sep) => (xs) => xs.join(sep);
export const escapeJsonString = (s) => JSON.stringify(s).slice(1, -1);
export const escapeLine = (s) =>
  s.replace(/\\/g, '\\\\').replace(/\n/g, '\\n').replace(/\r/g, '\\r').replace(/\t/g, '\\t');

export const unescapeLine = (s) => {
  if (!s.includes('\\')) return s;
  let out = '';
  for (let i = 0; i < s.length; i++) {
    if (s[i] === '\\' && i + 1 < s.length) {
      i++;
      const c = s[i];
      if (c === 'n') out += '\n';
      else if (c === 'r') out += '\r';
      else if (c === 't') out += '\t';
      else if (c === '\\') out += '\\';
      else out += '\\' + c;
    } else {
      out += s[i];
    }
  }
  return out;
};

export const splitLines = (s) => s.split('\n');

export const parseNumberImpl = (s) => {
  if (!DECIMAL_NUMBER_RE.test(s)) return { ok: false, value: 0 };
  const v = Number(s);
  return Number.isFinite(v) ? { ok: true, value: v } : { ok: false, value: 0 };
};

export const parseHexIntImpl = (s) => {
  if (!HEX_INT_RE.test(s)) return { ok: false, value: 0 };
  const v = Number.parseInt(s, 16);
  return Number.isSafeInteger(v) ? { ok: true, value: v } : { ok: false, value: 0 };
};

export const charFromCode = (c) => String.fromCodePoint(c);

export const newNativeCodePoints = (s) => {
  const cps = Array.from(s, (ch) => ch.codePointAt(0));
  return { s, cps, isBmp: s.length === cps.length };
};

export const nativeCodePointsArray = (ncp) => ncp.cps;

export const codePointsToString = (cps) => {
  const n = cps.length;
  if (n === 0) return '';
  if (n <= CODEPOINT_CHUNK) return String.fromCodePoint(...cps);
  let out = '';
  for (let i = 0; i < n; i += CODEPOINT_CHUNK) {
    out += String.fromCodePoint(...cps.slice(i, i + CODEPOINT_CHUNK));
  }
  return out;
};

export const nativeCodePointsSlice = (ncp) => (start) => (end) => {
  const s = Math.max(0, start);
  const e = Math.min(ncp.cps.length, end);
  if (s >= e) return '';
  if (ncp.isBmp) return ncp.s.slice(s, e);
  return codePointsToString(ncp.cps.slice(s, e));
};

export const isUnicodeLower = (cp) => /\p{Ll}|\p{Lm}|\p{Lo}/u.test(String.fromCodePoint(cp));
export const isUnicodeUpper = (cp) => /\p{Lu}|\p{Lt}/u.test(String.fromCodePoint(cp));
export const isUnicodeOp = (cp) => /\p{S}|\p{P}/u.test(String.fromCodePoint(cp));
