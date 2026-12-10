-- | Direct projection and non-escaping `Let` scalar replacement for record
-- | literals and saturated ADT constructors.
module Phpurs.TastPass.Simplify.DataElim
  ( matchCtorVal
  , tryElimCtorLet
  , tryElimRecordLet
  , tryProjectCtorField
  , tryProjectLitRecord
  , tryProjectTaggedCtorField
  ) where

import Prelude

import Data.Array as A
import Data.Foldable (foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.TastPass.Common.NeutralExpr (LetFrame, collectFlatApps, local, peel, rewrapLetFrames)
import Phpurs.TastPass.Common.Scope
  ( allNonShadowed
  , countLevel
  , foldNonShadowed
  , mapNonShadowed
  , maxLevel
  )
import Phpurs.TastPass.Simplify.Scope (isAtomicSafe)
import Phpurs.TastPass.Simplify.Support (isPureAllocOrAtom)
import PureScript.Backend.Optimizer.CoreFn
  ( Ident(..)
  , Literal(..)
  , ModuleName(..)
  , Prop(..)
  , Qualified(..)
  )
import PureScript.Backend.Optimizer.Semantics (NeutralExpr(..))
import PureScript.Backend.Optimizer.Syntax
  ( BackendAccessor(..)
  , BackendOperator(..)
  , BackendOperator1(..)
  , BackendSyntax(..)
  , Level(..)
  )

-- | Direct field projection on a saturated constructor (or known standard
-- | saturated constructor application) when all dropped fields are pure.
tryProjectCtorField :: NeutralExpr -> Int -> Maybe NeutralExpr
tryProjectCtorField target idx = matchCtorVal target >>= \m -> projectFromFields m.fields idx

-- | Like `tryProjectCtorField`, requiring the constructor qualifier to equal `ctor`.
tryProjectTaggedCtorField :: Qualified Ident -> Int -> NeutralExpr -> Maybe NeutralExpr
tryProjectTaggedCtorField ctor idx expr = case matchCtorVal expr of
  Just { qual, fields } | qual == ctor -> projectFromFields fields idx
  _ -> Nothing

projectFromFields :: Array (Tuple String NeutralExpr) -> Int -> Maybe NeutralExpr
projectFromFields fields idx = case A.index fields idx of
  Just (Tuple _ v)
    | A.all (\(Tuple i (Tuple _ e)) -> i == idx || isPureAllocOrAtom e)
        (A.mapWithIndex Tuple fields) -> Just v
  _ -> Nothing

matchCtorVal
  :: NeutralExpr -> Maybe { qual :: Qualified Ident, fields :: Array (Tuple String NeutralExpr) }
matchCtorVal expr = case peel expr of
  CtorSaturated qual _ _ _ fields -> Just { qual, fields }
  App _ _ ->
    let
      Tuple head args = collectFlatApps expr
    in
      case peel head, args of
        Var q@(Qualified (Just (ModuleName "Data.Tuple")) (Ident "Tuple")), [ a, b ] ->
          Just { qual: q, fields: [ Tuple "value0" a, Tuple "value1" b ] }
        Var q@(Qualified (Just (ModuleName "Data.Either")) (Ident "Left")), [ a ] ->
          Just { qual: q, fields: [ Tuple "value0" a ] }
        Var q@(Qualified (Just (ModuleName "Data.Either")) (Ident "Right")), [ a ] ->
          Just { qual: q, fields: [ Tuple "value0" a ] }
        Var q@(Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")), [ a ] ->
          Just { qual: q, fields: [ Tuple "value0" a ] }
        _, _ -> Nothing
  _ -> Nothing

-- | Shared scalar-replacement frame builder: keeps atomic used fields inline,
-- | binds non-atomic used fields (and non-pure unused fields when
-- | `keepUnusedImpure` is true) into fresh `Let` frames in evaluation order.
buildScalarFields
  :: forall k
   . Ord k
  => Boolean
  -> Int
  -> NeutralExpr
  -> Set k
  -> Array (Tuple k NeutralExpr)
  -> { frames :: Array LetFrame, fieldExprs :: Map k NeutralExpr }
buildScalarFields keepUnusedImpure startLvl body usedKeys entries =
  let
    res = foldl step { nextLvl: startLvl, frames: [], fieldExprs: Map.empty } entries
  in
    { frames: res.frames, fieldExprs: res.fieldExprs }
  where
  step acc (Tuple k v)
    | Set.member k usedKeys =
        if isAtomicSafe v body then
          acc { fieldExprs = Map.insert k v acc.fieldExprs }
        else
          let
            fLvl = Level acc.nextLvl
          in
            { nextLvl: acc.nextLvl + 1
            , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
            , fieldExprs: Map.insert k (NeutralExpr (Local Nothing fLvl)) acc.fieldExprs
            }
    | not keepUnusedImpure || isPureAllocOrAtom v = acc
    | otherwise =
        let
          fLvl = Level acc.nextLvl
        in
          acc
            { nextLvl = acc.nextLvl + 1
            , frames = A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
            }

-- | Scalar-replace a `Let`-bound saturated constructor when every use in `body`
-- | is a direct `GetCtorField` projection or `OpIsTag` check, preserving exact
-- | evaluation order for any non-pure unused fields.
tryElimCtorLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryElimCtorLet lvl val body = case matchCtorVal val of
  Just { qual, fields }
    | not (A.null fields)
    , countLevel lvl body > 0
    , allUsesAreCtorProj lvl body ->
        let
          usedIdxs = collectCtorFieldIdxs lvl body
          inBounds = A.all (\i -> i >= 0 && i < A.length fields) (A.fromFoldable usedIdxs)
        in
          if not inBounds then Nothing
          else
            let
              startLvl = max (maxLevel val) (maxLevel body) + 1
              entries = A.mapWithIndex (\i (Tuple _ v) -> Tuple i v) fields
              built = buildScalarFields true startLvl body usedIdxs entries
              rewritten = replaceCtorProjs lvl qual built.fieldExprs body
            in
              Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreCtorProj :: Level -> NeutralExpr -> Boolean
allUsesAreCtorProj target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    Accessor arg (GetCtorField _ _ _ _ _ _) | local target arg -> true
    PrimOp (Op1 (OpIsTag _) arg) | local target arg -> true
    other -> allNonShadowed target go other

collectCtorFieldIdxs :: Level -> NeutralExpr -> Set Int
collectCtorFieldIdxs target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetCtorField _ _ _ _ _ idx) | local target arg -> Set.singleton idx
    other -> foldNonShadowed target (\s child -> Set.union s (go child)) Set.empty other

replaceCtorProjs :: Level -> Qualified Ident -> Map Int NeutralExpr -> NeutralExpr -> NeutralExpr
replaceCtorProjs target qual fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetCtorField _ _ _ _ _ idx)
      | local target arg
      , Just rep <- Map.lookup idx fieldExprs -> rep
    PrimOp (Op1 (OpIsTag tag) arg)
      | local target arg ->
          NeutralExpr (Lit (LitBoolean (tag == qual)))
    other -> mapNonShadowed target go other

-- | Direct field projection on a record literal when all dropped fields are pure.
tryProjectLitRecord :: NeutralExpr -> String -> Maybe NeutralExpr
tryProjectLitRecord target prop = case peel target of
  Lit (LitRecord props) ->
    let
      found = A.find (\(Prop k _) -> k == prop) props
      othersPure = A.all (\(Prop k v) -> k == prop || isPureAllocOrAtom v) props
    in
      case found of
        Just (Prop _ v) | othersPure -> Just v
        _ -> Nothing
  _ -> Nothing

-- | Scalar-replace a `Let`-bound record literal when every use in `body` is a
-- | direct `GetProp` field projection and unused fields are pure.
tryElimRecordLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryElimRecordLet lvl val body = case peel val of
  Lit (LitRecord props) | countLevel lvl body > 0 && allUsesAreRecordGetProp lvl body ->
    let
      usedKeys = collectRecordGetProps lvl body
      entries = map (\(Prop k v) -> Tuple k v) props
      propMap = Map.fromFoldable entries
      allUsedPresent = A.all (\k -> Map.member k propMap) (A.fromFoldable usedKeys)
      unusedPure = A.all (\(Prop k v) -> Set.member k usedKeys || isPureAllocOrAtom v) props
    in
      if not (allUsedPresent && unusedPure) then Nothing
      else
        let
          startLvl = max (maxLevel val) (maxLevel body) + 1
          built = buildScalarFields false startLvl body usedKeys entries
          rewritten = replaceRecordGetProps lvl built.fieldExprs body
        in
          Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreRecordGetProp :: Level -> NeutralExpr -> Boolean
allUsesAreRecordGetProp target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    Accessor arg (GetProp _) | local target arg -> true
    other -> allNonShadowed target go other

collectRecordGetProps :: Level -> NeutralExpr -> Set String
collectRecordGetProps target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetProp k) | local target arg -> Set.singleton k
    other -> foldNonShadowed target (\s child -> Set.union s (go child)) Set.empty other

replaceRecordGetProps :: Level -> Map String NeutralExpr -> NeutralExpr -> NeutralExpr
replaceRecordGetProps target fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetProp k)
      | local target arg
      , Just rep <- Map.lookup k fieldExprs -> rep
    other -> mapNonShadowed target go other
