// Golden case: record construction, field access and update must print
// identically, including the fused update path.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Nothing } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import {
  demoModule,
  fn,
  int,
  intNum,
  litInt,
  local,
  nonRecGroups,
  renderModular,
} from './_helpers.mjs';

export const name = 'records';

const row = new T.Record(new T.Row([new Tuple('value', int)], Nothing.value));

const make = fn('make', [int], row, new S.Lit(new T.LitRecord([new T.Prop('value', local(0))])));
const read = fn('read', [row], int, new S.Accessor(local(0, row), new S.GetProp('value')));
const bump = fn(
  'bump',
  [row],
  row,
  new S.Update(local(0, row), [
    new T.Prop(
      'value',
      intNum(S.OpAdd.value, new S.Accessor(local(0, row), new S.GetProp('value')), litInt(1)),
    ),
  ]),
);

const module = demoModule({ bindings: nonRecGroups([make, read, bump]) });

export function render() {
  return renderModular(module);
}
