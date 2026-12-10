// Golden case: an ADT with a nullary and a single-field constructor round-trips
// through the nullable-constructor layout and prints byte-for-byte.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import {
  branch,
  call,
  demoModule,
  int,
  intOrd,
  litInt,
  local,
  nonRecGroups,
  q,
  renderModular,
  typed,
} from './_helpers.mjs';

export const name = 'nullable';

const tree = new T.ADT('Demo.Tree', ['Demo', 'Tree'], []);
const tag = (ctor, expression) => new S.PrimOp(new S.Op1(new S.OpIsTag(q(ctor)), expression));
const ctor = (ctorName, fields = []) =>
  new S.CtorSaturated(
    q(ctorName),
    T.SumType.value,
    'Tree',
    ctorName,
    fields.map((f, i) => new Tuple('value' + i, f)),
  );
const field = (ctorName, expression) =>
  new S.Accessor(
    expression,
    new S.GetCtorField(q(ctorName), T.SumType.value, 'Tree', ctorName, 'value0', 0),
  );
const fn = (identifier, type, body) =>
  new Tuple(identifier, typed(type, new S.Abs([new Tuple(new Just('x0'), 0)], typed(type, body))));

const make = fn(
  'make',
  new T.Func([int], tree),
  branch(intOrd(S.OpGt.value, local(0), litInt(-1)), ctor('Box', [local(0)]), ctor('Empty')),
);
const read = fn(
  'read',
  new T.Func([tree], int),
  branch(
    tag('Empty', local(0, tree)),
    litInt(-1),
    branch(tag('Box', local(0, tree)), field('Box', local(0, tree)), new S.Fail('unreachable')),
  ),
);
const score = fn(
  'score',
  new T.Func([int], int),
  call('read', [typed(tree, call('make', [local(0)]))]),
);

const module = demoModule({
  bindings: nonRecGroups([new Tuple('Empty', ctor('Empty')), make, read, score]),
  dataDecls: [
    {
      name: 'Tree',
      vars: [],
      constructors: [
        { name: 'Empty', fields: [] },
        { name: 'Box', fields: [int] },
      ],
    },
  ],
});

export function render() {
  return renderModular(module);
}
