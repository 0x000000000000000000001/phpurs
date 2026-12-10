import { createHash } from 'node:crypto';

export const fingerprintBytesImpl = (bytes) => createHash('sha256').update(bytes).digest('hex');
