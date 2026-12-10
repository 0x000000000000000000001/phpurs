// Golden case: a bundle prefixes the shared runtime and inlines the module.
import { call, demoModule, fn, int, litInt, nonRecGroups, renderBundle } from './_helpers.mjs';

export const name = 'bundle';

const main = fn('main', [], int, call('add', [litInt(1), litInt(2)]));
const module = demoModule({ bindings: nonRecGroups([main]) });

export function render() {
  return renderBundle(module);
}
