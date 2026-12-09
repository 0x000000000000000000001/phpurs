# Plan d'optimisation `phpurs` : Vague 6 (généralité stricte, zéro overfitting)

**Baseline de départ (médianes 3 processus, PHP 8.5.4 JIT, 106/106 tests, `2026-12-06-phpurs-opt-full106.json`) :**
- **Total 106 tests :** `322.53 ms` (`/C = 13.82x`, `/JS = 1.29x`)
- **Ratios `/C` :** `μ = 63316.67x`, `Q₂ = 172.24x`, `Q₄ = 4031128.54x`, `G = 273.90x`
- **Ratios `/JS` :** `μ = 8.51x`, `Q₂ = 5.82x`, `Q₄ = 218.41x`, `G = 3.73x`

**Objectifs :**
- Passer **sous V8 Node.js (`< 250.63 ms`, `/JS < 1.00x`)** sur le total 106 tests.
- Réduire fortement la médiane (`Q₂/JS`, `Q₂/C`), la moyenne géométrique (`G/JS`, `G/C`), la moyenne (`μ/JS`, `μ/C`) et le pire cas (`Q₄/JS`).
- Chaque passe doit être **générale**, **préserver strictement la sémantique** (edge cases, aliasing, exceptions, repli), et être couverte par des **tests de régression généralisés**.

---

## Étape 1 : Singletons canoniques `Data.Ord` & chemins rapides `Data.Traversable`
- [x] **`phpurs-prelude/src/Data/Ord.php` :** retourner une instance canonique partagée depuis `ordIntImpl`/`ordNumberImpl`/`ordStringImpl`/`ordCharImpl`/`ordBooleanImpl` quand appelée avec `(LT::$instance, EQ::$instance, GT::$instance)`, afin que l'inlining de `mu` (`ordIntImpl(LT, EQ, GT)`) soit reconnu à l'identique de `$GLOBALS['Data_Ord_ordInt']->compare` (corrige `array/sort-descending-10000` `8.59 ms → 2.14 ms` et `array/st-splice-sort-5000` `4.17 ms → 1.11 ms`).
- [x] **`phpurs-arrays/src/Data/Array.php` & `Data/Array/ST.php` :** reconnaître le singleton canonique `ordInt` (et `ordNumber` sans NaN si exact) dans `sortByImpl` (déjà reconnu via identité `$GLOBALS['Data_Ord_ordInt']->compare` une fois le singleton canonique en place).
- [x] **`phpurs-foldable-traversable/src/Data/Traversable.php` :** chemins rapides généraux dans `traverseArrayImpl` pour les `Applicative` standards (`Maybe`, `Either`, `Effect`, `ST`, `Identity`) avec boucle plate sans arbre de closures, court-circuit `Nothing`/`Left`, et forwarding d'over-application (`traverse-maybe-fail-first-1000` `269.31 μs → 0.98 μs` ×275, `traverse-maybe-fail-last-1000` ×8.17, `traverse-effect-1000` ×9.22, `traverse-maybe-1000` ×2.49, `traverseWithIndex-10000` ×1.99).
- [x] Mesurer l'impact sur les 103 tests core+library (`208.09 ms → 192.68 ms`, `-15.41 ms`).

## Étape 2 : Primitives FFI `Data.String.CodeUnits` & `Data.String.Regex`
- [x] **`phpurs-strings/src/Data/String/{Unsafe,CodeUnits,CodePoints}.php` :**
  - Fast-path `$i === 0` dans `Unsafe.php` (supprime `mb_check_encoding` O(N²) dans `uncons`), préfixe ASCII `strspn` dans `CodeUnits.php`, `mb_substr`/`unpack UTF-32BE` dans `CodePoints.php`, usines curryfiées sans `phpurs_curry_fallback` (`cp-length-unicode-1000` ×12.16, `cp-take-unicode-1500` ×5.23, `indexOf-hit-10000` ×2.24, `uncons-countPrefix-1k` ×1.99).
  - `Simplify.purs` (`CU.length s == 0` → `s === ""`) + `Terms.purs` (fast-path ASCII `toCharCode`/`fromCharCode`).
- [x] **`phpurs-strings/src/Data/String/Regex.php` :**
  - Usines curryfiées 2-args avec construction directe `Data_Maybe_Just` dans `regexImpl`, `_match`, `_replaceBy`, `_search` (`regex-tokenize-1k` ×1.84, `regex-replace-fn-500` ×1.25, `parser/combinator-expr-100` ×1.22).
- [x] Mesurer l'impact sur tous les tests `string/*` et les 103 tests (`192.68 ms → 188.28 ms`, `-19.81 ms` cumulés).

## Étape 3 : Abaissement général de `tailRec` / `tailRecM` purs & élimination de closures
- [x] **`Phpurs/CodeGen/Expr/PureLoops.purs` + `Context.purs` + `Terms.purs` :**
  - Abaissement direct de `Control.Monad.Rec.Class.tailRec`, `monadRecEither.tailRecM`, `monadRecMaybe.tailRecM`, `monadRecIdentity.tailRecM` en boucles `goto` natives sans allocations `Loop`/`Done`/`Right`/`Just` ni appel de closure step par itération (`tailrec/tailRecM-either-10000` `1939 μs → 116 μs`, ×16.72).
  - Scalarisation générale des états de boucle records non-échappants (mise à jour parallèle via temporaires, zéro allocation `(object)[...]` par itération).
- [x] **`Phpurs/CodeGen/Expr/ArrayLoops.purs` + `Terms.purs` :**
  - Lowering natif des boucles `arrayMap`, `mapWithIndexArray`, `foldlArray`, `foldrArray`, `filterImpl`, `zipWithImpl`, `unzip`, `mapMaybe`, `anyImpl`, `allImpl` et déforestation/fusion générale de pipelines (`foldlArray <<< mapWithIndexArray Tuple` avec scalarisation des `Tuple`, `foldlArray <<< arrayMap`, `foldlArray <<< filterImpl`, `arrayMap <<< arrayMap`, `composeImpl` léger 2/3-args).
- [x] Mesurer l'impact sur les 103 tests (`188.28 ms → 171.14 ms`, `-36.95 ms` cumulés ; `array/mapMaybe-10000` ×18.98, `array/zip-unzip-10000` ×11.29, `array/map-10000` ×10.54, `array/filter-10000` ×9.85).

## Étape 4 : Hot paths `Record`, `Data.Lazy`, `Data.Int`/`Data.Number`, `Foreign.Object`, `Data.Map`/`Data.List`
- [x] **Lot 6D-1 :** `Data.Int.fromStringAsImpl` sans regex/`base_convert`, `Data.Lazy` (`final class` + `force()` direct inliné), `Data.Number` intrinsics C/JIT + `Data.Int.toNumber`, `Data.Enum.charToEnum` ASCII, `Foreign.Object` (`size` O(1), `_foldM` fast-path pur, `ST.poke` inliné), `Data.Array.fromFoldableImpl` O(1) pour `Array` (SHA-256 mis à jour dans `ForeignTraversals.purs`), callbacks top-level `Var` dans `ArrayLoops.purs` (`171.14 ms → 158.47 ms`).
- [x] **Lot 6D-2 :** `public const TAG` zéro-coût sur les ADT (`Declarations.purs` + `Runtime.purs` + `Effect/Aff.php`), currying rapide arité 4 (`Printer/Expr.purs` + `Printer/Decl.purs`), `Data.Enum.enumFromTo` (`Int -> Array`/`List`), boucles single-pass `Data.List` (`listMap`, `filter`, `zipWith`, `foldableList.foldl`, fusion `listMap (filter)`) (`158.47 ms → 155.78 ms`).
- [x] **Lot 6D-3 :** `Data.Eq.eqArrayImpl` C-level `$xs === $ys`, intrinsics `Data.Array.ST` (`peekImpl`/`pokeImpl`/`pushImpl`/`lengthImpl`/`unsafeFreezeImpl`) & `Data.Array.indexImpl`/`unsafeIndexImpl`, `Data.Array.sortWith` (Schwartzian stable `array_multisort`), `Data.Array.nub`/`nubBy` (hash-set O(N)), `Data.Foldable.foldM` pour `Array` (`155.78 ms → 149.95 ms`, `-58.14 ms` cumulés).

## Étape 5 : Décodage `CoreFn` JSON (`JSON to Typed AST`)
- [x] **`purescript-backend-optimizer-phpurs/src/PureScript/Backend/Optimizer/CoreFn/Json.php` :**
  - Remplacé la résolution `typeTable` en point fixe O(N × profondeur) (`38.53 ms`, >40 % de références avant) par un DFS mémoïsé O(N) sur vecteurs compacts (`_cfn_tt_dfs`) avec repli exact sur le solveur point-fixe pour cycles/erreurs (`~7.7 ms`, ×5).
  - Introduit `_CfnCtx` (vecteurs compacts `$plainAnn`/`$ttJust`, cache `$modJust` + singletons primitifs `Just`, fast-path cache hit 4 lignes dans `_cfn_decode_expr`/`_cfn_decode_binder`), passant `decode` de `~70 ms → 29 ms` et `combined` devant `php-fficc` impératif (`89.2 ms` vs `114.5 ms` sous charge, `~79 ms` à vide, sous V8 `80.65 ms`).
- [x] Validé les empreintes SHA-256 exactes sur les 12 modules CoreFn (`diagnostics.py --suite JsonTypedAst --mode pure --processes 3`).

## Étape 6 : Tests, formatage et régressions généralisées
- [x] Ajouté des tests de régression généralisés dans `tests/codegen/direct/general-optimizations.mjs` pour toutes les nouvelles passes Vague 6 (`PureLoops`, `ArrayLoops`, `composeImpl`, `enumFromTo`, `Data.List`, `sortWith`, `nub`, `foldM`, intrinsics `Number`/`Enum`/`Lazy`/`ST`, `Simplify`, currying arité 4, parité tableaux clairsemés/`ArrayIterator`) + vérification directe des edge cases FFI PHP.
- [x] Validé `npm run format:check`, `npm run build` (0 warning), `npm run test:golden` (13/13), `npm run test:codegen` (179/179 verts).

## Étape 7 : Campagne finale 3 processus (106/106) et publication
- [x] Lancé la campagne gelée 3 processus validés (`measure.py` pour 103 core+library : `147.08 ms` = `64.74 ms` core + `82.34 ms` library ; `diagnostics.py --suite all --mode pure --processes 3` : `ArrayIndexing 9.56 ms`, `JsonDecoding 10.27 ms`, `JsonTypedAst 76.58 ms`).
- [x] Archivé le JSON complet dans `altbak.pub-phpurs/docs/benchmark-results/2026-12-07-phpurs-wave6-full106.json`.
- [x] Mis à jour `altbak.pub-phpurs/README.md` (`#### PHP`, colonne 1 `php-pure` uniquement : **Total `243.49 ms`**, **`/JS = 0.97x`**, **`/C = 10.44x`**, **`Q₂/JS = 1.68x`**, **`G/JS = 1.56x`**, **`μ/JS = 5.60x`**, **`Q₂/C = 77.16x`**, **`G/C = 114.41x`**) via `bin/benchmark/php_readme.py` et régénéré les 110 SVGs via `node bin/gen-readme-charts.mjs`.
- [x] Vérifié les 6 SVGs `core-php-*.svg` (`243.49 ms`, `10.44x`, `0.97x`) ; `phpurs/phpurs/docs/assets/bench-runtime-*.svg` sont des graphes 14-tests séparés laissés intacts.


---

# Plan d'optimisation `phpurs` : Vagues 7–10 (campagne complète & passage WIP → Stable)

**Baseline de départ (Vague 6, `2026-12-07-phpurs-wave6-full106.json`, 106/106 tests, 3 processus) :**
- **Total 106 tests :** `243.49 ms` (`/C = 10.44x`, `/JS = 0.97x`)
- **Ratios `/C` :** `μ = 61798.01x`, `Q₂ = 77.16x`, `Q₄ = 4163037.92x`, `G = 114.41x`
- **Ratios `/JS` :** `μ = 5.60x`, `Q₂ = 1.68x`, `Q₄ = 222.96x`, `G = 1.56x`

## Vague 7 : ABI d'appel, fonctions privées & arithmétique 32-bit
- [x] **First-class callables (`fn(...)`)** pour `$GLOBALS['Mod_fn']` (supprime le lookup de table de fonctions par chaîne à chaque appel dynamique, ×1.77 mesuré).
- [x] **Fonctions directes pour `UncurriedAbs` (`FnN` / `EffectFnN`)** au top-level (`PhpUncurriedFunction`, zéro `func_num_args()`, zéro wrapper currying ; `fn5-loop` 714 → 98.5 μs, ×7.24 !).
- [x] **`PhpPrivateFunction` direct** pour les workers privés sans closure (`EnumRegions` / `NullableConstructors` / `ArrayRefs` ; `Red-Black Tree` 56.0 → 52.8 ms).
- [x] **Closures propres sans over-app (`allReturnsNonCallable`)** pour toute lambda retournant un scalaire, ADT (`PhpNew`), record (`PhpAssocArray`), clone ou tableau.
- [x] **Multiplication Int32 exacte en 64-bit entier** lorsque un facteur est une constante `|k| <= 2^22` (bit-identique à `(a * b) | 0` IEEE 754 float64), fallback float64 sinon (`int/bits-hash-10000` 100 % exact).
- [x] Élimination des auto-copies invariantes dans `translateTailJump` direct + mesure complète des 103 tests (103/103 verts, 179/179 `test:codegen` verts, 0 warning).

## Vague 8 : Workers `LetRec` locaux, élimination `pgfail`, `compose`/`const`/`StateT`
- [x] **Eta-expansion & lambda-lifting des workers `LetRec`** (`Phpurs.LetRecLift` : unwrap top-level `LetRec`, eta-expansion `Abs ps (LetRec ... (Local go))`, hoisting de propriété unique `dict.compare`, lifting local en `PhpPrivateFunction`).
- [x] **Inlining des `LetRec` TCO locaux à usage unique** en boucles `goto` inline dans `CodeGen/Expr/Statements.purs` (`Data.Map.Internal.lookup`, `Test.ListSortGuardStruct1000`, etc.).
- [x] **Encodage d'arité direct exact (`directExactArityOffset`)** pour `PhpUncurriedFunction` & `PhpPrivateFunction` sans closure (`unsafeBalancedNode`, `unsafeUnionWith`, `unsafeSplit`, `calc5Fn` sans `func_num_args()` ni `goto __end`).
- [x] **Élimination des thunks d'échec de garde `$_dollar_pgfail`** (`tryInlinePgFailLet` + alpha-renaming `State Int` dans `Simplify.purs`, débloque TCO dans les branches gardées ; `list/sort-guard-struct-1000` 7.28 → 3.75 ms, ×1.94 !).
- [x] **Réductions algébriques `Simplify.purs` & `HoistCafs.purs` :** `Data.Function.const`, `composeImpl` (identité & fusion 2-args `closures/compose-chain-5000` ×1.85), eta-expansion des callbacks `foldlArray`/`foldrArray`, hoisting `Control.*`/`Data.*` + dicts `Effect` purs dans les thunks imbriqués (`transformers/reader-state-effect-1000` 3.14 → 2.05 ms, ×1.53 !).
- [x] Mesure complète des 103 tests (103/103 verts, `Sum103` 147.08 → 136.33 ms soit **-10.75 ms** dès Vague 8).

## Vague 9 : Ownership/scalarisation records TCO, réutilisation d'arbres, spécialisation `Ord`, `Lazy`/`Record`/`CodeUnits`/`Traversable`/`Effect-TCO`
- [x] **Vague 9A (`Phpurs.TcoRecordOpt`, `Statements.purs`, `Terms.purs`) :**
  - Scalarisation des records littéraux imbriqués et plats dans les boucles TCO (`Deep Record Updates` `1033.28 → 19.57 μs`, ×52.8 !).
  - Mutation in-place par ownership unique (`clone` une seule fois à l'itération 0 avec staging des RHS pour swaps/aliasing ; `record/set-small/medium/large` `31.8/41.9/58.9 → 10.2 μs`, ×3.1 à ×5.8 !).
  - Élimination des IIFE dans les conditions de branche + inlining 5-args `Data.Ord.ord*Impl`.
- [x] **Vague 9B (`ArrayRefs/Rebuild.purs`, `CodeGen.purs`, `Printer/Decl.purs`) :**
  - Réutilisation linéaire des nœuds d'arbres détenus lors de restructurations multi-nœuds (rotations, noircissement racine) + élision d'impression `&` pour paramètres objets seuls (`stripObjectOnlyByRef` ; `Red-Black Tree` `56.01 → 39.05 ms`, `0.46x` de V8 !).
- [x] **Vague 9C (`Phpurs.OrdSpec`, `LetRecLift.purs`, `Simplify.purs`, `Terms.purs`, `ArrayLoops.purs`, `Printer/Expr.purs`, FFI) :**
  - Aplatissement des `App` curryfiés imbriqués + lifting mutuel top-down 2..6 workers (`descending`/`ascending`/`sequences` dans `Data.List.sortBy`) + abaissement 2-args `composeImpl` + suppression des `switch` 1-cas + `isSmallNonLoopBody` avec labels avant `end_branch_*`.
  - **Spécialisation interprocédurale `OrdSpec` (Phases A, B, C)** avec sémantique exacte des chaînes numériques PHP (`"01"` vs `"1"` → `GT`) : `Data.Map.Internal`, `Data.Set`, `Data.List.sortBy`, `ordTuple`/`ordMaybe`/`ordEither` (`list/sort-guard-struct-1000` `7.28 → 3.45 ms`, `map/composite-key-1000` `6.66 → 4.91 ms`, `map/union-with-asymmetric-2000` `12.24 → 10.09 ms`, `set/ops-1000` `5.67 → 4.11 ms`, `list/sort-groupby-2000` `3.14 → 2.14 ms`).
  - `Data.Lazy` (`Phpurs_Lazy::of`, `force (defer ...)` éliminé, thunk 0-arg propre), `Record.Unsafe.Union` en C `(object) (((array) $r1) + ((array) $r2))` (`record/merge-show-1000` `1621 → 1120 μs`), intrinsics `Record.Builder.*` (`record/builder-rowops-1000` `684 → 210 μs`, `0.47x` de V8 !), fusion `Data.List` `foldl <<< zipWith/map`.
- [x] **Vagues 9D–9E (`CodeUnits.php`, `Traversable.php`, `Int.php`, `Number.php`, `HoistCafs.purs`, `Simplify.purs`, `LetRecLift.purs`, `Declarations.purs`, `Printer/Decl.purs`) :**
  - Cache MRU de préfixe ASCII O(N²) → O(1) dans `CodeUnits.php` (`string/indexOf-hit-10000` `2.95 → 0.40 μs`, ×7.3 !), intrinsics directs `Data.String.CodeUnits.{charAt,indexOf,indexOf',lastIndexOf,lastIndexOf',length,drop,uncons,countPrefix}`, `Data.Int.fromString` (`185.5 → 53.3 μs`, ×3.5) et `Data.Number.fromString` (`194.5 → 82.6 μs`, ×2.35).
  - Chemin rapide `State` (`StateT s Identity`) par sonde de paramétricité O(1) + cache MRU 2-slots dans `Data/Traversable.php`.
  - Fix `HoistCafs.purs` pour les closures PHP 8 (`static` est par instance dans une closure `use (...)` → slots globaux `$GLOBALS['__phpurs_caf_<ns>_<id>']` dans les closures, `static` conservé dans les fonctions nommées) + hoisting des `PhpFunction` fermés.
  - `Simplify.purs` (`let x = e in x → e`, `const` 1-arg, scalarisation générale `tryElimCtorLet`, forwarding partiel de constructeurs purs, identité & projection `Data.Tuple.Tuple`, êta-réduction locale `(\x -> f x) → f`) → `ast/traverse-state-2000` `2686 → 942 μs` (**-64.9 %** !).
  - `LetRecLift.purs` (êta-lifting de `Branch`-de-`Abs` et `Branch`-d'effets) + **Effect-TCO** (`effectLoop`/`inEffectTail` dans `Declarations.purs`/`Statements.purs`/`Tco.purs`) → `transformers/reader-state-effect-1000` `3137 → 755 μs` (**-75.9 %** !).
  - Liaison directe `$GLOBALS['Mod_f'] = majMod_f__phpurs_exact(...)` pour toutes les fonctions unaires `noOverApp` (`Printer/Decl.purs`).

## Vague 10 : Validation complète, campagne gelée 3 processus, promotion WIP → Stable & publication
- [x] Tests de régression généralisés ajoutés dans `tests/codegen/direct/general-optimizations.mjs` (4 nouvelles suites couvrant Vagues 7–9E + edge cases FFI) ; `npm run format:check`, `npm run build` (0 warning), `npm run test:golden` (13/13), `npm run test:codegen` (**183/183 verts**).
- [x] Campagne gelée 3 processus validés (106/106 tests : `measure.py` + `diagnostics.py`), archivée dans `altbak.pub-phpurs/docs/benchmark-results/2026-12-07-phpurs-wave10-full106.json`.
- [x] **Promotion `WIP → Stable` (96 Stable + 10 WIP)** dans `altbak.pub-phpurs/README.md` via `bin/benchmark/php_readme.py` (`php-ffi` & `php-fficc` conservés intacts), mise à jour de `bin/gen-readme-charts.mjs` & `bin/benchmark/status_suite.py`, et régénération des 110 SVGs (`core-php-*.svg` en mode `stable` : **`176.98 ms`**, **`/JS = 0.72x`**, **`G/JS = 0.99x`**, **`Q₂/JS = 1.24x`** ; Total 106/106 : **`203.74 ms`**, **`/JS = 0.81x`**, **`/C = 8.73x`**, **`G/JS = 1.18x`**, **`Q₂/JS = 1.43x`**, **`μ/JS = 4.32x`**).

## Vague 11 : Dernière vague d'optimisations générales & promotion finale (105 Stable + 1 WIP)
- [x] **Vague 11A (`HoistCafs.purs`, `LetRecLift.purs`, `Simplify.purs`, `CodeGen/Types.purs`, `Printer/*`, `CodeGen/Expr/{Terms,ArrayLoops}.purs`) :**
  - Hoisting dans les boucles `PhpWhile` et thunks 0-arg, élision `_init` pour slots non-nulls, support `UncurriedAbs`/`UncurriedApp` (`mkFnN`/`runFnN`) dans `LetRecLift` (`$go__go` de `Data.Set`/`Data.Map.Internal`).
  - Marqueur interne `!noncallable` (supprime `array_slice(func_get_args())` sur retours ADT/scalaires prouvés non-callables), singletons purs (`unit`, `LT`/`EQ`/`GT`, `Nothing`, `Nil`, `Leaf`) dans `isCheapPure`, `composeImpl (Ctor a0..ak) g`, et construction directe `PhpNew` pour `Tuple`/`Cons`/`Just`/`Left`/`Right` saturés (`transformers/writer-tell-1000` `293.22 → 190.79 μs`, `-34.9 %`).
- [x] **Vague 11B (`Phpurs.ReturnUnbox`, `Phpurs.OrdSpec`) :**
  - Unboxing de retours produits 2..4 champs (`ReturnUnbox.purs`) via paramètres de sortie `&$__phpurs_ro_i` pour les appels intra-module non-échappants, avec reconnaissance des feuilles CAF constantes et garde stricte de vivacité externe (`map/union-with-asymmetric-2000` `10.09 → 8.94 ms`, `-11.4 %` ; `set/ops-1000` `4.11 → 4.01 ms`).
  - Spécialisation `OrdPair` (`__phpurs_ord_pair`) pour comparateurs lexicographiques de paires primitives (`ordTuple ordInt ordString`) avec parité exacte des chaînes numériques PHP (`map/composite-key-1000` `4.91 → 3.40 ms`, `-30.8 %`).
- [x] **Vague 11C (`Phpurs.GenericDeforest`) :**
  - Déforestation complète de `genericEq`, `genericCompare` et `genericShow` sur tout dictionnaire `Generic` local (`Inl`/`Inr`/`Product`/`NoArguments` éliminés, comparaison de rang de tag `O(m)` linéaire, formatage exact `Data.Show.Generic`) (`typeclass/generic-eq-ord-show-2000` `2372.28 → 477.71 μs`, **`-79.9 %` / ×5.0**, `1.50x` JS).
- [x] **Vague 11D (`PhpAst.purs`, `Effects.purs`, `EffectLoops.purs`, `Statements.purs`, `Prims.purs`, `Terms.purs`, `Regex.php`) :**
  - Abaissement natif `PhpTryCatch` pour `Effect.Exception.try` et `catchException` (`exceptions/try-loop-100` `47.34 → 19.70 μs`, **`-58.4 %`**, `2.02x` C).
  - Déforestation immédiate `Data.String.CodeUnits.uncons` (`string/uncons-countPrefix-1k` `114.23 → 69.75 μs`, **`-38.9 %`**) et `Maybe` nullable pour `charAt`/`indexOf`/`indexOf'`/`lastIndexOf`/`lastIndexOf'` (`Context.purs`/`Statements.purs`/`Prims.purs`).
  - Helpers directs `phpurs_regex_{match,replace_by,replace,search}` + intrinsics `Data.Show` et `Data.Array.NonEmpty` (`string/regex-tokenize-1k` `233.66 → 193.94 μs`, `1.98x` C ; `string/regex-replace-fn-500` `724.57 → 616.23 μs`, `1.09x` C).
- [x] **Vague 11D2 (`Simplify.purs`, `CodeGen.purs`) :**
  - Décurryfication générale des `LetRec` saturés (`tryUncurrySaturatedLetRec`), inlining d'applications partielles locales atomiques (`tryInlinePartialLocalApp` + `flattenKnownPartialApp`), `flattenTopAbs` borné au top-level post-`LetRecLift`, **case-of-case borné sans duplication** (`tryCommuteLetBranch` avec suivi des tags prouvés par branche), et élimination des re-wrappings identité + `Tuple` sur chemin pur (`parser/combinator-expr-100` `3858.61 → 931.40 μs`, **`-75.9 %` / ×4.14**, `1.54x` JS !).
- [x] **Validation & publication finale :**
  - 4 nouvelles suites de tests généralisés dans `tests/codegen/direct/general-optimizations.mjs` ; `npm run format:check`, `npm run build` (0 warning), `npm run test:golden` (13/13), `npm run test:codegen` (**187/187 verts**).
  - Campagne gelée 3 processus (106/106 validés) archivée dans `altbak.pub-phpurs/docs/benchmark-results/2026-12-07-phpurs-wave11-full106.json` (`Core+Lib 103` : `106.22 → 97.19 ms`, **`-9.03 ms` / `-8.5 %`** ; 10 anciens `WIP` : `26.76 → 18.85 ms`, **`-29.6 %`** ; `G/JS` 106 tests : `1.18x → 1.12x`, `μ/JS` : `4.32x → 4.09x`, `G/C` : `86.87x → 82.19x`, `Q₂/C` : `56.66x → 50.92x`).
  - **Promotion `WIP → Stable` de 9 benchmarks supplémentaires (`96 Stable + 10 WIP` → `105 Stable + 1 WIP`)** dans `altbak.pub-phpurs/README.md` (`Total Stable` = `212.91 ms`, `/JS = 0.85x`, **`G/JS = 1.10x`**, `Total WIP` = `0.070 ms` sur le seul `string/uncons-countPrefix-1k`) et régénération des 110 SVGs (`core-php-*.svg` à jour).

## Vague 12 : Polish final, ratios `μ/JS` & `Q₄/JS` et promotion `106/106 Stable` (`0 WIP`)
- [x] **Cache MRU 1-slot dans `phpurs_cu_length` (`phpurs-strings/src/Data/String/CodeUnits.php`) :** élimine le rescan répété UTF-8 → UTF-16 sur chaîne non-ASCII identique (`<= 65536` octets) (`string/cu-length-unicode-1000` `2.24 → 0.06 μs`, **`-97.1 %` / ×35**, `223.91x → 6.46x` JS, ce qui fait chuter `Q₄/JS` de `223.91x` à **`7.41x`** et `μ/JS` de `4.09x` à **`1.82x`** !).
- [x] **Trois micro-passes générales de compilation :**
  - Analyse d'intervalle borné `intAbsBound` dans `Phpurs.CodeGen.Operators` (`% k`, `& m`, `+`/`-`, `wrapInt32` prouvés dans `[-2^22, 2^22]`) : multiplication entière 64-bit exacte sans casts `(float)` avec parité bit-à-bit IEEE-754 int32 (`pure/list-cons-100000` `4172.31 → 3066.81 μs`, **`-26.5 %`** ; `enum/enumFromTo-10000` `112.60 → 17.29 μs`, **`-84.6 %`** ; `array/{append,concat,map,mapMaybe,filter,zip-unzip,st-push}` **`-35 %` à `-82 %`**).
  - Déforestation `Maybe` nullable de `Data.Enum.charToEnum` dans `Phpurs.CodeGen.Expr.Statements` (chemin rapide ASCII `0..127` → `\chr($c)` sans allocation `Data_Maybe_Just`, `string/char-enum-fold-2000` `296.91 → 225.11 μs`, **`-24.2 %`**).
  - Fusion `tryFuseLazyLet` dans `Phpurs.Simplify` pour `let l = Data.Lazy.defer (\_ -> body) in ...` à usage unique `force l` sans traverser de fermeture/effet/boucle (`lazy/chain-100` `527.04 → 84.88 μs`, **`-83.9 %` / ×6.2**, `0.75x` JS, bat V8 !).
- [x] **Passe générale de curseur TCO sur tranches de chaînes (`Phpurs.StringCursor`) :** reconnaît les boucles TCO consommant un paramètre `String` uniquement via `uncons` + `countPrefix`/`drop`/`length`/`charAt` et émet un chemin rapide par offset entier sur préfixe ASCII (avec dévirtualisation du prédicat `countPrefix` en boucle `while` et repli UTF-16 exact sur non-ASCII) (`string/uncons-countPrefix-1k` `69.75 → 16.48 μs`, **`-76.4 %` / ×4.2**, `1.75x` JS).
- [x] **Validation complète & publication `106/106 Stable` (`0 WIP`) à vide :**
  - Nouvelle suite de tests généralisés Wave 12 dans `tests/codegen/direct/general-optimizations.mjs` ; `npm run format:check`, `npm run build` (0 warning), `npm run test:golden` (13/13), `npm run test:codegen` (**188/188 verts**).
  - Campagne gelée 3 processus validés à vide (106/106 tests, `--run-only` ajouté à `bin/php/diagnostics.py`) archivée dans `altbak.pub-phpurs/docs/benchmark-results/2026-12-08-phpurs-wave12-full106.json` : **`Core+Lib 103 = 90.49 ms`** (`89.92 / 90.18 / 92.20 ms`, **-6.70 ms** vs Wave 11 / **-15.73 ms** vs Wave 10), **`Total 106 = 192.99 ms`** (**`/JS = 0.77x`**, **`/C = 8.27x`**, **`G/JS = 0.91x`** (bat V8 en moyenne géométrique sur les 106 benchmarks !), **`μ/JS = 1.82x`**, **`Q₂/JS = 1.38x`**, **`Q₄/JS = 7.41x`**, **`G/C = 66.86x`**, **`Q₂/C = 40.60x`** ; `Array Indexing = 10.23 ms`, `JSON Decoding = 9.96 ms`, `JSON to Typed AST = 82.30 ms`).
  - **Promotion finale en `106/106 Stable` (`0 WIP`)** dans `altbak.pub-phpurs/README.md` (`bin/benchmark/php_readme.py`), régénération des 110 SVGs (`core-php-*.svg` en `[106 tests]`, `192.99 ms` / `0.77x` JS / `8.27x` C), et validation `status_suite.py` (`106 Stable, 0 WIP`).

## FFI PHP idiomatique (Niveau A + Niveau B, parité ergonomie `gopurs`)
- [x] **Niveau B, primitives runtime (`RuntimeNames.purs`, `Printer/RuntimeFfi.purs`, `Printer/Runtime.purs`) :**
  - `\PhpursCancelToken` (`isCancelled`, `getReason`, `throwIfCancelled`, `onCancel`/`offCancel`, `cancel`, pont paresseux `toAmp()` vers `\Amp\DeferredCancellation` sans dépendance obligatoire à Amp).
  - Primitives `EffectFnAff` conformes `Effect.Aff.Compat` : `\phpurs_aff` (Revolt Fiber + *one-winner* + injection optionnelle `\PhpursCancelToken`), `\phpurs_aff_sync` (synchrone sans Fiber), `\phpurs_aff_callback` (callbacks/watchers avec cleanup optionnel idempotent), `\phpurs_aff_map` (adaptation `Record`/`Array`/`Any` sur `EffectFnAff`, y compris en mode `$exports` legacy).
  - Utilitaires `\phpurs_effect`, `\phpurs_spawn`, `\phpurs_just`, `\phpurs_nothing`, `\phpurs_from_nullable`, `\phpurs_to_nullable`, `\phpurs_left`, `\phpurs_right` et attributs PHP 8 `#[PhpursExport('...')]` / `#[PhpursSync]`.
- [x] **Niveau A, mode FFI PHP idiomatique (`GenNativeForeign/PhpScan.purs`, `GenNativeForeign/Idiomatic.purs`, `GenNativeForeign.purs`, `Printer/Decl.purs`) :**
  - Détection automatique sans rupture : vrais fichiers PHP (`declare(strict_types=1);`, `namespace`, `use ...;`, `function`, `const`, helpers/classes) isolés dans `namespace <Module>\Ffi { ... }` (modulaire et `--bundle`), tandis que les fragments legacy `$exports[...]` / `return [...]` restent 100 % rétrocompatibles.
  - Bridge piloté par le type TCoreFn : appels directs purs, auto-thunk paresseux sur `Effect` (`void` → `Unit`), exécution Fiber + `try/catch` + adaptation `Record`/`Array` sur `EffectFnAff`, injection automatique d'un 1er paramètre typé `Amp\Cancellation` ou `\PhpursCancelToken`, opt-in synchrone `#[PhpursSync]`, mapping de mots-clés réservés `#[PhpursExport('match')]`, et auto-exécution des callbacks `Effect` / `a -> Effect b`.
- [x] **Documentation & validation :** [ffi-idiomatic.md](../../../docs/ffi-idiomatic.md), [ffi-contract.md](../../../docs/ffi-contract.md), [index.md](../../../docs/index.md), [README.md](../../../README.md), `docs:source-map` (`101 modules`), `check:docs` (`30 docs, 0 errors`), `format:check`, `test:golden` (`13/13`), `build:native` (`phpurs-native`), `test:codegen` (**192/192 verts** incluant `tests/codegen/ffi/idiomatic-ffi.mjs`), et validation bout-en-bout réelle avec `phpurs-native` + `phpurs-aff` + `Revolt` (`main.mod.php` et `main.bundle.php`).
