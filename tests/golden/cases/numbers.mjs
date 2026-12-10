// Golden case: Int and Number literal formatting.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { demoModule, int, nonRecGroups, renderModular, typed } from './_helpers.mjs';

export const name = 'numbers';

const intBinding = (bindingName, value) =>
  new Tuple(bindingName, typed(int, new S.Lit(new T.LitInt(value))));
const numberBinding = (bindingName, value) =>
  new Tuple(bindingName, typed(T.Number.value, new S.Lit(new T.LitNumber(value))));

const bindings = [
  intBinding('zero', 0),
  intBinding('negativeInt', -42),
  intBinding('maxInt', 2147483647),
  numberBinding('half', 1.5),
  numberBinding('negative', -0.25),
  numberBinding('whole', 2.0),
  numberBinding('small', 0.000001),
];

const module = demoModule({ bindings: nonRecGroups(bindings) });

export function render() {
  return renderModular(module);
}
