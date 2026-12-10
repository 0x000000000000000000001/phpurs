// Golden case: literal alternatives become a PHP switch, other branches stay
// as if statements.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import {
  demoModule,
  fn,
  int,
  intOrd,
  local,
  nonRecGroups,
  renderModular,
  typedLitInt,
} from './_helpers.mjs';

export const name = 'branches';

const multiBranch = (cases, fallback) =>
  new S.Branch(
    cases.map(([condition, body]) => new S.Pair(condition, body)),
    fallback,
  );

const classify = fn(
  'classify',
  [int],
  int,
  multiBranch(
    [
      [intOrd(S.OpEq.value, local(0), typedLitInt(0)), typedLitInt(10)],
      [intOrd(S.OpEq.value, local(0), typedLitInt(1)), typedLitInt(20)],
    ],
    typedLitInt(30),
  ),
);
const sign = fn(
  'sign',
  [int],
  int,
  multiBranch([[intOrd(S.OpGt.value, local(0), typedLitInt(0)), typedLitInt(1)]], typedLitInt(-1)),
);

const module = demoModule({ bindings: nonRecGroups([classify, sign]) });

export function render() {
  return renderModular(module);
}
