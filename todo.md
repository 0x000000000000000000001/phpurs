# Plan d'optimisation `phpurs` — Vague 6 (généralité stricte, zéro overfitting)

**Baseline de départ (médianes 3 processus, PHP 8.5.4 JIT, 106/106 tests, `2026-12-06-phpurs-opt-full106.json`) :**
- **Total 106 tests :** `322.53 ms` (`/C = 13.82x`, `/JS = 1.29x`)
- **Ratios `/C` :** `μ = 63316.67x`, `Q₂ = 172.24x`, `Q₄ = 4031128.54x`, `G = 273.90x`
- **Ratios `/JS` :** `μ = 8.51x`, `Q₂ = 5.82x`, `Q₄ = 218.41x`, `G = 3.73x`

**Objectifs :**
- Passer **sous V8 Node.js (`< 250.63 ms`, `/JS < 1.00x`)** sur le total 106 tests.
- Réduire fortement la médiane (`Q₂/JS`, `Q₂/C`), la moyenne géométrique (`G/JS`, `G/C`), la moyenne (`μ/JS`, `μ/C`) et le pire cas (`Q₄/JS`).
- Chaque passe doit être **générale**, **préserver strictement la sémantique** (edge cases, aliasing, exceptions, repli), et être couverte par des **tests de régression généralisés**.

---

## Étape 1 — Singletons canoniques `Data.Ord` & chemins rapides `Data.Traversable`
- [x] **`phpurs-prelude/src/Data/Ord.php` :** retourner une instance canonique partagée depuis `ordIntImpl`/`ordNumberImpl`/`ordStringImpl`/`ordCharImpl`/`ordBooleanImpl` quand appelée avec `(LT::$instance, EQ::$instance, GT::$instance)`, afin que l'inlining de `mu` (`ordIntImpl(LT, EQ, GT)`) soit reconnu à l'identique de `$GLOBALS['Data_Ord_ordInt']->compare` (corrige `array/sort-descending-10000` `8.59 ms → 2.14 ms` et `array/st-splice-sort-5000` `4.17 ms → 1.11 ms`).
- [x] **`phpurs-arrays/src/Data/Array.php` & `Data/Array/ST.php` :** reconnaître le singleton canonique `ordInt` (et `ordNumber` sans NaN si exact) dans `sortByImpl` (déjà reconnu via identité `$GLOBALS['Data_Ord_ordInt']->compare` une fois le singleton canonique en place).
- [x] **`phpurs-foldable-traversable/src/Data/Traversable.php` :** chemins rapides généraux dans `traverseArrayImpl` pour les `Applicative` standards (`Maybe`, `Either`, `Effect`, `ST`, `Identity`) avec boucle plate sans arbre de closures, court-circuit `Nothing`/`Left`, et forwarding d'over-application (`traverse-maybe-fail-first-1000` `269.31 μs → 0.98 μs` ×275, `traverse-maybe-fail-last-1000` ×8.17, `traverse-effect-1000` ×9.22, `traverse-maybe-1000` ×2.49, `traverseWithIndex-10000` ×1.99).
- [x] Mesurer l'impact sur les 103 tests core+library (`208.09 ms → 192.68 ms`, `-15.41 ms`).

## Étape 2 — Primitives FFI `Data.String.CodeUnits` & `Data.String.Regex`
- [x] **`phpurs-strings/src/Data/String/{Unsafe,CodeUnits,CodePoints}.php` :**
  - Fast-path `$i === 0` dans `Unsafe.php` (supprime `mb_check_encoding` O(N²) dans `uncons`), préfixe ASCII `strspn` dans `CodeUnits.php`, `mb_substr`/`unpack UTF-32BE` dans `CodePoints.php`, usines curryfiées sans `phpurs_curry_fallback` (`cp-length-unicode-1000` ×12.16, `cp-take-unicode-1500` ×5.23, `indexOf-hit-10000` ×2.24, `uncons-countPrefix-1k` ×1.99).
  - `Simplify.purs` (`CU.length s == 0` → `s === ""`) + `Terms.purs` (fast-path ASCII `toCharCode`/`fromCharCode`).
- [x] **`phpurs-strings/src/Data/String/Regex.php` :**
  - Usines curryfiées 2-args avec construction directe `Data_Maybe_Just` dans `regexImpl`, `_match`, `_replaceBy`, `_search` (`regex-tokenize-1k` ×1.84, `regex-replace-fn-500` ×1.25, `parser/combinator-expr-100` ×1.22).
- [x] Mesurer l'impact sur tous les tests `string/*` et les 103 tests (`192.68 ms → 188.28 ms`, `-19.81 ms` cumulés).

## Étape 3 — Abaissement général de `tailRec` / `tailRecM` purs & élimination de closures
- [x] **`Phpurs/CodeGen/Expr/PureLoops.purs` + `Context.purs` + `Terms.purs` :**
  - Abaissement direct de `Control.Monad.Rec.Class.tailRec`, `monadRecEither.tailRecM`, `monadRecMaybe.tailRecM`, `monadRecIdentity.tailRecM` en boucles `goto` natives sans allocations `Loop`/`Done`/`Right`/`Just` ni appel de closure step par itération (`tailrec/tailRecM-either-10000` `1939 μs → 116 μs`, ×16.72).
  - Scalarisation générale des états de boucle records non-échappants (mise à jour parallèle via temporaires, zéro allocation `(object)[...]` par itération).
- [x] **`Phpurs/CodeGen/Expr/ArrayLoops.purs` + `Terms.purs` :**
  - Lowering natif des boucles `arrayMap`, `mapWithIndexArray`, `foldlArray`, `foldrArray`, `filterImpl`, `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`, `allImpl` et déforestation/fusion générale de pipelines (`foldlArray <<< mapWithIndexArray Tuple` avec scalarisation des `Tuple`, `foldlArray <<< arrayMap`, `foldlArray <<< filterImpl`, `arrayMap <<< arrayMap`, `composeImpl` léger 2/3-args).
- [x] Mesurer l'impact sur les 103 tests (`188.28 ms → 171.14 ms`, `-36.95 ms` cumulés ; `array/mapMaybe-10000` ×18.98, `array/zip-unzip-10000` ×11.29, `array/map-10000` ×10.54, `array/filter-10000` ×9.85).

## Étape 4 — Hot paths `Record`, `Data.Lazy`, `Data.Int`/`Data.Number`, `Foreign.Object`, `Data.Map`/`Data.List`
- [x] **Lot 6D-1 :** `Data.Int.fromStringAsImpl` sans regex/`base_convert`, `Data.Lazy` (`final class` + `force()` direct inliné), `Data.Number` intrinsics C/JIT + `Data.Int.toNumber`, `Data.Enum.charToEnum` ASCII, `Foreign.Object` (`size` O(1), `_foldM` fast-path pur, `ST.poke` inliné), `Data.Array.fromFoldableImpl` O(1) pour `Array` (SHA-256 mis à jour dans `ForeignTraversals.purs`), callbacks top-level `Var` dans `ArrayLoops.purs` (`171.14 ms → 158.47 ms`).
- [x] **Lot 6D-2 :** `public const TAG` zéro-coût sur les ADT (`Declarations.purs` + `Runtime.purs` + `Effect/Aff.php`), currying rapide arité 4 (`Printer/Expr.purs` + `Printer/Decl.purs`), `Data.Enum.enumFromTo` (`Int -> Array`/`List`), boucles single-pass `Data.List` (`listMap`, `filter`, `zipWith`, `foldableList.foldl`, fusion `listMap (filter)`) (`158.47 ms → 155.78 ms`).
- [x] **Lot 6D-3 :** `Data.Eq.eqArrayImpl` C-level `$xs === $ys`, intrinsics `Data.Array.ST` (`peekImpl`/`pokeImpl`/`pushImpl`/`lengthImpl`/`unsafeFreezeImpl`) & `Data.Array.indexImpl`/`unsafeIndexImpl`, `Data.Array.sortWith` (Schwartzian stable `array_multisort`), `Data.Array.nub`/`nubBy` (hash-set O(N)), `Data.Foldable.foldM` pour `Array` (`155.78 ms → 149.95 ms`, `-58.14 ms` cumulés).

## Étape 5 — Décodage `CoreFn` JSON (`JSON to Typed AST`)
- [x] **`purescript-backend-optimizer-phpurs/src/PureScript/Backend/Optimizer/CoreFn/Json.php` :**
  - Remplacé la résolution `typeTable` en point fixe O(N × profondeur) (`38.53 ms`, >40 % de références avant) par un DFS mémoïsé O(N) sur vecteurs compacts (`_cfn_tt_dfs`) avec repli exact sur le solveur point-fixe pour cycles/erreurs (`~7.7 ms`, ×5).
  - Introduit `_CfnCtx` (vecteurs compacts `$plainAnn`/`$ttJust`, cache `$modJust` + singletons primitifs `Just`, fast-path cache hit 4 lignes dans `_cfn_decode_expr`/`_cfn_decode_binder`), passant `decode` de `~70 ms → 29 ms` et `combined` devant `php-fficc` impératif (`89.2 ms` vs `114.5 ms` sous charge, `~79 ms` à vide, sous V8 `80.65 ms`).
- [x] Validé les empreintes SHA-256 exactes sur les 12 modules CoreFn (`diagnostics.py --suite JsonTypedAst --mode pure --processes 3`).

## Étape 6 — Tests, formatage et régressions généralisées
- [x] Ajouté des tests de régression généralisés dans `tests/codegen/direct/general-optimizations.mjs` pour toutes les nouvelles passes Vague 6 (`PureLoops`, `ArrayLoops`, `composeImpl`, `enumFromTo`, `Data.List`, `sortWith`, `nub`, `foldM`, intrinsics `Number`/`Enum`/`Lazy`/`ST`, `Simplify`, currying arité 4, parité tableaux clairsemés/`ArrayIterator`) + vérification directe des edge cases FFI PHP.
- [x] Validé `npm run format:check`, `npm run build` (0 warning), `npm run test:golden` (13/13), `npm run test:codegen` (179/179 verts).

## Étape 7 — Campagne finale 3 processus (106/106) et publication
- [x] Lancé la campagne gelée 3 processus validés (`measure.py` pour 103 core+library : `147.08 ms` = `64.74 ms` core + `82.34 ms` library ; `diagnostics.py --suite all --mode pure --processes 3` : `ArrayIndexing 9.56 ms`, `JsonDecoding 10.27 ms`, `JsonTypedAst 76.58 ms`).
- [x] Archivé le JSON complet dans `altbak.pub-phpurs/docs/benchmark-results/2026-12-07-phpurs-wave6-full106.json`.
- [x] Mis à jour `altbak.pub-phpurs/README.md` (`#### PHP`, colonne 1 `php-pure` uniquement : **Total `243.49 ms`**, **`/JS = 0.97x`**, **`/C = 10.44x`**, **`Q₂/JS = 1.68x`**, **`G/JS = 1.56x`**, **`μ/JS = 5.60x`**, **`Q₂/C = 77.16x`**, **`G/C = 114.41x`**) via `bin/benchmark/php_readme.py` et régénéré les 110 SVGs via `node bin/gen-readme-charts.mjs`.
- [x] Vérifié les 6 SVGs `core-php-*.svg` (`243.49 ms`, `10.44x`, `0.97x`) ; `phpurs/phpurs/docs/assets/bench-runtime-*.svg` sont des graphes 14-tests séparés laissés intacts.
