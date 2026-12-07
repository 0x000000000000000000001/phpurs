-- | Lazy hoisting of pure closed subexpressions (CAFs) out of value-taking
-- | functions and TCO loops.
-- |
-- | PureScript inlining can move top-level dictionary trees and constant decoder
-- | combinators inside loops and repeatedly called closures. This pass floats
-- | closed, pure expressions built from standard pure modules into lazy
-- | per-call slots (for TCO loops) or function-local static slots (for
-- | value-taking functions with `length args > 0`). It never floats out of
-- | 0-arg Effect thunks (`function() { ... }`).
module Phpurs.HoistCafs (optimize) where

import Prelude

import Control.Monad.State (State, get, modify_, runState)
import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpDecl, PhpExpr(..), PhpFile)
import Phpurs.PhpAst.Traversal (children)

optimize :: PhpFile -> PhpFile
optimize file =
  let
    nsPrefix = String.joinWith "_" file.namespace
    Tuple decls' _ = runState (traverseArray (optimizeDecl nsPrefix) file.decls) 0
  in
    file { decls = decls' }

optimizeDecl :: String -> PhpDecl -> State Int PhpDecl
optimizeDecl nsPrefix decl = case decl.expression of
  PhpNativeFunction name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix false (hasLoop body) body
    pure (decl { expression = PhpNativeFunction name args ret body' })
  PhpUncurriedFunction name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix false (hasLoop body) body
    pure (decl { expression = PhpUncurriedFunction name args ret body' })
  PhpPrivateFunction name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix false (hasLoop body) body
    pure (decl { expression = PhpPrivateFunction name args ret body' })
  PhpCompactLoop name args ret body | A.length args > 0 -> do
    body' <- hoistBody nsPrefix false (hasLoop body) body
    pure (decl { expression = PhpCompactLoop name args ret body' })
  PhpGlobalAssign name expr -> do
    expr' <- hoistNestedFunctions nsPrefix expr
    pure (decl { expression = PhpGlobalAssign name expr' })
  _ -> pure decl

hasLoop :: Array PhpExpr -> Boolean
hasLoop = any checkExpr
  where
  checkExpr = case _ of
    PhpGoto lbl -> String.take 9 lbl == "tco_loop_"
    PhpWhile _ _ -> true
    PhpFunction _ _ _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    other -> any checkExpr (children other)

-- | Recurse into top-level values (e.g. records holding dictionary methods) to
-- | optimize value-taking closures (`length args > 0`) and 0-arg thunks with loops.
hoistNestedFunctions :: String -> PhpExpr -> State Int PhpExpr
hoistNestedFunctions nsPrefix = go
  where
  go = case _ of
    PhpFunction caps args ret body
      | A.length args > 0 -> do
          -- Top-level closed closures inside a module-level `PhpGlobalAssign`
          -- are instantiated once at module load, so `static` inside them is
          -- per-process; closures with captures or inside functions use
          -- `inClosure = true` (`$GLOBALS` slots) since PHP binds `static` per
          -- closure instance.
          let inClos = not (A.null caps)
          body' <- hoistBody nsPrefix inClos (hasLoop body) body
          pure (PhpFunction caps args ret body')
      | hasLoop body -> do
          body' <- hoistBody nsPrefix true true body
          pure (PhpFunction caps args ret body')
      | otherwise -> do
          body' <- traverseArray go body
          pure (PhpFunction caps args ret body')
    PhpIf cond yes no ->
      PhpIf <$> go cond <*> traverseArray go yes <*> traverseArray go no
    PhpSwitch subj cases mbDef -> do
      subj' <- go subj
      cases' <- traverseArray
        (\c -> (\stmts' -> c { stmts = stmts' }) <$> traverseArray go c.stmts)
        cases
      mbDef' <- case mbDef of
        Just def -> Just <$> traverseArray go def
        Nothing -> pure Nothing
      pure (PhpSwitch subj' cases' mbDef')
    PhpWhile cond body ->
      PhpWhile <$> go cond <*> traverseArray go body
    PhpTryCatch tryBody errVar catchBody ->
      PhpTryCatch <$> traverseArray go tryBody <*> pure errVar <*> traverseArray go catchBody
    PhpAssign v e -> PhpAssign v <$> go e
    PhpAssignExpr lhs rhs -> PhpAssignExpr <$> go lhs <*> go rhs
    PhpReturn e -> PhpReturn <$> go e
    PhpThrow e -> PhpThrow <$> go e
    PhpCall fn args -> do
      fn' <- go fn
      args' <- traverseArray go args
      pure (PhpCall fn' args')
    PhpNamedCall name args -> PhpNamedCall name <$> traverseArray go args
    PhpDirectCall name args -> PhpDirectCall name <$> traverseArray go args
    PhpNew cls args -> PhpNew cls <$> traverseArray go args
    PhpArray xs -> PhpArray <$> traverseArray go xs
    PhpAssocArray ps -> PhpAssocArray <$> traverseArray
      (\p -> (\v -> p { value = v }) <$> go p.value)
      ps
    PhpPropertyAccess e p -> (\e' -> PhpPropertyAccess e' p) <$> go e
    PhpRecordAccess e p -> (\e' -> PhpRecordAccess e' p) <$> go e
    PhpArrayIndex a i -> PhpArrayIndex <$> go a <*> go i
    PhpBinOp op l r -> PhpBinOp op <$> go l <*> go r
    PhpUnaryOp op e -> PhpUnaryOp op <$> go e
    PhpInstanceOf e cls -> (\e' -> PhpInstanceOf e' cls) <$> go e
    PhpClone e -> PhpClone <$> go e
    PhpTernary c t e -> PhpTernary <$> go c <*> go t <*> go e
    other -> pure other

type HoistState =
  { nsPrefix :: String
  , inClosure :: Boolean
  , nextId :: Int
  , nextGlobalId :: Int
  , loopInits :: Array PhpExpr
  }

-- | When `isLoop` is true, hoist pure closed subexpressions into per-call lazy
-- | local slots initialized before the TCO loop label (backed by module-global
-- | slots when inside a closure).
-- | When `isLoop` is false:
-- |   - directly inside a named top-level function (`inClosure == false`), use
-- |     lazy PHP `static` slots (once per process, zero `$GLOBALS` lookup);
-- |   - inside an anonymous closure (`inClosure == true`), use module-unique
-- |     `$GLOBALS['__phpurs_caf_<ns>_<id>']` slots, because PHP 8 allocates
-- |     separate `static` variable tables for each closure instance with `use`.
hoistBody :: String -> Boolean -> Boolean -> Array PhpExpr -> State Int (Array PhpExpr)
hoistBody nsPrefix inClosure isLoop stmts = do
  gid <- get
  let
    Tuple rewritten st = runState (hoistStmts isLoop stmts)
      { nsPrefix, inClosure, nextId: 0, nextGlobalId: gid, loopInits: [] }
  modify_ (\_ -> st.nextGlobalId)
  pure
    ( if A.null st.loopInits then rewritten
      else st.loopInits <> rewritten
    )

hoistStmts :: Boolean -> Array PhpExpr -> State HoistState (Array PhpExpr)
hoistStmts isLoop stmts = do
  results <- traverseArray (hoistStmt isLoop) stmts
  pure (A.concat results)

hoistStmt :: Boolean -> PhpExpr -> State HoistState (Array PhpExpr)
hoistStmt isLoop stmt = case stmt of
  PhpIf cond yes no -> do
    Tuple cond' pre <- hoistExpr isLoop cond
    yes' <- hoistStmts isLoop yes
    no' <- hoistStmts isLoop no
    pure (pre <> [ PhpIf cond' yes' no' ])

  PhpSwitch subj cases mbDef -> do
    Tuple subj' pre <- hoistExpr isLoop subj
    cases' <- traverseArray
      ( \c -> do
          stmts' <- hoistStmts isLoop c.stmts
          pure (c { stmts = stmts' })
      )
      cases
    mbDef' <- case mbDef of
      Just def -> Just <$> hoistStmts isLoop def
      Nothing -> pure Nothing
    pure (pre <> [ PhpSwitch subj' cases' mbDef' ])

  PhpWhile cond body -> do
    Tuple cond' pre <- hoistExpr isLoop cond
    body' <- hoistStmts isLoop body
    pure (pre <> [ PhpWhile cond' body' ])

  PhpTryCatch tryBody errVar catchBody -> do
    tryBody' <- hoistStmts isLoop tryBody
    catchBody' <- hoistStmts isLoop catchBody
    pure [ PhpTryCatch tryBody' errVar catchBody' ]

  PhpAssign v e -> do
    Tuple e' pre <- hoistExpr isLoop e
    pure (pre <> [ PhpAssign v e' ])

  PhpAssignExpr lhs rhs -> do
    Tuple rhs' pre <- hoistExpr isLoop rhs
    pure (pre <> [ PhpAssignExpr lhs rhs' ])

  PhpReturn e -> do
    Tuple e' pre <- hoistExpr isLoop e
    pure (pre <> [ PhpReturn e' ])

  PhpThrow e -> do
    Tuple e' pre <- hoistExpr isLoop e
    pure (pre <> [ PhpThrow e' ])

  other -> do
    Tuple other' pre <- hoistExpr isLoop other
    pure (pre <> [ other' ])

hoistExpr :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistExpr isLoop expr
  | isHoistable isLoop expr = do
      st <- get
      let idx = st.nextId
      let varName = (if isLoop then "__phpurs_licm_" else "__phpurs_caf_") <> show idx
      let flagName = varName <> "_init"
      let
        Tuple expr' gidAfterNested = runState (hoistNestedFunctions st.nsPrefix expr)
          st.nextGlobalId
      if isLoop then do
        let
          useGlobalBacking = st.inClosure && isPureClosed false expr'
          gKey = "__phpurs_caf_" <> st.nsPrefix <> "_" <> show gidAfterNested
          nextGid = if useGlobalBacking then gidAfterNested + 1 else gidAfterNested
          nonNull = case expr' of
            PhpFunction _ _ _ _ -> true
            PhpNew _ _ -> true
            PhpAssocArray _ -> true
            _ -> false
        modify_ \s ->
          s
            { nextId = idx + 1
            , nextGlobalId = nextGid
            , loopInits = s.loopInits
                <>
                  ( if nonNull then [ PhpAssign varName PhpNull ]
                    else [ PhpAssign varName PhpNull, PhpAssign flagName (PhpBoolean false) ]
                  )
            }
        let
          fillStmts =
            if useGlobalBacking then
              globalLazyInit varName gKey expr'
            else
              [ PhpAssign varName expr' ]
          lazyInit =
            if nonNull then
              [ PhpIf (PhpBinOp "===" (PhpVar varName) PhpNull) fillStmts [] ]
            else
              [ PhpIf (PhpUnaryOp "!" (PhpVar flagName))
                  (fillStmts <> [ PhpAssign flagName (PhpBoolean true) ])
                  []
              ]
        pure (Tuple (PhpVar varName) lazyInit)
      else if st.inClosure then do
        let gKey = "__phpurs_caf_" <> st.nsPrefix <> "_" <> show gidAfterNested
        modify_ \s -> s { nextId = idx + 1, nextGlobalId = gidAfterNested + 1 }
        pure (Tuple (PhpVar varName) (globalLazyInit varName gKey expr'))
      else do
        modify_ \s -> s { nextId = idx + 1, nextGlobalId = gidAfterNested }
        let
          lazyInit = case expr' of
            PhpFunction _ _ _ _ ->
              [ PhpRaw ("static $" <> varName <> " = null")
              , PhpIf (PhpBinOp "===" (PhpVar varName) PhpNull)
                  [ PhpAssign varName expr' ]
                  []
              ]
            _ ->
              [ PhpRaw ("static $" <> varName <> " = null")
              , PhpRaw ("static $" <> flagName <> " = false")
              , PhpIf (PhpUnaryOp "!" (PhpVar flagName))
                  [ PhpAssign varName expr', PhpAssign flagName (PhpBoolean true) ]
                  []
              ]
        pure (Tuple (PhpVar varName) lazyInit)

  | otherwise = case expr of
      PhpFunction caps args ret body -> do
        st <- get
        let
          bodyIsLoop = hasLoop body
          -- Inside a closure returned from a function, any nested closure with
          -- captures (or inside a closure) needs global-slot CAFs; for a 0-arg
          -- Effect thunk with a loop (`tco_loop_*` or `while`), use `isLoop = true`
          -- so CAFs are hoisted to local slots before the loop AND backed by globals.
          childInClosure = true
          childIsLoop = bodyIsLoop
          Tuple body' nextGid = runState (hoistBody st.nsPrefix childInClosure childIsLoop body)
            st.nextGlobalId
        modify_ \s -> s { nextGlobalId = nextGid }
        pure (Tuple (PhpFunction caps args ret body') [])
      PhpCompactFunction caps args ret body ->
        pure (Tuple (PhpCompactFunction caps args ret body) [])
      PhpCall _ _ -> hoistCallChain isLoop expr
      PhpNamedCall name args -> do
        Tuple args' pre <- hoistExprArray isLoop args
        pure (Tuple (PhpNamedCall name args') pre)
      PhpDirectCall name args -> do
        Tuple args' pre <- hoistExprArray isLoop args
        pure (Tuple (PhpDirectCall name args') pre)
      PhpNew cls args -> do
        Tuple args' pre <- hoistExprArray isLoop args
        pure (Tuple (PhpNew cls args') pre)
      PhpArray args -> do
        Tuple args' pre <- hoistExprArray isLoop args
        pure (Tuple (PhpArray args') pre)
      PhpAssocArray props -> do
        Tuple props' pre <- hoistProps isLoop props
        pure (Tuple (PhpAssocArray props') pre)
      PhpPropertyAccess e p -> do
        Tuple e' pre <- hoistExpr isLoop e
        pure (Tuple (PhpPropertyAccess e' p) pre)
      PhpRecordAccess e p -> do
        Tuple e' pre <- hoistExpr isLoop e
        pure (Tuple (PhpRecordAccess e' p) pre)
      PhpArrayIndex a i -> do
        Tuple a' pre1 <- hoistExpr isLoop a
        Tuple i' pre2 <- hoistExpr isLoop i
        pure (Tuple (PhpArrayIndex a' i') (pre1 <> pre2))
      PhpBinOp op l r
        | op == "&&" || op == "||" -> do
            -- Preserve short-circuiting: only hoist from the left operand.
            Tuple l' pre <- hoistExpr isLoop l
            pure (Tuple (PhpBinOp op l' r) pre)
        | otherwise -> do
            Tuple l' pre1 <- hoistExpr isLoop l
            Tuple r' pre2 <- hoistExpr isLoop r
            pure (Tuple (PhpBinOp op l' r') (pre1 <> pre2))
      PhpUnaryOp op e -> do
        Tuple e' pre <- hoistExpr isLoop e
        pure (Tuple (PhpUnaryOp op e') pre)
      PhpInstanceOf e cls -> do
        Tuple e' pre <- hoistExpr isLoop e
        pure (Tuple (PhpInstanceOf e' cls) pre)
      PhpClone e -> do
        Tuple e' pre <- hoistExpr isLoop e
        pure (Tuple (PhpClone e') pre)
      PhpTernary c t e -> do
        Tuple c' pre <- hoistExpr isLoop c
        pure (Tuple (PhpTernary c' t e) pre)
      PhpMatch s cases def -> do
        Tuple s' pre <- hoistExpr isLoop s
        pure (Tuple (PhpMatch s' cases def) pre)
      other -> pure (Tuple other [])

hoistCallChain :: Boolean -> PhpExpr -> State HoistState (Tuple PhpExpr (Array PhpExpr))
hoistCallChain isLoop expr =
  let
    Tuple root stages = peelStages expr
  in
    case root of
      PhpGlobalVar _ _ -> rebuildStages root stages []
      PhpRecordAccess _ _ ->
        case A.uncons stages of
          Just { head: stage0, tail }
            | not (A.null tail)
            , all isDictOrFnArg stage0
            , isHoistable isLoop (PhpCall root stage0) -> do
                Tuple hoisted preFirst <- hoistExpr isLoop (PhpCall root stage0)
                rebuildStages hoisted tail preFirst
          _ -> do
            Tuple root' preRoot <- hoistExpr isLoop root
            rebuildStages root' stages preRoot
      _ -> do
        Tuple root' preRoot <- hoistExpr isLoop root
        rebuildStages root' stages preRoot
  where
  isDictOrFnArg = case _ of
    PhpGlobalVar _ _ -> true
    PhpAssocArray _ -> true
    PhpRecordAccess _ _ -> true
    PhpPropertyAccess _ _ -> true
    PhpCall _ _ -> true
    _ -> false

  peelStages = case _ of
    PhpCall fn args ->
      let
        Tuple r ss = peelStages fn
      in
        Tuple r (A.snoc ss args)
    other -> Tuple other []

  rebuildStages acc stages pre = case A.uncons stages of
    Nothing -> pure (Tuple acc pre)
    Just { head: args, tail } -> do
      Tuple args' preArgs <- hoistExprArray isLoop args
      rebuildStages (PhpCall acc args') tail (pre <> preArgs)

hoistExprArray
  :: Boolean -> Array PhpExpr -> State HoistState (Tuple (Array PhpExpr) (Array PhpExpr))
hoistExprArray isLoop arr = go arr [] []
  where
  go xs acc pre = case A.uncons xs of
    Nothing -> pure (Tuple acc pre)
    Just { head, tail } -> do
      Tuple h' p <- hoistExpr isLoop head
      go tail (A.snoc acc h') (pre <> p)

hoistProps
  :: Boolean
  -> Array { key :: String, value :: PhpExpr }
  -> State HoistState (Tuple (Array { key :: String, value :: PhpExpr }) (Array PhpExpr))
hoistProps isLoop arr = go arr [] []
  where
  go xs acc pre = case A.uncons xs of
    Nothing -> pure (Tuple acc pre)
    Just { head, tail } -> do
      Tuple v' p <- hoistExpr isLoop head.value
      go tail (A.snoc acc (head { value = v' })) (pre <> p)

traverseArray :: forall a b s. (a -> State s b) -> Array a -> State s (Array b)
traverseArray f arr = go arr []
  where
  go xs acc = case A.uncons xs of
    Nothing -> pure acc
    Just { head, tail } -> do
      y <- f head
      go tail (A.snoc acc y)

globalLazyInit :: String -> String -> PhpExpr -> Array PhpExpr
globalLazyInit varName gKey expr =
  let
    slot = PhpGlobalSlot gKey
    nonNull = case expr of
      PhpFunction _ _ _ _ -> true
      PhpNew _ _ -> true
      PhpAssocArray _ -> true
      _ -> false
    missingCond =
      if nonNull then
        PhpBinOp "===" (PhpVar varName) PhpNull
      else
        PhpBinOp "&&"
          (PhpBinOp "===" (PhpVar varName) PhpNull)
          (PhpUnaryOp "!" (PhpNamedCall "\\array_key_exists" [ PhpString gKey, PhpVar "GLOBALS" ]))
  in
    [ PhpAssign varName (PhpBinOp "??" slot PhpNull)
    , PhpIf missingCond
        [ PhpAssign varName expr
        , PhpAssignExpr slot (PhpVar varName)
        ]
        []
    ]

-- | Eligibility predicate for hoisting a closed pure expression.
-- | Requires at least one allocating/computing form (`PhpCall`, non-nullary `PhpNew`,
-- | or `PhpAssocArray`) and a minimum size so trivial reads are untouched.
isHoistable :: Boolean -> PhpExpr -> Boolean
isHoistable isLoop expr = case expr of
  PhpFunction caps args _ _ ->
    A.null caps && A.length args > 0
  _ ->
    hasWorthwhileWork expr
      && exprNodes expr >= 4
      && isPureClosed isLoop expr

hasWorthwhileWork :: PhpExpr -> Boolean
hasWorthwhileWork = case _ of
  PhpCall _ _ -> true
  PhpNew _ args -> not (A.null args)
  PhpAssocArray _ -> true
  other -> any hasWorthwhileWork (children other)

exprNodes :: PhpExpr -> Int
exprNodes e = 1 + foldl (\acc c -> acc + exprNodes c) 0 (children e)

isPureClosed :: Boolean -> PhpExpr -> Boolean
isPureClosed isLoop = go
  where
  go = case _ of
    PhpVar _ -> false
    PhpAssign _ _ -> false
    PhpAssignExpr _ _ -> false
    PhpIf _ _ _ -> false
    PhpSwitch _ _ _ -> false
    PhpWhile _ _ -> false
    PhpTryCatch _ _ _ -> false
    PhpGoto _ -> false
    PhpLabel _ -> false
    PhpContinue -> false
    PhpReturn _ -> false
    PhpThrow _ -> false
    PhpUnset _ -> false
    PhpRaw _ -> false
    PhpNamedCall _ _ -> false
    PhpDirectCall _ _ -> false
    PhpCompactFunction _ _ _ _ -> false
    PhpCompactLoop _ _ _ _ -> false
    PhpNativeFunction _ _ _ _ -> false
    PhpUncurriedFunction _ _ _ _ -> false
    PhpPrivateFunction _ _ _ _ -> false
    PhpGlobalAssign _ _ -> false
    PhpGlobalSlot _ -> false
    PhpFunction caps args _ _ ->
      -- Closed value-taking helper closure (e.g. reflectSymbol inside a dict record)
      A.null caps && A.length args > 0
    PhpGlobalVar mbMod ident -> isPureModuleRef mbMod ident
    PhpCall fn args ->
      calleeAllowed fn && go fn && all go args
    PhpNew _ args -> all go args
    PhpArray xs -> all go xs
    PhpAssocArray xs -> all (\p -> go p.value) xs
    PhpPropertyAccess e _ -> go e
    PhpRecordAccess e _ -> go e
    PhpArrayIndex a i -> go a && go i
    PhpBinOp _ a b -> go a && go b
    PhpUnaryOp _ e -> go e
    PhpInstanceOf e _ -> go e
    PhpClone e -> go e
    PhpTernary c t e -> go c && go t && go e
    PhpMatch s cs d -> go s && all (\c -> go c.val && go c.body) cs && go d
    PhpInt _ -> true
    PhpNumber _ -> true
    PhpString _ -> true
    PhpBoolean _ -> true
    PhpNull -> true

  -- For cross-call static CAF hoisting (non-loop), restrict calls to pure stdlib
  -- dictionary/combinator modules (`Data.*`, `Control.*`, `Foreign.Object`, `Record.*`).
  -- Inside a TCO loop (per-call LICM, zero cross-call state), any pure module is allowed.
  calleeAllowed fn =
    if isLoop then true
    else case fn of
      PhpGlobalVar (Just parts) _ -> isStdPureLib parts
      PhpCall inner _ -> calleeAllowed inner
      PhpRecordAccess _ _ -> true
      PhpPropertyAccess _ _ -> true
      _ -> false

  isStdPureLib parts = case A.head parts of
    Just "Data" -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
    Just "Control" -> not (A.elem "ST" parts)
    Just "Record" -> not (A.elem "ST" parts)
    Just "Foreign" -> parts == [ "Foreign", "Object" ]
    _ -> false

  isPureModuleRef mbMod ident = case mbMod of
    Nothing -> true
    Just parts -> case A.head parts of
      Just "Effect" ->
        (parts == [ "Effect" ] || parts == [ "Effect", "Class" ]) && isPureDictIdent ident
      Just "Bench" -> false
      Just "Debug" -> false
      Just "Partial" -> false
      Just "Node" -> false
      Just "Random" -> false
      Just "Unsafe" -> false
      Just "Test" -> not (A.elem "QuickCheck" parts)
      Just _ -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
      Nothing -> true

  isPureDictIdent name =
    String.take 5 name == "monad"
      || String.take 7 name == "functor"
      || String.take 5 name == "apply"
      || String.take 11 name == "applicative"
      || String.take 4 name == "bind"
