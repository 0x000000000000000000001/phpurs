-- | Scalar replacement analysis and loop-state initialization/update emission
-- | for pure `Control.Monad.Rec.Class` loops.
module Phpurs.CodeGen.Loops.PureLoops.State
  ( emitLoopJump
  , emitLoopJumpExpr
  , emitScalarInit
  , findScalarRecordKeys
  ) where

import Prelude

import Data.Array as Array
import Data.Array.NonEmpty as NEA
import Data.Foldable (all, foldl)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.CodeGen.Context (TranslationContext)
import Phpurs.CodeGen.Expr.Support (Translate, translateValue)
import Phpurs.CodeGen.Loops.Common (countTcoLevel, isLocalTco, peelTco)
import Phpurs.CodeGen.Loops.PureLoops.Support
  ( LoopState(..)
  , PureRecKind(..)
  , ScalarField
  , matchRecordProps
  , propsMatchKeys
  )
import Phpurs.PhpAst (PhpExpr(..))
import PureScript.Backend.Optimizer.Codegen.Tco (TcoExpr(..))
import PureScript.Backend.Optimizer.CoreFn (Ident(..), ModuleName(..), Prop(..), Qualified(..))
import PureScript.Backend.Optimizer.Syntax (BackendAccessor(..), BackendSyntax(..), Level, Pair(..))
import PureScript.Backend.Optimizer.Syntax as Syn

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
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitScalarInit translate ctx nextId fields fieldMap initArg =
  case matchRecordProps initArg of
    Just props | propsMatchKeys props fieldMap ->
      foldl
        ( \acc (Prop k v) ->
            let
              resV = translateValue translate ctx acc.nextId v
              targetVar = fromMaybe "" (Map.lookup k fieldMap)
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
        unpackStmts = map
          (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar initVar) f.key))
          fields
      in
        { stmts: resInit.stmts <> [ PhpAssign initVar resInit.expr ] <> unpackStmts
        , nextId: resInit.nextId + 1
        }

-- | Emit parallel loop-state update and jump to `loopLabel`.
emitLoopJump
  :: Translate
  -> TranslationContext
  -> LoopState
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitLoopJump translate ctx loopState loopLabel nextId nextArg = case loopState of
  BoxedParam paramVar ->
    let
      res = translateValue translate ctx nextId nextArg
    in
      { stmts: res.stmts <> [ PhpAssign paramVar res.expr, PhpGoto loopLabel ]
      , nextId: res.nextId
      }
  ScalarRecord fields fieldMap ->
    emitScalarRecordJump translate ctx fields fieldMap loopLabel nextId nextArg

emitScalarRecordJump
  :: Translate
  -> TranslationContext
  -> Array ScalarField
  -> Map String String
  -> String
  -> Int
  -> TcoExpr
  -> { stmts :: Array PhpExpr, nextId :: Int }
emitScalarRecordJump translate ctx fields fieldMap loopLabel nextId nextArg =
  case matchRecordProps nextArg of
    Just props | propsMatchKeys props fieldMap ->
      let
        evaluated = foldl
          ( \acc (Prop k v) ->
              let
                resV = translateValue translate ctx acc.nextId v
                tmpVar = "__sr_next_" <> show resV.nextId
                targetVar = fromMaybe "" (Map.lookup k fieldMap)
              in
                { stmts: acc.stmts <> resV.stmts <> [ PhpAssign tmpVar resV.expr ]
                , commits: Array.snoc acc.commits (PhpAssign targetVar (PhpVar tmpVar))
                , nextId: resV.nextId + 1
                }
          )
          { stmts: [], commits: [], nextId }
          props
      in
        { stmts: evaluated.stmts <> evaluated.commits <> [ PhpGoto loopLabel ]
        , nextId: evaluated.nextId
        }
    _ ->
      let
        res = translateValue translate ctx nextId nextArg
        dynVar = "__sr_dyn_" <> show res.nextId
        unpackStmts = map
          (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar dynVar) f.key))
          fields
      in
        { stmts:
            res.stmts
              <> [ PhpAssign dynVar res.expr ]
              <> unpackStmts
              <> [ PhpGoto loopLabel ]
        , nextId: res.nextId + 1
        }

emitLoopJumpExpr
  :: LoopState -> String -> Int -> PhpExpr -> { stmts :: Array PhpExpr, nextId :: Int }
emitLoopJumpExpr loopState loopLabel nextId payloadExpr = case loopState of
  BoxedParam paramVar ->
    { stmts: [ PhpAssign paramVar payloadExpr, PhpGoto loopLabel ]
    , nextId
    }
  ScalarRecord fields _ ->
    let
      dynVar = "__sr_dyn_" <> show nextId
      unpackStmts = map
        (\f -> PhpAssign f.var (PhpRecordAccess (PhpVar dynVar) f.key))
        fields
    in
      { stmts: [ PhpAssign dynVar payloadExpr ] <> unpackStmts <> [ PhpGoto loopLabel ]
      , nextId: nextId + 1
      }

findScalarRecordKeys :: PureRecKind -> Level -> TcoExpr -> Maybe (Array String)
findScalarRecordKeys kind paramLvl body = do
  accessedProps <- collectParamProps paramLvl body
  let payloads = collectLoopPayloads kind body
  first <- Array.head payloads
  firstKeys <- recordKeySet first
  if Set.isEmpty firstKeys then Nothing
  else if
    all (\p -> recordKeySet p == Just firstKeys) payloads
      && all (\k -> Set.member k firstKeys) accessedProps then
    Just (Array.fromFoldable firstKeys)
  else
    Nothing

recordKeySet :: TcoExpr -> Maybe (Set String)
recordKeySet expr = do
  props <- matchRecordProps expr
  let keys = map (\(Prop k _) -> k) props
  let keySet = Set.fromFoldable keys
  if Set.size keySet == Array.length props then Just keySet else Nothing

-- | Collect all properties accessed on `paramLvl`. Returns `Nothing` if
-- | `paramLvl` escapes anywhere (used outside `GetProp`, or captured inside a
-- | nested closure / effect thunk / recursive binding).
collectParamProps :: Level -> TcoExpr -> Maybe (Set String)
collectParamProps target expr@(TcoExpr _ syntax) = case syntax of
  Typed _ inner -> collectParamProps target inner
  Syn.TypeApp inner _ -> collectParamProps target inner
  Accessor base (GetProp prop) | isLocalTco target base ->
    Just (Set.singleton prop)
  Local _ l | l == target ->
    Nothing
  Let _ l val body -> do
    s1 <- collectParamProps target val
    if l == target then Just s1
    else Set.union s1 <$> collectParamProps target body
  EffectBind _ l val body -> do
    s1 <- collectParamProps target val
    if l == target then Just s1
    else Set.union s1 <$> collectParamProps target body
  Abs _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedAbs _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  UncurriedEffectAbs _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  EffectDefer _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  LetRec _ _ _ ->
    if countTcoLevel target expr == 0 then Just Set.empty else Nothing
  other ->
    foldl
      (\mbAcc child -> Set.union <$> mbAcc <*> collectParamProps target child)
      (Just Set.empty)
      other

collectLoopPayloads :: PureRecKind -> TcoExpr -> Array TcoExpr
collectLoopPayloads kind expr = case peelTco expr of
  Let _ _ _ body -> collectLoopPayloads kind body
  Branch pairs def ->
    Array.concatMap (\(Pair _ b) -> collectLoopPayloads kind b) (NEA.toArray pairs)
      <> collectLoopPayloads kind def
  Fail _ -> []
  other -> case kind, other of
    RecPure,
    CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
      [ Tuple _ arg ] ->
      [ arg ]
    RecEither,
    CtorSaturated (Qualified (Just (ModuleName "Data.Either")) (Ident "Right")) _ _ _
      [ Tuple _ inner ] ->
      extractLoopArg inner
    RecMaybe,
    CtorSaturated (Qualified (Just (ModuleName "Data.Maybe")) (Ident "Just")) _ _ _
      [ Tuple _ inner ] ->
      extractLoopArg inner
    _, _ -> []

extractLoopArg :: TcoExpr -> Array TcoExpr
extractLoopArg inner = case peelTco inner of
  CtorSaturated (Qualified (Just (ModuleName "Control.Monad.Rec.Class")) (Ident "Loop")) _ _ _
    [ Tuple _ arg ] ->
    [ arg ]
  _ -> []
