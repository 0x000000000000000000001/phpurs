export const rawLen = (s) => s.length;

export const rawCodeAt = (s) => (i) => (i >= 0 && i < s.length ? s.charCodeAt(i) : -1);

export const rawIndexOfByte = (s) => (needle) => (start) => {
  const st = start < 0 ? 0 : start;
  if (st >= s.length || needle < 0 || needle > 255) return -1;
  return s.indexOf(String.fromCharCode(needle), st);
};

export const rawSlice = (s) => (start) => (end) => {
  const a = start < 0 ? 0 : start;
  const b = end > s.length ? s.length : end;
  return a >= b ? '' : s.slice(a, b);
};
