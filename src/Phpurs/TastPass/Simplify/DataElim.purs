-- | Direct projection and non-escaping `Let` scalar replacement for record
-- | literals and saturated ADT constructors.
module Phpurs.TastPass.Simplify.DataElim
  ( matchCtorVal
  , tryElimCtorLet
  , tryElimRecordLet
  , tryProjectCtorField
  , tryProjectLitRecord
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
import Phpurs.TastPass.Simplify.Scope (countLevel, isAtomicSafe, mapNonShadowed, maxLevel)
import Phpurs.TastPass.Simplify.Support
  ( collectFlatApps
  , isCheapPure
  , isLocalLevel
  , peel
  , rewrapLetFrames
  )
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
-- | saturated constructor application) when all dropped fields are cheap & pure.
tryProjectCtorField :: NeutralExpr -> Int -> Maybe NeutralExpr
tryProjectCtorField target idx = case matchCtorVal target of
  Just { fields } ->
    case A.index fields idx of
      Just (Tuple _ v)
        | A.all (\(Tuple i (Tuple _ e)) -> i == idx || isCheapPure e)
            (A.mapWithIndex Tuple fields) -> Just v
      _ -> Nothing
  Nothing -> Nothing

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

-- | Scalar-replace a `Let`-bound saturated constructor when every use in `body`
-- | is a direct `GetCtorField` projection or `OpIsTag` check, preserving exact
-- | evaluation order for any non-cheap unused fields.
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
              built = foldl
                ( \acc (Tuple i (Tuple _ v)) ->
                    if Set.member i usedIdxs then
                      if isAtomicSafe v body then
                        acc { fieldExprs = Map.insert i v acc.fieldExprs }
                      else
                        let
                          fLvl = Level acc.nextLvl
                        in
                          { nextLvl: acc.nextLvl + 1
                          , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                          , fieldExprs: Map.insert i (NeutralExpr (Local Nothing fLvl))
                              acc.fieldExprs
                          }
                    else if isCheapPure v then acc
                    else
                      let
                        fLvl = Level acc.nextLvl
                      in
                        acc
                          { nextLvl = acc.nextLvl + 1
                          , frames = A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                          }
                )
                { nextLvl: startLvl, frames: [], fieldExprs: Map.empty }
                (A.mapWithIndex Tuple fields)
              rewritten = replaceCtorProjs lvl qual built.fieldExprs body
            in
              Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreCtorProj :: Level -> NeutralExpr -> Boolean
allUsesAreCtorProj target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  Accessor arg (GetCtorField _ _ _ _ _ _) | isLocalLevel target arg -> true
  PrimOp (Op1 (OpIsTag _) arg) | isLocalLevel target arg -> true
  Let _ l val body ->
    allUsesAreCtorProj target val && (l == target || allUsesAreCtorProj target body)
  EffectBind _ l val body ->
    allUsesAreCtorProj target val && (l == target || allUsesAreCtorProj target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreCtorProj target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreCtorProj target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreCtorProj target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreCtorProj target v) (NEA.toArray binds) &&
          allUsesAreCtorProj target body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreCtorProj target child) true other

collectCtorFieldIdxs :: Level -> NeutralExpr -> Set Int
collectCtorFieldIdxs target (NeutralExpr syntax) = case syntax of
  Accessor arg (GetCtorField _ _ _ _ _ idx) | isLocalLevel target arg -> Set.singleton idx
  Let _ l val body ->
    Set.union (collectCtorFieldIdxs target val)
      (if l == target then Set.empty else collectCtorFieldIdxs target body)
  EffectBind _ l val body ->
    Set.union (collectCtorFieldIdxs target val)
      (if l == target then Set.empty else collectCtorFieldIdxs target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then Set.empty
    else collectCtorFieldIdxs target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectCtorFieldIdxs target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectCtorFieldIdxs target body
  LetRec l binds body ->
    if l == target then Set.empty
    else Set.union
      ( foldl (\s (Tuple _ v) -> Set.union s (collectCtorFieldIdxs target v)) Set.empty
          (NEA.toArray binds)
      )
      (collectCtorFieldIdxs target body)
  other ->
    foldl (\s child -> Set.union s (collectCtorFieldIdxs target child)) Set.empty other

replaceCtorProjs :: Level -> Qualified Ident -> Map Int NeutralExpr -> NeutralExpr -> NeutralExpr
replaceCtorProjs target qual fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetCtorField _ _ _ _ _ idx)
      | isLocalLevel target arg
      , Just rep <- Map.lookup idx fieldExprs -> rep
    PrimOp (Op1 (OpIsTag tag) arg)
      | isLocalLevel target arg ->
          NeutralExpr (Lit (LitBoolean (tag == qual)))
    other -> mapNonShadowed target go other

-- | Direct field projection on a record literal when all dropped fields are cheap & pure.
tryProjectLitRecord :: NeutralExpr -> String -> Maybe NeutralExpr
tryProjectLitRecord target prop = case peel target of
  Lit (LitRecord props) ->
    let
      found = A.find (\(Prop k _) -> k == prop) props
      othersPure = A.all (\(Prop k v) -> k == prop || isCheapPure v) props
    in
      case found of
        Just (Prop _ v) | othersPure -> Just v
        _ -> Nothing
  _ -> Nothing

-- | Scalar-replace a `Let`-bound record literal when every use in `body` is a
-- | direct `GetProp` field projection and unused fields are cheap & pure.
tryElimRecordLet :: Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
tryElimRecordLet lvl val body = case peel val of
  Lit (LitRecord props) | countLevel lvl body > 0 && allUsesAreRecordGetProp lvl body ->
    let
      usedKeys = collectRecordGetProps lvl body
      propMap = Map.fromFoldable (map (\(Prop k v) -> Tuple k v) props)
      allUsedPresent = A.all (\k -> Map.member k propMap) (A.fromFoldable usedKeys)
      unusedPure = A.all (\(Prop k v) -> Set.member k usedKeys || isCheapPure v) props
    in
      if not (allUsedPresent && unusedPure) then Nothing
      else
        let
          startLvl = max (maxLevel val) (maxLevel body) + 1
          built = foldl
            ( \acc (Prop k v) ->
                if not (Set.member k usedKeys) then acc
                else if isAtomicSafe v body then
                  acc { fieldExprs = Map.insert k v acc.fieldExprs }
                else
                  let
                    fLvl = Level acc.nextLvl
                  in
                    { nextLvl: acc.nextLvl + 1
                    , frames: A.snoc acc.frames { ident: Nothing, level: fLvl, value: v }
                    , fieldExprs: Map.insert k (NeutralExpr (Local Nothing fLvl)) acc.fieldExprs
                    }
            )
            { nextLvl: startLvl, frames: [], fieldExprs: Map.empty }
            props
          rewritten = replaceRecordGetProps lvl built.fieldExprs body
        in
          Just (rewrapLetFrames built.frames rewritten)
  _ -> Nothing

allUsesAreRecordGetProp :: Level -> NeutralExpr -> Boolean
allUsesAreRecordGetProp target (NeutralExpr syntax) = case syntax of
  Local _ l -> l /= target
  Accessor arg (GetProp _) | isLocalLevel target arg -> true
  Let _ l val body ->
    allUsesAreRecordGetProp target val && (l == target || allUsesAreRecordGetProp target body)
  EffectBind _ l val body ->
    allUsesAreRecordGetProp target val && (l == target || allUsesAreRecordGetProp target body)
  Abs params body ->
    A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) || allUsesAreRecordGetProp target body
  UncurriedAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreRecordGetProp target body
  UncurriedEffectAbs params body ->
    A.any (\(Tuple _ l) -> l == target) params || allUsesAreRecordGetProp target body
  LetRec l binds body ->
    l == target ||
      ( A.all (\(Tuple _ v) -> allUsesAreRecordGetProp target v) (NEA.toArray binds) &&
          allUsesAreRecordGetProp target body
      )
  other ->
    foldl (\acc child -> acc && allUsesAreRecordGetProp target child) true other

collectRecordGetProps :: Level -> NeutralExpr -> Set String
collectRecordGetProps target (NeutralExpr syntax) = case syntax of
  Accessor arg (GetProp k) | isLocalLevel target arg -> Set.singleton k
  Let _ l val body ->
    Set.union (collectRecordGetProps target val)
      (if l == target then Set.empty else collectRecordGetProps target body)
  EffectBind _ l val body ->
    Set.union (collectRecordGetProps target val)
      (if l == target then Set.empty else collectRecordGetProps target body)
  Abs params body ->
    if A.any (\(Tuple _ l) -> l == target) (NEA.toArray params) then Set.empty
    else collectRecordGetProps target body
  UncurriedAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectRecordGetProps target body
  UncurriedEffectAbs params body ->
    if A.any (\(Tuple _ l) -> l == target) params then Set.empty
    else collectRecordGetProps target body
  LetRec l binds body ->
    if l == target then Set.empty
    else Set.union
      ( foldl (\s (Tuple _ v) -> Set.union s (collectRecordGetProps target v)) Set.empty
          (NEA.toArray binds)
      )
      (collectRecordGetProps target body)
  other ->
    foldl (\s child -> Set.union s (collectRecordGetProps target child)) Set.empty other

replaceRecordGetProps :: Level -> Map String NeutralExpr -> NeutralExpr -> NeutralExpr
replaceRecordGetProps target fieldExprs = go
  where
  go (NeutralExpr syntax) = case syntax of
    Accessor arg (GetProp k)
      | isLocalLevel target arg
      , Just rep <- Map.lookup k fieldExprs -> rep
    other -> mapNonShadowed target go other
