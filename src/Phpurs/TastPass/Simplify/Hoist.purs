-- | General TAST hoisting & scalar-replacement helpers for `Phpurs.TastPass.Simplify`:
-- | 1. Inline `Let x (Var q) body` when `x` is only called directly (turns indirect
-- |    `$GLOBALS` closure calls into direct calls / `new` constructors).
-- | 2. Push single-field `GetCtorField` projections through `Branch`/`Let`/`EffectBind`
-- |    into constructor leaves, eliminating intermediate `Tuple`/`Either`/`Maybe` boxes.
-- | 3. Float a uniform leading `Abs` parameter out of pure O(1) `Branch`/`Let` dispatch
-- |    in self-recursive bindings (`StateT`/`ReaderT` style), unlocking direct TCO loops.
module Phpurs.TastPass.Simplify.Hoist
  ( tryFloatRecAbs
  , tryInlineVarCallLet
  , tryPushCtorProjection
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..))
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Simplify.DataElim (matchCtorVal)
import Phpurs.TastPass.Simplify.Scope (countLevel, mapNonShadowed, maxLevel)
import Phpurs.TastPass.Simplify.Support
  ( collectFlatApps
  , exprSize
  , isCheapPure
  , isLocalLevel
  , peel
  )
import PureScript.Backend.Optimizer.CoreFn (Ident(..), Literal(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendOperatorNum(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )

-- | Inline `let x = Var q in body` when every use of `x` is a direct `App` head,
-- | turning indirect `$GLOBALS` closure calls into direct calls or constructors.
tryInlineVarCallLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineVarCallLet lvl val body = case peel val of
  Var _ | countLevel lvl body > 0 && allUsesAreCallHead lvl body ->
    Just (replaceLocal lvl val body)
  _ -> Nothing

allUsesAreCallHead :: Level -> NeutralExpr -> Boolean
allUsesAreCallHead target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    App fn args
      | isLocalLevel target fn -> A.all go (NEA.toArray args)
    Let _ l v b -> go v && (l == target || go b)
    EffectBind _ l v b -> go v && (l == target || go b)
    Abs ps b -> A.any (\(Tuple _ l) -> l == target) (NEA.toArray ps) || go b
    UncurriedAbs ps b -> A.any (\(Tuple _ l) -> l == target) ps || go b
    UncurriedEffectAbs ps b -> A.any (\(Tuple _ l) -> l == target) ps || go b
    LetRec l binds b ->
      l == target || (A.all (\(Tuple _ v) -> go v) (NEA.toArray binds) && go b)
    other -> foldl (\acc child -> acc && go child) true other

replaceLocal :: Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
replaceLocal target rep = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == target -> rep
    other -> mapNonShadowed target go other

-- | Push a uniform single-field constructor projection on a `Let` or `EffectBind`
-- | binder into all leaves of its RHS (`Branch`/`Let`/`EffectBind`/`EffectPure`).
tryPushCtorProjection
  :: Boolean -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryPushCtorProjection isEffect ident lvl val body = do
  { ctor, idx } <- findUniformCtorProj lvl body
  val' <- projectValue isEffect false ctor idx val
  let body' = rewriteUniformProj lvl ident body
  pure
    ( NeutralExpr
        ( if isEffect then EffectBind ident lvl val' body'
          else Let ident lvl val' body'
        )
    )

data ProjState
  = ProjNone
  | ProjSingle (Qualified Ident) Int
  | ProjInvalid

findUniformCtorProj :: Level -> NeutralExpr -> Maybe { ctor :: Qualified Ident, idx :: Int }
findUniformCtorProj target expr = case scan expr ProjNone of
  ProjSingle ctor idx -> Just { ctor, idx }
  _ -> Nothing
  where
  merge s ctor idx = case s of
    ProjNone -> ProjSingle ctor idx
    ProjSingle c i | c == ctor && i == idx -> s
    _ -> ProjInvalid
  scan (NeutralExpr syntax) st = case st of
    ProjInvalid -> ProjInvalid
    _ -> case syntax of
      Local _ l | l == target -> ProjInvalid
      Accessor arg (GetCtorField ctor _ _ _ _ idx) | isLocalLevel target arg ->
        merge st ctor idx
      Let _ l v b ->
        let
          st1 = scan v st
        in
          if l == target then st1 else scan b st1
      EffectBind _ l v b ->
        let
          st1 = scan v st
        in
          if l == target then st1 else scan b st1
      Abs ps b ->
        if A.any (\(Tuple _ l) -> l == target) (NEA.toArray ps) then st else scan b st
      UncurriedAbs ps b ->
        if A.any (\(Tuple _ l) -> l == target) ps then st else scan b st
      UncurriedEffectAbs ps b ->
        if A.any (\(Tuple _ l) -> l == target) ps then st else scan b st
      LetRec l binds b ->
        if l == target then st
        else scan b (foldl (\s (Tuple _ v) -> scan v s) st (NEA.toArray binds))
      other -> foldl (\s child -> scan child s) st other

rewriteUniformProj :: Level -> Maybe Ident -> NeutralExpr -> NeutralExpr
rewriteUniformProj target ident = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetCtorField _ _ _ _ _ _) | isLocalLevel target arg ->
      NeutralExpr (Local ident target)
    other -> mapNonShadowed target go other

projectValue
  :: Boolean -> Boolean -> Qualified Ident -> Int -> NeutralExpr -> Maybe NeutralExpr
projectValue isEffect sawControl ctor idx expr = case peel expr of
  Branch pairs def -> do
    pairs' <- traverse (\(Pair c b) -> Pair c <$> projectValue isEffect true ctor idx b) pairs
    def' <- case peel def of
      Fail _ -> pure def
      _ -> projectValue isEffect true ctor idx def
    pure (NeutralExpr (Branch pairs' def'))
  Let id l v b ->
    NeutralExpr <<< Let id l v <$> projectValue isEffect true ctor idx b
  EffectBind id l m k | isEffect ->
    NeutralExpr <<< EffectBind id l m <$> projectValue true true ctor idx k
  EffectDefer m | isEffect ->
    NeutralExpr <<< EffectDefer <$> projectValue true true ctor idx m
  EffectPure v | isEffect && sawControl ->
    NeutralExpr <<< EffectPure <$> projectValue false true ctor idx v
  _ | not isEffect && sawControl ->
    extractCtorField ctor idx expr
  _ -> Nothing

extractCtorField :: Qualified Ident -> Int -> NeutralExpr -> Maybe NeutralExpr
extractCtorField ctor idx expr = case matchCtorVal expr of
  Just { qual, fields } | qual == ctor ->
    case A.index fields idx of
      Just (Tuple _ v)
        | A.all (\(Tuple i (Tuple _ e)) -> i == idx || isCheapPure e)
            (A.mapWithIndex Tuple fields) -> Just v
      _ -> Nothing
  _ -> Nothing

-- | Float a uniform leading `Abs` parameter out of pure O(1) `Branch`/`Let`
-- | dispatch in a self-recursive binding when the body self-applies with an extra
-- | argument, turning closure-returning monadic recursion into direct TCO.
tryFloatRecAbs :: ModuleName -> Ident -> NeutralExpr -> NeutralExpr
tryFloatRecAbs modName ident expr = case peel expr of
  Abs params body
    | hasOverAppliedSelfCall (Qualified (Just modName) ident) (NEA.length params) body ->
        let
          fresh = Level (maxLevel expr + 1)
        in
          case floatOneAbs fresh body of
            Just body' ->
              NeutralExpr (Abs (NEA.snoc params (Tuple (Just (Ident "s")) fresh)) body')
            Nothing -> expr
  _ -> expr

hasOverAppliedSelfCall :: Qualified Ident -> Int -> NeutralExpr -> Boolean
hasOverAppliedSelfCall self arity = go
  where
  go e@(NeutralExpr syntax) = case syntax of
    App _ _ ->
      let
        Tuple head args = collectFlatApps e
      in
        case peel head of
          Var q | q == self && A.length args > arity -> true
          _ -> foldl (\acc child -> acc || go child) false syntax
    _ -> foldl (\acc child -> acc || go child) false syntax

floatOneAbs :: Level -> NeutralExpr -> Maybe NeutralExpr
floatOneAbs fresh expr = case peel expr of
  Abs ps body ->
    let
      Tuple _ pLvl = NEA.head ps
      body' = renameBinder pLvl (Just (Ident "s")) fresh body
    in
      case NEA.fromArray (NEA.tail ps) of
        Just rest -> Just (NeutralExpr (Abs rest body'))
        Nothing -> Just body'
  Let id l v b | isCheapFloatExpr v ->
    NeutralExpr <<< Let id l v <$> floatOneAbs fresh b
  Branch pairs def
    | A.all (\(Pair c _) -> isCheapFloatExpr c) (NEA.toArray pairs) ->
        case peel def of
          Fail _ | isTotalTagBranch (NEA.toArray pairs) -> do
            pairs' <- traverse (\(Pair c b) -> Pair c <$> floatOneAbs fresh b) pairs
            pure (NeutralExpr (Branch pairs' def))
          Fail _ -> Nothing
          _ -> do
            pairs' <- traverse (\(Pair c b) -> Pair c <$> floatOneAbs fresh b) pairs
            def' <- floatOneAbs fresh def
            pure (NeutralExpr (Branch pairs' def'))
  _ -> Nothing

renameBinder :: Level -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr
renameBinder old newIdent newLvl = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l | l == old -> NeutralExpr (Local newIdent newLvl)
    other -> mapNonShadowed old go other

isCheapFloatExpr :: NeutralExpr -> Boolean
isCheapFloatExpr expr = exprSize expr <= Budget.inputNodes && go expr
  where
  go e = case peel e of
    Lit (LitInt _) -> true
    Lit (LitNumber _) -> true
    Lit (LitString _) -> true
    Lit (LitChar _) -> true
    Lit (LitBoolean _) -> true
    Local _ _ -> true
    Var _ -> true
    PrimUndefined -> true
    Accessor target _ -> go target
    CtorSaturated _ _ _ _ fields -> A.all (\(Tuple _ v) -> go v) fields
    PrimOp (Op1 _ a) -> go a
    PrimOp (Op2 op a b) -> isSafeOp op b && go a && go b
    Branch pairs def ->
      A.all (\(Pair c b) -> go c && go b) (NEA.toArray pairs) && go def
    Let _ _ v b -> go v && go b
    UncurriedApp fn args -> isArrayIndexImpl fn && A.all go args
    App _ _ ->
      let
        Tuple head args = collectFlatApps e
      in
        isArrayIndexImpl head && A.all go args
    _ -> false
  isArrayIndexImpl fn = case peel fn of
    Var (Qualified (Just (ModuleName "Data.Array")) (Ident "indexImpl")) -> true
    _ -> false
  isSafeOp op rhs = case op of
    OpIntNum OpDivide -> nonZeroInt rhs
    OpIntNum OpMod -> nonZeroInt rhs
    _ -> true
  nonZeroInt e = case peel e of
    Lit (LitInt k) -> k /= 0
    _ -> false

isTotalTagBranch :: Array (Pair NeutralExpr) -> Boolean
isTotalTagBranch pairs =
  let
    tags = A.mapMaybe (\(Pair c _) -> matchIsTag c) pairs
    has m i = A.elem (Qualified (Just (ModuleName m)) (Ident i)) tags
  in
    (has "Data.Maybe" "Just" && has "Data.Maybe" "Nothing")
      || (has "Data.Either" "Left" && has "Data.Either" "Right")

matchIsTag :: NeutralExpr -> Maybe (Qualified Ident)
matchIsTag expr = case peel expr of
  PrimOp (Op1 (OpIsTag tag) _) -> Just tag
  _ -> Nothing
