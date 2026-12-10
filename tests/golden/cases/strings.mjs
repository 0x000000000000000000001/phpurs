// Golden case: PHP string escaping and character literals.
import * as S from '../../../output/PureScript.Backend.Optimizer.Syntax/index.js';
import * as T from '../../../output/PureScript.Backend.Optimizer.CoreFn/index.js';
import { Just } from '../../../output/Data.Maybe/index.js';
import { Tuple } from '../../../output/Data.Tuple/index.js';
import { demoModule, nonRecGroups, renderModular, typed } from './_helpers.mjs';

export const name = 'strings';

const text = 'quote " backslash \\ dollar $var newline \n tab \t single \' end';
const bindings = [
  new Tuple('text', typed(T.String.value, new S.Lit(new T.LitString(text)))),
  new Tuple('letter', typed(T.Char.value, new S.Lit(new T.LitChar('é')))),
  new Tuple(
    'echo',
    typed(
      new T.Func([T.String.value], T.String.value),
      new S.Abs(
        [new Tuple(new Just('value'), 0)],
        typed(T.String.value, new S.Local(new Just('value'), 0)),
      ),
    ),
  ),
];

const module = demoModule({ bindings: nonRecGroups(bindings) });

export function render() {
  return renderModular(module);
}
