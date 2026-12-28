// Node.js fallback stubs for Phpurs.Build.DaemonHost (persistent daemon requires phpurs-native).
export const isDaemonSupported = false;

export const daemonEnvEnabled = () => false;

export const isInteractiveStderr = () => false;

export const exitProcessArena = () => {};

export const currentWorkingDir = () => process.cwd();

export const defaultSocketPath = () => '/tmp/phpurs-daemon.sock';

export const daemonStart = () => () => ({
  ok: false,
  alreadyRunning: false,
  message: 'phpurs daemon requires the native phpurs-native binary',
});

export const daemonStop = () => () => ({
  ok: false,
  wasRunning: false,
  message: 'phpurs daemon requires the native phpurs-native binary',
});

export const daemonStatus = () => () => ({
  running: false,
  message: 'phpurs daemon requires the native phpurs-native binary',
});

export const daemonClientBuild = () => () => () => ({
  fallback: true,
  exitCode: 0,
});

export const daemonBind = () => () => ({
  ok: false,
  error: 'phpurs daemon requires the native phpurs-native binary',
  server: null,
});

export const daemonAccept = () => () => ({
  kind: 'eof',
  cwd: '',
  args: [],
  conn: null,
});

export const daemonReplyStatus = () => () => () => () => {};
export const daemonReplyStop = () => () => {};
export const daemonReplyBuild = () => () => () => () => () => {};
export const daemonCloseServer = () => () => {};

export const runCapturedInDirImpl = () => (action) => () => ({
  exitCode: action()(),
  stdout: '',
  stderr: '',
});

export const runDetachedImpl = (action) => () => {
  action()();
};

export const newLatch = () => ({});
export const signalLatch = () => () => () => () => {};
export const waitLatch = () => () => ({ ok: true, error: '' });
export const exitWithCode = (code) => () => {
  process.exit(code);
};
