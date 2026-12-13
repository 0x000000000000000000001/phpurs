-- | Direct projection and non-escaping `Let` scalar replacement for record
-- | literals and saturated ADT constructors.
module Phpurs.TastPass.Simplify.DataElim
  ( matchCtorVal
  , tryElimCtorLet
  , tryElimRecordLet
  , tryInlineAtomicRecordLet
  , tryProjectCtorField
  , tryProjectEscapingRecordLet
  , tryProjectLitRecord
  , tryProjectTaggedCtorField
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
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
  , countLevelCap
  , foldNonShadowed
  , freeLevels
  , hasFreeLevel
  , mapNonShadowed
  , maxLevel
  )
import Phpurs.TastPass.Simplify.Scope (isAtomicSafe)
import Phpurs.TastPass.Simplify.Support (isPureAllocOrAtom, isStrictAtomicPure)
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
  , Pair(..)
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
        Var q@(Qualified (Just (ModuleName "Data.List.Types")) (Ident "Cons")), [ a, b ] ->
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
    , hasFreeLevel lvl body
    , allUsesAreCtorProj qual lvl body ->
        let
          usedIdxs = collectCtorFieldIdxs qual lvl body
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

matchTagCheck :: Level -> NeutralExpr -> Maybe (Qualified Ident)
matchTagCheck target cond = case peel cond of
  PrimOp (Op1 (OpIsTag tag) arg) | local target arg -> Just tag
  _ -> Nothing

allUsesAreCtorProj :: Qualified Ident -> Level -> NeutralExpr -> Boolean
allUsesAreCtorProj qual target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Local _ l -> l /= target
    Accessor arg (GetCtorField _ _ _ _ _ _) | local target arg -> true
    PrimOp (Op1 (OpIsTag _) arg) | local target arg -> true
    Branch pairs def -> goPairs (NEA.toArray pairs) def
    other -> allNonShadowed target go other
  goPairs arr def = case A.uncons arr of
    Nothing -> go def
    Just { head: Pair cond arm, tail } -> case matchTagCheck target cond of
      Just tag
        | tag == qual -> go arm
        | otherwise -> goPairs tail def
      Nothing -> go cond && go arm && goPairs tail def

collectCtorFieldIdxs :: Qualified Ident -> Level -> NeutralExpr -> Set Int
collectCtorFieldIdxs qual target = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetCtorField _ _ _ _ _ idx) | local target arg -> Set.singleton idx
    Branch pairs def -> goPairs (NEA.toArray pairs) def Set.empty
    other -> foldNonShadowed target (\s child -> Set.union s (go child)) Set.empty other
  goPairs arr def acc = case A.uncons arr of
    Nothing -> Set.union acc (go def)
    Just { head: Pair cond arm, tail } -> case matchTagCheck target cond of
      Just tag
        | tag == qual -> Set.union acc (go arm)
        | otherwise -> goPairs tail def acc
      Nothing -> goPairs tail def (Set.union acc (Set.union (go cond) (go arm)))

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
    Branch pairs def -> goPairs [] (NEA.toArray pairs) def
    other -> mapNonShadowed target go other
  goPairs kept arr def = case A.uncons arr of
    Nothing -> case NEA.fromArray kept of
      Just ne -> NeutralExpr (Branch ne (go def))
      Nothing -> go def
    Just { head: Pair cond arm, tail } -> case matchTagCheck target cond of
      Just tag
        | tag == qual -> case NEA.fromArray kept of
            Just ne -> NeutralExpr (Branch ne (go arm))
            Nothing -> go arm
        | otherwise -> goPairs kept tail def
      Nothing -> goPairs (A.snoc kept (Pair (go cond) (go arm))) tail def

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
  Lit (LitRecord props) | hasFreeLevel lvl body && allUsesAreRecordGetProp lvl body ->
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

-- | When a `Let`-bound record literal escapes (e.g. passed to a tail call or
-- | returned) yet also has direct `GetProp` reads in `body`, hoist any
-- | non-atomic projected fields into `Let` frames before the record and replace
-- | those `GetProp` reads with the hoisted atoms/locals.
tryProjectEscapingRecordLet
  :: Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryProjectEscapingRecordLet ident lvl val body = case peel val of
  Lit (LitRecord props) ->
    let
      usedKeys = collectRecordGetProps lvl body
    in
      if Set.isEmpty usedKeys then Nothing
      else
        let
          entries = map (\(Prop k v) -> Tuple k v) props
          propMap = Map.fromFoldable entries
          allUsedPresent = A.all (\k -> Map.member k propMap) (A.fromFoldable usedKeys)
        in
          if not allUsedPresent then Nothing
          else
            let
              startLvl = max (maxLevel val) (maxLevel body) + 1
              built = buildScalarFields false startLvl body usedKeys entries
              newProps = map
                ( \(Prop k v) -> Prop k
                    ( case Map.lookup k built.fieldExprs of
                        Just fExpr -> fExpr
                        Nothing -> v
                    )
                )
                props
              newVal = NeutralExpr (Lit (LitRecord newProps))
              rewritten = replaceRecordGetProps lvl built.fieldExprs body
            in
              Just (rewrapLetFrames built.frames (NeutralExpr (Let ident lvl newVal rewritten)))
  _ -> Nothing

-- | Inline a single-use `Let`-bound `LitRecord` whose fields are all strictly
-- | atomic and pure when that single use sits in a non-capturing strict `App`
-- | argument or `LitRecord` field (enabling nested `LitRecord` TCO scalarization).
tryInlineAtomicRecordLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryInlineAtomicRecordLet lvl val body = case peel val of
  Lit (LitRecord props)
    | A.all (\(Prop _ v) -> isAtomicRecField v) props
    , countLevelCap 2 lvl body == 1 ->
        rewriteAtomicRecUse lvl (freeLevels val) val Set.empty body
  _ -> Nothing
  where
  isAtomicRecField e = case peel e of
    Lit (LitRecord ps) -> A.all (\(Prop _ v) -> isAtomicRecField v) ps
    _ -> isStrictAtomicPure e

rewriteAtomicRecUse
  :: Level -> Set Level -> NeutralExpr -> Set Level -> NeutralExpr -> Maybe NeutralExpr
rewriteAtomicRecUse target recFvs val shadowed expr = case peel expr of
  Let ident l v b ->
    case rewriteAtomicRecUse target recFvs val shadowed v of
      Just v' -> Just (NeutralExpr (Let ident l v' b))
      Nothing
        | l == target -> Nothing
        | otherwise ->
            let
              sh' = if Set.member l recFvs then Set.insert l shadowed else shadowed
            in
              map (\b' -> NeutralExpr (Let ident l v b'))
                (rewriteAtomicRecUse target recFvs val sh' b)
  Lit (LitRecord props) | Set.isEmpty shadowed ->
    map (\ps -> NeutralExpr (Lit (LitRecord ps))) (rewriteProps props)
  App fn args | Set.isEmpty shadowed ->
    map (\a' -> NeutralExpr (App fn a')) (rewriteArgs (NEA.toArray args) >>= NEA.fromArray)
  _ -> Nothing
  where
  rewriteArg arg
    | local target arg = Just val
    | Lit (LitRecord props) <- peel arg =
        map (\ps -> NeutralExpr (Lit (LitRecord ps))) (rewriteProps props)
    | otherwise = Nothing
  rewriteProps props = go 0
    where
    go i = case A.index props i of
      Nothing -> Nothing
      Just (Prop k e) -> case rewriteArg e of
        Just e' -> A.updateAt i (Prop k e') props
        Nothing -> go (i + 1)
  rewriteArgs arr = go 0
    where
    go i = case A.index arr i of
      Nothing -> Nothing
      Just a -> case rewriteArg a of
        Just a' -> A.updateAt i a' arr
        Nothing -> go (i + 1)
