-- | General typed-AST simplifications on `NeutralExpr`:
-- | 1. Immediate beta-reduction of `App (Abs ...) args` and `UncurriedApp (UncurriedAbs ...) args`.
-- | 2. Single-use `Branch` application commutation (`App (Branch ...) [arg]`), eliminating
-- |    monadic bind continuation closures (`Either`, `Maybe`, parsers, codecs).
-- | 3. Single-use `Let`-bound lambda inlining when the single occurrence is in direct call position.
-- | 4. Deforestation of primitive `Data.Ord.ord*Impl` comparisons tested only via `OpIsTag`.
-- | 5. Record literal projection & non-escaping record `Let` scalar replacement.
-- | 6. Effect monad normalizations and `Effect.Ref` / `ST.Internal.modifyImpl` lowering to `PrimEffect`.
module Phpurs.TastPass.Simplify (optimize) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Simplify.Algebra
  ( betaReduceApp
  , flattenKnownPartialApp
  , liftLetOutOfApp
  , simplifyStringLenZeroCmp
  , tryEtaExpandFoldCallback
  , tryLowerConst
  )
import Phpurs.TastPass.Simplify.Branches
  ( commuteBranchApp
  , foldConstBranches
  , simplifyIdentityBranchRewraps
  , tryCollapseIdentityBranch
  , tryCommuteLetBranch
  )
import Phpurs.TastPass.Simplify.Compose (tryLowerCompose)
import Phpurs.TastPass.Simplify.DataElim
  ( tryElimCtorLet
  , tryElimRecordLet
  , tryProjectCtorField
  , tryProjectLitRecord
  )
import Phpurs.TastPass.Simplify.Effects (tryLowerEffectRef, tryLowerTransformerDict)
import Phpurs.TastPass.Simplify.Hoist
  ( tryFloatRecAbs
  , tryInlineVarCallLet
  , tryPushCtorProjection
  )
import Phpurs.TastPass.Simplify.Inline
  ( tryInlineConstLet
  , tryInlinePartialLocalApp
  , tryInlinePgFailLet
  , tryUncurrySaturatedLetRec
  )
import Phpurs.TastPass.Simplify.JoinPoint (tryInlineJoinPointLet)
import Phpurs.TastPass.Simplify.Lazy (tryFuseLazyLet, tryLowerForceDefer)
import Phpurs.TastPass.Simplify.OrdDeforest
  ( matchOrdImpl
  , ordTagOf
  , tryDeforestOrdLet
  , tryFoldTrichotomyBranch
  )
import Phpurs.TastPass.Simplify.PartialHof (collectLocalHofs, trySpecializeTopApp)
import Phpurs.TastPass.Simplify.Scope (countLevel, freeLevels, maxLevel, renameLevel)
import Phpurs.TastPass.Simplify.SingleCall (tryInlineSingleCallLet)
import Phpurs.TastPass.Simplify.Support
  ( SimplifyCtx
  , extractQualIdent
  , isCheapPure
  , isLocalLevel
  , isNeutralEffectNode
  , peel
  , samePurePath
  , wrapLets
  )
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Qualified(..))
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendOperator2(..)
  , BackendSyntax(..)
  , Level(..)
  , Pair(..)
  )
import PureScript.Backend.Optimizer.Syntax as Syn

optimize :: BackendModule -> BackendModule
optimize mod = go 3 mod
  where
  go remaining curMod =
    let
      arities = collectLocalArities curMod
      hofs = collectLocalHofs curMod
      ctx = { modName: curMod.name, localArities: arities }
      nextBindings = map
        ( \g -> g
            { bindings = map
                ( \(Tuple ident expr) ->
                    let
                      spec =
                        if g.recursive then expr
                        else case trySpecializeTopApp curMod.name arities hofs ident expr of
                          Just s -> s
                          Nothing -> expr
                      base = flattenTopAbs (simplify ctx Budget.simplifyDepth spec)
                      floated =
                        if g.recursive && A.length g.bindings == 1 then
                          tryFloatRecAbs curMod.name ident base
                        else base
                    in
                      Tuple ident floated
                )
                g.bindings
            }
        )
        curMod.bindings
      nextMod = curMod { bindings = nextBindings }
      nextArities = collectLocalArities nextMod
    in
      if remaining <= 1 || nextArities == arities then nextMod
      else go (remaining - 1) nextMod

collectLocalArities :: BackendModule -> Map Ident Int
collectLocalArities mod =
  foldl
    ( \acc g ->
        foldl
          ( \m (Tuple ident expr) -> case peel expr of
              Abs params _ -> Map.insert ident (A.length (NEA.toArray params)) m
              _ -> m
          )
          acc
          g.bindings
    )
    Map.empty
    mod.bindings

-- | Flatten nested `Abs` only at top-level binding boundaries (e.g. after
-- | `LetRecLift` lifts an intermediate `LetRec` out of `\x -> let rec ... in \y z -> ...`).
-- | Avoids merging inner callbacks whose declared arity is matched by `ArrayLoops`
-- | or `tryLowerCompose`, or whose partial-application call depth would double.
flattenTopAbs :: NeutralExpr -> NeutralExpr
flattenTopAbs (NeutralExpr syntax) = case syntax of
  Typed ty inner -> NeutralExpr (Typed ty (flattenTopAbs inner))
  Syn.TypeApp inner ty -> NeutralExpr (Syn.TypeApp (flattenTopAbs inner) ty)
  Abs ps body -> case peel body of
    Abs qs innerBody ->
      let
        psArr = NEA.toArray ps
        qsArr = NEA.toArray qs
        pLvls = Set.fromFoldable (map (\(Tuple _ l) -> l) psArr)
      in
        if A.all (\(Tuple _ l) -> not (Set.member l pLvls)) qsArr then
          case NEA.fromArray (psArr <> qsArr) of
            Just merged -> flattenTopAbs (NeutralExpr (Abs merged innerBody))
            Nothing -> NeutralExpr (Abs ps body)
        else NeutralExpr (Abs ps body)
    _ -> NeutralExpr (Abs ps body)
  other -> NeutralExpr other

simplify :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
simplify ctx fuel (NeutralExpr syntax) =
  let
    descended = NeutralExpr (map (simplify ctx fuel) syntax)
  in
    if fuel <= 0 then descended else step ctx fuel descended

step :: SimplifyCtx -> Int -> NeutralExpr -> NeutralExpr
step _ fuel expr | fuel <= 0 = expr
step ctx fuel expr@(NeutralExpr syntax) = case syntax of
  App fn args -> stepApp ctx fuel expr fn args
  UncurriedApp fn args ->
    case tryLowerEffectRef expr of
      Just lowered -> simplify ctx (fuel - 1) lowered
      Nothing -> case peel fn of
        UncurriedAbs params body | A.length params == A.length args ->
          simplify ctx (fuel - 1) (wrapLets (A.zip params args) body)
        _ -> expr
  Accessor target (GetProp prop) ->
    case tryProjectLitRecord target prop of
      Just projected -> simplify ctx (fuel - 1) projected
      Nothing -> expr
  Accessor target (GetCtorField _ _ _ _ _ idx) ->
    case tryProjectCtorField target idx of
      Just projected -> simplify ctx (fuel - 1) projected
      Nothing -> expr
  CtorSaturated (Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")) _ _ _
    [ Tuple _ f0, Tuple _ f1 ]
    | Accessor s0 (GetCtorField _ _ _ _ _ 0) <- peel f0
    , Accessor s1 (GetCtorField _ _ _ _ _ 1) <- peel f1
    , samePurePath s0 s1 -> s0
  Let ident lvl val body -> stepLet ctx fuel ident lvl val body
  LetRec goLvl binds recBody ->
    case tryUncurrySaturatedLetRec goLvl binds recBody of
      Just uncurried -> simplify ctx (fuel - 1) uncurried
      Nothing -> expr
  EffectBind ident lvl val body -> stepEffectBind ctx fuel expr ident lvl val body
  Branch pairs def -> stepBranch ctx fuel expr pairs def
  PrimOp (Op1 (OpIsTag tag) arg) ->
    case ordTagOf tag, matchOrdImpl arg of
      Just cmpOp, Just { op, left, right } ->
        NeutralExpr (PrimOp (Op2 (op cmpOp) left right))
      _, _ -> expr
  PrimOp (Op2 (OpIntOrd cmpOp) left right) ->
    case simplifyStringLenZeroCmp cmpOp left right of
      Just simplified -> simplified
      Nothing -> expr
  Abs params body
    | [ Tuple _ pLvl ] <- NEA.toArray params
    , App fn args <- peel body
    , [ arg ] <- NEA.toArray args
    , Local _ aLvl <- peel arg
    , aLvl == pLvl
    , Local _ fLvl <- peel fn
    , fLvl /= pLvl -> fn
  _ -> expr

stepApp
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> NeutralExpr
stepApp ctx fuel expr fn args =
  case tryLowerEffectRef expr of
    Just lowered -> simplify ctx (fuel - 1) lowered
    Nothing -> case tryLowerTransformerDict expr of
      Just loweredT -> simplify ctx (fuel - 1) loweredT
      Nothing -> stepAppRest ctx fuel expr fn args

stepAppRest
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> NeutralExpr
  -> NEA.NonEmptyArray NeutralExpr
  -> NeutralExpr
stepAppRest ctx fuel expr fn args =
  case tryLowerForceDefer expr of
    Just forced -> simplify ctx (fuel - 1) forced
    Nothing -> case tryLowerConst expr of
      Just reducedConst -> simplify ctx (fuel - 1) reducedConst
      Nothing -> case tryLowerCompose expr of
        Just composed -> simplify ctx (fuel - 1) composed
        Nothing -> case tryEtaExpandFoldCallback expr of
          Just etaExpanded -> simplify ctx (fuel - 1) etaExpanded
          Nothing -> case betaReduceApp fn (NEA.toArray args) of
            Just reduced -> simplify ctx (fuel - 1) reduced
            Nothing -> case flattenKnownPartialApp ctx fn args of
              Just flattened -> simplify ctx (fuel - 1) flattened
              Nothing -> case liftLetOutOfApp fn args of
                Just lifted -> simplify ctx (fuel - 1) lifted
                Nothing -> case commuteBranchApp fn (NEA.toArray args) of
                  Just commuted -> simplify ctx (fuel - 1) commuted
                  Nothing -> expr

stepLet
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLet ctx fuel ident lvl val body =
  if isLocalLevel lvl body then
    simplify ctx (fuel - 1) val
  else if countLevel lvl body == 0 && isCheapPure val then
    simplify ctx (fuel - 1) body
  else case peel val of
    Let id2 l2 v1 v2 | l2 == lvl || not (Set.member l2 (freeLevels body)) ->
      let
        Tuple l2' v2' =
          if l2 == lvl then
            let
              fresh = Level (max (maxLevel val) (maxLevel body) + 1)
            in
              Tuple fresh (renameLevel l2 fresh v2)
          else Tuple l2 v2
      in
        simplify ctx (fuel - 1)
          (NeutralExpr (Let id2 l2' v1 (NeutralExpr (Let ident lvl v2' body))))
    _ -> case peel body of
      EffectBind id2 l2 target innerBody
        | isLocalLevel lvl target && countLevel lvl innerBody == 0 ->
            simplify ctx (fuel - 1) (NeutralExpr (EffectBind id2 l2 val innerBody))
      EffectDefer deferred
        | isNeutralEffectNode val
        , EffectBind id2 l2 target innerBody <- peel deferred
        , isLocalLevel lvl target && countLevel lvl innerBody == 0 ->
            simplify ctx (fuel - 1)
              (NeutralExpr (EffectDefer (NeutralExpr (EffectBind id2 l2 val innerBody))))
      _ -> stepLetRewrites ctx fuel ident lvl val body

stepLetRewrites
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLetRewrites ctx fuel ident lvl val body =
  case tryElimRecordLet lvl val body of
    Just elim -> simplify ctx (fuel - 1) elim
    Nothing -> case tryElimCtorLet lvl val body of
      Just elimCtor -> simplify ctx (fuel - 1) elimCtor
      Nothing -> case tryPushCtorProjection false ident lvl val body of
        Just pushed -> simplify ctx (fuel - 1) pushed
        Nothing -> case tryInlineVarCallLet lvl val body of
          Just inlinedVar -> simplify ctx (fuel - 1) inlinedVar
          Nothing -> stepLetRewritesRest ctx fuel ident lvl val body

stepLetRewritesRest
  :: SimplifyCtx -> Int -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> NeutralExpr
stepLetRewritesRest ctx fuel ident lvl val body =
  case tryDeforestOrdLet lvl val body of
    Just deforested -> simplify ctx (fuel - 1) deforested
    Nothing -> case tryInlineConstLet lvl val body of
      Just inlinedConst -> simplify ctx (fuel - 1) inlinedConst
      Nothing -> case tryInlinePgFailLet lvl val body of
        Just inlinedPg -> simplify ctx (fuel - 1) inlinedPg
        Nothing -> case tryInlinePartialLocalApp ctx lvl val body of
          Just inlinedPartial -> simplify ctx (fuel - 1) inlinedPartial
          Nothing -> case tryFuseLazyLet lvl val body of
            Just fusedLazy -> simplify ctx (fuel - 1) fusedLazy
            Nothing -> case tryInlineSingleCallLet lvl val body of
              Just inlined -> simplify ctx (fuel - 1) inlined
              Nothing -> case tryInlineJoinPointLet lvl val body of
                Just inlinedJoin -> simplify ctx (fuel - 1) inlinedJoin
                Nothing -> case tryCommuteLetBranch ident lvl val body of
                  Just commuted -> simplify ctx (fuel - 1) commuted
                  Nothing -> NeutralExpr (Let ident lvl val body)

stepEffectBind
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> Maybe Ident
  -> Level
  -> NeutralExpr
  -> NeutralExpr
  -> NeutralExpr
stepEffectBind ctx fuel expr ident lvl val body = case peel val of
  EffectBind id2 l2 m k | l2 == lvl || not (Set.member l2 (freeLevels body)) ->
    let
      Tuple l2' k' =
        if l2 == lvl then
          let
            fresh = Level (max (maxLevel val) (maxLevel body) + 1)
          in
            Tuple fresh (renameLevel l2 fresh k)
        else Tuple l2 k
    in
      simplify ctx (fuel - 1)
        (NeutralExpr (EffectBind id2 l2' m (NeutralExpr (EffectBind ident lvl k' body))))
  Let id2 l2 v m
    | isNeutralEffectNode m && (l2 == lvl || not (Set.member l2 (freeLevels body))) ->
        let
          Tuple l2' m' =
            if l2 == lvl then
              let
                fresh = Level (max (maxLevel val) (maxLevel body) + 1)
              in
                Tuple fresh (renameLevel l2 fresh m)
            else Tuple l2 m
        in
          simplify ctx (fuel - 1)
            (NeutralExpr (Let id2 l2' v (NeutralExpr (EffectBind ident lvl m' body))))
  EffectPure v | isNeutralEffectNode body ->
    simplify ctx (fuel - 1) (NeutralExpr (Let ident lvl v body))
  _ -> case tryPushCtorProjection true ident lvl val body of
    Just pushed -> simplify ctx (fuel - 1) pushed
    Nothing -> expr

stepBranch
  :: SimplifyCtx
  -> Int
  -> NeutralExpr
  -> NEA.NonEmptyArray (Pair NeutralExpr)
  -> NeutralExpr
  -> NeutralExpr
stepBranch ctx fuel expr pairs def = case foldConstBranches (NEA.toArray pairs) def of
  Just folded -> simplify ctx (fuel - 1) folded
  Nothing -> case NEA.toArray pairs of
    [ Pair cond thenExpr ]
      | PrimOp (Op1 (OpIsTag tag) subj) <- peel cond
      , Local _ l1 <- peel subj
      , Local _ l2 <- peel def
      , l1 == l2
      , CtorSaturated ctorMod _ _ ctorName [] <- peel thenExpr
      , ctorMod == tag || unwrap ctorName == unwrap (extractQualIdent tag) ->
          def
    pairsArr -> case tryCollapseIdentityBranch pairsArr of
      Just idRes -> simplify ctx (fuel - 1) idRes
      Nothing -> case tryFoldTrichotomyBranch pairsArr of
        Just triRes -> simplify ctx (fuel - 1) triRes
        Nothing -> case simplifyIdentityBranchRewraps pairsArr of
          Just pairsArr' -> case NEA.fromArray pairsArr' of
            Just nePairs -> simplify ctx (fuel - 1) (NeutralExpr (Branch nePairs def))
            Nothing -> expr
          Nothing -> expr
