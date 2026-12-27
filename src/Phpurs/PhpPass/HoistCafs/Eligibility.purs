-- | Purity, closedness, and loop-presence predicates deciding which
-- | subexpressions `HoistCafs` may float into lazy CAF or LICM slots.
module Phpurs.PhpPass.HoistCafs.Eligibility
  ( PureLocalFn
  , PurityEnv
  , collectImmutableLocals
  , collectPureLocalFns
  , emptyPurityEnv
  , hasLoop
  , isHoistable
  , isNonNullResult
  , isPureClosed
  , localFnKey
  , selectPureLocalPrefix
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (all, any, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), isJust)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.PhpAst (PhpDecl, PhpExpr(..))
import Phpurs.PhpAst.Analysis (isTcoLoopLabel)
import Phpurs.PhpAst.Traversal (children, localChildren)

type PureLocalFn =
  { arity :: Int
  , returnsPureClosure :: Boolean
  }

type PurityEnv =
  { namespace :: Array String
  , modulePrefix :: String
  , pureLocalFns :: Map String PureLocalFn
  }

emptyPurityEnv :: Array String -> PurityEnv
emptyPurityEnv namespace =
  { namespace
  , modulePrefix: if A.null namespace then "" else String.joinWith "_" namespace <> "_"
  , pureLocalFns: Map.empty
  }

localFnKey :: PurityEnv -> PhpExpr -> Maybe String
localFnKey env = case _ of
  PhpGlobalVar (Just mod) ident | mod == env.namespace -> Just (env.modulePrefix <> ident)
  PhpGlobalVar Nothing ident -> Just ident
  _ -> Nothing

-- | Locals assigned strictly once by `PhpAssign` in `stmts` (outside nested
-- | closures) and never mutated via `PhpAssignExpr`, `PhpUnset`, `PhpTryCatch`,
-- | or parameter/capture bindings.
collectImmutableLocals :: Set String -> Array PhpExpr -> Set String
collectImmutableLocals excluded stmts =
  let
    st = foldl scan { counts: Map.empty, mutated: excluded } stmts
  in
    Set.fromFoldable
      ( A.mapMaybe
          ( \(Tuple v n) ->
              if n == 1 && not (Set.member v st.mutated) then Just v else Nothing
          )
          (Map.toUnfoldable st.counts :: Array (Tuple String Int))
      )
  where
  bump v = Map.alter
    ( Just <<< case _ of
        Nothing -> 1
        Just n -> n + 1
    )
    v

  collectVars acc = case _ of
    PhpVar v -> Set.insert v acc
    other -> foldl collectVars acc (children other)

  scan acc = case _ of
    PhpAssign v rhs ->
      scan (acc { counts = bump v acc.counts }) rhs
    PhpAssignExpr lhs rhs ->
      scan (acc { mutated = collectVars acc.mutated lhs }) rhs
    PhpUnset v -> acc { mutated = Set.insert v acc.mutated }
    PhpTryCatch tryBody errVar catchBody ->
      let
        acc1 = foldl scan (acc { mutated = Set.insert errVar acc.mutated }) tryBody
      in
        foldl scan acc1 catchBody
    other -> foldl scan acc (localChildren other)

hasLoop :: Array PhpExpr -> Boolean
hasLoop = any checkExpr
  where
  checkExpr = case _ of
    PhpGoto lbl -> isTcoLoopLabel lbl
    PhpWhile _ _ -> true
    other -> any checkExpr (localChildren other)

isNonNullResult :: PhpExpr -> Boolean
isNonNullResult = case _ of
  PhpFunction _ _ _ _ -> true
  PhpNew _ _ -> true
  PhpAssocArray _ -> true
  _ -> false

-- | Eligibility predicate for hoisting a closed pure expression.
-- | Requires at least one allocating/computing form (`PhpCall`, non-nullary `PhpNew`,
-- | or `PhpAssocArray`) and a minimum size so trivial reads are untouched.
isHoistable :: PurityEnv -> Boolean -> Set String -> PhpExpr -> Boolean
isHoistable env isLoop cafLocals expr = case expr of
  PhpFunction caps args _ _ ->
    all (\c -> Set.member c cafLocals) caps && A.length args > 0
  _ ->
    hasWorthwhileWork expr
      && exprNodes expr >= Budget.cafHoistMinNodes
      && isPureClosed (if isLoop then env else env { pureLocalFns = Map.empty }) cafLocals expr

hasWorthwhileWork :: PhpExpr -> Boolean
hasWorthwhileWork = case _ of
  PhpCall _ _ -> true
  PhpNamedCall "\\array_fill" _ -> true
  PhpNew _ args -> not (A.null args)
  PhpAssocArray _ -> true
  other -> any hasWorthwhileWork (children other)

-- | Count AST nodes across all scopes (including closure bodies) so hoisting
-- | decisions account for work inside constructed closures.
exprNodes :: PhpExpr -> Int
exprNodes e = 1 + foldl (\acc c -> acc + exprNodes c) 0 (children e)

isPureClosed :: PurityEnv -> Set String -> PhpExpr -> Boolean
isPureClosed env cafLocals = go
  where
  go = case _ of
    PhpVar v -> Set.member v cafLocals
    PhpFunction caps args _ _ ->
      all (\c -> Set.member c cafLocals) caps && A.length args > 0
    PhpGlobalVar mbMod ident -> isPureModuleRef mbMod ident
    PhpCall fn args -> not (A.null args) && calleeAllowed env fn && go fn && all go args
    PhpNamedCall "\\array_fill" [ PhpInt 0, PhpInt k, v ] | k >= 0 -> go v
    PhpNew _ args -> all go args
    PhpArray xs -> all go xs
    PhpAssocArray [] -> false
    -- Exclude 1-field `{ value: ... }` mutable `Ref`/`STRef` boxes from CAF hoisting.
    PhpAssocArray [ { key: "value" } ] -> false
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
    _ -> false

-- | Restrict hoisted calls to pure stdlib dictionary/combinator modules
-- | (`Data.*`, `Control.*`, `Foreign.Object`, `Record.*`), dictionary
-- | projections (`$dict->method(...)`), and proven-pure same-module functions
-- | (in loop LICM only), never invoking arbitrary external user modules or
-- | 0-arg effect thunks.
calleeAllowed :: PurityEnv -> PhpExpr -> Boolean
calleeAllowed env = case _ of
  PhpGlobalVar (Just parts) ident ->
    isStdPureLib parts
      || (parts == env.namespace && Map.member (env.modulePrefix <> ident) env.pureLocalFns)
  PhpGlobalVar Nothing ident -> Map.member ident env.pureLocalFns
  PhpCall inner _ -> calleeAllowed env inner
  PhpRecordAccess _ _ -> true
  PhpPropertyAccess _ _ -> true
  _ -> false

isStdPureLib :: Array String -> Boolean
isStdPureLib parts = case A.head parts of
  Just "Data" -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
  Just "Control" -> not (A.elem "ST" parts)
  Just "Record" -> not (A.elem "ST" parts)
  Just "Foreign" -> parts == [ "Foreign", "Object" ]
  _ -> false

isPureModuleRef :: Maybe (Array String) -> String -> Boolean
isPureModuleRef mbMod ident = case mbMod of
  Nothing -> true
  Just parts -> case A.head parts of
    Just "Effect" ->
      (parts == [ "Effect" ] || parts == [ "Effect", "Class" ]) && isPureDictIdent ident
    Just "Debug" -> false
    Just "Partial" -> false
    Just "Node" -> false
    Just "Random" -> false
    Just "Unsafe" -> false
    Just _ -> not (A.elem "ST" parts) && parts /= [ "Data", "Lazy" ]
    Nothing -> false

isPureDictIdent :: String -> Boolean
isPureDictIdent name =
  isJust (String.stripPrefix (Pattern "monad") name)
    || isJust (String.stripPrefix (Pattern "functor") name)
    || isJust (String.stripPrefix (Pattern "apply") name)
    || isJust (String.stripPrefix (Pattern "applicative") name)
    || isJust (String.stripPrefix (Pattern "bind") name)

-- | Sound bottom-up fixpoint identifying non-recursive, effect-free, throw-free
-- | same-module functions (and whether their returned 1-arg closure is itself a
-- | pure combinator built solely from dictionary projections and pure calls).
collectPureLocalFns :: Array String -> Array PhpDecl -> Map String PureLocalFn
collectPureLocalFns namespace decls =
  let
    base = emptyPurityEnv namespace
    cands = A.mapMaybe extractFn decls
  in
    if A.null cands then Map.empty else fixpoint 8 base cands Map.empty
  where
  extractFn d = case d.expression of
    PhpNativeFunction name args _ body | A.length args > 0 ->
      Just { name, arity: A.length args, body }
    PhpUncurriedFunction name args _ body | A.length args > 0 ->
      Just { name, arity: A.length args, body }
    PhpPrivateFunction name args _ body | A.length args > 0 ->
      Just { name, arity: A.length args, body }
    _ -> Nothing

  fixpoint rounds base cands cur
    | rounds <= 0 = cur
    | otherwise =
        let
          env = base { pureLocalFns = cur }
          next = foldl (stepCand env) cur cands
        in
          if next == cur then cur else fixpoint (rounds - 1) base cands next

  stepCand env acc c = case analyzePureBody env Set.empty c.body of
    Nothing -> acc
    Just res ->
      Map.insert c.name
        { arity: c.arity, returnsPureClosure: res.hasReturn && res.returnsPureClosure }
        acc

type PureBodyRes =
  { pureClosVars :: Set String
  , returnsPureClosure :: Boolean
  , hasReturn :: Boolean
  }

analyzePureBody :: PurityEnv -> Set String -> Array PhpExpr -> Maybe PureBodyRes
analyzePureBody env initClos = foldl step
  (Just { pureClosVars: initClos, returnsPureClosure: true, hasReturn: false })
  where
  step Nothing _ = Nothing
  step (Just st) stmt = case stmt of
    PhpAssign v rhs
      | isPureLocalExpr env Set.empty rhs ->
          let
            clos' =
              if isPureClosureExpr env st.pureClosVars rhs then Set.insert v st.pureClosVars
              else Set.delete v st.pureClosVars
          in
            Just (st { pureClosVars = clos' })
      | otherwise -> Nothing
    PhpReturn rhs
      | isPureLocalExpr env Set.empty rhs ->
          Just
            ( st
                { hasReturn = true
                , returnsPureClosure = st.returnsPureClosure && isPureClosureExpr env
                    st.pureClosVars
                    rhs
                }
            )
      | otherwise -> Nothing
    PhpIf cond yes no
      | isPureLocalExpr env Set.empty cond -> do
          rYes <- analyzePureBody env st.pureClosVars yes
          rNo <- analyzePureBody env st.pureClosVars no
          let
            retClos =
              (not rYes.hasReturn || rYes.returnsPureClosure)
                && (not rNo.hasReturn || rNo.returnsPureClosure)
          Just
            { pureClosVars: Set.intersection rYes.pureClosVars rNo.pureClosVars
            , hasReturn: st.hasReturn || rYes.hasReturn || rNo.hasReturn
            , returnsPureClosure: st.returnsPureClosure && retClos
            }
      | otherwise -> Nothing
    PhpLabel _ -> Just st
    _ -> Nothing

isPureLocalExpr :: PurityEnv -> Set String -> PhpExpr -> Boolean
isPureLocalExpr env callableVars = go
  where
  go = case _ of
    PhpVar _ -> true
    PhpFunction _ args _ _ -> A.length args > 0
    PhpGlobalVar mbMod ident -> isPureModuleRef mbMod ident
    PhpCall fn args ->
      not (A.null args) && callTargetPure fn && go fn && all go args
    PhpNew _ args -> all go args
    PhpArray xs -> all go xs
    PhpAssocArray [] -> false
    PhpAssocArray [ { key: "value" } ] -> false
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
    _ -> false

  callTargetPure = case _ of
    PhpVar v -> Set.member v callableVars
    PhpCall inner _ -> callTargetPure inner
    other -> calleeAllowed env other

isPureClosureExpr :: PurityEnv -> Set String -> PhpExpr -> Boolean
isPureClosureExpr env pureClosVars = case _ of
  PhpVar v -> Set.member v pureClosVars
  PhpRecordAccess _ _ -> true
  PhpPropertyAccess _ _ -> true
  e@(PhpCall _ _) ->
    let
      Tuple root totalArgs = peelCallCount e
    in
      isDictCallChain root || case localFnKey env root of
        Just k -> case Map.lookup k env.pureLocalFns of
          Just info -> info.returnsPureClosure && totalArgs == info.arity
          Nothing -> false
        Nothing -> false
  PhpFunction _ fnArgs _ fnBody | A.length fnArgs == 1 ->
    let
      initClos = foldl (\s a -> Set.delete a.name s) pureClosVars fnArgs
    in
      isJust (foldl (stepClosureStmt env) (Just initClos) fnBody)
  _ -> false
  where
  peelCallCount = case _ of
    PhpCall inner args ->
      let
        Tuple r n = peelCallCount inner
      in
        Tuple r (n + A.length args)
    other -> Tuple other 0

  isDictCallChain = case _ of
    PhpRecordAccess _ _ -> true
    PhpPropertyAccess _ _ -> true
    PhpCall inner _ -> isDictCallChain inner
    _ -> false

stepClosureStmt :: PurityEnv -> Maybe (Set String) -> PhpExpr -> Maybe (Set String)
stepClosureStmt env acc stmt = case acc of
  Nothing -> Nothing
  Just clos -> case stmt of
    PhpAssign v rhs | isPureLocalExpr env clos rhs -> Just (Set.delete v clos)
    PhpReturn rhs | isPureLocalExpr env clos rhs -> Just clos
    _ -> Nothing

-- | Return the number of leading curried call stages that form a closed,
-- | proven-pure same-module prefix (including one pure closure application when
-- | the callee returns a proven-pure combinator closure), leaving at least one
-- | trailing dynamic stage.
selectPureLocalPrefix
  :: PurityEnv -> Set String -> PhpExpr -> Array (Array PhpExpr) -> Maybe Int
selectPureLocalPrefix env cafLocals root stages = do
  k <- localFnKey env root
  info <- Map.lookup k env.pureLocalFns
  let
    maxArgs = if info.returnsPureClosure then info.arity + 1 else info.arity
    Tuple prefixLen argCount = go maxArgs 0 0 stages
  if argCount >= info.arity && prefixLen < A.length stages then Just prefixLen else Nothing
  where
  go maxArgs len n arr = case A.uncons arr of
    Just { head: stage, tail }
      | n + A.length stage <= maxArgs
      , all (isPureClosed env cafLocals) stage ->
          go maxArgs (len + 1) (n + A.length stage) tail
    _ -> Tuple len n
