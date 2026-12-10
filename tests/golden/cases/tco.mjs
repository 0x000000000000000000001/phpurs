// Golden case: a self-recursive tail call must print the TCO loop protocol.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import {
  branch,
  call,
  demoModule,
  fn,
  int,
  intNum,
  intOrd,
  litInt,
  local,
  renderModular,
} from './_helpers.mjs';

export const name = 'tco';

const loop = fn(
  'loop',
  [int],
  int,
  branch(
    intOrd(S.OpGt.value, local(0), litInt(0)),
    call('loop', [intNum(S.OpSubtract.value, local(0), litInt(1))]),
    litInt(0),
  ),
);

const module = demoModule({
  bindings: [{ recursive: true, bindings: [loop] }],
});

export function render() {
  return renderModular(module);
}
