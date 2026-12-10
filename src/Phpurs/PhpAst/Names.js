const escapeCommon = (s, escapeUpper) => {
  let out = '';
  let last = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    let rep = null;
    if (escapeUpper && c >= 'A' && c <= 'Z') rep = 'maj' + c;
    else if (c === "'") rep = '__prime__';
    else if (c === '"') rep = 'dquote';
    else if (c === '$') rep = 'dollar';
    else if (c === '\\') rep = 'bslash';
    else if (c === '/') rep = 'slash';
    if (rep !== null) {
      out += s.slice(last, i) + rep;
      last = i + 1;
    }
  }
  return last === 0 ? s : out + s.slice(last);
};

export const safeName = (s) => escapeCommon(s, false);

export const safeFuncName = (s) => escapeCommon(s, true);
