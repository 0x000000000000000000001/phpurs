-- | Shared record-literal analysis and scalarized-field initialization helpers
-- | used across both `PureLoops` (`tailRec` state scalarization) and
-- | `ArrayLoops.FoldScalar` (record accumulator scalarization).
module Phpurs.CodeGen.Loops.ScalarRecord
  ( ScalarField
  , collectRecordPropAccesses
  , emitRecordUnpack
  , emitScalarInit
  , matchRecordProps
  , propsMatchKeys
  , recordKeySet
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (StepOut, countTcoLevel, isLocalTco, peelTco)
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Literal(..), Prop(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level)
import PureScript.Backend.Optimizer.Syntax as Syn

type ScalarField =
  { key :: String
  , var :: String
  }

-- | Match a record literal after peeling outer type annotations.
matchRecordProps :: TcoExpr -> Maybe (Array (Prop TcoExpr))
matchRecordProps expr = case peelTco expr of
  Lit (LitRecord props) -> Just props
  _ -> Nothing

-- | Check that `props` contains unique keys matching `fieldMap` exactly.
propsMatchKeys :: Array (Prop TcoExpr) -> Map String String -> Boolean
propsMatchKeys props fieldMap =
  Array.length props == Map.size fieldMap
    && all (\(Prop k _) -> Map.member k fieldMap) props
    && Set.size (Set.fromFoldable (map (\(Prop k _) -> k) props)) == Array.length props

-- | Extract the unique key set of a record literal, returning `Nothing` for
-- | non-literals or literals with duplicate labels.
recordKeySet :: TcoExpr -> Maybe (Set String)
recordKeySet expr = do
  props <- matchRecordProps expr
  let ks = Set.fromFoldable (map (\(Prop k _) -> k) props)
  if Set.size ks == Array.length props then Just ks else Nothing

-- | Emit assignments unpacking each scalarized field from PHP object `$recVar`.
emitRecordUnpack :: String -> Array ScalarField -> Array PhpExpr
emitRecordUnpack recVar =
  map (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar recVar) f.key))

-- | Initialize scalarized loop-state variables directly from a record literal
-- | when possible (zero allocation), or by unpacking an arbitrary record value
-- | once before loop entry.
emitScalarInit
  :: Translate
  -> TranslationContext
  -> Int
  -> Array ScalarField
  -> Map String String
  -> TcoExpr
  -> StepOut
emitScalarInit translate ctx nextId fields fieldMap initArg =
  case matchRecordProps initArg of
    Just props | propsMatchKeys props fieldMap ->
      foldl
        ( \acc (Prop k v) -> case Map.lookup k fieldMap of
            -- `propsMatchKeys` guarantees every key is present in `fieldMap`.
            Nothing -> acc
            Just targetVar ->
              let
                resV = translateValue translate ctx acc.nextId v
              in
                { stmts: acc.stmts <> resV.stmts <> [ PhpAssign targetVar resV.expr ]
                , nextId: resV.nextId
                }
        )
        { stmts: [], nextId }
        props
    _ ->
      let
        resInit = translateValue translate ctx nextId initArg
        initVar = "__sr_init_" <> show resInit.nextId
      in
        { stmts: resInit.stmts <> [ PhpAssign initVar resInit.expr ]
            <> emitRecordUnpack initVar fields
        , nextId: resInit.nextId + 1
        }

-- | Collect all `GetProp` accesses on local `target`. Returns `Nothing` if
-- | `target` escapes anywhere (used outside `GetProp`, captured in a closure or
-- | effect thunk, or captured by a `LetRec` binding RHS). Non-capturing
-- | `LetRec` blocks recurse into their body.
collectRecordPropAccesses :: Level -> TcoExpr -> Maybe (Set String)
collectRecordPropAccesses target expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> collectRecordPropAccesses target inner
  Syn.TypeApp inner _ -> collectRecordPropAccesses target inner
  Accessor base (GetProp prop) | isLocalTco target base -> Just (Set.singleton prop)
  Local _ l | l == target -> Nothing
  Let _ l val body -> do
    s1 <- collectRecordPropAccesses target val
    if l == target then Just s1
    else Set.union s1 <$> collectRecordPropAccesses target body
  EffectBind _ l val body -> do
    s1 <- collectRecordPropAccesses target val
    if l == target then Just s1
    else Set.union s1 <$> collectRecordPropAccesses target body
  Abs _ _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedAbs _ _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedEffectAbs _ _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  EffectDefer _ -> if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  LetRec l binds body ->
    if l == target then Just Set.empty
    else if all (\(Tuple _ rhs) -> countTcoLevel target rhs == 0) (NEA.toArray binds) then
      collectRecordPropAccesses target body
    else Nothing
  other ->
    foldl
      (\mbAcc child -> Set.union <$> mbAcc <*> collectRecordPropAccesses target child)
      (Just Set.empty)
      other
