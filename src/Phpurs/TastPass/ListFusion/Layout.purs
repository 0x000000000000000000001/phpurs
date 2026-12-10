-- | List ADT layout discovery, shared prefix families, and TAST matchers for
-- | `Phpurs.TastPass.ListFusion`.
module Phpurs.TastPass.ListFusion.Layout
  ( FoldCombiner(..)
  , ListLayout
  , TopFoldProof
  , bLvl
  , collectAbs
  , discoverLayouts
  , isField
  , isNilExpr
  , isPurePredOp
  , isSimpleAdd
  , loopFamily
  , matchCombiner
  , matchConsExpr
  , matchListBranch
  , proveTopFold
  , sieveFamily
  ) where

import Prelude

import Data.Array as A
import Data.Array.NonEmpty as NEA
import Data.Maybe (Maybe(..))
import Data.Newtype (unwrap)
import Data.Set (Set)
import Data.Set as Set
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Data.Tuple (Tuple(..))
import Phpurs.Budget as Budget
import Phpurs.TastPass.Common.NeutralExpr
  ( Binder
  , bounded
  , collectFlatApps
  , distinct
  , integer
  , local
  , peel
  , require
  , typed
  )
import PureScript.Backend.Optimizer.Convert (BackendModule)
import PureScript.Backend.Optimizer.CoreFn
  ( ConstructorType(..)
  , DataDecl
  , ExprType(..)
  , Ident(..)
  , Literal(..)
  , ModuleName(..)
  , ProperName(..)
  , Qualified(..)
  )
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

-- | Shared name-prefix families for generated loop and sieve workers so
-- | `ListFusion` emission and `ArrayRange.isAlreadyGuardedWorker` stay in sync.
loopFamily :: String
loopFamily = "__phpurs_lf_"

sieveFamily :: String
sieveFamily = "__phpurs_sieve_"

type ListLayout =
  { typeName :: String
  , empty :: Qualified Ident
  , cons :: Qualified Ident
  , consName :: String
  , head :: Int
  , tail :: Int
  }

data FoldCombiner = FoldCombiner
  { accLvl :: Level
  , elemLvl :: Level
  , stepBody :: NeutralExpr
  , isPureIntAdd :: Boolean
  }

discoverLayouts :: BackendModule -> Array ListLayout
discoverLayouts mod = A.mapMaybe (layoutFor mod.name) mod.dataDecls

layoutFor :: ModuleName -> DataDecl -> Maybe ListLayout
layoutFor mn decl = do
  require (A.length decl.constructors == 2)
  empty <- A.find (\c -> A.null c.fields) decl.constructors
  cons <- A.find (\c -> A.length c.fields == 2) decl.constructors
  require (empty.name /= cons.name)
  let
    fqn = unwrap mn <> "." <> decl.name
    path = String.split (Pattern ".") fqn
  Tuple elemTy selfTy <- case decl.vars of
    [ v ] -> Just (Tuple (TypeVar v) (ADT fqn path [ TypeVar v ]))
    [] -> Just (Tuple Int (ADT fqn path []))
    _ -> Nothing
  head <- A.findIndex (_ == elemTy) cons.fields
  tail <- A.findIndex (_ == selfTy) cons.fields
  require (head /= tail)
  pure
    { typeName: decl.name
    , empty: qual empty.name
    , cons: qual cons.name
    , consName: cons.name
    , head
    , tail
    }
  where
  qual name = Qualified (Just mn) (Ident name)

collectAbs :: NeutralExpr -> { params :: Array Binder, body :: NeutralExpr }
collectAbs = go []
  where
  go acc expr = case peel expr of
    Abs args body -> go (acc <> NEA.toArray args) body
    _ -> { params: acc, body: expr }

bLvl :: Binder -> Level
bLvl (Tuple _ l) = l

isNilExpr :: ListLayout -> NeutralExpr -> Boolean
isNilExpr layout expr = case peel expr of
  CtorSaturated q _ _ _ fields -> q == layout.empty && A.null fields
  Var q -> q == layout.empty
  _ -> false

matchConsExpr :: ListLayout -> NeutralExpr -> Maybe { head :: NeutralExpr, tail :: NeutralExpr }
matchConsExpr layout expr = case peel expr of
  CtorSaturated q _ _ _ fields
    | q == layout.cons
    , Just (Tuple _ h) <- A.index fields layout.head
    , Just (Tuple _ t) <- A.index fields layout.tail ->
        Just { head: h, tail: t }
  _ -> Nothing

isTag :: Qualified Ident -> Level -> NeutralExpr -> Boolean
isTag ctor subjLvl expr = case peel expr of
  PrimOp (Op1 (OpIsTag name) val) -> name == ctor && local subjLvl val
  _ -> false

isField :: ListLayout -> Level -> Int -> NeutralExpr -> Boolean
isField layout subjLvl idx expr = case peel expr of
  Accessor val acc -> local subjLvl val && acc ==
    GetCtorField layout.cons SumType (ProperName layout.typeName) (Ident layout.consName)
      ("value" <> show idx)
      idx
  _ -> false

matchListBranch
  :: ListLayout
  -> Level
  -> NeutralExpr
  -> Maybe { nilArm :: NeutralExpr, consArm :: NeutralExpr }
matchListBranch layout listLvl expr = case peel expr of
  Branch branches fallback -> case NEA.toArray branches, peel fallback of
    [ Pair c1 b1, Pair c2 b2 ], Fail _
      | isTag layout.empty listLvl c1 && isTag layout.cons listLvl c2 ->
          Just { nilArm: b1, consArm: b2 }
      | isTag layout.cons listLvl c1 && isTag layout.empty listLvl c2 ->
          Just { nilArm: b2, consArm: b1 }
    _, _ -> Nothing
  _ -> Nothing

-- | Binary operators allowed in pure integer filter predicates. `OpMod`
-- | requires either a nonzero integer literal or a divisor in `nonzeroEnvLvls`.
isPurePredOp :: Set Level -> BackendOperator2 -> NeutralExpr -> Boolean
isPurePredOp nonzeroEnvLvls op rhs = case op of
  OpIntOrd _ -> true
  OpBooleanAnd -> true
  OpBooleanOr -> true
  OpIntBitAnd -> true
  OpIntNum OpAdd -> true
  OpIntNum OpSubtract -> true
  OpIntNum OpMultiply -> true
  OpIntNum OpMod -> case integer rhs of
    Just k -> k /= 0
    Nothing -> case peel rhs of
      Local _ l -> Set.member l nonzeroEnvLvls
      _ -> false
  _ -> false

matchCombiner :: NeutralExpr -> Maybe FoldCombiner
matchCombiner expr = case peel expr of
  Var (Qualified (Just (ModuleName "Data.Semiring")) (Ident "intAdd")) ->
    Just (mkOpCombiner OpAdd true)
  Var (Qualified (Just (ModuleName "Data.Semiring")) (Ident "intMul")) ->
    Just (mkOpCombiner OpMultiply false)
  _ -> do
    require (bounded Budget.listLayoutMaxCtors expr)
    let fn = collectAbs expr
    case fn.params of
      [ Tuple _ aLvl, Tuple _ eLvl ] | aLvl /= eLvl -> do
        require (isPureBinaryBody aLvl eLvl fn.body)
        pure
          ( FoldCombiner
              { accLvl: aLvl
              , elemLvl: eLvl
              , stepBody: fn.body
              , isPureIntAdd: isSimpleAdd aLvl eLvl fn.body
              }
          )
      _ -> Nothing

mkOpCombiner :: BackendOperatorNum -> Boolean -> FoldCombiner
mkOpCombiner op isAdd =
  let
    a = typed Int (NeutralExpr (Local (Just (Ident "acc")) (Level 0)))
    e = typed Int (NeutralExpr (Local (Just (Ident "elem")) (Level 1)))
  in
    FoldCombiner
      { accLvl: Level 0
      , elemLvl: Level 1
      , stepBody: typed Int (NeutralExpr (PrimOp (Op2 (OpIntNum op) a e)))
      , isPureIntAdd: isAdd
      }

isPureBinaryBody :: Level -> Level -> NeutralExpr -> Boolean
isPureBinaryBody aLvl eLvl = go
  where
  go e = case peel e of
    Lit (LitInt _) -> true
    Local _ l -> l == aLvl || l == eLvl
    PrimOp (Op2 (OpIntNum op) l r) | op == OpAdd || op == OpSubtract || op == OpMultiply ->
      go l && go r
    _ -> false

isSimpleAdd :: Level -> Level -> NeutralExpr -> Boolean
isSimpleAdd aLvl eLvl e = case peel e of
  PrimOp (Op2 (OpIntNum OpAdd) l r) ->
    (local aLvl l && local eLvl r) || (local eLvl l && local aLvl r)
  _ -> false

type TopFoldProof = { layout :: ListLayout }

proveTopFold :: ModuleName -> Array ListLayout -> Ident -> NeutralExpr -> Maybe TopFoldProof
proveTopFold mn layouts ident expr = do
  require (bounded Budget.proofNodes expr)
  let fn = collectAbs expr
  case fn.params of
    [ cb, acc, lst ] | distinct [ bLvl cb, bLvl acc, bLvl lst ] ->
      A.findMap (matchTopFold mn ident (bLvl cb) (bLvl acc) (bLvl lst) fn.body) layouts
    _ -> Nothing

matchTopFold
  :: ModuleName
  -> Ident
  -> Level
  -> Level
  -> Level
  -> NeutralExpr
  -> ListLayout
  -> Maybe TopFoldProof
matchTopFold mn ident cbLvl accLvl lstLvl body layout = do
  { nilArm, consArm } <- matchListBranch layout lstLvl body
  require (local accLvl nilArm)
  let Tuple callFn callArgs = collectFlatApps consArm
  case peel callFn, callArgs of
    Var (Qualified (Just qm) qi), [ a0, a1, a2 ]
      | qm == mn && qi == ident && local cbLvl a0 && isField layout lstLvl layout.tail a2 ->
          let
            Tuple stepFn stepArgs = collectFlatApps a1
          in
            if local cbLvl stepFn then case stepArgs of
              [ s0, s1 ] | local accLvl s0 && isField layout lstLvl layout.head s1 -> Just
                { layout }
              _ -> Nothing
            else Nothing
    _, _ -> Nothing
