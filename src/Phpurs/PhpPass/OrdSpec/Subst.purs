-- | Ordering-result substitution (`instanceof LT/EQ/GT` -> native/pair checks)
-- | with flow-sensitive tag exclusion tracking for `Phpurs.PhpPass.OrdSpec`.
module Phpurs.PhpPass.OrdSpec.Subst
  ( SubstCtx
  , substOrdVar
  ) where

import Prelude

import Data.Array as A
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpAst.Analysis (blockTerminates)
import Phpurs.PhpAst.Traversal (mapChildren)
import Phpurs.PhpPass.OrdSpec.Pairs (modeOrdCond, modeOrdCondNeg)
import Phpurs.PhpPass.OrdSpec.Support (OrdMode, allOrdTags, isOrdClass)

type SubstCtx =
  { mode :: OrdMode
  , ordVar :: String
  , aRef :: PhpExpr
  , bRef :: PhpExpr
  , mbPair0 :: Maybe { a0 :: PhpExpr, b0 :: PhpExpr }
  }

-- | Substitute all `instanceof LT/EQ/GT` tests on `ordVar` in `restStmts`,
-- | tracking ordering tags already excluded by earlier unconditionally-exiting
-- | branches in the same sequential block.
substOrdVar :: SubstCtx -> Array PhpExpr -> Array PhpExpr
substOrdVar ctx = substOrdBlock ctx Set.empty

substOrdBlock :: SubstCtx -> Set String -> Array PhpExpr -> Array PhpExpr
substOrdBlock ctx excluded stmts = case A.uncons stmts of
  Nothing -> []
  Just { head: stmt, tail: rest } -> case stmt of
    PhpLabel _ -> A.cons stmt (substOrdBlock ctx Set.empty rest)
    PhpIf (PhpInstanceOf (PhpVar v) cls) t [] | v == ctx.ordVar && isOrdClass cls ->
      substOrdTagIf ctx excluded cls t rest
    PhpIf cond t e ->
      let
        cond' = substOrdExpr ctx excluded cond
        t' = substOrdBlock ctx Set.empty t
        e' = substOrdBlock ctx Set.empty e
      in
        A.cons (PhpIf cond' t' e') (substOrdBlock ctx excluded rest)
    PhpWhile cond b ->
      A.cons (PhpWhile (substOrdExpr ctx Set.empty cond) (substOrdBlock ctx Set.empty b))
        (substOrdBlock ctx excluded rest)
    PhpSwitch subj cases def ->
      A.cons
        ( PhpSwitch (substOrdExpr ctx excluded subj)
            ( map
                ( \c ->
                    { matchCases: map (substOrdExpr ctx Set.empty) c.matchCases
                    , stmts: substOrdBlock ctx Set.empty c.stmts
                    }
                )
                cases
            )
            (map (substOrdBlock ctx Set.empty) def)
        )
        (substOrdBlock ctx excluded rest)
    other -> A.cons (substOrdExpr ctx excluded other) (substOrdBlock ctx excluded rest)

substOrdTagIf
  :: SubstCtx -> Set String -> String -> Array PhpExpr -> Array PhpExpr -> Array PhpExpr
substOrdTagIf ctx excluded cls t rest =
  let
    t' = substOrdBlock ctx Set.empty t
    otherTwo = Set.delete cls allOrdTags
  in
    if Set.subset otherTwo excluded then
      -- Both other ordering outcomes already unconditionally exited, so
      -- this branch is guaranteed taken (exact semantics preserved).
      t' <> substOrdBlock ctx (Set.insert cls excluded) rest
    else
      let
        cond' = modeOrdCond ctx.mode excluded cls ctx.aRef ctx.bRef ctx.mbPair0
        excluded' = if blockTerminates t' then Set.insert cls excluded else excluded
      in
        A.cons (PhpIf cond' t' []) (substOrdBlock ctx excluded' rest)

substOrdExpr :: SubstCtx -> Set String -> PhpExpr -> PhpExpr
substOrdExpr ctx excluded = go
  where
  go expr = case expr of
    PhpUnaryOp "!" (PhpInstanceOf (PhpVar v) cls) | v == ctx.ordVar && isOrdClass cls ->
      modeOrdCondNeg ctx.mode cls ctx.aRef ctx.bRef
    PhpInstanceOf (PhpVar v) cls | v == ctx.ordVar && isOrdClass cls ->
      modeOrdCond ctx.mode excluded cls ctx.aRef ctx.bRef ctx.mbPair0
    PhpIf cond t e ->
      PhpIf (go cond) (substOrdBlock ctx Set.empty t) (substOrdBlock ctx Set.empty e)
    PhpWhile cond b -> PhpWhile (go cond) (substOrdBlock ctx Set.empty b)
    PhpSwitch subj cases def ->
      PhpSwitch (go subj)
        ( map
            (\c -> { matchCases: map go c.matchCases, stmts: substOrdBlock ctx Set.empty c.stmts })
            cases
        )
        (map (substOrdBlock ctx Set.empty) def)
    PhpFunction _ _ _ _ -> expr
    PhpCompactFunction _ _ _ _ -> expr
    PhpTryCatch _ _ _ -> expr
    PhpCompactLoop _ _ _ _ -> expr
    PhpNativeFunction _ _ _ _ -> expr
    PhpUncurriedFunction _ _ _ _ -> expr
    PhpPrivateFunction _ _ _ _ -> expr
    PhpGlobalAssign _ _ -> expr
    _ -> mapChildren go expr
