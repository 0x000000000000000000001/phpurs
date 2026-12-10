// Golden case: ADT constructors, tag tests and branches must print identically.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import {
  branch,
  call,
  demoModule,
  fn,
  int,
  intOrd,
  litInt,
  local,
  nonRecGroups,
  q,
  renderModular,
  typed,
} from './_helpers.mjs';

export const name = 'adt';

const color = new T.ADT('Demo.Color', ['Demo', 'Color'], []);
const constructor = (tag) => new S.CtorSaturated(q(tag), T.SumType.value, 'Color', tag, []);

const choose = fn(
  'choose',
  [int],
  color,
  branch(intOrd(S.OpGt.value, local(0), litInt(0)), constructor('Red'), constructor('Blue')),
);
const read = fn(
  'read',
  [color],
  int,
  branch(new S.PrimOp(new S.Op1(new S.OpIsTag(q('Red')), local(0, color))), litInt(1), litInt(2)),
);
const score = fn('score', [int], int, call('read', [typed(color, call('choose', [local(0)]))]));

const module = demoModule({
  bindings: nonRecGroups([choose, read, score]),
  dataDecls: [
    {
      name: 'Color',
      vars: [],
      constructors: [
        { name: 'Red', fields: [] },
        { name: 'Blue', fields: [] },
      ],
    },
  ],
});

export function render() {
  return renderModular(module);
}
