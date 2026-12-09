import { statSync } from 'node:fs';

const minPollMs = 50;

export const waitForSourceChangeImpl = (paths) => (pollMs) => (_onError, onSuccess) => {
  const interval = Math.max(minPollMs, pollMs | 0);
  const snap = () =>
    paths.map((p) => {
      try {
        const s = statSync(p);
        return `${s.mtimeMs}:${s.size}`;
      } catch {
        return '';
      }
    });
  const base = snap();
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
    const cur = snap();
    for (let i = 0; i < cur.length; i++) {
      if (cur[i] !== base[i]) {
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
