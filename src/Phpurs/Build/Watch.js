import { statSync } from 'node:fs';

const minPollMs = 50;

const stampOf = (p) => {
  try {
    const s = statSync(p);
    return `${s.mtimeMs}:${s.size}`;
  } catch {
    return '';
  }
};

export const waitForSourceChangeImpl = (paths) => (pollMs) => (_onError, onSuccess) => {
  const interval = Math.max(minPollMs, pollMs | 0);
  const base = paths.map(stampOf);
  let settled = false;
  const cleanup = () => {
    clearInterval(timer);
    process.removeListener('SIGINT', onSig);
    process.removeListener('SIGTERM', onSig);
  };
  const finish = (val) => {
    if (settled) return;
    settled = true;
    cleanup();
    onSuccess(val);
  };
  const onSig = () => finish(false);
  process.once('SIGINT', onSig);
  process.once('SIGTERM', onSig);
  const timer = setInterval(() => {
    for (let i = 0; i < paths.length; i++) {
      if (stampOf(paths[i]) !== base[i]) {
        finish(true);
        return;
      }
    }
  }, interval);
  return (_err, _onCancelErr, onCancelOk) => {
    settled = true;
    cleanup();
    onCancelOk();
  };
};
