export const cliArgs = () => process.argv.slice(2);

export const exitFailure = () => {
  process.exit(1);
};

export const exitSuccess = () => {};

// Packaged JS builds supply Toolchain explicitly via mainWithToolchain.
export const nativeHostIdentity = () => '';
